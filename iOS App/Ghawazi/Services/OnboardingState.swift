// Tasks 70/73/75 — persisted onboarding state: first-launch flag, picked-bank ids, and the
// "history imported" marker the setup checklist reads. Mirrors `FeatureFlags`: an @AppStorage-backed
// @MainActor ObservableObject with `nonisolated` static persisted accessors so off-main paths can read.
//
// SH-039 — the picked-bank id set is sensitive financial-relationship metadata (which banks a user
// holds). Previously it lived in `@AppStorage("ghawazi.onboarding.pickedBanks")`, i.e. the app's plist,
// which is captured verbatim in unencrypted device/iCloud backups and was never cleared on erasure. It is
// now backed by `KeychainBankSelectionStore` (device-only, backup-excluded, file-protected — the same
// accessibility class as the trial/entitlement stores), with a one-time migration that lifts any existing
// plist value into the Keychain and scrubs it from the plist. `purgeAll()` clears it for the consent
// purge, and `persistedClearPickedBanks()` lets the account-deletion wipe remove it without an instance.
//
// B7 — `hasCompletedOnboarding` is now the SOLE gate `RootTabView` presents `OnboardingFlowView` on.
// Previously `RootTabView` owned a second, separate `@AppStorage("ghawazi.hasSeenSetupTour")` flag for
// that gate, so this type's flag and the actual presentation gate could (and did) drift — Settings'
// "Replay setup" flipped this flag while `RootTabView` kept reading the other one, so it was silently
// inert. One-time migration in `init` seeds this flag (and `hasEverCompletedOnboarding`) from the retired
// key so existing users who already saw the tour are never re-shown it.
import SwiftUI
import Security
import Combine

/// Device-only, backup-excluded Keychain store for the comma-joined picked-bank ids (SH-039). Mirrors
/// `KeychainTrialStore`: a single generic-password item under `…AfterFirstUnlockThisDeviceOnly` in the
/// modern data-protection keychain, never synced to iCloud Keychain. The value is the same comma-joined
/// `BankOption` id string the @AppStorage variant used, stored as UTF-8 — so the public `pickedBankIds`
/// contract is unchanged, only the storage substrate moved off the backup-captured plist.
public struct KeychainBankSelectionStore: Sendable {
    public static let defaultService = "net.albayyan.ghawazi.onboarding"
    public static let defaultAccount = "pickedBanks"

    private let service: String
    private let account: String

    public init(service: String = KeychainBankSelectionStore.defaultService,
                account: String = KeychainBankSelectionStore.defaultAccount) {
        self.service = service
        self.account = account
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            // SH-002: force the modern data-protection keychain (never the legacy file-based one).
            kSecUseDataProtectionKeychain as String: true,
            // SH-003: never sync to iCloud Keychain — bank-relationship metadata must stay device-local.
            kSecAttrSynchronizable as String: false
        ]
    }

    /// The comma-joined raw value, or `nil` if nothing has been stored. Empty string is a valid stored
    /// value (means "explicitly none selected"); `nil` means "never written".
    public func loadRaw() -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// Persist the comma-joined raw value (add-or-update). An empty string is stored as-is.
    /// Returns `true` only when the Keychain write actually succeeded — callers that scrub a legacy
    /// source (SYS-28) must not delete it unless this returns `true`, or the value is lost if the write
    /// fails (e.g. `errSecInteractionNotAllowed` before first unlock).
    @discardableResult
    public func saveRaw(_ raw: String) -> Bool {
        let data = Data(raw.utf8)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(baseQuery as CFDictionary,
                                         [kSecValueData as String: data] as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery.merge(attributes) { _, new in new }
            return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
        }
        return updateStatus == errSecSuccess
    }

    /// Remove the stored selection entirely.
    public func clear() { SecItemDelete(baseQuery as CFDictionary) }
}

/// Persisted onboarding/first-run preferences. Inject at the root via `.environmentObject(OnboardingState())`
/// and read with `@EnvironmentObject var onboarding: OnboardingState`. Every write persists to
/// UserDefaults automatically via @AppStorage.
///
/// Offline-first: this is purely local device state — no network, no account required. A fresh install
/// shows onboarding; once finished it never shows again unless `restartOnboarding()` is called.
@MainActor
public final class OnboardingState: ObservableObject {

    /// Whether the user has completed (or skipped) the first-run onboarding flow. Drives whether the
    /// onboarding sheet/screen is presented at launch. The single source of truth for that gate — B7
    /// retired the second, separate flag `RootTabView` used to own for the same purpose.
    @AppStorage("ghawazi.onboarding.completed") public var hasCompletedOnboarding: Bool = false

    /// B7 — set once, the first time onboarding ever completes, and never cleared by `restartOnboarding()`
    /// (unlike `hasCompletedOnboarding`, which flips back to `false` to re-trigger the gate). Lets a
    /// Settings-triggered replay tell itself apart from a genuine first run, so it can skip the
    /// restore-on-fresh-install step — re-running a backup import against a device that already has live
    /// data is not something that step is designed for.
    @AppStorage("ghawazi.onboarding.everCompleted") public var hasEverCompletedOnboarding: Bool = false

