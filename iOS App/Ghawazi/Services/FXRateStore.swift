// A manual/optional FX-rate book: stores rate observations per pair, exposes the latest + a history.
import Foundation

/// An in-memory, `Codable` book of `ExchangeRate` observations, keyed by pair. Pure value type so a host
/// can persist it (JSON) and unit tests need no storage. Offline-first: every rate is user-entered or
/// from an OPTIONAL refresh — the app never blocks on a network for FX.
///
/// History is kept (not just the latest) so task 88's chart can plot a series and task 87's alert can
/// see direction. Observations are deduped by (pair, asOf-day, source) — re-entering today's manual rate
/// replaces it rather than piling up.
public struct FXRateBook: Codable, Sendable, Equatable {

    private var rates: [ExchangeRate] = []

    // Memoization (PERF-057/060): derived, non-encoded caches rebuilt from `rates` on every mutation.
    // `index` groups observations by `pairKey` in original insertion order (identical to filtering
    // `rates`), so per-pair reads skip the O(n) full-array rescan. `cachedPairs` precomputes the
    // pair-picker list. Only `rates` participates in Codable/Equatable; the caches are pure functions of
    // it, rebuilt in `init`, `record`, and on decode.
    private var index: [String: [ExchangeRate]] = [:]
    private var cachedPairs: [String] = []

    public init(_ rates: [ExchangeRate] = []) {
        self.rates = rates
        rebuildCaches()
    }

