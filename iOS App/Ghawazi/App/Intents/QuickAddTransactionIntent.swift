// Tasks 81 / 79 — Action Button & interactive-widget quick add.
//
// A fully on-device App Intent that records ONE transaction with no taps and no app launch. It is the
// glanceable counterpart to ForwardMessageIntent: where that parses a forwarded bank SMS, this records
// a user-defined PRESET ("Coffee 1.500") or a parameterized amount. It is MANUAL ENTRY — which the
// product rules say must always work, offline, on every tier — so it is NOT premium-gated and runs no
// AI. Bind it to the Action Button (iPhone 15 Pro+) or run it from Shortcuts/Siri; from iOS 17 a
// `Button(intent:)` in the widget calls it inline.
import AppIntents
import Foundation
#if canImport(WidgetKit)
import WidgetKit
#endif

/// A reusable quick-add template the user configures once (label + amount + currency + direction). Stored
/// as primitives only — mirroring `WidgetMoney` — so the widget and the intent share it through the App
/// Group with no app domain types. `currencyScale` is persisted explicitly so a 3-decimal currency (OMR)
/// is never re-derived as 2 decimals (the same INF#44 discipline as `TransactionDTO.currencyScale`).
public struct QuickAddPreset: Codable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public let label: String
    public let amountMinor: Int64
    public let currencyCode: String
    public let currencyScale: Int
    public let isDebit: Bool
    public let merchantName: String?

    public init(id: UUID = UUID(), label: String, amountMinor: Int64, currencyCode: String,
                currencyScale: Int, isDebit: Bool, merchantName: String? = nil) {
        self.id = id
        self.label = label
        self.amountMinor = amountMinor
        self.currencyCode = currencyCode
        self.currencyScale = max(0, currencyScale)
        self.isDebit = isDebit
        self.merchantName = merchantName
    }

    /// The preset amount as `Money`, honoring the stored scale (never re-derives OMR as 2 decimals).
    public var money: Money {
        Money(amountMinor: amountMinor, currency: Currency(code: currencyCode, minorUnitScale: currencyScale))
    }

    /// Build a high-confidence manual `Transaction` from this preset. No `rawMessage` (manual entry has
    /// no source text), `.high` confidence (the user chose it deliberately), `.posted` status.
    public func makeTransaction(accountId: UUID, now: Date = Date()) -> Transaction {
        Transaction(
            accountId: accountId,
            amount: money,
            direction: isDebit ? .debit : .credit,
            date: now,
            merchantName: merchantName,
            confidence: .high,
            createdAt: now
        )
    }
}

/// App Group–backed store for the user's quick-add presets (shared with the widget button). Falls back
/// to `.standard` when the App Group isn't configured yet, mirroring `WidgetSnapshotStore`.
public enum QuickAddPresetStore {
    private static let key = "ghawazi.quickadd.presets"
    private static var defaults: UserDefaults {
        WidgetSnapshotStore.appGroupIdentifier.flatMap { UserDefaults(suiteName: $0) } ?? .standard
    }
    public static func load() -> [QuickAddPreset] {
        guard let data = defaults.data(forKey: key),
              let presets = try? JSONDecoder().decode([QuickAddPreset].self, from: data) else { return [] }
        return presets
    }
    public static func save(_ presets: [QuickAddPreset]) {
        guard let data = try? JSONEncoder().encode(presets) else { return }
        defaults.set(data, forKey: key)
    }
}

/// Pure planner for the parameterized path — separated from the AppIntents runtime so it is unit-tested
/// directly. Converts a user-typed decimal amount to a preset using `Money`'s integer string parser (no
/// float multiply, which would mis-scale OMR). The amount arrives as a binary `Double` (AppIntents gives
/// no lossless decimal/string), so it is rounded to the currency scale with an EXPLICIT, documented mode
/// (SYS-15) before parsing — never left to an implicit, platform-dependent `String(format:)` conversion.
/// Defaults to OMR (the launch market) unless the caller threads a currency. Returns `nil` for a
/// non-positive amount so the intent can reply "nothing to add" instead of recording a zero.
public enum QuickAddPlanner {
    /// SEC-254: hard caps for untrusted intent parameters. A looping/malicious shortcut must not be able
    /// to push a megabyte-long merchant string into the store, nor an absurd amount that would overflow.
    /// `maxMerchantLength` mirrors the review-flow merchant field; `maxMajorUnits` keeps the amount well
    /// inside `Int64` after scaling so `Money`'s integer parser never has to reject on overflow.
    static let maxMerchantLength = 120
    static let maxMajorUnits: Double = 1_000_000_000_000   // 1e12 major units, far below Int64 range at any scale

