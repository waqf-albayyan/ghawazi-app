// Bilingual finance glossary (#132): a searchable AR/EN list of finance terms with short definitions.
// Each row shows the term in the active language with its other-language equivalent beneath, so an
// Arabic user always sees the English word too (and vice versa) — that pairing is the point of the
// glossary. Static, offline, deterministic (`Glossary`).
import SwiftUI

struct GlossaryView: View {
    @State private var query = ""

    private var terms: [GlossaryTerm] { Glossary.search(query, locale: Locale.current) }

    var body: some View {
        List {
            if terms.isEmpty {
                ContentUnavailableView.search(text: query)
            } else {
                ForEach(terms) { term in
                    VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                        HStack(alignment: .firstTextBaseline, spacing: ThemeTokens.spaceSM) {
                            Text(term.term.resolved(Locale.current))
                                .font(ThemeTokens.fontBodyMedium)
                                .foregroundStyle(ThemeTokens.textPrimary)
                            Text(otherLanguage(term.term))
                                .font(ThemeTokens.fontCaption)
                                .foregroundStyle(ThemeTokens.textTertiary)
                        }
                        Text(term.definition.resolved(Locale.current))
                            .font(ThemeTokens.fontFootnote)
                            .foregroundStyle(ThemeTokens.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, ThemeTokens.spaceXS)
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .muscatPage()
        .navigationTitle("Glossary")
        .searchable(text: $query, prompt: Text("Search terms"))
    }

    /// The equivalent in the language the user is NOT currently reading (shown as the secondary label).
    private func otherLanguage(_ text: LocalizedText) -> String {
        Locale.current.language.languageCode?.identifier == "ar" ? text.en : text.ar
    }
}

#Preview {
    NavigationStack { GlossaryView() }
}
