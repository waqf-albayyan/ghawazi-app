// Opt-in preferences for proactive alerts (items 54–60). Mirrors `FeatureFlags`' pattern: an
// @MainActor ObservableObject backed by @AppStorage, plus `nonisolated` static accessors so the
// background ingestion path can read a preference without a live instance (UserDefaults reads are
// thread-safe).
//
// CALM BY DEFAULT: every alert kind defaults OFF and the OS permission is requested lazily (only when
// the user enables their first alert), so a fresh install never asks for notification permission or
// fires anything until the user opts in. Free — no AI is involved.
import SwiftUI

@MainActor
public final class NotificationPreferences: ObservableObject {

    public init() {}

    // MARK: - Per-kind opt-in toggles (all default OFF)

    @AppStorage("ghawazi.notif.largeTransaction") var largeTransactionEnabled = false
    @AppStorage("ghawazi.notif.unusualSpend")     var unusualSpendEnabled = false
    @AppStorage("ghawazi.notif.salaryReceived")   var salaryReceivedEnabled = false
    @AppStorage("ghawazi.notif.plannedPayment")   var plannedPaymentEnabled = false
    @AppStorage("ghawazi.notif.reviewQueue")      var reviewQueueEnabled = false
    @AppStorage("ghawazi.notif.duplicate")        var duplicateEnabled = false
    /// A successful, high-confidence background (Shortcuts SMS) parse — the notification announcing "a
    /// transaction landed with no taps". Distinct from `reviewQueueEnabled` (which governs both the
    /// backlog nudge and the per-message low-confidence "needs review" notification — the two share one
    /// toggle since they're the same underlying concern, just different triggers).
    @AppStorage("ghawazi.notif.transactionParsed") var transactionParsedEnabled = false
    /// The optional push counterpart to the persistent in-app untracked-balance-change banner (bank-
    /// balance-supersedes-ledger). The in-app banner itself is not gated by this — it is always shown,
    /// per the product requirement that the warning must be discoverable regardless of notification
    /// opt-in; this toggle only controls whether it ALSO fires a push.
    @AppStorage("ghawazi.notif.untrackedBalance")  var untrackedBalanceEnabled = false

    /// Digest cadence (off / daily / weekly), persisted as the raw value.
    @AppStorage("ghawazi.notif.digestCadence") private var rawDigestCadence: String =
        NotificationDecisionEngine.DigestCadence.off.rawValue

    var digestCadence: NotificationDecisionEngine.DigestCadence {
        get { NotificationDecisionEngine.DigestCadence(rawValue: rawDigestCadence) ?? .off }
        set { rawDigestCadence = newValue.rawValue }
    }

    /// The large-transaction threshold, in MAJOR units of the user's primary currency, persisted as a
    /// plain decimal string so the integer-minor-units invariant is reconstructed exactly per currency
    /// (OMR is 3-decimal — never assume 2). `0`/empty means "use the default" supplied by the caller.
    @AppStorage("ghawazi.notif.largeThresholdMajor") var largeThresholdMajor: String = ""

    /// Resolve the large-transaction threshold as `Money` in `currency`, or `nil` to fall back to the
    /// caller's default. Reconstructs minor units via `Money.parse` so the per-currency scale is honored.
    func largeThreshold(in currency: Currency) -> Money? {
        let trimmed = largeThresholdMajor.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let parsed = try? Money.parse(trimmed, currency: currency).money,
              parsed.amountMinor > 0 else { return nil }
        return parsed
    }

    /// Whether ANY alert kind is enabled — drives whether we need OS permission at all.
    var anyEnabled: Bool {
        largeTransactionEnabled || unusualSpendEnabled || salaryReceivedEnabled ||
        plannedPaymentEnabled || reviewQueueEnabled || duplicateEnabled || digestCadence != .off ||
        transactionParsedEnabled || untrackedBalanceEnabled
    }

    // MARK: - Nonisolated background reads (mirror FeatureFlags)

    /// Whether a given alert kind is enabled, read off the main actor (for the background ingestion
    /// path that decides whether to schedule large/unusual/salary/duplicate alerts after a parse).
    nonisolated static func isEnabled(_ kind: AlertKind, defaults: UserDefaults = .standard) -> Bool {
        switch kind {
        case .largeTransaction:       return defaults.bool(forKey: "ghawazi.notif.largeTransaction")
        case .unusualSpend:           return defaults.bool(forKey: "ghawazi.notif.unusualSpend")
        case .salaryReceived:         return defaults.bool(forKey: "ghawazi.notif.salaryReceived")
        case .plannedPaymentReminder: return defaults.bool(forKey: "ghawazi.notif.plannedPayment")
        case .reviewQueueNudge:       return defaults.bool(forKey: "ghawazi.notif.reviewQueue")
        case .duplicateDetected:      return defaults.bool(forKey: "ghawazi.notif.duplicate")
        // The per-message "needs review" alert shares the backlog-nudge toggle (same underlying concern).
        case .parseNeedsReview:       return defaults.bool(forKey: "ghawazi.notif.reviewQueue")
        case .transactionParsed:      return defaults.bool(forKey: "ghawazi.notif.transactionParsed")
        case .untrackedBalanceChange: return defaults.bool(forKey: "ghawazi.notif.untrackedBalance")
        case .spendDigest:
            let raw = defaults.string(forKey: "ghawazi.notif.digestCadence") ?? ""
            return (NotificationDecisionEngine.DigestCadence(rawValue: raw) ?? .off) != .off
        }
    }

    /// Read the persisted large-transaction threshold off the main actor, resolved in `currency`.
    nonisolated static func largeThreshold(in currency: Currency, defaults: UserDefaults = .standard) -> Money? {
        let raw = (defaults.string(forKey: "ghawazi.notif.largeThresholdMajor") ?? "")
            .trimmingCharacters(in: .whitespaces)
        guard !raw.isEmpty, let parsed = try? Money.parse(raw, currency: currency).money,
              parsed.amountMinor > 0 else { return nil }
        return parsed
    }
}
