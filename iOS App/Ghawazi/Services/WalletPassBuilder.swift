// Task 77 — pure Apple Wallet pass.json builder for a glanceable balance pass.
//
// PassKit needs a `pass.json`, a `manifest.json` of SHA-1 hashes, a PKCS#7 signature, and image assets,
// zipped into a `.pkpass`. Only the SIGNING step needs an Apple-issued certificate + the PassKit
// entitlement (see deferReason); the pass.json itself is pure data we can build, test, and hash here.
// This builder emits a flat deep-Omani-green `generic` pass whose fields carry the per-currency balance
// formatted from integer minor units (reusing `WidgetMoney.display`). Keys are sorted so the serialized
// bytes are deterministic — important because the manifest hashes them.
import Foundation

/// The data a balance pass shows. Built app-side from the same snapshot the widgets read.
public struct BalancePassModel: Sendable {
    public let serialNumber: String
    public let scopeLabel: String
    public let balances: [WidgetMoney]
    public let updatedAt: Date

    public init(serialNumber: String, scopeLabel: String, balances: [WidgetMoney], updatedAt: Date) {
        self.serialNumber = serialNumber
        self.scopeLabel = scopeLabel
        self.balances = balances
        self.updatedAt = updatedAt
    }
}

public struct WalletPassBuilder: Sendable {

    /// Flat deep Omani green (#1E6F4C) as a Wallet `rgb()` string — NO gradient (brand).
    public static let brandBackground = "rgb(30, 111, 76)"
    public static let foreground = "rgb(255, 255, 255)"
    public static let labelColor = "rgb(220, 235, 228)"

    /// The Pass Type Identifier registered in the Apple Developer portal (placeholder until provisioned).
    public let passTypeIdentifier: String
    public let teamIdentifier: String
    public let organizationName: String

    public init(
        passTypeIdentifier: String? = nil,
        teamIdentifier: String,
        organizationName: String = "Ghawazi"
    ) {
        self.passTypeIdentifier = passTypeIdentifier ?? "pass.\(ForkConfiguration.bundleIdentifier).balance"
        self.teamIdentifier = teamIdentifier
        self.organizationName = organizationName
    }

    /// The `pass.json` body as a dictionary (so tests can assert structure without re-parsing JSON).
    public func passDictionary(for model: BalancePassModel, locale: Locale = .current) -> [String: Any] {
        let isArabic = locale.language.languageCode?.identifier == "ar"
        let balanceLabel = isArabic ? "الرصيد" : "Balance"

        var primaryFields: [[String: Any]] = []
        if let first = model.balances.first {
            // Primary keeps a clean label and a code-bearing value (the prominent figure reads on its own);
            // extra currencies fall to secondary fields below. RPT-37's substantive fix is the empty-balance
            // placeholder (else branch), not reformatting this field.
            primaryFields.append([
                "key": "balance",
                "label": balanceLabel,
                "value": first.display(showCode: true)
            ])
        } else {
            // No balances (fresh/filtered scope): show an explicit placeholder rather than a blank pass.
            primaryFields.append([
                "key": "balance",
                "label": balanceLabel,
                "value": isArabic ? "لا يوجد رصيد بعد" : "No balance yet"
            ])
        }
        // Extra currencies become secondary fields (a single primary figure can't show them all).
        let secondaryFields: [[String: Any]] = model.balances.dropFirst().map { money in
            [
                "key": "balance_\(money.currencyCode)",
                "label": money.currencyCode,
                "value": money.display(showCode: false)
            ]
        }

        let generic: [String: Any] = [
            "primaryFields": primaryFields,
            "secondaryFields": secondaryFields,
            "auxiliaryFields": [[
                "key": "scope",
                "label": isArabic ? "النطاق" : "Scope",
                "value": model.scopeLabel
            ]]
        ]

        return [
            "formatVersion": 1,
            "passTypeIdentifier": passTypeIdentifier,
            "teamIdentifier": teamIdentifier,
            "organizationName": organizationName,
            "serialNumber": model.serialNumber,
            "description": isArabic ? "رصيد غوازي" : "Ghawazi balance",
            "backgroundColor": Self.brandBackground,
            "foregroundColor": Self.foreground,
            "labelColor": Self.labelColor,
            "generic": generic
        ]
    }

    /// Deterministic `pass.json` bytes (sorted keys) ready to drop into a signed manifest.
    public func passJSON(for model: BalancePassModel, locale: Locale = .current) throws -> Data {
        try JSONSerialization.data(
            withJSONObject: passDictionary(for: model, locale: locale),
            options: [.sortedKeys]
        )
    }
}
