// User-selectable app icon.
//
// The OMR option uses the primary icon. Spark, SAR, AED and USD are alternates.
// Keep these identifiers stable for existing installations and saved preferences.
//
// Backed by iOS alternate app icons. The alternate `.appiconset`s live in `Assets.xcassets` and are
// compiled into the bundle via the `ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES` build setting; the
// asset compiler synthesizes the required `CFBundleIcons` Info.plist entries, so no manual plist edits
// are needed. Switching uses the public `UIApplication.setAlternateIconName` API (which shows the
// system "icon changed" confirmation — unavoidable and expected).
import SwiftUI
import UIKit

/// The set of selectable icons. `omr` maps to the primary `AppIcon`; the rest map to alternates.
enum AppIconOption: String, CaseIterable, Identifiable {
    case `default`
    case omr
    case sar
    case aed
    case usd

    var id: String { rawValue }

    /// Asset-catalog name passed to `setAlternateIconName`. `nil` restores the primary icon. These must
    /// match the `.appiconset` names AND the `ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES` build setting.
    var alternateIconName: String? {
        switch self {
        case .default: return "AppIcon-Spark"
        case .omr: return nil
        case .sar: return "AppIcon-SAR"
        case .aed: return "AppIcon-AED"
        case .usd: return "AppIcon-USD"
        }
    }

    /// Imageset bundled for the in-app picker thumbnail (alternate icons can't be reliably loaded by
    /// `UIImage(named:)`, so each option ships a dedicated preview image).
    var previewAssetName: String {
        switch self {
        case .default: return "IconPreview-Default"
        case .omr: return "IconPreview-OMR"
        case .sar: return "IconPreview-SAR"
        case .aed: return "IconPreview-AED"
        case .usd: return "IconPreview-USD"
        }
    }

    var title: String {
        switch self {
        case .default: return String(localized: "Spark")
        case .omr: return String(localized: "Omani Rial")
        case .sar: return String(localized: "Saudi Riyal")
        case .aed: return String(localized: "UAE Dirham")
        case .usd: return String(localized: "US Dollar")
        }
    }

    /// Currency code displayed below the option’s title.
    var currencyCode: String? {
        switch self {
        case .default: return nil
        case .omr: return "OMR"
        case .sar: return "SAR"
        case .aed: return "AED"
        case .usd: return "USD"
        }
    }

    /// Resolve the option matching a live alternate-icon name (falls back to `.omr`, the primary icon).
    static func resolve(alternateIconName name: String?) -> AppIconOption {
        guard let name else { return .omr }
        return AppIconOption.allCases.first { $0.alternateIconName == name } ?? .omr
    }
}

/// Drives app-icon selection and reflects the live system state.
@MainActor
final class AppIconService: ObservableObject {
    /// The icon currently applied. Initialized from the live system value so it survives relaunch.
    @Published private(set) var current: AppIconOption
    /// Set when a switch fails (e.g. unsupported device); cleared on the next success.
    @Published var lastError: String?

    private let application: UIApplication
    private let defaults: UserDefaults

    /// UserDefaults key holding the desired `AppIconOption.rawValue`. Persisted independently of the live
    /// system value so the choice survives a device restore / enterprise reset that silently drops the
    /// alternate icon (SYS-27), and so `current` doesn't have to re-query the system on every init (PERF-272).
    private static let desiredIconKey = "ghawazi.appIcon.desired"

    @MainActor
    init(application: UIApplication = .shared, defaults: UserDefaults = .standard) {
        self.application = application
        self.defaults = defaults
        // Prefer the persisted desired icon as the source of truth; fall back to the live system value
        // (first launch / no stored preference) and record it.
        if let raw = defaults.string(forKey: Self.desiredIconKey),
           let stored = AppIconOption(rawValue: raw) {
            self.current = stored
            // Best-effort re-apply if iOS silently reverted the alternate icon (device restore, etc.).
            if application.supportsAlternateIcons,
               application.alternateIconName != stored.alternateIconName {
                let target = stored.alternateIconName
                Task { @MainActor [application] in
                    try? await application.setAlternateIconName(target)
                }
            }
        } else {
            let resolved = AppIconOption.resolve(alternateIconName: application.alternateIconName)
            self.current = resolved
            defaults.set(resolved.rawValue, forKey: Self.desiredIconKey)
        }
    }

    /// Whether the device permits alternate icons at all (some restricted/enterprise contexts don't).
    var supportsAlternateIcons: Bool { application.supportsAlternateIcons }

    /// Apply the chosen icon. No-op when already current (so the system "icon changed" alert doesn't
    /// fire needlessly). `current` advances only on success; a failure leaves the old icon in place and
    /// surfaces `lastError` rather than silently swallowing it.
    func select(_ option: AppIconOption) async {
        guard option != current else { return }
        guard application.supportsAlternateIcons else {
            lastError = "This device doesn’t support changing the app icon."
            return
        }
        do {
            try await application.setAlternateIconName(option.alternateIconName)
            current = option
            defaults.set(option.rawValue, forKey: Self.desiredIconKey)
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }
}
