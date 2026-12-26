// Task 125 — Mileage / per-diem log entry. A manual record of a business trip's reimbursable mileage
// and/or a per-diem day allowance, so a freelancer can claim travel costs alongside their expense report
// (task 124). Pure value type — integer minor units for money, integer metres for distance — offline and
// deterministic. Manual entry only (it's a self-reported claim), which matches the product rule that
// manual entry must always work.
import Foundation

/// One mileage-and/or-per-diem claim line.
///
/// Distance is stored as integer **metres** (like money's minor units) so unit display (km vs miles) is a
/// presentation concern and the stored value never loses precision to a Double. The reimbursable amount is
/// `Money` (integer minor units) — either entered directly or computed by `MileagePerDiemCalculator` from
/// a per-km rate.
public struct MileageEntry: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    /// The day of travel.
    public var date: Date
    /// Free-text purpose / route, e.g. "Client site visit — Muscat → Sohar".
    public var purpose: String?
    /// Distance travelled, in integer metres. `0` for a pure per-diem (no-driving) day.
    public var distanceMetres: Int64
    /// Number of per-diem days claimed for this entry (e.g. an overnight trip = 2). `0` = none.
    public var perDiemDays: Int
    /// The total reimbursable amount for this entry, in minor units of `currencyCode`. This is the stored
    /// claim figure; `MileagePerDiemCalculator` can derive it from rates, or the user can enter it.
    public var amountMinor: Int64
    /// ISO currency code for `amountMinor` (the user's home/business currency).
    public var currencyCode: String
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        date: Date,
        purpose: String? = nil,
        distanceMetres: Int64 = 0,
        perDiemDays: Int = 0,
        amountMinor: Int64 = 0,
        currencyCode: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.date = date
        self.purpose = purpose
        self.distanceMetres = Swift.max(0, distanceMetres)
        self.perDiemDays = Swift.max(0, perDiemDays)
        self.amountMinor = amountMinor
        self.currencyCode = currencyCode.uppercased()
        self.createdAt = createdAt
    }

    /// The claim's currency, resolved with its known scale.
    public var currency: Currency { Currency(code: currencyCode) }
    /// The reimbursable amount as `Money`.
    public var amount: Money { Money(amountMinor: amountMinor, currency: currency) }
    /// Distance in kilometres (presentation only), exact to 3 decimals via metre integers.
    public var distanceKilometres: Double { Double(distanceMetres) / 1000 }
    /// Distance in miles (presentation only).
    public var distanceMiles: Double { Double(distanceMetres) / 1609.344 }
}
