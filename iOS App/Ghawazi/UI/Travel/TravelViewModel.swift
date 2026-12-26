// Drives the Travel & FX screen: loads trips, FX rates, alerts; computes budget/fee/detection.
import SwiftUI

/// View model for the Travel & FX hub. Keeps the SwiftUI body thin and the math in the pure services
/// (`TripBudgetService`, `ForeignFeeService`, `TripDetector`, `FXTargetAlertService`). Persists via the
/// UserDefaults-backed stores; all gating is decided from the injected entitlement/advanced inputs.
@MainActor
final class TravelViewModel: ObservableObject {
    @Published private(set) var trips: TripBook = TripBook()
    @Published private(set) var fxBook: FXRateBook = FXRateBook()
    @Published private(set) var alerts: [FXTargetAlert] = []
    @Published private(set) var suggestions: [TripSuggestion] = []

    /// Foreign-transaction fee assumption in basis points (3% default). Persisted.
    @AppStorage("ghawazi.foreignFeeBasisPoints") var feeBasisPoints: Int = ForeignFeeService.defaultFeeBasisPoints

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        _feeBasisPoints = AppStorage(wrappedValue: ForeignFeeService.defaultFeeBasisPoints,
                                    "ghawazi.foreignFeeBasisPoints", store: defaults)
    }

    private let tripBudget = TripBudgetService()
    private let feeService = ForeignFeeService()
    private let detector = TripDetector()
    private let alertService = FXTargetAlertService()

    /// All transactions, supplied by the host on appear (the repository is async).
    private var transactions: [Transaction] = []
    /// Ledger aggregation is refreshed on snapshot/trip changes, never on each SwiftUI body pass.
    /// Keep time-dependent pacing outside this cache so crossing a day boundary stays correct.
    private var tripSpend: [Trip: Money] = [:]

    func reloadStores() {
        trips = TripStore.load(defaults: defaults)
        rebuildTripSpend()
        fxBook = FXRateStore.load(defaults: defaults)
        alerts = FXTargetAlertStore.load(defaults: defaults)
    }

    /// Keep the full ledger for detection and every trip detail. Fee methods separately scope this
    /// snapshot to the active trip, so historical details never inherit another trip's narrowed data.
    func setTransactions(_ txs: [Transaction], homeCurrencyCode: String) {
        transactions = txs
        rebuildTripSpend()
        suggestions = detector.detect(transactions: txs,
                                      homeCurrencyCode: homeCurrencyCode,
                                      existingTrips: trips.all)
    }

    // MARK: - Trips

    var activeTrip: Trip? { trips.activeTrip() }

    func budgetProgress(for trip: Trip, now: Date = Date()) -> TripBudgetProgress {
        let spent: Money
        if let cached = tripSpend[trip] {
            spent = cached
        } else {
            // A detail can retain a trip value after it is edited/deleted. Resolve that value once
            // against the current snapshot too; a later snapshot refresh clears these entries.
            spent = tripBudget.spent(on: trip, transactions: transactions)
            tripSpend[trip] = spent
        }
        return tripBudget.progress(for: trip, spent: spent, now: now)
    }

    private func rebuildTripSpend() {
        tripSpend.removeAll(keepingCapacity: true)
        for trip in trips.all {
            tripSpend[trip] = tripBudget.spent(on: trip, transactions: transactions)
        }
    }

    func saveTrip(_ trip: Trip) {
        trips.upsert(trip)
        rebuildTripSpend()
        TripStore.save(trips, defaults: defaults)
        // A new/edited trip can absorb a previously-suggested run.
        suggestions.removeAll { $0.tripCurrencyCode == trip.tripCurrencyCode && trip.dateRange.overlaps(min($0.startDate, $0.endDate)...max($0.startDate, $0.endDate)) }
    }

    func deleteTrip(id: UUID) {
        trips.remove(id: id)
        rebuildTripSpend()
        TripStore.save(trips, defaults: defaults)
    }

    func acceptSuggestion(_ suggestion: TripSuggestion, name: String) {
        saveTrip(suggestion.makeTrip(name: name))
        suggestions.removeAll { $0.id == suggestion.id }
    }

    func dismissSuggestion(_ suggestion: TripSuggestion) {
        suggestions.removeAll { $0.id == suggestion.id }
    }

    // MARK: - FX rates

    func recordRate(base: String, quote: String, decimal: String, asOf: Date = Date()) -> Bool {
        guard let rate = ExchangeRate(base: base, quote: quote, decimalRate: decimal, asOf: asOf) else { return false }
        fxBook.record(rate)
        FXRateStore.save(fxBook, defaults: defaults)
        return true
    }

    func rateHistory(base: String, quote: String) -> [ExchangeRate] {
        fxBook.history(base: base, quote: quote)
    }

    // MARK: - Target alerts

    var triggeredAlerts: [FXTargetAlertService.TriggeredAlert] {
        alertService.met(alerts: alerts, book: fxBook)
    }

    func addAlert(base: String, quote: String, decimalTarget: String, direction: FXTargetAlert.Direction) -> Bool {
        guard let alert = FXTargetAlert(base: base, quote: quote, decimalTarget: decimalTarget, direction: direction) else { return false }
        alerts.append(alert)
        FXTargetAlertStore.save(alerts, defaults: defaults)
        return true
    }

    func deleteAlert(id: UUID) {
        alerts.removeAll { $0.id == id }
        FXTargetAlertStore.save(alerts, defaults: defaults)
    }

    // MARK: - Foreign fees

    func feeSummaries(homeCurrency: Currency, now: Date = Date()) -> [ForeignFeeSummary] {
        feeService.summaries(transactions: transactions, homeCurrency: homeCurrency,
                             feeBasisPoints: feeBasisPoints, book: fxBook,
                             in: trips.activeTrip(at: now)?.dateRange, now: now)
    }

    func totalEstimatedFee(homeCurrency: Currency, now: Date = Date()) -> Money {
        feeService.totalEstimatedFee(transactions: transactions, homeCurrency: homeCurrency,
                                     feeBasisPoints: feeBasisPoints, book: fxBook,
                                     in: trips.activeTrip(at: now)?.dateRange, now: now)
    }
}
