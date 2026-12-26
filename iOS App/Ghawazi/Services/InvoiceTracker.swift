// Task 126 — Invoice-due tracker. Pure, deterministic queries over a list of `Invoice`s: what's
// outstanding, what's overdue, what's due soon, and the per-currency totals owed. Offline, no AI,
// integer minor units, no implicit FX (one currency per total). Mirrors `ReportingService`'s posture.
import Foundation

/// An invoice bucketed by its due status relative to "now".
public enum InvoiceDueState: String, Hashable, Sendable {
    /// Open and already past its due date.
    case overdue
    /// Open and due within the "soon" window (default 7 days).
    case dueSoon
    /// Open and due later than the soon window.
    case upcoming
    /// Paid or cancelled — settled.
    case settled
}

/// Per-currency outstanding totals.
public struct InvoiceOutstanding: Hashable, Sendable, Identifiable {
    public let currency: Currency
    /// All OPEN invoices' total (overdue + due-soon + upcoming).
    public let outstanding: Money
    /// Of that, the OVERDUE portion.
    public let overdue: Money
    /// Count of open invoices.
    public let openCount: Int
    /// Count of overdue invoices.
    public let overdueCount: Int

    public var id: String { currency.code }
}

/// Pure invoice queries. Stateless; pass the invoices + `now`, get the answer.
public struct InvoiceTracker: Sendable {

    /// Days-out threshold for the "due soon" bucket. Default one week.
    public let dueSoonWindowDays: Int

    public init(dueSoonWindowDays: Int = 7) {
        self.dueSoonWindowDays = Swift.max(0, dueSoonWindowDays)
    }

    /// Classify a single invoice at `now`.
    public func dueState(of invoice: Invoice, now: Date = Date(), calendar: Calendar = ReportingService.reportCalendar) -> InvoiceDueState {
        guard invoice.status == .open else { return .settled }
        guard let days = invoice.daysUntilDue(now: now, calendar: calendar) else { return .settled }
        if days < 0 { return .overdue }
        if days <= dueSoonWindowDays { return .dueSoon }
        return .upcoming
    }

    /// All OPEN invoices, sorted by due date ascending (most-urgent first), with overdue naturally
    /// leading. Paid/cancelled are excluded.
    public func outstandingInvoices(_ invoices: [Invoice], now: Date = Date()) -> [Invoice] {
        invoices
            .filter { $0.status == .open }
            .sorted {
                $0.dueDate != $1.dueDate ? $0.dueDate < $1.dueDate : $0.id.uuidString < $1.id.uuidString
            }
    }

    /// OPEN invoices past their due date at `now`, most-overdue first.
    public func overdueInvoices(_ invoices: [Invoice], now: Date = Date(), calendar: Calendar = ReportingService.reportCalendar) -> [Invoice] {
        invoices
            .filter { $0.isOverdue(at: now, calendar: calendar) }
            .sorted {
                $0.dueDate != $1.dueDate ? $0.dueDate < $1.dueDate : $0.id.uuidString < $1.id.uuidString
            }
    }

    /// OPEN invoices due within the soon-window (today … +window days), excluding already-overdue ones.
    public func dueSoonInvoices(_ invoices: [Invoice], now: Date = Date(), calendar: Calendar = ReportingService.reportCalendar) -> [Invoice] {
        outstandingInvoices(invoices, now: now).filter { dueState(of: $0, now: now, calendar: calendar) == .dueSoon }
    }

