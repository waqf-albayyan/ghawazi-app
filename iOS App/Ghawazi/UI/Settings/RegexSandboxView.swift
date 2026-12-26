// Advanced (#114): run a candidate template against stored message history (read-only dry run).
import SwiftUI

struct RegexSandboxView: View {
    /// The template to dry-run. `nil` when the draft upstream is invalid (the view shows guidance).
    let template: CustomTemplate?
    var senderId: String?
    let repository: any TransactionRepository

    @EnvironmentObject private var env: AppEnvironment
    @StateObject private var read = LedgerReadState<RegexSandbox.Run?>()
    @State private var attempt = 0

    var body: some View {
        Form {
            if template == nil {
                Section {
                    Text("Finish a valid template (at least a working amount pattern) to test it against your history.")
                        .font(ThemeTokens.fontFootnote).foregroundStyle(.secondary)
                }
            } else if let run = read.current ?? nil {
                Section("Result") {
                    LabeledContent("Messages tested", value: "\(run.summary.total)")
                    LabeledContent("Matched", value: "\(run.summary.matched)")
                    LabeledContent("Match rate", value: percent(run.summary.matchRate))
                    LabeledContent("High confidence", value: "\(run.summary.highConfidence)")
                    LabeledContent("Needs review (low)", value: "\(run.summary.lowConfidence)")
                }
                if run.matches.isEmpty {
                    Section { Text("No stored messages matched this template.").foregroundStyle(.secondary) }
                } else {
                    Section("Sample matches") {
                        ForEach(run.matches.prefix(20)) { outcome in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(outcome.result?.amount.value?.formatted() ?? "—")
                                    .font(ThemeTokens.fontBodyMedium)
                                Text(outcome.rawMessage)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                    }
                }
            } else if read.phase == .empty {
                Section { Text("No saved bank messages to test against yet.").foregroundStyle(.secondary) }
            } else if read.phase == .loading {
                Section { ProgressView() }
            } else {
                LedgerReadFailure(lastSuccess: read.lastSuccess) { attempt += 1 }
            }
        }
        .navigationTitle("Test against history")
        .task(id: attempt) {
            guard let template else { return }
            await read.reload(scope: LedgerReadScope(environment: env), isEmpty: { $0 == nil }) {
                let all = try await repository.fetchAll()
                let sandbox = RegexSandbox()
                let corpus = sandbox.corpus(from: all)
                guard !corpus.isEmpty else { return nil }
                return sandbox.run(template: template, over: corpus, senderId: senderId)
            }
        }
    }

    private func percent(_ value: Double) -> String {
        let f = NumberFormatter(); f.numberStyle = .percent; f.maximumFractionDigits = 0
        return f.string(from: value as NSNumber) ?? "\(Int(value * 100))%"
    }
}

#Preview {
    NavigationStack {
        RegexSandboxView(template: nil, repository: AppEnvironment.preview().repository)
    }
}