    public static func presetFromParameters(
        amount: Double,
        isExpense: Bool,
        merchant: String?,
        currency: Currency = .omr
    ) -> QuickAddPreset? {
        // SEC-254: validate + clamp the raw Double before any conversion. Reject non-finite (NaN/±Inf)
        // and out-of-range values instead of letting the rounding step emit garbage or a giant string.
        guard amount.isFinite, amount > 0, amount <= maxMajorUnits else { return nil }
        // SYS-15: round the binary `Double` to the currency scale with an EXPLICIT mode via `Decimal`,
        // then route the resulting plain string through `Money`'s integer parser (exact integer math,
        // overflow-guarded). The prior `String(format: "%.*f", amount)` relied on implicit, platform-
        // dependent printf rounding — a silent binary-float→decimal conversion, the very hazard the
        // "no float multiply" note claims to avoid. `.plain` = round-half-away-from-zero, the intuitive
        // commercial rounding for a user-typed amount ("add 1.005" records 1.005, not a truncated 1.004).
        // `NSDecimalNumber.stringValue` is locale-independent (always "."), never grouped, and stays in
        // plain notation across the clamped range; `Money.parse` right-pads any short fraction to scale.
        var decimalAmount = Decimal(amount)
        var roundedAmount = Decimal()
        NSDecimalRound(&roundedAmount, &decimalAmount, currency.minorUnitScale, .plain)
        let text = NSDecimalNumber(decimal: roundedAmount).stringValue
        guard let parsed = try? Money(decimalString: text, currency: currency), parsed.amountMinor > 0 else { return nil }
        // SEC-254: length-cap the merchant so a hostile shortcut can't persist an unbounded string.
        let trimmedMerchant = merchant?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(maxMerchantLength)
            .description
        let hasMerchant = trimmedMerchant?.isEmpty == false
        return QuickAddPreset(
            label: hasMerchant ? trimmedMerchant! : (isExpense ? "Expense" : "Income"),
            amountMinor: parsed.amountMinor,
            currencyCode: currency.code,
            currencyScale: currency.minorUnitScale,
            isDebit: isExpense,
            merchantName: hasMerchant ? trimmedMerchant : nil
        )
    }
}

/// SEC-251: a small persisted sliding-window rate limiter so a malicious/looping shortcut (or a runaway
/// widget button) cannot flood the store with quick-add entries. State lives in the App Group defaults —
/// the same surface the intent already uses — so the cap holds across the extension/app process boundary
/// and across separate intent invocations (each `perform()` is a fresh process). Deterministic and offline.
enum QuickAddRateLimiter {
    /// Max inserts allowed within any rolling `window`. Generous for a human (a tap every ~2s) but hard
    /// stop for an automated flood.
    static let maxPerWindow = 30
    static let window: TimeInterval = 60
    private static let key = "ghawazi.quickadd.ratelimit.timestamps"

    private static var defaults: UserDefaults {
        WidgetSnapshotStore.appGroupIdentifier.flatMap { UserDefaults(suiteName: $0) } ?? .standard
    }

    /// Record an attempt at `now` and report whether it is within the cap. Prunes timestamps outside the
    /// window first, then admits (and stores) the new attempt only if the window still has room.
    static func allow(now: Date = Date()) -> Bool {
        let cutoff = now.addingTimeInterval(-window)
        var stamps = (defaults.array(forKey: key) as? [Double] ?? []).filter { $0 >= cutoff.timeIntervalSince1970 }
        guard stamps.count < maxPerWindow else {
            // Persist the pruned list so old entries don't linger, but do not admit this attempt.
            defaults.set(stamps, forKey: key)
            return false
        }
        stamps.append(now.timeIntervalSince1970)
        defaults.set(stamps, forKey: key)
        return true
    }
}

