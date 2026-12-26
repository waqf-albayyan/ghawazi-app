// Parsing accuracy self-check (#131, Advanced). Runs `ParsingSelfCheck` (deterministic, offline, no AI)
// over the bundled redacted samples and shows a pass rate plus a per-sample breakdown. Surfaced behind
// Advanced mode in the help center so it stays a power-user diagnostic, not everyday UI.
import SwiftUI

struct ParsingSelfCheckView: View {
    @State private var report: ParsingSelfCheckReport?
    @State private var isRunning = false

    var body: some View {
        List {
            Section {
                Button {
                    runCheck()
                } label: {
                    Label(isRunning ? "Running…" : "Run self-check", systemImage: "checkmark.seal")
                }
                .disabled(isRunning)
            } footer: {
                Text("Reads a set of bundled sample messages with the on-device parser only — no AI, no internet — and reports how many were read correctly.")
            }

            if let report {
                Section {
                    LabeledContent("Pass rate", value: "\(report.passPercent)%")
                    LabeledContent("Passed", value: "\(report.passedCount) / \(report.total)")
                    Label(report.meetsLaunchGate ? "Meets the accuracy target" : "Below the accuracy target",
                          systemImage: report.meetsLaunchGate ? "checkmark.circle" : "exclamationmark.triangle")
                        .foregroundStyle(report.meetsLaunchGate ? ThemeTokens.semanticCredit : ThemeTokens.warningText)
                } header: {
                    Text("Result")
                }

                Section {
                    ForEach(report.results) { result in
                        HStack {
                            Image(systemName: result.passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundStyle(result.passed ? ThemeTokens.semanticCredit : ThemeTokens.semanticDebit)
                                // Pass/fail is conveyed only by icon shape + colour; spell it out so the
                                // combined element below carries the status to VoiceOver.
                                .accessibilityLabel(result.passed
                                    ? Text("Passed")
                                    : Text("Failed"))
                            VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                                Text(result.sample.label)
                                    .font(ThemeTokens.fontFootnote)
                                    .foregroundStyle(ThemeTokens.textPrimary)
                                if let detail = result.detail {
                                    Text(detail.resolved(Locale.current))
                                        .font(ThemeTokens.fontCaption)
                                        .foregroundStyle(ThemeTokens.textSecondary)
                                }
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                } header: {
                    Text("Samples")
                }
            }
        }
        .muscatPage()
        .navigationTitle("Parser self-check")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// Run the deterministic check (no AI/network), then publish the report.
    private func runCheck() {
        isRunning = true
        Task {
            let result = await ParsingSelfCheck.run()
            report = result
            isRunning = false
        }
    }
}

#Preview {
    NavigationStack { ParsingSelfCheckView() }
}
