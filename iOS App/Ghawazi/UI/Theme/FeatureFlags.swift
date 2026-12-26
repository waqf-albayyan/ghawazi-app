// App preferences and the legacy purchase display mirror.
import SwiftUI

/// Inject into the SwiftUI environment via `.environmentObject(FeatureFlags())` at the root.
///
/// Views read flags with `@EnvironmentObject var flags: FeatureFlags`.
/// All writes persist to UserDefaults automatically via @AppStorage.
@MainActor
final class FeatureFlags: ObservableObject {
    /// Advanced mode unlocks custom regex, rule building, and deeper charts.
    @AppStorage("ghawazi.advancedMode") var advancedMode: Bool = false

    /// Local display only. Hosted permissions require current, account-bound service rights.
    nonisolated static let tierDefaultsKey = "ghawazi.tier"

    /// Persisted raw tier string; defaults to free. SEE `tierDefaultsKey`: a non-authoritative mirror.
    @AppStorage("ghawazi.tier") private var rawTier: String = Tier.free.rawValue

    /// The user's current entitlement tier (UI mirror — see `tierDefaultsKey`).
    var tier: Tier { Tier(rawValue: rawTier) ?? .free }

    /// Mirror the verified entitlement tier into this UserDefaults store — called by
    /// `EntitlementCoordinator`/the purchase-restore flow with an already-verified tier (v0.9.4). This
    /// only *reflects* a verified value for older UI; it grants nothing on its own.
    func setTier(_ tier: Tier) { rawTier = tier.rawValue }

    /// Legacy display mirror. Never use this to authorize a request.
    nonisolated static func persistedTier(defaults: UserDefaults = .standard) -> Tier {
        Tier(rawValue: defaults.string(forKey: tierDefaultsKey) ?? "") ?? .free
    }

    /// UserDefaults key for the on-device-AI preference. Mirrors the `@AppStorage` on `aiOnDevice`.
    nonisolated static let aiEnabledDefaultsKey = "ghawazi.aiOnDevice"

    /// The user's on-device-AI preference (Settings, v0.7.9). On by default; the device-capability
    /// check happens where the client is built, so a user toggle of `true` on an unsupported device
    /// still resolves to unavailable. Users on a capable device get on-device AI unless they
    /// turn this off.
    @AppStorage("ghawazi.aiOnDevice") var aiOnDevice: Bool = true

