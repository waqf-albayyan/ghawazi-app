// Decoy / duress PIN setup (Task 103). Lets the user set a real PIN and a separate decoy PIN that
// opens a safe view of the app under coercion. Compiles and drives `DuressPINService`; the lock-screen
// integration that consumes `PINUnlockResult.duress` to switch the app into decoy mode is wired in
// `RootTabView` (see sharedEdits) — that part requires the live lock UI to verify on device.
import SwiftUI

struct DuressPINSetupView: View {
    let service: DuressPINService

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @State private var realPIN = ""
    @State private var realPINConfirm = ""
    @State private var duressPIN = ""
    @State private var duressPINConfirm = ""
    @State private var status: Status = .idle
    @State private var hasRealPIN = false
    @State private var hasDuressPIN = false

    private enum Status: Equatable {
        case idle, savedReal, savedDuress, error(String)
    }

    var body: some View {
        Form {
            Section {
                SecureField("PIN", text: $realPIN)
                    .keyboardType(.numberPad)
                    .onChange(of: realPIN) { _, newValue in realPIN = Self.digitsOnly(newValue) }
                SecureField("Confirm PIN", text: $realPINConfirm)
                    .keyboardType(.numberPad)
                    .onChange(of: realPINConfirm) { _, newValue in realPINConfirm = Self.digitsOnly(newValue) }
                Button("Save PIN") { saveRealPIN() }
                    .disabled(realPIN.count < DuressPINService.minLength || realPIN != realPINConfirm)
            } header: {
                Text("Unlock PIN")
            } footer: {
                Text(hasRealPIN
                     ? "A PIN is set. Enter a new one to replace it."
                     : "Set a PIN of at least \(DuressPINService.minLength) digits to unlock Ghawazi.")
            }

            if hasRealPIN {
                Section {
                    SecureField("Decoy PIN", text: $duressPIN)
                        .keyboardType(.numberPad)
                        .onChange(of: duressPIN) { _, newValue in duressPIN = Self.digitsOnly(newValue) }
                    SecureField("Confirm decoy PIN", text: $duressPINConfirm)
                        .keyboardType(.numberPad)
                        .onChange(of: duressPINConfirm) { _, newValue in duressPINConfirm = Self.digitsOnly(newValue) }
                    Button("Save decoy PIN") { saveDuressPIN() }
                        // UI3-15: also disable while the decoy would collide with the real PIN. The
                        // service still rejects a duplicate at save (defense in depth), but comparing
                        // via `evaluate` — which matches against the stored real-PIN hash in constant
                        // time, without any plaintext — lets us block Save up front so the user isn't
                        // left thinking a silently-failed save protected them.
                        .disabled(duressPIN.count < DuressPINService.minLength
                                  || duressPIN != duressPINConfirm
                                  || duressCollidesWithReal)
                    // UI3-15: unmistakable inline signal that the two PINs must differ, shown as soon
                    // as a fully-entered decoy matches the real PIN (before any tap).
                    if duressCollidesWithReal {
                        Text("The decoy PIN must be different from your unlock PIN.")
                            .font(ThemeTokens.fontFootnote)
                            .foregroundStyle(ThemeTokens.semanticDebit)
                    }
                    if hasDuressPIN {
                        Button("Remove decoy PIN", role: .destructive) {
                            service.clearDuressPIN()
                            hasDuressPIN = false
                            duressPIN = ""
                            duressPINConfirm = ""
                            status = .idle
                        }
                    }
                } header: {
                    Text("Decoy PIN")
                } footer: {
                    Text("Set a separate decoy PIN. If someone forces you to open Ghawazi, enter the decoy PIN instead — it opens a safe, empty view with your sensitive accounts hidden, and looks exactly like a normal unlock. The decoy PIN must be different from your unlock PIN.")
                }
            }

            switch status {
            case .savedReal:    notice("Your unlock PIN was saved.")
            case .savedDuress:  notice("Your decoy PIN was saved.")
            case .error(let m): notice(m, isError: true)
            case .idle:         EmptyView()
            }
        }
        .navigationTitle("PIN & decoy")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { refreshState() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refreshState() }
        }
    }

    /// UI3-15: whether the currently-entered decoy PIN equals the configured real PIN. Only meaningful
    /// once a full-length decoy is typed; `evaluate` compares against the stored real-PIN hash in
    /// constant time (no plaintext real PIN is available in this view — `realPIN` is cleared after save).
    private var duressCollidesWithReal: Bool {
        duressPIN.count >= DuressPINService.minLength && service.evaluate(duressPIN) == .real
    }

    /// Re-read the service so the decoy section's visibility and footer copy stay in sync if the PIN
    /// state is changed elsewhere while this view is on screen.
    private func refreshState() {
        hasRealPIN = service.isPINSet
        hasDuressPIN = service.isDuressSet
    }

    /// Longest PIN accepted by the entry fields. The numeric keypad must be able to reproduce it, so
    /// cap length to avoid an unwieldy PIN that can lock the user out.
    private static let maxLength = 12

    /// Strip any non-digit characters and cap length. `.numberPad` is bypassable via a hardware keyboard
    /// or paste, so the bindings are filtered here to keep the service's numeric weak-PIN checks meaningful.
    private static func digitsOnly(_ s: String) -> String {
        String(s.filter(\.isNumber).prefix(maxLength))
    }

    private func notice(_ text: String, isError: Bool = false) -> some View {
        Section {
            Text(text)
                .font(ThemeTokens.fontFootnote)
                .foregroundStyle(isError ? ThemeTokens.semanticDebit : ThemeTokens.brand)
                // A11Y: color alone marks this as an error; state it explicitly for VoiceOver. Never
                // includes PIN digits -- `text` is always one of the fixed status/error strings above,
                // the same ones already shown to a sighted user, nothing more.
                .accessibilityLabel(isError
                    ? String(localized: "a11y.form.errorPrefix", defaultValue: "Error: \(text)", comment: "Accessibility label prefixing a form validation/save error with 'Error:' for VoiceOver")
                    : text)
        }
    }

    private func saveRealPIN() {
        do {
            try service.setRealPIN(realPIN)
            realPIN = ""; realPINConfirm = ""
            hasRealPIN = true
            status = .savedReal
        } catch DuressPINError.tooShort {
            status = .error(String(localized: "PIN is too short."))
        } catch DuressPINError.tooWeak {
            status = .error(String(localized: "Choose a less predictable PIN — avoid 123456 or repeated digits."))
        } catch DuressPINError.duplicatesRealPIN {
            status = .error(String(localized: "Your PIN can't match the decoy PIN."))
        } catch {
            status = .error(String(localized: "Couldn't save your PIN."))
        }
    }

    private func saveDuressPIN() {
        do {
            try service.setDuressPIN(duressPIN)
            duressPIN = ""; duressPINConfirm = ""
            hasDuressPIN = true
            status = .savedDuress
        } catch DuressPINError.duplicatesRealPIN {
            status = .error(String(localized: "The decoy PIN must be different from your unlock PIN."))
        } catch DuressPINError.tooShort {
            status = .error(String(localized: "PIN is too short."))
        } catch DuressPINError.tooWeak {
            status = .error(String(localized: "Choose a less predictable PIN — avoid 123456 or repeated digits."))
        } catch DuressPINError.noRealPIN {
            status = .error(String(localized: "Set your unlock PIN first."))
        } catch {
            status = .error(String(localized: "Couldn't save your decoy PIN."))
        }
    }
}

#Preview {
    NavigationStack { DuressPINSetupView(service: DuressPINService(store: InMemoryPINStore())) }
}