    /// Whether the user has imported history at least once (Tasks 71/72) — completes that checklist step
    /// and is set by the migration wizard on a successful commit.
    @AppStorage("ghawazi.onboarding.importedHistory") public var hasImportedHistory: Bool = false

    // Wizard progress describes the instructions. Only the intent can supply receipts.
    // No sender, bank, message body, transaction ID or monetary value is saved here.
    private let defaults: UserDefaults
    private var progressObserver: AnyCancellable?
    @Published private(set) var shortcut = ShortcutProgress()

    func recordWizard(_ stage: ShortcutProgress.Stage) {
        if stage == .offered && shortcut.stage != .notOffered { return }
        defaults.set(stage.rawValue, forKey: Self.wizardStageKey)
        refreshShortcut()
    }

    func refreshShortcut() {
        let value = Self.progress(in: defaults)
        if value != shortcut { shortcut = value }
    }

    private static func progress(in defaults: UserDefaults) -> ShortcutProgress {
        let legacy = defaults.bool(forKey: automationWizardSeenKey)
        let stage = defaults.string(forKey: wizardStageKey).flatMap(ShortcutProgress.Stage.init(rawValue:))
        return ShortcutProgress(stage: stage ?? (legacy ? .offered : .notOffered),
                                lastCapture: defaults.object(forKey: captureKey) as? Date,
                                lastTest: defaults.object(forKey: testKey) as? Date)
    }

    nonisolated static let testMessage = "GHAWAZI-TEST"
    nonisolated static let wizardStageKey = "ghawazi.onboarding.shortcutStage"
    nonisolated static let captureKey = "ghawazi.onboarding.lastShortcutCapture"
    nonisolated static let testKey = "ghawazi.onboarding.lastShortcutTest"

    /// Intercept only the exact private test in ForwardMessageIntent, before parsing.
    nonisolated static func receiveShortcutTest(_ body: String, at date: Date = Date(),
                                                defaults: UserDefaults = .standard) -> Bool {
        guard body == testMessage else { return false }
        defaults.set(date, forKey: testKey)
        return true
    }

    nonisolated static func recordShortcutCapture(at date: Date = Date(), defaults: UserDefaults = .standard) {
        defaults.set(date, forKey: captureKey)
    }

    /// Whether the user explicitly dismissed the Home setup-checklist card via its (X). Distinct from
    /// `hasCompletedOnboarding` (which gates the first-run FLOW, not the card): the card's own visibility
    /// must read THIS flag, or tapping (X) does nothing. Reset by `restartOnboarding()` so "Show setup
    /// tour" brings the checklist back.
    @AppStorage("ghawazi.onboarding.checklistDismissed") public var hasDismissedChecklist: Bool = false

    /// SH-039 — backing store for the picked-bank ids, now in the file-protected, backup-excluded
    /// Keychain instead of the backup-captured plist.
    private let bankStore: KeychainBankSelectionStore

    /// In-memory mirror of the comma-joined raw value. `@AppStorage` previously auto-published on write;
    /// since the Keychain has no Combine bridge we cache the value and drive `objectWillChange` manually.
    private var cachedRawPickedBanks: String

    /// Legacy plist key the picked banks used to live under (pre-SH-039). Retained only for one-time
    /// migration + scrub.
    nonisolated public static let legacyPickedBanksKey = "ghawazi.onboarding.pickedBanks"

