// In-app help center (#127): a searchable, browsable list of bundled bilingual help topics, grouped by
// category, with a detail view per article. Fully offline and deterministic — `HelpCatalog` is the
// content source. Flat, list-based, brand-disciplined (no gradients).
import SwiftUI

struct HelpCenterView: View {
    @State private var query = ""
    /// Memoized filtered result. Recomputed only when `query` changes (via `.onChange`), not on every
    /// unrelated `body` re-render, so search parsing does not re-run per keystroke redraw.
    @State private var grouped: [(category: HelpTopic.Category, topics: [HelpTopic])] = HelpCenterView.regroup(for: "")

    /// Filtered topics, regrouped by category so the section structure survives a search.
    private static func regroup(for query: String) -> [(category: HelpTopic.Category, topics: [HelpTopic])] {
        let matches = HelpCatalog.search(query)
        return HelpTopic.Category.allCases.compactMap { category in
            let topics = matches.filter { $0.category == category }
            return topics.isEmpty ? nil : (category, topics)
        }
    }

    var body: some View {
        List {
            if grouped.isEmpty {
                ContentUnavailableView.search(text: query)
            } else {
                ForEach(grouped, id: \.category.id) { group in
                    Section(localized(group.category.title)) {
                        ForEach(group.topics) { topic in
                            NavigationLink {
                                HelpTopicDetailView(topic: topic)
                            } label: {
                                Label {
                                    Text(localized(topic.title))
                                } icon: {
                                    Image(systemName: topic.systemImage)
                                        .foregroundStyle(ThemeTokens.brand)
                                }
                            }
                        }
                    }
                }
            }
        }
        .muscatPage()
        .navigationTitle("Help")
        .searchable(text: $query, prompt: Text("Search help"))
        .onChange(of: query) { _, newValue in
            grouped = HelpCenterView.regroup(for: newValue)
        }
    }

    private func localized(_ text: LocalizedText) -> String { text.resolved(Locale.current) }
}

/// One help article: title, then its body rendered as stacked paragraphs.
struct HelpTopicDetailView: View {
    let topic: HelpTopic

    private var paragraphs: [String] {
        topic.body.resolved(Locale.current)
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceMD) {
                Label {
                    Text(topic.title.resolved(Locale.current))
                        .font(ThemeTokens.fontTitle2)
                        .foregroundStyle(ThemeTokens.textPrimary)
                } icon: {
                    Image(systemName: topic.systemImage)
                        .foregroundStyle(ThemeTokens.brand)
                }

                ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, paragraph in
                    Text(paragraph)
                        .font(ThemeTokens.fontBody)
                        .foregroundStyle(ThemeTokens.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(ThemeTokens.spaceMD)
        }
        .muscatPage()
        .navigationTitle(Text(topic.title.resolved(Locale.current)))
        .navigationBarTitleDisplayMode(.inline)
    }
}

#Preview {
    NavigationStack { HelpCenterView() }
}
