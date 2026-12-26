import SwiftUI

extension View {
    // Keep a single field identity while the amount is partially typed. Switching
    // branches here removes the first responder at the decimal separator.
    func moneyEntryAccessibility(_ text: String, currency: Currency, allowZero: Bool = false) -> some View {
        let value: Text
        let hint: Text
        switch MoneyEntry.parse(text, currency: currency, allowZero: allowZero) {
        case .success(let money):
            value = Text(verbatim: money.displayString(showCode: true))
            hint = Text(verbatim: "")
        case .failure(let problem):
            value = Text(verbatim: text)
            hint = problem.feedback(currency: currency, allowZero: allowZero)
        }
        return accessibilityValue(value).accessibilityHint(hint)
    }

    /// Apply before the toolbar so a failed write never disables Cancel or Done.
    func sharingFeedback(_ store: SharingStore) -> some View {
        modifier(SharingFeedback(store: store))
    }
}

private struct SharingFeedback: ViewModifier {
    @ObservedObject var store: SharingStore

    func body(content: Content) -> some View {
        content
            .disabled(store.failure != nil)
            .safeAreaInset(edge: .top) {
                if let failure = store.failure {
                    VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                        Label(message(failure), systemImage: "exclamationmark.triangle")
                        Button("Try again") { store.retryLoad() }
                            .buttonStyle(.bordered)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                    .muscatCard()
                    .padding(.horizontal, ThemeTokens.spaceMD)
                }
            }
    }

    private func message(_ failure: DefaultsJSON.Failure) -> LocalizedStringKey {
        switch failure {
        case .damaged, .rollbackFailed: return "sharing.recovery.damaged"
        case .incompatible: return "sharing.recovery.incompatible"
        case .stale: return "sharing.recovery.changed"
        case .encoding, .writeDenied: return "sharing.recovery.unsaved"
        }
    }
}

struct MoneyEntryFeedback: View {
    let text: String
    let currency: Currency
    var showWhenEmpty = false
    var allowZero = false

    var body: some View {
        if (showWhenEmpty || !text.isEmpty),
           case let .failure(problem) = MoneyEntry.parse(text, currency: currency, allowZero: allowZero) {
            problem.feedback(currency: currency, allowZero: allowZero)
                .font(ThemeTokens.fontCaption)
                .foregroundStyle(ThemeTokens.warningText)
        }
    }
}

private extension MoneyEntry.Failure {
    func feedback(currency: Currency, allowZero: Bool) -> Text {
        switch self {
        case .invalid:
            return Text("Enter a valid amount (up to \(currency.minorUnitScale) decimals).")
        case .nonPositive:
            if allowZero { return Text("Enter a valid amount.") }
            return Text("Enter an amount greater than zero.")
        }
    }
}
