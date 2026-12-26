// Preserve historical events from earlier versions, including services no longer available.
import SwiftUI

struct WhatLeavesMyPhoneView: View {
    let ledger: DataEgressLedger

    @State private var events: [DataEgressEvent] = []
    @ScaledMetric(relativeTo: .largeTitle) private var emptyStateIconSize: CGFloat = 44

    var body: some View {
        Group {
            if events.isEmpty {
                emptyState
            } else {
                List {
                    Section {
                        ForEach(events) { event in
                            row(event)
                        }
                    } footer: {
                        Text("privacy.log.history")
                    }
                }
                .muscatPage()
            }
        }
        .navigationTitle("What leaves my phone")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { events = ledger.events() }
    }

    private var emptyState: some View {
        VStack(spacing: ThemeTokens.spaceMD) {
            Image(systemName: "lock.shield")
                .font(.system(size: emptyStateIconSize))
                .foregroundStyle(ThemeTokens.brand)
                .accessibilityHidden(true)
            Text("privacy.log.empty")
                .font(ThemeTokens.fontTitle3)
                .foregroundStyle(ThemeTokens.textPrimary)
            Text("privacy.log.scope")
                .font(ThemeTokens.fontSubheadline)
                .foregroundStyle(ThemeTokens.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, ThemeTokens.spaceLG)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ThemeTokens.backgroundPrimary)
    }

    private func row(_ event: DataEgressEvent) -> some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
            Text(label(for: event.kind))
                .font(ThemeTokens.fontBodyMedium)
                .foregroundStyle(ThemeTokens.textPrimary)
            if let detail = event.detail, !detail.isEmpty {
                Text(detail)
                    .font(ThemeTokens.fontFootnote)
                    .foregroundStyle(ThemeTokens.textSecondary)
            }
            HStack(spacing: ThemeTokens.spaceXS) {
                if let dest = event.destination, !dest.isEmpty {
                    Text(dest)
                    Text("·")
                }
                Text(event.date, format: .dateTime.day().month().year().hour().minute())
            }
            .font(ThemeTokens.fontCaption)
            .foregroundStyle(ThemeTokens.textTertiary)
        }
        .padding(.vertical, ThemeTokens.spaceXS)
    }

    /// Localized label for a kind. The English source strings below are the Localizable.strings keys
    /// (the Arabic catalog is keyed on these exact English strings), so they resolve in every language.
    private func label(for kind: DataEgressKind) -> String {
        switch kind {
        case .cloudAIMessage:        return String(localized: "Bank message sent to Cloud AI")
        case .cloudAICategorization: return String(localized: "Merchant and amount sent to Cloud AI")
        case .cloudAICacheHit:       return String(localized: "Bank message matched a cached result")
        case .mapsLookup:            return String(localized: "Merchant name sent for category lookup")
        case .trainingShare:         return String(localized: "Anonymous parsing patterns shared")
        case .telemetryUpload:       return String(localized: "Anonymous diagnostics uploaded")
        case .cloudSync:             return String(localized: "Data synced to your account")
        case .profileUpdate:         return String(localized: "Account details updated on the server")
        case .userExport:            return String(localized: "You exported a file")
        }
    }
}

#Preview {
    let ledger = DataEgressLedger(defaults: UserDefaults(suiteName: "preview.egress")!)
    ledger.record(.userExport)
    return NavigationStack { WhatLeavesMyPhoneView(ledger: ledger) }
}
