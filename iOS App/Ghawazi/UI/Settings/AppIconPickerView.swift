// App-icon picker — Spark + currency variants (OMR / SAR / AED / USD).
//
// Presented from SettingsView. Each row shows the icon's marketing face, its name, and a checkmark on
// the active one; tapping applies it via `AppIconService` (which calls the system alternate-icon API).
import SwiftUI

struct AppIconPickerView: View {
    @ObservedObject var iconService: AppIconService

    var body: some View {
        List {
            Section {
                ForEach(AppIconOption.allCases) { option in
                    Button {
                        Task { await iconService.select(option) }
                    } label: {
                        row(for: option)
                    }
                    .buttonStyle(.plain)
                    .disabled(!iconService.supportsAlternateIcons)
                }
            } footer: {
                if let error = iconService.lastError {
                    Text(error).foregroundStyle(.red)
                } else if !iconService.supportsAlternateIcons {
                    Text("This device doesn’t support changing the app icon.")
                } else {
                    Text("Choose the icon for your Home Screen.")
                }
            }
        }
        .muscatPage()
        .navigationTitle("App Icon")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func row(for option: AppIconOption) -> some View {
        HStack(spacing: 14) {
            Image(option.previewAssetName)
                .resizable()
                .scaledToFill()
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08))
                )

            VStack(alignment: .leading, spacing: 2) {
                Text(option.title)
                    .foregroundStyle(.primary)
                if let code = option.currencyCode {
                    Text(code)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            if iconService.current == option {
                Image(systemName: "checkmark")
                    .fontWeight(.semibold)
                    .foregroundStyle(.tint)
            }
        }
        .contentShape(Rectangle())
        .padding(.vertical, 4)
    }
}

#Preview {
    NavigationStack {
        AppIconPickerView(iconService: AppIconService())
    }
}