    /// Per-currency outstanding + overdue totals. One entry per currency that has an open invoice, sorted
    /// by currency code (no implicit FX, mirroring `ReportingService.spendingCurrencies`).
    public func outstandingTotals(_ invoices: [Invoice], now: Date = Date(), calendar: Calendar = ReportingService.reportCalendar) -> [InvoiceOutstanding] {
        var openMinor: [String: Int64] = [:]
        var overdueMinor: [String: Int64] = [:]
        var openCount: [String: Int] = [:]
        var overdueCount: [String: Int] = [:]
        var scaleByCode: [String: Int] = [:]

        for inv in invoices where inv.status == .open {
            let code = inv.currencyCode
            scaleByCode[code] = inv.currency.minorUnitScale
            openMinor[code, default: 0] += inv.amountMinor
            openCount[code, default: 0] += 1
            if inv.isOverdue(at: now, calendar: calendar) {
                overdueMinor[code, default: 0] += inv.amountMinor
                overdueCount[code, default: 0] += 1
            }
        }

        return openMinor.keys.sorted().map { code in
            let currency = Currency(code: code, minorUnitScale: scaleByCode[code] ?? Currency(code: code).minorUnitScale)
            return InvoiceOutstanding(
                currency: currency,
                outstanding: Money(amountMinor: openMinor[code] ?? 0, currency: currency),
                overdue: Money(amountMinor: overdueMinor[code] ?? 0, currency: currency),
                openCount: openCount[code] ?? 0,
                overdueCount: overdueCount[code] ?? 0
            )
        }
    }

    // MARK: - NF-099 — Per-client ledger
    //
    // `outstandingTotals` answers "how much is owed to me, per currency" but never "how much has
    // Client X paid / still owes me". `Invoice.client` already carries the payer, so we can roll up
    // issued / paid / outstanding / overdue and the average days-to-pay per client — deterministic,
    // offline, integer minor units. As elsewhere in this file there is NO implicit FX: a client who
    // invoices in two currencies yields two rows (one per currency). Premium (freelance tier) gating
    // lives at the call site (entitlement check) — the math itself is pure.

    /// A per-(client, currency) rollup of everything that client has been billed and has settled.
    public struct InvoiceClientLedger: Hashable, Sendable, Identifiable {
        /// Client / payer name (verbatim, after the tracker's normalization key — see `clientLedgers`).
        public let client: String
        public let currency: Currency

        /// Total of every NON-cancelled invoice issued to this client (open + paid).
        public let issued: Money
        /// Total marked paid.
        public let paid: Money
        /// Total still open, derived structurally as `issued − paid` (both over the non-cancelled set).
        /// Equal to the sum of open invoices while status ∈ {open, paid, cancelled}.
        public let outstanding: Money
        /// Of the outstanding amount, the portion that is overdue at `now`.
        public let overdue: Money

        /// Count of non-cancelled invoices issued.
        public let invoiceCount: Int
        /// Count of paid invoices.
        public let paidCount: Int
        /// Count of still-open invoices.
        public let openCount: Int
        /// Count of overdue invoices.
        public let overdueCount: Int

        /// Mean whole days between issue and payment across this client's PAID invoices, rounded to the
        /// nearest day. `nil` when the client has no paid invoice yet (nothing to average). Never negative.
        public let averageDaysToPay: Int?

        /// Stable identity: client + currency, so two-currency clients don't collide.
        public var id: String { "\(client)|\(currency.code)" }

        /// Whether this client currently owes anything.
        public var hasOutstanding: Bool { outstanding.amountMinor > 0 }
    }

