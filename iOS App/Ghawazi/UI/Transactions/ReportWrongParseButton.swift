// Mark a transaction on this device without sending a report.
import SwiftUI

struct ReportWrongParseButton: View {
    let transaction: Transaction
    let feedback: ParseFeedbackService

    @State private var reported: Bool

    init(transaction: Transaction, feedback: ParseFeedbackService) {
        self.transaction = transaction
        self.feedback = feedback
        _reported = State(initialValue: feedback.isReported(transaction.id))
    }

    var body: some View {
        Button {
            if reported {
                feedback.unreport(transaction.id)
                reported = false
            } else {
                feedback.report(transaction)
                reported = true
            }
        } label: {
            Label(
                reported ? String(localized: "parse.flag.marked") : String(localized: "parse.flag.mark"),
                systemImage: reported ? "checkmark.circle.fill" : "exclamationmark.bubble"
            )
            .foregroundStyle(reported ? ThemeTokens.brand : ThemeTokens.textSecondary)
        }
        .accessibilityHint(reported
                           ? String(localized: "parse.flag.undo")
                           : String(localized: "parse.flag.detail"))
    }
}

#Preview {
    let env = AppEnvironment.preview()
    let feedback = ParseFeedbackService(telemetry: env.telemetry,
                                        defaults: UserDefaults(suiteName: "preview.feedback")!)
    let tx = Transaction(accountId: UUID(), amount: Money(amountMinor: 1250, currency: .omr),
                         direction: .debit, date: Date())
    return Form { ReportWrongParseButton(transaction: tx, feedback: feedback) }
}
