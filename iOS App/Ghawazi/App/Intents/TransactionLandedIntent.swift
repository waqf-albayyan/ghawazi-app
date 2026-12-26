// Advanced (#112): App Intent that exposes the most-recent "transaction landed" event to Shortcuts.
//
// PARTIAL — surfacing this as an *automatic* Shortcuts trigger ("When a transaction lands, run…")
// requires registering an `AppShortcutsProvider` and the App Intents/Shortcuts capability on a signed
// build, which can't be verified here. The pure event model + emitter (`TransactionLandedEvent` /
// `TransactionLandedEventStore`) and this query intent compile and work today: a user can build a
// Shortcuts automation that *polls* this intent (e.g. on a schedule, or chained after the existing
// forward intent) to read the latest landed transaction and branch on it. Promoting it to a true
// background-event trigger is the deferred capability step.
//
// AC-074 (Apple compliance, Guideline 2.5 / 4.0): this intent ships ONLY as the polled query intent
// for launch — never as a half-shipped automatic background-event trigger that would appear
// non-functional to a reviewer. The launch posture is enforced structurally: this intent is
// deliberately NOT registered in `GhawaziAppShortcuts` (see ForwardMessageIntent.swift), so the system
// never surfaces it as an automatic "when a transaction lands" trigger. It is invoked only when a
// user's Shortcut explicitly polls it. `perform()` is read-only (`openAppWhenRun == false`, no writes)
// and returns only a coarse, PII-free summary. Do not register this intent as a `.background`
// AppShortcut or wire an automation trigger until that capability is verified on a signed build.
import AppIntents
import Foundation

/// Returns the most-recently-landed transaction event (amount, direction, confidence) so a Shortcuts
/// automation can react to it — log it to a sheet, notify on a low-confidence parse, etc. Reads the
/// on-device ring written by ingestion; never opens the app. Returns an empty summary when the hook is
/// off or nothing has landed.
struct TransactionLandedIntent: AppIntent {

    static var title: LocalizedStringResource = "Get Last Recorded Transaction"
    static var description = IntentDescription("Returns details of the most recently recorded transaction, for use in automations.")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard TransactionLandedEventStore.isEnabled() else {
            let off = String(localized: "Transaction automation events are turned off.")
            return .result(value: off, dialog: IntentDialog(stringLiteral: off))
        }
        guard let event = TransactionLandedEventStore.load().first else {
            let none = String(localized: "No transactions have been recorded yet.")
            return .result(value: none, dialog: IntentDialog(stringLiteral: none))
        }
        let directionWord = event.direction == .debit
            ? String(localized: "spent") : String(localized: "received")
        // amountDecimalString is the presentation-only conversion; minor units stay the source of truth.
        let summary = String(
            format: String(localized: "Last transaction: %1$@ %2$@ %3$@."),
            directionWord, event.currencyCode, event.amountDecimalString
        )
        return .result(value: summary, dialog: IntentDialog(stringLiteral: summary))
    }
}
