// Help, support & feedback hub (category 17). One screen that ties together the help center (#127),
// glossary (#132), feedback composer (#129), unknown-message report (#130), and — behind Advanced mode —
// the parsing self-check (#131). Reached from Settings ▸ Help. Flat list, brand-disciplined.
//
// The contextual-tips reset lives here too (#128 management surface), wired to the shared `SeenTipsStore`
// so a user who dismissed tips can bring them back.
import SwiftUI

struct HelpRootView: View {
    let isDecoy: Bool

    /// Advanced gates the self-check (a power-user diagnostic). Reads `FeatureFlags.advancedMode`, the
    /// same non-spoofable convenience flag Settings uses for other advanced surfaces.
    @EnvironmentObject private var featureFlags: FeatureFlags
    /// Shared tips store so "reset tips" affects the inline tips shown elsewhere.
    @ObservedObject private var seenTips = SeenTipsStore.shared

    var body: some View {
        List {
            Section {
                NavigationLink {
                    HelpCenterView()
                } label: {
                    Label("Help topics", systemImage: "questionmark.circle")
                }
                NavigationLink {
                    GlossaryView()
                } label: {
                    Label("Finance glossary", systemImage: "character.book.closed")
                }
                // This editor reads and deletes real retained messages.
                if !isDecoy {
                    NavigationLink {
                        UnknownMessageReportView()
                    } label: {
                        Label("parser.retention.title", systemImage: "tray.and.arrow.down")
                    }
                }
            } header: {
                Text("Learn")
            }

            Section {
                NavigationLink {
                    FeedbackComposerView()
                } label: {
                    Label("Send feedback", systemImage: "envelope")
                }
            } header: {
                Text("Get in touch")
            } footer: {
                Text("help.feedback.local")
            }

            Section {
                Button {
                    seenTips.resetAll()
                } label: {
                    Label("Show tips again", systemImage: "lightbulb")
                }
                .disabled(seenTips.dismissed.isEmpty)
                // A11Y: `.disabled` alone only makes VoiceOver announce "dimmed" -- it doesn't explain
                // why. State the reason so a VoiceOver user isn't left guessing.
                .accessibilityHint(seenTips.dismissed.isEmpty
                    ? String(localized: "help.showTips.a11y.hint", defaultValue: "No dismissed tips to restore", comment: "Accessibility hint explaining why the 'Show tips again' button is disabled")
                    : "")
            } footer: {
                Text("Bring back the inline help tips you've dismissed.")
            }

            if featureFlags.advancedMode {
                Section {
                    NavigationLink {
                        ParsingSelfCheckView()
                    } label: {
                        Label("Parser self-check", systemImage: "checkmark.seal")
                    }
                } header: {
                    Text("Advanced")
                } footer: {
                    Text("Check on-device reading accuracy against bundled sample messages.")
                }
            }
        }
        .muscatPage()
        .navigationTitle("Help & feedback")
    }
}

#Preview {
    let env = AppEnvironment.preview()
    return NavigationStack { HelpRootView(isDecoy: false) }
        .environmentObject(env.featureFlags)
}
