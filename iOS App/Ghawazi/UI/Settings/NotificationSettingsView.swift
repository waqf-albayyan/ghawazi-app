// Opt-in controls for proactive alerts (items 54–60). Calm by default: every toggle starts OFF and
// the OS permission prompt is requested LAZILY — only when the user enables their first alert — so a
// fresh install never asks. Free feature (no AI involved). Reached from SettingsView's "Alerts" row.
import SwiftUI
import UserNotifications

struct NotificationSettingsView: View {
    @ObservedObject var preferences: NotificationPreferences
    /// Built lazily so opening the screen doesn't touch the notification center; created on first
    /// permission request.
    @State private var service: NotificationService?
    /// Current OS authorization, so we can show a calm "enable in Settings" note when denied.
    @State private var authStatus: UNAuthorizationStatus = .notDetermined

    var body: some View {
        Form {
            Section {
                Toggle(String(localized: "notif.settings.large"), isOn: largeTransactionBinding)
                LabeledContent(String(localized: "notif.settings.largeThreshold")) {
                    TextField(String(localized: "notif.settings.largeThreshold.placeholder"),
                              text: $preferences.largeThresholdMajor)
                        .keyboardType(.decimalPad)
                        .multilineTextAlignment(.trailing)
                }
                .disabled(!preferences.largeTransactionEnabled)
                if thresholdIsInvalid {
                    let invalidAmountMessage = String(localized: "Enter a valid amount.")
                    Text(invalidAmountMessage)
                        .font(.caption)
                        .foregroundStyle(ThemeTokens.warningText)
                        // A11Y: color alone marks this as a validation error for VoiceOver.
                        .accessibilityLabel(String(localized: "a11y.form.errorPrefix", defaultValue: "Error: \(invalidAmountMessage)"))
                }
            } header: {
                Text(String(localized: "notif.settings.section.spending"))
            } footer: {
                Text(String(localized: "notif.settings.large.footer"))
            }

            Section {
                Toggle(String(localized: "notif.settings.unusual"), isOn: gated($preferences.unusualSpendEnabled))
                Toggle(String(localized: "notif.settings.salary"), isOn: gated($preferences.salaryReceivedEnabled))
                Toggle(String(localized: "notif.settings.planned"), isOn: gated($preferences.plannedPaymentEnabled))
            } footer: {
                Text(String(localized: "notif.settings.unusual.footer"))
            }

            // The spend-digest picker is deliberately absent until a periodic scheduler exists. A digest
            // must fire on a cadence with the app closed, which needs BGTaskScheduler; there is none, so
            // every option here except "Off" was a setting that could never produce a notification.
            // Restore this Section together with the background task — the decision engine's digest logic
            // is already written and tested, so only the trigger is missing.

            Section {
                Toggle(String(localized: "notif.settings.parsed"), isOn: gated($preferences.transactionParsedEnabled))
                Toggle(String(localized: "notif.settings.review"), isOn: gated($preferences.reviewQueueEnabled))
                Toggle(String(localized: "notif.settings.untrackedBalance"), isOn: gated($preferences.untrackedBalanceEnabled))
                // The duplicate-skipped toggle is deliberately absent: `notifyDuplicateSkipped` needs the
                // Transaction that was skipped, and a duplicate is never stored — `IngestionService
                // .Outcome.duplicate` carries nothing. Restore it if `Outcome` ever carries the parsed-
                // but-discarded row (see ForwardMessageIntent.process).
            } header: {
                Text(String(localized: "notif.settings.section.parsing"))
            } footer: {
                if authStatus == .denied {
                    Text(String(localized: "notif.settings.denied.footer"))
                        .foregroundStyle(ThemeTokens.warningText)
                } else {
                    // These three only ever fire for messages Ghawazi records AUTOMATICALLY in the
                    // background — automatic message forwarding is a premium feature; the footer says so
                    // rather than implying a free user gets automatic capture just because the toggle exists.
                    Text(String(localized: "notif.settings.parsing.footer"))
                }
            }
        }
        .navigationTitle(String(localized: "notif.settings.title"))
        .navigationBarTitleDisplayMode(.inline)
        .keyboardDismissToolbar()
        .task { await refreshAuthStatus() }
    }

    /// The large-transaction toggle: same lazy-permission behavior as `gated`, but also clears the
    /// stale threshold text when turned OFF so a disabled field never keeps a hidden value that would
    /// silently re-arm the next time the toggle is enabled.
    private var largeTransactionBinding: Binding<Bool> {
        Binding(
            get: { preferences.largeTransactionEnabled },
            set: { newValue in
                preferences.largeTransactionEnabled = newValue
                if newValue {
                    Task { await requestPermissionIfNeeded() }
                } else {
                    preferences.largeThresholdMajor = ""
                }
            }
        )
    }

    /// True only when the field is active and holds non-empty text that does not parse to a positive
    /// amount in the home currency — surfaces inline feedback for a comma/thousands/non-numeric entry
    /// that would otherwise be silently ignored (the resolver falls back to the caller's default).
    private var thresholdIsInvalid: Bool {
        guard preferences.largeTransactionEnabled else { return false }
        let trimmed = preferences.largeThresholdMajor.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        return preferences.largeThreshold(in: HomeCurrency.current()) == nil
    }

    /// A binding that, when turned ON, lazily asks for OS permission in context.
    private func gated(_ source: Binding<Bool>) -> Binding<Bool> {
        Binding(
            get: { source.wrappedValue },
            set: { newValue in
                source.wrappedValue = newValue
                if newValue { Task { await requestPermissionIfNeeded() } }
            }
        )
    }

    private var digestBinding: Binding<NotificationDecisionEngine.DigestCadence> {
        Binding(
            get: { preferences.digestCadence },
            set: { newValue in
                preferences.digestCadence = newValue
                if newValue != .off { Task { await requestPermissionIfNeeded() } }
            }
        )
    }

    private func requestPermissionIfNeeded() async {
        let svc = service ?? NotificationService(preferences: preferences)
        service = svc
        _ = await svc.ensurePermission()
        await refreshAuthStatus()
    }

    private func refreshAuthStatus() async {
        authStatus = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }
}