    /// Normalization key used to group invoices by client so that "Acme", "acme" and " Acme " collapse
    /// into one ledger row. Display uses the first verbatim spelling encountered (sorted for determinism).
    private func clientKey(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Per-client (and per-currency) ledgers: issued / paid / outstanding / overdue + counts and the
    /// average days-to-pay. One row per (client, currency); cancelled invoices are excluded from the
    /// money totals but their clients still appear if they have any non-cancelled invoice. Sorted by
    /// outstanding-descending then client name, so the biggest debtors lead.
    public func clientLedgers(_ invoices: [Invoice], now: Date = Date(), calendar: Calendar = ReportingService.reportCalendar) -> [InvoiceClientLedger] {
        // Accumulator per (clientKey|currencyCode).
        struct Acc {
            var displayName: String
            var displayDate: Date // issueDate of the invoice that supplied displayName
            var currencyCode: String
            var scale: Int
            var issuedMinor: Int64 = 0
            var paidMinor: Int64 = 0
            var overdueMinor: Int64 = 0
            var invoiceCount: Int = 0
            var paidCount: Int = 0
            var openCount: Int = 0
            var overdueCount: Int = 0
            var daysToPaySum: Int = 0
            var daysToPayN: Int = 0
        }

        var byKey: [String: Acc] = [:]

        for inv in invoices where inv.status != .cancelled {
            let cKey = clientKey(inv.client)
            let code = inv.currencyCode
            let key = "\(cKey)|\(code)"

            let cleanedName = inv.client.trimmingCharacters(in: .whitespacesAndNewlines)
            var acc = byKey[key] ?? Acc(displayName: cleanedName, displayDate: inv.issueDate, currencyCode: code, scale: inv.currency.minorUnitScale)
            // Display the trimmed spelling from the most recently issued invoice, falling
            // back to lexicographic order only to break exact-date ties for determinism.
            if inv.issueDate > acc.displayDate
                || (inv.issueDate == acc.displayDate && cleanedName < acc.displayName) {
                acc.displayName = cleanedName
                acc.displayDate = inv.issueDate
            }

            acc.invoiceCount += 1
            acc.issuedMinor += inv.amountMinor

            switch inv.status {
            case .paid:
                acc.paidMinor += inv.amountMinor
                acc.paidCount += 1
                if let d = daysBetween(inv.issueDate, inv.paidDate, calendar: calendar) {
                    acc.daysToPaySum += Swift.max(0, d)
                    acc.daysToPayN += 1
                }
            case .open:
                acc.openCount += 1
                if inv.isOverdue(at: now, calendar: calendar) {
                    acc.overdueMinor += inv.amountMinor
                    acc.overdueCount += 1
                }
            case .cancelled:
                break // already filtered
            }

            byKey[key] = acc
        }

        let ledgers: [InvoiceClientLedger] = byKey.values.map { acc in
            let currency = Currency(code: acc.currencyCode, minorUnitScale: acc.scale)
            let avg: Int? = acc.daysToPayN > 0
                ? Int((Double(acc.daysToPaySum) / Double(acc.daysToPayN)).rounded())
                : nil
            return InvoiceClientLedger(
                client: acc.displayName,
                currency: currency,
                issued: Money(amountMinor: acc.issuedMinor, currency: currency),
                paid: Money(amountMinor: acc.paidMinor, currency: currency),
                // Structural invariant: outstanding == issued − paid (both accumulated over the same
                // non-cancelled set), so the field can never diverge from the documented formula even
                // if the status set grows. Non-negative by construction (paid ⊆ issued).
                outstanding: Money(amountMinor: acc.issuedMinor - acc.paidMinor, currency: currency),
                overdue: Money(amountMinor: acc.overdueMinor, currency: currency),
                invoiceCount: acc.invoiceCount,
                paidCount: acc.paidCount,
                openCount: acc.openCount,
                overdueCount: acc.overdueCount,
                averageDaysToPay: avg
            )
        }

        return ledgers.sorted {
            if $0.outstanding.amountMinor != $1.outstanding.amountMinor {
                return $0.outstanding.amountMinor > $1.outstanding.amountMinor
            }
            if $0.client != $1.client { return $0.client < $1.client }
            return $0.currency.code < $1.currency.code
        }
    }

    /// The ledger row(s) for a single client (one per currency they invoice in). Matches on the same
    /// case/whitespace-insensitive key as `clientLedgers`. Empty when the client has no non-cancelled
    /// invoice. Convenience for a per-client drill-down screen.
    public func ledger(forClient client: String, in invoices: [Invoice], now: Date = Date(), calendar: Calendar = ReportingService.reportCalendar) -> [InvoiceClientLedger] {
        let want = clientKey(client)
        return clientLedgers(invoices, now: now, calendar: calendar).filter { clientKey($0.client) == want }
    }

    /// Whole days between two dates on the report calendar (start-of-day to start-of-day). `nil` if the
    /// end date is missing. Used for average-days-to-pay.
    private func daysBetween(_ start: Date, _ end: Date?, calendar: Calendar) -> Int? {
        guard let end else { return nil }
        let from = calendar.startOfDay(for: start)
        let to = calendar.startOfDay(for: end)
        return calendar.dateComponents([.day], from: from, to: to).day
    }
}
