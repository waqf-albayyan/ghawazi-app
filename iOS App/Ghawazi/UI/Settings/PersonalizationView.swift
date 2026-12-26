// S17 — Personalization & accessibility settings (tasks 92, 94, 95, 96, 98, 99, + entry to 97).
//
// One screen gathering the on-device personalization choices, mirroring SettingsView's Form/Section
// pattern. Nothing here is premium-gated — personalization and accessibility are core. Flat deep-green
// styling (brand); RTL-correct via standard SwiftUI controls; every control plays a selection haptic
// (itself gated by the haptics toggle on this screen).
import SwiftUI

struct PersonalizationView: View {
    @EnvironmentObject private var appearance: AppearanceSettings
    /// Per-category icon/color editor entry needs the categories + store.
    let categories: [Category]

    var body: some View {
        Form {
            // 92 — accent color (in-brand greens only).
            Section {
                Picker("Accent color", selection: accentBinding) {
                    ForEach(AccentColor.allCases, id: \.self) { choice in
                        HStack {
                            // A11Y: a color swatch conveys nothing extra to VoiceOver beyond the name
                            // text already alongside it -- state that explicitly rather than relying on
                            // `Circle` staying silent by default.
                            Circle()
                                .fill(ThemeTokens.accent(for: choice))
                                .frame(width: 18, height: 18)
                                .overlay(Circle().stroke(ThemeTokens.separator, lineWidth: 0.5))
                                .accessibilityHidden(true)
                            Text(choice.displayName())
                        }
                        .tag(choice)
                    }
                }
            } header: {
                Text("Accent")
            } footer: {
                Text("Choose your accent — always an in-brand Omani green.")
            }

            // 94 — configurable Home hero metric.
            Section {
                Picker("Home headline", selection: heroBinding) {
                    ForEach(HeroMetric.allCases, id: \.self) { metric in
                        Text(metric.displayName()).tag(metric)
                    }
                }
            } header: {
                Text("Home")
            } footer: {
                Text("Pick the figure shown largest on your Home screen.")
            }

            // 95 — large-number / high-contrast accessibility mode.
            Section {
                Toggle("Larger numbers", isOn: boolBinding(\.largeNumbers))
                Toggle("Higher contrast", isOn: boolBinding(\.highContrast))
            } header: {
                Text("Legibility")
            } footer: {
                Text("Make amounts bigger and increase contrast. Works alongside your system text size and Increase Contrast settings.")
            }

            // 96 — color-blind-safe semantic palette.
            Section {
                Picker("Income & expense colors", selection: paletteBinding) {
                    ForEach(SemanticPalette.allCases, id: \.self) { palette in
                        Text(palette.displayName()).tag(palette)
                    }
                }
            } header: {
                Text("Colors")
            } footer: {
                Text("The color-blind-friendly palette uses blue and orange instead of green and red. A + or − sign is always shown too, so meaning never relies on color alone.")
            }

            // 98 — list density.
            Section {
                Picker("List density", selection: densityBinding) {
                    ForEach(ListDensity.allCases, id: \.self) { density in
                        Text(density.displayName()).tag(density)
                    }
                }
                .pickerStyle(.segmented)
            } header: {
                Text("Lists")
            } footer: {
                Text("Compact fits more rows on screen; comfortable adds breathing room.")
            }

            // 99 — haptic feedback toggle.
            Section {
                Toggle("Haptic feedback", isOn: hapticsBinding)
            } header: {
                Text("Haptics")
            } footer: {
                Text("Subtle vibrations for taps and confirmations. Your device's system haptics setting still applies.")
            }

            // 97 — per-category custom icon/color.
            Section {
                NavigationLink {
                    CategoryAppearanceListView(categories: categories)
                } label: {
                    Text("Category icons & colors")
                }
            } footer: {
                Text("Give each category its own icon and color.")
            }
        }
        .navigationTitle("Personalization")
    }

    // MARK: - Bindings (each plays a selection haptic, gated by the haptics preference)

    private var accentBinding: Binding<AccentColor> {
        Binding(get: { appearance.accent }, set: { appearance.accent = $0; tick() })
    }
    private var heroBinding: Binding<HeroMetric> {
        Binding(get: { appearance.heroMetric }, set: { appearance.heroMetric = $0; tick() })
    }
    private var paletteBinding: Binding<SemanticPalette> {
        Binding(get: { appearance.semanticPalette }, set: { appearance.semanticPalette = $0; tick() })
    }
    private var densityBinding: Binding<ListDensity> {
        Binding(get: { appearance.listDensity }, set: { appearance.listDensity = $0; tick() })
    }
    private var hapticsBinding: Binding<Bool> {
        Binding(get: { appearance.hapticsEnabled }, set: {
            appearance.hapticsEnabled = $0
            if $0 { HapticFeedback.play(.success, enabled: true) }   // confirm only when turning ON
        })
    }
    private func boolBinding(_ keyPath: ReferenceWritableKeyPath<AppearanceSettings, Bool>) -> Binding<Bool> {
        Binding(get: { appearance[keyPath: keyPath] }, set: { appearance[keyPath: keyPath] = $0; tick() })
    }

    private func tick() { HapticFeedback.play(.selection, enabled: appearance.hapticsEnabled) }
}

#Preview {
    NavigationStack {
        PersonalizationView(categories: SampleData.categories)
            .environmentObject(AppearanceSettings())
    }
}