/// The intent itself. Two modes: a `presetId` (the widget button / a configured Action Button) records
/// the saved preset; otherwise the typed `amount`/`isExpense`/`merchant` parameters build one on the fly.
struct QuickAddTransactionIntent: AppIntent {

    static var title: LocalizedStringResource = "Quick Add Transaction"
    static var description = IntentDescription("Records a quick expense or income with no taps.")
    /// Stay in the background like the forward intent — the whole point is a tapless record.
    static var openAppWhenRun: Bool = false

    /// When set, record the saved preset with this id (used by the widget button / Action Button).
    @Parameter(title: "Preset")
    var presetId: String?

    @Parameter(title: "Amount")
    var amount: Double?

    @Parameter(title: "Is expense", default: true)
    var isExpense: Bool

    @Parameter(title: "Merchant")
    var merchant: String?

    // AppIntents needs a no-arg init; the second lets the widget Button pass a preset id inline.
    init() {}
    init(presetId: String) { self.presetId = presetId }

    static var parameterSummary: some ParameterSummary {
        Summary("Quick add \(\.$amount)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        // Resolve the preset: by id, or built from the typed parameters.
        let preset: QuickAddPreset?
        if let presetId, let uuid = UUID(uuidString: presetId) {
            preset = QuickAddPresetStore.load().first { $0.id == uuid }
        } else if let amount {
            preset = QuickAddPlanner.presetFromParameters(amount: amount, isExpense: isExpense, merchant: merchant)
        } else {
            preset = QuickAddPresetStore.load().first   // sensible default: the user's first preset
        }

        guard let preset else {
            return Self.reply(String(localized: "Nothing to add."))
        }

        // SEC-251: cap how many quick-adds a single shortcut/widget can drive per minute. A looping
        // automation would otherwise flood the store; the human path (a tap every couple of seconds)
        // stays well under the cap. Checked after resolving the preset so an empty run isn't counted.
        guard QuickAddRateLimiter.allow() else {
            return Self.reply(String(localized: "Too many quick adds — please wait a moment."))
        }

        // Manual entry is always allowed (no tier gate, no AI). Record straight through the shared store,
        // reusing the ingestion composition's shared-mapper fallback (JI-10) so an unmapped quick-add
        // lands in the SAME inbox account `ForwardMessageIntent`'s unmapped senders use, not a
        // second, independent phantom id.
        let accountId = IngestionComposition.sharedMapper.fallbackAccountId
        let transaction = preset.makeTransaction(accountId: accountId)
        do {
            let container = PersistenceController.shared.container
            let store = TransactionStore(modelContainer: container)
            try await store.insert(transaction)

            // JI-09/JI-10: make sure the inbox this quick-add just landed in is a real, visible `Account`
            // row — idempotent, so this is a no-op after the first quick-add ever lands there.
            let ensureAccountStore = AccountStore(modelContainer: container)
            await IngestionComposition.ensureUnassignedAccountExists(in: ensureAccountStore)

            // PE-084: Update the App-Group snapshot BEFORE reloading timelines so the widget sees the new balance.
            // SEC-258: but NOT while app lock is engaged. A background intent must not read the full ledger
            // and publish real balances to the app group when the app is locked — that would let the Siri/
            // Shortcuts surface refresh the widget's real figures around the lock. The manual insert above
            // still succeeds (it writes, never reads/leaks); the balance snapshot simply waits for the next
            // in-app foreground refresh after a real unlock.
            #if canImport(WidgetKit)
            await WidgetSnapshotWriter.refreshAfterIntent(accounts: ensureAccountStore, transactions: store)
            #endif
        } catch {
            return Self.reply(String(localized: "Couldn't save right now — please try again."))
        }

        let summary = "\(String(localized: "Saved")) \(preset.money.formatted())"
        return Self.reply(summary)
    }

    private static func reply(_ message: String) -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        .result(value: message, dialog: "\(message)")
    }
}
