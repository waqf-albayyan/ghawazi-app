// NF-047 — manual balance adjustment / reconcile entry: "set this account to X as of today".
//
// When SMS history has gaps the running balance drifts. Rather than inventing a fake transaction, the user
// posts an authoritative correction that writes a `userConfirm`-style ledger anchor (via
// `BalanceLedger.applyManualAdjustment`) plus a recorded adjustment delta the caller can log as an audit
// note. Distinct from FB1-33's confirm *prompt*: this is a user-initiated correction screen.
//
// Deterministic, free, offline — manual entry always works. The view is SwiftUI-only and store-agnostic: it
// parses the typed figure into a `Money` and hands it back through `onApply`; the host applies it to the
// ledger and records the audit note (the delta returned by `applyManualAdjustment`).
import SwiftUI

/// SwiftUI-free draft for the adjust form, so parsing/validation is pure and unit-testable (reusable on
/// Android later). The view owns one as `@State`.
struct BalanceAdjustDraft {
    var amountText: String = ""

    /// Parse the typed figure into a `Money` in `currency`, or `nil` when blank/invalid. Reuses `Money`'s
    /// scale-aware decimal parser (OMR 3-decimal etc.), so over-precise input is rejected, not silently
    /// rounded.
    func makeTarget(currency: Currency) -> Money? {
        let trimmed = amountText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return try? Money(decimalString: trimmed, currency: currency)
    }
}

/// Post a one-time "set this account to X as of `asOf`" correction.
///
/// Inputs are injected so the screen previews/tests without a store: `accountName`/`currency` label the
/// form, `currentBalance` (optional) shows the figure being corrected and lets the view preview the delta,
/// and `onApply(target, asOf)` is where the host writes the ledger anchor + audit note. Closing the sheet is
/// `onCancel`.
struct BalanceAdjustView: View {
    let accountName: String
    let currency: Currency
    let currentBalance: Money?
    let onApply: (_ target: Money, _ asOf: Date) -> Void
    var onCancel: () -> Void = {}

    @State private var draft = BalanceAdjustDraft()
    @State private var asOf = Date()

    /// The signed change the correction would post (target − current), for an inline preview before applying.
    private var previewDelta: Money? {
        guard let target = draft.makeTarget(currency: currency), let current = currentBalance,
              current.currency.code == currency.code else { return nil }
        return Money(amountMinor: target.amountMinor - current.amountMinor, currency: currency)
    }

    /// A `currentBalance` in a different currency than the form's `currency` can't be corrected here: the
    /// posted target would anchor the account to a figure in the wrong currency. Block Apply in that case.
    private var currencyMismatch: Bool {
        guard let current = currentBalance else { return false }
        return current.currency.code != currency.code
    }

    private var canApply: Bool { draft.makeTarget(currency: currency) != nil && !currencyMismatch }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if let current = currentBalance {
                        LabeledContent(String(localized: "Current balance"),
                                       value: current.displayString(showCode: true))
                    }
                    HStack {
                        Text(currency.code)
                            .foregroundStyle(ThemeTokens.textSecondary)
                        TextField(String(localized: "New balance"), text: $draft.amountText)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                    }
                    DatePicker(String(localized: "As of"), selection: $asOf,
                               in: ...Date(), displayedComponents: .date)
                } header: {
                    Text(accountName)
                } footer: {
                    if let delta = previewDelta, !delta.isZero {
                        let magnitude = Money(amountMinor: abs(delta.amountMinor), currency: currency)
                        let sign = delta.isNegative ? "−" : "+"
                        Text(String(localized: "Adjustment: ") + sign + magnitude.displayString(showCode: false))
                            .foregroundStyle(delta.isNegative ? ThemeTokens.selectedDebit : ThemeTokens.selectedCredit)
                    } else {
                        Text(String(localized: "Posts a correction, not a transaction. Later activity re-anchors from this figure."))
                    }
                }
            }
            .navigationTitle(String(localized: "Adjust Balance"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel"), action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Apply")) {
                        if let target = draft.makeTarget(currency: currency) {
                            onApply(target, asOf)
                        }
                    }
                    .disabled(!canApply)
                }
            }
            .keyboardDismissToolbar()
        }
    }
}
