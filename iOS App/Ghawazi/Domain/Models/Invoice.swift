// Task 126 — Invoice-due tracker model. A freelancer's outstanding invoice: who owes, how much, when it's
// due, and whether it's been paid. Pure value type — integer minor units, ISO currency code — so it is
// offline-first and deterministic. The due/overdue computation lives in `InvoiceTracker`.
import Foundation

/// The settlement state of an invoice.
public enum InvoiceStatus: String, Codable, Hashable, Sendable, CaseIterable {
    /// Issued, not yet paid.
    case open = "open"
    /// Paid in full.
    case paid = "paid"
    /// Written off / cancelled — excluded from "owed to you" totals but kept for records.
    case cancelled = "cancelled"

    public var displayNameEn: String {
        switch self {
        case .open: return "Open"
        case .paid: return "Paid"
        case .cancelled: return "Cancelled"
        }
    }
    public var displayNameAr: String {
        switch self {
        case .open: return "مفتوحة"
        case .paid: return "مدفوعة"
        case .cancelled: return "ملغاة"
        }
    }
    public func displayName(locale: Locale = .current) -> String {
        locale.language.languageCode?.identifier == "ar" ? displayNameAr : displayNameEn
    }
}

/// A single invoice the user has issued to a client.
public struct Invoice: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    /// User-facing invoice number / reference, e.g. "INV-2026-014".
    public var number: String
    /// Client / payer name.
    public var client: String
    /// Invoice total, in minor units of `currencyCode` (VAT-inclusive — what the client owes).
    public var amountMinor: Int64
    public var currencyCode: String
    /// When the invoice was issued.
    public var issueDate: Date
    /// When payment is due.
    public var dueDate: Date
    public var status: InvoiceStatus
    /// When it was marked paid (nil unless `status == .paid`).
    public var paidDate: Date?
    public var note: String?
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        number: String,
        client: String,
        amountMinor: Int64,
        currencyCode: String,
        issueDate: Date,
        dueDate: Date,
        status: InvoiceStatus = .open,
        paidDate: Date? = nil,
        note: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.number = number
        self.client = client
        self.amountMinor = amountMinor
        self.currencyCode = currencyCode.uppercased()
        self.issueDate = issueDate
        self.dueDate = dueDate
        self.status = status
        self.paidDate = paidDate
        self.note = note
        self.createdAt = createdAt
    }

    public var currency: Currency { Currency(code: currencyCode) }
    public var amount: Money { Money(amountMinor: amountMinor, currency: currency) }

    /// Whether the invoice is still awaiting payment (open).
    public var isOutstanding: Bool { status == .open }

    /// Whether an OPEN invoice is past its due date at `now`. Paid/cancelled invoices are never overdue.
    public func isOverdue(at now: Date = Date(), calendar: Calendar = ReportingService.reportCalendar) -> Bool {
        guard status == .open else { return false }
        return calendar.startOfDay(for: dueDate) < calendar.startOfDay(for: now)
    }

    /// Whole days until due (negative when overdue), measured on the report calendar. `nil` for
    /// paid/cancelled invoices (nothing to count down).
    public func daysUntilDue(now: Date = Date(), calendar: Calendar = ReportingService.reportCalendar) -> Int? {
        guard status == .open else { return nil }
        let from = calendar.startOfDay(for: now)
        let to = calendar.startOfDay(for: dueDate)
        return calendar.dateComponents([.day], from: from, to: to).day
    }
}
