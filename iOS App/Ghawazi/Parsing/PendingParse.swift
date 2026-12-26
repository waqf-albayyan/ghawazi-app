// Staging for a PARTIAL parse (amount or direction recovered, not both) — LP-5 design decision A.
import Foundation
import CryptoKit

/// A parse that L4 (`SalvageLayer`) could not complete — it recovered an amount or a direction, but not
/// both — held here until the user supplies the missing piece, rather than forced into `Transaction`
/// (whose `amount`/`direction` stay non-optional; dozens of readers across the app — reporting, balance
/// math, bill intelligence, insights, cash flow, net worth, the widget snapshot, Zakat — treat them as
/// invariants, and the backup/sync wire formats both currently REQUIRE them). `ParseResult` already IS the
/// partial model (LP-3): per-field optional values, per-field confidence, and `missingFields`. This is
/// just that result plus the bookkeeping needed to show and complete it later.
///
/// **Device-local only.** Never synced, never included in a backup — a staged partial has no stable
/// server identity yet and promoting one always goes through the normal ingestion path (see
/// `IngestionService.completeStaged`), so there is nothing here the server ever needs to see.
public struct PendingParse: Codable, Hashable, Sendable, Identifiable {
    /// Stable key derived from the normalized `rawMessage` (see `key(for:)`) — NOT a random UUID, so the
    /// same message re-forwarded (or the same message re-parsed and now complete after a parser update)
    /// dedups against its own earlier staged entry instead of piling up duplicates.
    public let id: String
    public var parseResult: ParseResult
    public var receivedAt: Date
    public var senderId: String?
    public var source: ImportSource

    public init(parseResult: ParseResult, receivedAt: Date = Date(), senderId: String? = nil, source: ImportSource) {
        self.id = PendingParse.key(for: parseResult.rawMessage)
        self.parseResult = parseResult
        self.receivedAt = receivedAt
        self.senderId = senderId
        self.source = source
    }

    /// Normalized-rawMessage hash (SHA-256, hex) used as the dedup key. Normalizing first (folding
    /// Arabic-Indic digits, bidi marks, NBSP — the same fold every parser stage already applies) means two
    /// byte-different copies of the same forwarded SMS still collapse to one staged entry.
    public static func key(for rawMessage: String) -> String {
        let normalized = TemplateRegex.normalize(rawMessage).trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = SHA256.hash(data: Data(normalized.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Convenience passthrough — which fields still need a human's input.
    public var missingFields: Set<ParsedFieldKind> { parseResult.missingFields }

    /// The single most actionable missing field to focus the completion UI on, per the review-row-focus
    /// priority the spec lays out (§5): a missing institution routes to account mapping first (it is the
    /// least the user should have to think about), then direction, then amount, then date. Only the fields
    /// that actually gate `Transaction` construction (amount/direction) are meant to be completed here —
    /// `institution`/`date`/`merchant`/`accountRef`/`balance` already have a safe fallback elsewhere in the
    /// pipeline, but a stale/legacy staged entry could in principle carry any of them, so this stays total.
    public var primaryMissingField: ParsedFieldKind? {
        let priority: [ParsedFieldKind] = [.institution, .direction, .amount, .date, .accountRef, .balance, .merchant]
        return priority.first { missingFields.contains($0) }
    }
}

/// On-device store for staged partial parses. Mirrors `DriftCaptureStore`'s posture exactly: an
/// `@MainActor` `ObservableObject` for the review-queue UI plus `nonisolated` static helpers for the
/// background ingestion path (which has no live instance). File-protected, backup-excluded, TTL- and
/// count-bounded so it can never silently grow forever or bury the review queue in noise.
@MainActor
public final class PendingParseStore: ObservableObject {

    @Published public private(set) var items: [PendingParse]

    private let fileURL: URL

    /// Keep the most recent N staged partials — bounded so a burst of unparseable/partial messages can't
    /// grow this file (or the review queue) without limit.
    static let maxCount = 150
    /// Time-based retention: a staged partial nobody completed within this window is quietly dropped on
    /// the next read/write, same posture as `DriftCaptureStore.retention`.
    nonisolated static let retention: TimeInterval = 45 * 24 * 60 * 60

    public init(fileURL: URL = PendingParseStore.defaultFileURL) {
        self.fileURL = fileURL
        self.items = Self.load(fileURL: fileURL)
    }

    /// Reload from disk (after the background ingestion path stages a new partial while the UI was away).
    public func reload() { items = Self.load(fileURL: fileURL) }

    public func remove(_ item: PendingParse) {
        items.removeAll { $0.id == item.id }
        persist()
    }

    public func clear() {
        items.removeAll()
        persist()
    }

    private func persist() { Self.save(items, fileURL: fileURL) }

    // MARK: - Storage location (file-protected, backup-excluded — mirrors DriftCaptureStore)

    nonisolated public static var defaultFileURL: URL {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )) ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Ghawazi", isDirectory: true)
            .appendingPathComponent("pending-parses.json")
    }

    // MARK: - Retention

    /// Drop entries older than the TTL, then cap to the most recent `maxCount`. Input is assumed
    /// newest-first; output preserves that order.
    nonisolated static func prune(_ items: [PendingParse], now: Date = Date()) -> [PendingParse] {
        let cutoff = now.addingTimeInterval(-retention)
        return Array(items.filter { $0.receivedAt >= cutoff }.prefix(maxCount))
    }

    // MARK: - Nonisolated (background ingestion + load)

    nonisolated public static func load(fileURL: URL = defaultFileURL) -> [PendingParse] {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([PendingParse].self, from: data) else { return [] }
        return prune(decoded)
    }

    nonisolated static func save(_ items: [PendingParse], fileURL: URL = defaultFileURL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(items) else { return }
        try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUnlessOpen])
        excludeFromBackup(fileURL)
    }

    nonisolated private static func excludeFromBackup(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    /// Stage one partial (newest first, superseding any earlier staged attempt at the SAME message,
    /// TTL-bounded, capped). Called from `IngestionService` when a parse recovered an amount or a
    /// direction but not both. Thread-safe (atomic file replace).
    nonisolated public static func record(_ pending: PendingParse, fileURL: URL = defaultFileURL) {
        var items = load(fileURL: fileURL)
        items.removeAll { $0.id == pending.id }
        items.insert(pending, at: 0)
        save(prune(items, now: pending.receivedAt), fileURL: fileURL)
    }

    /// Remove a staged entry by its key — called once a message that was staged is either completed by the
    /// user or later parses to a full transaction on its own (e.g. after a parser update), so the same
    /// message re-forwarded doesn't leave a stale staged duplicate behind.
    nonisolated public static func removeByKey(_ key: String, fileURL: URL = defaultFileURL) {
        var items = load(fileURL: fileURL)
        let before = items.count
        items.removeAll { $0.id == key }
        guard items.count != before else { return }
        save(items, fileURL: fileURL)
    }
}