    public init(bankStore: KeychainBankSelectionStore = KeychainBankSelectionStore(),
                defaults: UserDefaults = .standard) {
        self.bankStore = bankStore
        self.defaults = defaults
        // B7 migration: `RootTabView` used to gate the tour on its own separate
        // `ghawazi.hasSeenSetupTour` flag instead of this type's `hasCompletedOnboarding`. One-time: if
        // that legacy flag was ever written, fold it into both flags here (before any view reads them
        // this launch) and scrub it, so an existing user who already saw the tour is never re-shown it,
        // and a genuine first-run user is unaffected. Runs at most once — the legacy key is removed
        // whether or not it was `true`, so this block is a no-op on every later launch.
        if defaults.object(forKey: Self.legacyHasSeenTourKey) != nil {
            if defaults.bool(forKey: Self.legacyHasSeenTourKey) {
                defaults.set(true, forKey: Self.completedKey)
                defaults.set(true, forKey: Self.everCompletedKey)
            }
            defaults.removeObject(forKey: Self.legacyHasSeenTourKey)
        }
        // SH-039 migration: if a value still sits in the old plist, lift it into the Keychain and scrub
        // the plist so the sensitive bank-relationship metadata stops being captured in backups.
        if let legacy = defaults.string(forKey: Self.legacyPickedBanksKey) {
            // SYS-28: only scrub the plist once the value is safely in the Keychain. If the Keychain
            // already holds a value the migration is done; otherwise the plist is removed only when the
            // write succeeds — a failed write (e.g. locked before first unlock) leaves the legacy key so
            // the next launch retries instead of permanently losing the selection.
            if let existing = bankStore.loadRaw() {
                defaults.removeObject(forKey: Self.legacyPickedBanksKey)
                self.cachedRawPickedBanks = existing
            } else if bankStore.saveRaw(legacy) {
                defaults.removeObject(forKey: Self.legacyPickedBanksKey)
                self.cachedRawPickedBanks = bankStore.loadRaw() ?? legacy
            } else {
                self.cachedRawPickedBanks = legacy
            }
        } else {
            self.cachedRawPickedBanks = bankStore.loadRaw() ?? ""
        }
        refreshShortcut()
        progressObserver = Foundation.NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification,
                                                                           object: defaults)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.refreshShortcut() }
            }
    }

    /// The selected bank ids as a set (empty when none chosen yet). Ids are canonicalized (trimmed +
    /// lowercased) on both read and write (SYS-29) so `"BankMuscat"` and `"bankmuscat"` collapse to a
    /// single entry — otherwise the same bank could be stored twice and `toggleBank` couldn't un-pick the
    /// other-cased value.
    public var pickedBankIds: Set<String> {
        get {
            Set(cachedRawPickedBanks.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty })
        }
        set {
            let raw = Set(newValue.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }).sorted().joined(separator: ",")
            guard raw != cachedRawPickedBanks else { return }
            objectWillChange.send()
            cachedRawPickedBanks = raw
            bankStore.saveRaw(raw)
        }
    }

    /// Whether the user has chosen at least one bank — the `pickBank` checklist step's completion input.
    public var hasPickedBank: Bool { !pickedBankIds.isEmpty }

    /// Toggle a bank id in the selection. The id is canonicalized (trimmed + lowercased, SYS-29) to
    /// match the set's normalization, so a differently-cased tap un-picks the existing entry.
    public func toggleBank(_ id: String) {
        let key = id.trimmingCharacters(in: .whitespaces).lowercased()
        guard !key.isEmpty else { return }
        var ids = pickedBankIds
        if ids.contains(key) { ids.remove(key) } else { ids.insert(key) }
        pickedBankIds = ids
    }

    /// Mark onboarding complete (called when the flow finishes or the user skips).
    public func finish() {
        hasCompletedOnboarding = true
        hasEverCompletedOnboarding = true
    }

    /// Re-show onboarding (e.g. from a Settings "Show setup tour" action). Does NOT clear the picked
    /// banks or imported-history markers — those are real user choices, not part of the tour. Flipping
    /// this flag is the whole replay mechanism: `RootTabView` presents `OnboardingFlowView` reactively
    /// whenever `hasCompletedOnboarding` is false (B7), so this alone re-triggers it over the running app.
    public func restartOnboarding() { hasCompletedOnboarding = false; hasDismissedChecklist = false }

    /// The user tapped (X) on the Home setup-checklist card — hide it without touching the first-run gate.
    public func dismissChecklist() { hasDismissedChecklist = true }

    /// Record that a history import succeeded (Tasks 71/72/76).
    public func markHistoryImported() { hasImportedHistory = true }

    /// SH-039 — consent purge: clear the picked-bank relationship metadata from the Keychain (and scrub
    /// any stray legacy plist value). Called when the user revokes data retention / runs a privacy purge.
    public func purgeAll(defaults: UserDefaults = .standard) {
        bankStore.clear()
        for key in [Self.wizardStageKey, Self.captureKey, Self.testKey, Self.automationWizardSeenKey] {
            self.defaults.removeObject(forKey: key)
        }
        refreshShortcut()
        defaults.removeObject(forKey: Self.legacyPickedBanksKey)
        if !cachedRawPickedBanks.isEmpty {
            objectWillChange.send()
            cachedRawPickedBanks = ""
        }
    }

    // MARK: - Nonisolated persisted accessors (mirror FeatureFlags)

    nonisolated public static let completedKey = "ghawazi.onboarding.completed"
    nonisolated public static let everCompletedKey = "ghawazi.onboarding.everCompleted"
    /// Historical Skip and Done were indistinguishable. Migrate only as offered.
    nonisolated public static let automationWizardSeenKey = "ghawazi.onboarding.automationWizardSeen"
    /// B7 — the retired flag `RootTabView` used to gate the tour on directly, before it was unified onto
    /// `completedKey`. Only read once, in `init`, to migrate existing users; never written after.
    nonisolated public static let legacyHasSeenTourKey = "ghawazi.hasSeenSetupTour"

    /// Read the completion flag without a live instance — for any off-main launch path that needs to know
    /// whether to skip onboarding. Defaults to `false` (show onboarding) when unset.
    nonisolated public static func persistedHasCompleted(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: completedKey)
    }

    /// SH-039 — remove the picked-bank Keychain item without a live instance, for the account-deletion
    /// wipe (`AccountDeletionService.wipeAll`, which already deletes the entitlement/duress/backup Keychain
    /// items the same way). The plist-domain removal in that wipe handles the legacy key; this covers the
    /// Keychain item the plist removal can't reach.
    nonisolated public static func persistedClearPickedBanks(
        service: String = KeychainBankSelectionStore.defaultService,
        account: String = KeychainBankSelectionStore.defaultAccount
    ) {
        KeychainBankSelectionStore(service: service, account: account).clear()
    }
}
