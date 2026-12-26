// [comp pilot] merge target: iOS App/Ghawazi/UI/Support/WhatsAppSupportRow.swift — implemented
//
// Feature #3 — WhatsApp support row. A reusable, tappable row ("WhatsApp Us") that deep-links into
// WhatsApp via a wa.me URL so users can reach support without leaving their contact list guessing.
// Drop it into any List/Section (e.g. the Settings Support section, next to Help / Feedback).
// Free feature, no gating. Fully deterministic; no network beyond the outbound WhatsApp deep link.
import SwiftUI

// merge-dep: `ThemeTokens` is the app-wide design-token enum (colors/spacing/fonts). It lives in the
// Xcode target, not in comp/. On merge this file compiles against it as-is — no shim needed.

struct CompSupportConfig {
    static var whatsAppURL: URL? {
        whatsAppURL(number: ForkConfiguration.value("GhawaziSupportWhatsApp"))
    }

    static func whatsAppURL(number: String?) -> URL? {
        guard let number,
              number.range(of: #"^\+[1-9][0-9]{7,14}$"#, options: .regularExpression) != nil else { return nil }
        return URL(string: "https://wa.me/" + String(number.dropFirst()))
    }
}

/// Reusable support row that opens WhatsApp chat with the support line.
///
/// Renders as a leading SF Symbol + stacked title/subtitle, matching the app's Label-based list
/// rows. If no valid number is configured the row is omitted entirely (no dead tap target).
struct WhatsAppSupportRow: View {
    @Environment(\.openURL) private var openURL

    var body: some View {
        if let url = CompSupportConfig.whatsAppURL {
            Button {
                openURL(url)
            } label: {
                Label {
                    VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                        Text(String(localized: "support.whatsapp.title"))
                            .font(ThemeTokens.fontBody)
                            .foregroundStyle(ThemeTokens.textPrimary)
                        Text(String(localized: "support.whatsapp.subtitle"))
                            .font(ThemeTokens.fontFootnote)
                            .foregroundStyle(ThemeTokens.textSecondary)
                    }
                } icon: {
                    Image(systemName: "message.fill")
                        .foregroundStyle(ThemeTokens.brand)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(String(localized: "support.whatsapp.title")))
            .accessibilityHint(Text(String(localized: "support.whatsapp.subtitle")))
        }
    }
}

#Preview {
    List {
        Section {
            WhatsAppSupportRow()
        } header: {
            Text("Support")
        }
    }
}