    /// Read the on-device-AI preference without a live instance — for the background ingestion path,
    /// which passes it as the `userEnabled` input when building the AI client.
    nonisolated static func persistedAIEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: aiEnabledDefaultsKey) == nil ? true : defaults.bool(forKey: aiEnabledDefaultsKey)
    }

    /// Whether this device can run Apple's on-device generative models — drives whether the Settings
    /// toggle is interactive or greyed out with an "unsupported" note.
    nonisolated static var onDeviceAISupported: Bool { OnDeviceModelCapabilityProbe.current() != .unsupported }

    /// UserDefaults key for the training-data sharing preference. Mirrors the `@AppStorage` on
    /// `shareTrainingData`; read by the background path that uploads after a template is taught.
    nonisolated static let shareTrainingDataKey = "ghawazi.shareTrainingData"

    /// The single "Help improve Ghawazi" consent switch. **Off by default (FIX-3b).** Historically this
    /// gated only the anonymized learned/AI-suggested regex templates (v0.13.6) — no transactions,
    /// amounts, balances, dates, merchants, or message text, only regex patterns + bank/language metadata
    /// (see `TrainingShareService`). It now ALSO drives the server-authoritative `profiles.improve_opt_in`
    /// flag (email-parsing §D2): when on, a forwarded bank email's ANONYMIZED structure (never account
    /// numbers/amounts/names — see `_shared/scrub/piiScrub.ts`) is kept after the device has loaded the
    /// transaction, instead of deleted. The user turns this on explicitly from Settings
    /// (`HTTPProfileClient.updateImproveOptIn` fires only from that direct toggle action — see FIX-3c,
    /// SettingsHubView no longer pushes it merely from opening the privacy screen); the off state is
    /// honoured by the background uploader via `persistedShareTrainingData()`.
    ///
    /// FIX-3b/3d migration: was previously `= true` (default-on), which contradicted the product's
    /// opt-in claim and the "What leaves my phone" copy. Flipping the compiled default to `false` is
    /// safe for every existing install: `@AppStorage` only reads this literal when the UserDefaults key
    /// has never been written, so a user who already interacted with the toggle (on OR off) keeps their
    /// stored choice untouched — nobody who explicitly opted in is silently flipped off, and nobody who
    /// never saw the toggle is silently left opted in.
    @AppStorage("ghawazi.shareTrainingData") var shareTrainingData: Bool = false

    /// Read the sharing preference without a live instance — for the background share path. Absent
    /// (never touched by the user) now resolves to `false` (off), matching the FIX-3b opt-in default.
    nonisolated static func persistedShareTrainingData(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: shareTrainingDataKey) == nil ? false : defaults.bool(forKey: shareTrainingDataKey)
    }

    /// Retain the old setting for reset and consent history. No live lookup is offered.
    @AppStorage("ghawazi.mapsEnrichment") var mapsEnrichment: Bool = false

    /// Local speed versus accuracy preference, also read by the Shortcut.
    @AppStorage("ghawazi.parsingMode") private var rawParsingMode: String = ParsingMode.balanced.rawValue

    var parsingMode: ParsingMode {
        get { ParsingMode(rawValue: rawParsingMode) ?? .balanced }
        set { rawParsingMode = newValue.rawValue }
    }

    /// S14-4 — the DISPLAY calendar (Gregorian / Hijri Umm al-Qura / other variants). Display-only:
    /// every aggregation path stays on `ReportingService.reportCalendar` (Gregorian/Asia-Muscat); this
    /// only changes how dates are rendered. Defaults to `.gregorian`.
    @AppStorage("ghawazi.calendarPreference") private var rawCalendarPreference: String = CalendarPreference.gregorian.rawValue

    var calendarPreference: CalendarPreference {
        get { CalendarPreference(rawValue: rawCalendarPreference) ?? .gregorian }
        set { rawCalendarPreference = newValue.rawValue }
    }

    /// UserDefaults key for the display-calendar preference (mirrors `rawCalendarPreference`).
    nonisolated static let calendarPreferenceKey = "ghawazi.calendarPreference"

    /// C-1 (audit 2026-08-05) — the REPORT timezone: which zone day/week/month boundaries are computed
    /// in. Distinct from `calendarPreference` above, which only changes how a date is *rendered*; this
    /// changes which bucket a transaction falls into, so it moves totals.
    ///
    /// Defaults to `Asia/Muscat`, the value that used to be hardcoded in `ReportingService`, so every
    /// existing install keeps identical bucketing until this is deliberately changed. Surfaced only in
    /// **advanced mode** — it is the Stage-17 "calendar timezone" tunable (`STAGED_PLAN.md:320`), and a
    /// beginner should never have to reason about zone boundaries to read their own spending.
    ///
    /// Stored as a raw identifier rather than an enum so the picker's curated list can grow (or a user
    /// can carry a zone forward) without a stored-value migration; `ReportingService` validates it and
    /// falls back to the default if the OS does not know the zone.
    @AppStorage(ReportingService.reportTimeZoneDefaultsKey) var reportTimeZoneIdentifier: String =
        ReportingService.defaultReportTimeZoneIdentifier

    /// Read the display calendar without a live instance — for the nonisolated row-building path
    /// (`TransactionListView.makeRows`). Defaults to `.gregorian` when unset.
    nonisolated static func persistedCalendar(defaults: UserDefaults = .standard) -> CalendarPreference {
        CalendarPreference(rawValue: defaults.string(forKey: calendarPreferenceKey) ?? "") ?? .gregorian
    }

    /// FB2-43 — which weekday numbers (Calendar: 1=Sun … 7=Sat) count as the "weekend" for the
    /// weekend-vs-weekday split. Default the Gulf weekend (Friday=6, Saturday=7); changeable in Settings.
    /// Stored as a comma-joined list of weekday numbers.
    @AppStorage("ghawazi.weekendDays") private var rawWeekendDays: String = "6,7"

    var weekendDays: Set<Int> {
        get {
            let parsed = Set(rawWeekendDays.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }.filter { (1...7).contains($0) })
            return parsed.isEmpty ? [6, 7] : parsed
        }
        set { rawWeekendDays = newValue.sorted().map(String.init).joined(separator: ",") }
    }

    /// FB2-41 — optional payday day-of-month (1…28) anchoring the pay-cycle view. `0` = unset (pay-cycle
    /// grouping is unavailable until the user sets it). A lightweight anchor, not the full salary subsystem.
    @AppStorage("ghawazi.paydayOfMonth") var paydayOfMonth: Int = 0

    /// The payday clamped to a valid day-of-month, or nil when unset.
    var payday: Int? {
        let d = paydayOfMonth
        return (1...28).contains(d) ? d : nil
    }

    /// FB2-51 — opt-in: fill a transaction's location from the user's device region when the message
    /// carries no location AND the region matches the transaction's currency country. Default OFF
    /// (privacy). Offline + permission-free (uses the device region, not GPS).
    @AppStorage("ghawazi.fillLocationFromRegion") var fillLocationFromRegion: Bool = false

    /// Read the location-fill preference without a live instance — for the background ingestion path.
    nonisolated static func persistedFillLocationFromRegion(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: "ghawazi.fillLocationFromRegion")   // default false
    }

    /// 121 — when ON, newly captured/ingested transactions default to the BUSINESS scope (a freelancer
    /// whose phone is mostly used for business). Default OFF: privacy-first, nothing is business until
    /// tagged. A convenience default only — it never reclassifies existing rows. FREE, non-security.
    @AppStorage("ghawazi.defaultBusinessScopeOn") var defaultBusinessScopeOn: Bool = false

    /// Read the default-scope preference without a live instance — for the background ingestion path,
    /// which stamps scope at insert time. Defaults to false (personal).
    nonisolated static func persistedDefaultBusinessScopeOn(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: "ghawazi.defaultBusinessScopeOn")   // default false
    }

    /// The default `TransactionScope` to stamp on new transactions per the preference above.
    var defaultTransactionScope: TransactionScope { defaultBusinessScopeOn ? .business : .personal }

    /// S16 — editable VAT rate, stored as integer BASIS POINTS (500 == 5%, the Oman standard / default).
    /// Persisted so a non-Oman business (or a future rate change) can set its own rate; threaded into the
    /// VAT summary + expense-report export. Basis points keep the stored value an exact integer (no Double).
    @AppStorage("ghawazi.vatRateBasisPoints") var vatRateBasisPoints: Int = VATRate.omanStandard.basisPoints

    /// The persisted VAT rate as a `VATRate` for the calculator/report builder (clamped ≥ 0 by VATRate).
    var vatRate: VATRate { VATRate(basisPoints: vatRateBasisPoints) }

    /// PDF import uses local OCR and deterministic statement parsing.
    @AppStorage("ghawazi.pdfStatementImportEnabled") var pdfStatementImportEnabled: Bool = true

    /// Local OCR, independent of the PDF preference.
    @AppStorage("ghawazi.receiptScanEnabled") var receiptScanEnabled: Bool = true

    /// PF-H — the BalanceLedger running-total checkpoint (Home reads a cached per-account balance instead
    /// of recomputing it over the full transaction history).
    ///
    /// Default **ON** as of the 2026-08-05 audit (P-3). It shipped default-OFF as a staged rollout gate,
    /// and then stayed off: the fast path existed, was tested (`BalanceCheckpointTests`), and reached
    /// exactly nobody, so every install paid the full-scan cost while the optimization decayed unused.
    ///
    /// Safe to default on because the checkpoint is fail-SAFE by construction, not by luck: it is served
    /// only when schemaVersion AND storeUUID AND epoch all match (`BalanceService.checkpointedAccountBalances`),
    /// and every other state — absent, corrupt, wrong schema, restored store, bumped epoch — falls back to
    /// a full recompute and rewrites the checkpoint. It never serves a partial or zero-based number. On the
    /// first launch after this change the checkpoint is simply absent, so that launch recomputes exactly as
    /// before and seeds the cache for subsequent ones.
    ///
    /// The flag is retained as the kill switch it was designed to be — flip it off to disable the fast
    /// path instantly, without a build.
    @AppStorage("ghawazi.balanceCheckpointEnabled") var balanceCheckpointEnabled: Bool = true

    /// Read the checkpoint preference without a live instance — `HomeViewModel.load()` runs its derived
    /// work off the main actor and cannot touch a `@MainActor` `FeatureFlags` instance from there.
    ///
    /// P-3: this is the accessor Home ACTUALLY reads, so it carries the real default. `defaults.bool`
    /// returns `false` for an absent key, so flipping the `@AppStorage` literal above without changing
    /// this line would have shipped a no-op: `@AppStorage`'s default only materializes once something
    /// reads it through a live `FeatureFlags` instance, which the off-actor path never does. Same
    /// absent-vs-false distinction `persistedAIEnabled` already makes above.
    nonisolated static func persistedBalanceCheckpointEnabled(defaults: UserDefaults = .standard) -> Bool {
        let key = "ghawazi.balanceCheckpointEnabled"
        return defaults.object(forKey: key) == nil ? true : defaults.bool(forKey: key)
    }
}