    private enum CodingKeys: String, CodingKey { case rates }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.rates = try container.decode([ExchangeRate].self, forKey: .rates)
        rebuildCaches()
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(rates, forKey: .rates)
    }

    // Equality is defined solely by observations; the caches are derived and never encoded/compared.
    public static func == (lhs: FXRateBook, rhs: FXRateBook) -> Bool { lhs.rates == rhs.rates }

    /// Rebuild the per-pair index + pair list from `rates`. Called on any mutation of `rates` so reads
    /// never rescan the whole array. Preserves original order within each pair (so `latest`'s `.max` and
    /// `history`'s sort see the same input a `filter` would have produced).
    private mutating func rebuildCaches() {
        var idx: [String: [ExchangeRate]] = [:]
        for r in rates { idx[r.pairKey, default: []].append(r) }
        self.index = idx
        // `pairs` is first-seen order over the newest-first global sort — replicate `all`'s ordering.
        var seen = Set<String>()
        var out: [String] = []
        for r in rates.sorted(by: { $0.asOf > $1.asOf }) where seen.insert(r.pairKey).inserted {
            out.append(r.pairKey)
        }
        self.cachedPairs = out
    }

    /// All stored observations, newest first.
    public var all: [ExchangeRate] {
        rates.sorted { $0.asOf > $1.asOf }
    }

    /// Record a rate, replacing a same-pair/same-day/same-source observation if present (so editing
    /// today's rate doesn't create duplicates). Returns the updated book (value semantics).
    public mutating func record(_ rate: ExchangeRate, calendar: Calendar = ReportingService.reportCalendar) {
        let day = calendar.startOfDay(for: rate.asOf)
        // Dedup keeps at most one observation per (pair, day, source), so replace that single slot in
        // place when it exists rather than compacting the whole array; append otherwise.
        if let idx = rates.firstIndex(where: {
            $0.pairKey == rate.pairKey
                && $0.source == rate.source
                && calendar.startOfDay(for: $0.asOf) == day
        }) {
            rates[idx] = rate
        } else {
            rates.append(rate)
        }
        rebuildCaches()
    }

    /// The most-recent observation for a pair, or `nil` if the pair is unknown.
    ///
    /// M-04: a user-entered `.manual` rate is a deliberate correction and must never be silently
    /// shadowed by a later optional `.refreshed` fetch (spec: custom overrides fetched, never
    /// auto-refreshed). The previous rule only protected `.manual` on an exact `asOf` tie, so a
    /// `.refreshed` observation stamped *after* the manual entry would win outright. Prefer the newest
    /// `.manual` observation whenever the pair has one at all; only fall back to the newest `.refreshed`
    /// observation when there is no manual entry for the pair.
    public func latest(base: String, quote: String) -> ExchangeRate? {
        let key = "\(base.uppercased())/\(quote.uppercased())"
        guard let observations = index[key], !observations.isEmpty else { return nil }
        let manualObservations = observations.filter { $0.source == .manual }
        let candidates = manualObservations.isEmpty ? observations : manualObservations
        return candidates.max { $0.asOf < $1.asOf }
    }

    /// The chronological (oldest→newest) history for a pair — for the history chart (task 88).
    public func history(base: String, quote: String) -> [ExchangeRate] {
        let key = "\(base.uppercased())/\(quote.uppercased())"
        return (index[key] ?? []).sorted { $0.asOf < $1.asOf }
    }

    /// Distinct pairs that have at least one observation, for a pair picker.
    public var pairs: [String] { cachedPairs }

    /// A resolved rate enriched with provenance the bare `ExchangeRate` can't carry (FX-11). Wraps the
    /// resolved rate with two signals a caller needs to display honestly:
    ///  - `isInverseOnly`: `true` when the rate was DERIVED by inverting the reverse pair because no direct
    ///    observation exists (e.g. only OMR/USD stored, USD/OMR requested). The shown figure is a computed
    ///    reciprocal rounded to micros, not a quoted rate — UI can flag that provenance.
    ///  - `observedAsOf`: the `asOf` of the UNDERLYING observation this rate came from, for staleness UI.
    ///    For a direct hit it equals `rate.asOf`. For an inverse derivation it is the reverse observation's
    ///    REAL timestamp — deliberately NOT the request time that `rate.asOf` carries (the synthesized
    ///    inverse keeps request time so persisting it never pollutes history with a fake past-day
    ///    observation; staleness must instead be judged against when the source rate was actually seen).
    public struct ResolvedRate: Hashable, Sendable {
        public let rate: ExchangeRate
        public let isInverseOnly: Bool
        public let observedAsOf: Date

        public init(rate: ExchangeRate, isInverseOnly: Bool, observedAsOf: Date) {
            self.rate = rate
            self.isInverseOnly = isInverseOnly
            self.observedAsOf = observedAsOf
        }
    }

    /// Resolve a pair to a rate plus provenance (FX-11), falling back to the INVERSE of the reverse pair
    /// when only that direction was entered. The inverse is computed in exact integer micros (no `Double`),
    /// so precision is preserved regardless of either currency's decimal scale (OMR is 3, never assume 2).
    /// Returns `nil` if neither direction exists.
    public func resolve(base: String, quote: String, asOf: Date = Date()) -> ResolvedRate? {
        let direct = latest(base: base, quote: quote)
        let reverse = latest(base: quote, quote: base)
        // A user override applies in either direction, even when there is a
        // refreshed quote in the requested direction. Direct manual wins ties.
        if let direct, direct.source == .manual || reverse?.source != .manual {
            guard direct.rateMicros > 0 else { return nil }
            return ResolvedRate(rate: direct, isInverseOnly: false, observedAsOf: direct.asOf)
        }
        if let reverse, reverse.rateMicros > 0 {
            // inverse micros = round(1e6 × 1e6 / reverseMicros)
            let num = ExchangeRate.microsPerUnit.multipliedReportingOverflow(by: ExchangeRate.microsPerUnit)
            guard !num.overflow else { return nil }
            let inv = FXConverter.roundedDivide(num.partialValue, by: reverse.rateMicros)
            // Preserve observation metadata even if the reciprocal rounds to zero.
            // Pricing callers reject unusable observations in resolvedRate and convert.
            // Stamp the synthesized inverse with the REQUEST time, not the reverse rate's old `asOf`: this
            // is a derived value, not a fresh observation of `base/quote`. Using the old timestamp would
            // fool freshness/staleness UI and, if a caller persisted it, pollute history with a fake
            // observation on a past day. The reverse rate's real `asOf` is surfaced via `observedAsOf`.
            let rate = ExchangeRate(base: base, quote: quote, rateMicros: inv, asOf: asOf, source: reverse.source)
            return ResolvedRate(rate: rate, isInverseOnly: true, observedAsOf: reverse.asOf)
        }
        return nil
    }

    /// Latest rate for a pair as the resolved `ExchangeRate`, falling back to the INVERSE of the reverse
    /// pair when only that direction was entered (e.g. user stored OMR/USD, asks for USD/OMR). The inverse
    /// is computed in exact integer micros. Returns `nil` if neither direction exists.
    ///
    /// Thin wrapper over `resolve` for callers that only need the rate; use `resolve` to also learn whether
    /// the rate was inverse-derived and when its underlying observation was actually seen (FX-11).
    public func resolvedRate(base: String, quote: String, asOf: Date = Date()) -> ExchangeRate? {
        guard let rate = resolve(base: base, quote: quote, asOf: asOf)?.rate, rate.rateMicros > 0 else { return nil }
        return rate
    }
}

/// UserDefaults-backed persistence for the FX book (mirrors `BalanceLedgerStore`). JSON blob under one
/// key; off-main-safe reads for any background path.
public enum FXRateStore {
    public static let defaultsKey = "ghawazi.fxRateBook"

    static func read(defaults: UserDefaults = .standard) throws -> FXRateBook {
        guard defaults.object(forKey: defaultsKey) != nil else { return FXRateBook() }
        guard let data = defaults.data(forKey: defaultsKey) else { throw CocoaError(.fileReadCorruptFile) }
        return try JSONDecoder().decode(FXRateBook.self, from: data)
    }

    public static func load(defaults: UserDefaults = .standard) -> FXRateBook {
        guard let data = defaults.data(forKey: defaultsKey),
              let book = try? JSONDecoder().decode(FXRateBook.self, from: data) else {
            return FXRateBook()
        }
        return book
    }

    public static func save(_ book: FXRateBook, defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(book) else { return }
        defaults.set(data, forKey: defaultsKey)
    }
}
