// Presentation vocabulary for a monetary amount's direction — credit/debit/transfer, or any signed
// delta (net worth, month-over-month change, a budget's over/under). Bundles icon + label + tint so a
// call site can never end up conveying gain/loss by color alone — mirrors masoon's `TaskRowStatus`
// pattern (masoon/apps/ios/Packages/Sources/MasoonDesignSystem/TaskRow.swift:47-80: "Icon + label +
// color, never color alone").
//
// PORTFOLIO-REVIEW-2026-07-17 Matrix #22: "Finance UIs paint gain green / loss red — the classic
// colorblind failure the review flags ghawazi as the urgent case for." This is the domain-agnostic
// status type that lets a call site add a real non-color signal (icon, or `label` via VoiceOver)
// instead of just picking `semanticCredit` vs `semanticDebit`. It does not replace those tokens — it
// wraps the DECISION of which one applies plus the icon/label that should accompany it, so a future
// call site can't reach for hue alone by omission.
//
// This is a presentation-layer type, not a domain one: `TransactionDirection` (Domain/Models) remains
// the source of truth for what a transaction IS; this only decides how a direction/delta is SHOWN.
import SwiftUI

/// Direction of a monetary amount, for display purposes only: whether it reads as a gain, a loss, or
/// carries no gain/loss meaning at all (an internal transfer, or an exact-zero delta).
public enum MoneyDirectionStatus: Sendable, Equatable {
    case gain
    case loss
    case neutral

    /// VoiceOver-facing description — the non-visual channel this type exists to guarantee. Never rely
    /// on `tint` alone; always expose this (directly, or folded into a fuller accessibility label) at
    /// call sites where the color is the only other cue.
    public var label: String {
        switch self {
        case .gain:    return String(localized: "Credit", comment: "Accessibility: money moving in / a positive amount")
        case .loss:    return String(localized: "Debit", comment: "Accessibility: money moving out / a negative amount")
        case .neutral: return String(localized: "Transfer", comment: "Accessibility: internal transfer or no change — neither a gain nor a loss")
        }
    }

    /// SF Symbol to render alongside (or instead of relying solely on) the tinted amount.
    public var icon: String {
        switch self {
        case .gain:    return "arrow.up.right.circle.fill"
        case .loss:    return "arrow.down.right.circle.fill"
        case .neutral: return "arrow.left.arrow.right.circle.fill"
        }
    }

    /// Uses `ThemeTokens.selectedCredit`/`selectedDebit` (S17/#96's palette-aware resolvers), NOT the
    /// fixed `semanticCredit`/`semanticDebit` — those already honor the user's persisted color-blind-safe
    /// semantic palette (`SemanticPalette.colorBlindSafe`, `AppearancePreferences.swift`). This type is
    /// meant to compose with that existing mechanism (icon/label as the color-independent channel; the
    /// palette choice as the color channel), not bypass it back to the fixed tokens.
    public var tint: Color {
        switch self {
        case .gain:    return ThemeTokens.selectedCredit
        case .loss:    return ThemeTokens.selectedDebit
        case .neutral: return ThemeTokens.textSecondary
        }
    }

    /// From the domain's transaction direction. T1: `.transfer` is balance/spend/income-neutral, so it
    /// maps to `.neutral`, matching every existing call site's "transfer reads as neutral" convention
    /// (e.g. TransactionListView's `isTransfer || direction == .transfer` checks).
    public init(direction: TransactionDirection) {
        switch direction {
        case .credit:   self = .gain
        case .debit:    self = .loss
        case .transfer: self = .neutral
        }
    }

    /// From a signed minor-unit delta (net worth, month-over-month change, budget remaining/over) —
    /// positive reads as a gain, negative as a loss, exactly zero as neutral.
    public init(signedMinor: Int64) {
        if signedMinor > 0 { self = .gain }
        else if signedMinor < 0 { self = .loss }
        else { self = .neutral }
    }
}
