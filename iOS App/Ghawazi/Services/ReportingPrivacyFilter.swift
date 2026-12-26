// Privacy-aware filtering for reports (Tasks 102 + 104). Pure, Sendable, no Apple-UI dependency —
// callers pre-filter the transaction set before handing it to `ReportingService`, so the reporting
// math stays untouched and offline/Android-portable.
//
// Two exclusions, both honored consistently across every report surface:
//  • Task 102 — `Transaction.excludedFromReports`: a per-transaction opt-out (refunds, transfers
//    between own accounts, a one-off the user doesn't want skewing trends). Excluded rows still exist
//    in the ledger and the full transaction list; they only drop out of aggregates.
//  • Task 104 — hidden (sensitive) accounts: transactions on a hidden account drop out of the default
//    reports until the account is revealed.
//  • Task 106 — category privacy locks: transactions whose category the user marked "locked" (Health,
//    Personal…) drop out of shared statements/reports so an exported PDF never leaks a private category
//    (SEC-195). The lock set is the policy held by `CategoryPrivacyLockStore`; pass it in so the export
//    path filters even when the live unlock gate is bypassed (a shared file has no interactive unlock).
//
// Keeping this as a free, pure function lets the Reports/Home call sites opt in explicitly and keeps
// `ReportingService` a single, well-tested aggregation core. (ReportingService additionally hard-drops
// `excludedFromReports` rows in its own spend filter as a belt-and-suspenders default — see the
// sharedEdit — so an aggregate is never silently wrong even if a caller forgets to pre-filter.)
import Foundation

public enum ReportingPrivacyFilter {

    /// The transactions that should participate in spending reports, given the exclusion preferences.
    ///
    /// - Parameters:
    ///   - transactions: the candidate set.
    ///   - hiddenAccountIds: accounts marked sensitive/hidden (Task 104). Pass empty to include all.
    ///   - lockedCategoryIds: categories the user marked privacy-locked (Task 106). Rows in these
    ///     categories drop out so shared statements/reports never leak them (SEC-195). Pass empty to
    ///     include all. Uncategorized rows (`categoryId == nil`) are never locked.
    ///   - includeExcluded: when `false` (default) drops rows the user flagged `excludedFromReports`.
    public static func reportable(
        _ transactions: [Transaction],
        hiddenAccountIds: Set<UUID> = [],
        lockedCategoryIds: Set<UUID> = [],
        includeExcluded: Bool = false
    ) -> [Transaction] {
        transactions.filter { tx in
            // A declined attempt never moved money — it must never become a phantom debit in spend aggregates.
            if !tx.status.affectsBalance { return false }
            if !includeExcluded && tx.excludedFromReports { return false }
            if hiddenAccountIds.contains(tx.accountId) { return false }
            if let categoryId = tx.categoryId, lockedCategoryIds.contains(categoryId) { return false }
            return true
        }
    }
}
