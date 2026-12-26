// Advanced (#115): configurable confidence thresholds — move the auto-accept / review banding lines.
import SwiftUI

struct ConfidenceThresholdsView: View {
    @ObservedObject var store: ConfidenceThresholdStore

    /// Edited values, in 0–100 for the sliders; committed to the store on change (re-clamped there).
    @State private var trust: Double = 80
    @State private var review: Double = 50

    /// The store's `minGap` (a fraction) expressed in the sliders' 0–100 scale.
    private let gap = ConfidenceThresholds.minGap * 100
    private let lower = ConfidenceThresholds.lowerBound * 100
    private let upper = ConfidenceThresholds.upperBound * 100

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading) {
                    Text("Auto-accept above \(Int(trust))%")
                        .font(ThemeTokens.fontBodyMedium)
                    // Live cross-bound: trust can never drop within `gap` of the review line, so
                    // the banding can't invert even mid-drag (the store enforces the same rule).
                    Slider(value: $trust, in: (review + gap)...upper, step: 1) { _ in commit() }
                }
                VStack(alignment: .leading) {
                    Text("Send to review below \(Int(review))%")
                        .font(ThemeTokens.fontBodyMedium)
                    // Live cross-bound: review can never rise within `gap` of the trust line.
                    Slider(value: $review, in: lower...(trust - gap), step: 1) { _ in commit() }
                }
            } header: {
                Text("Banding")
            } footer: {
                Text("Higher auto-accept means fewer transactions slip through unchecked; a higher review line sends more borderline parses to the review queue. These only re-band a score the parser already produced — they never change an amount.")
            }

            Section {
                LabeledContent("Trust above", value: "\(Int(store.thresholds.trustAbove * 100))%")
                LabeledContent("Review below", value: "\(Int(store.thresholds.reviewBelow * 100))%")
                Button("Reset to defaults") { store.reset(); sync() }
            } header: {
                Text("Current")
            }
        }
        .navigationTitle("Confidence")
        .onAppear { sync() }
    }

    private func sync() {
        trust = store.thresholds.trustAbove * 100
        review = store.thresholds.reviewBelow * 100
    }

    private func commit() {
        store.set(trustAbove: trust / 100, reviewBelow: review / 100)
        // Reflect any clamp the store applied (e.g. enforcing the minimum gap) back into the sliders.
        sync()
    }
}

#Preview {
    NavigationStack { ConfidenceThresholdsView(store: ConfidenceThresholdStore()) }
}
