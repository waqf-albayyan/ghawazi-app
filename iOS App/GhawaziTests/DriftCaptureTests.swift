// v0.13.7 — drift capture: record a known bank's unreadable messages for the user to teach a template.
// Hardened (security-audit-2026-06-21 §E): file-protected/backup-excluded store (#23), consent gate
// (#24), and a 90-day TTL (#26). Tests inject a temp file URL and an explicit consent flag.
import XCTest
@testable import Ghawazi

final class DriftCaptureTests: XCTestCase {

    /// A unique, throwaway store file per test so cases don't share state (and never touch the real store).
    private func freshFileURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("drift-test-\(UUID().uuidString).json")
    }
    private func freshDefaults() -> UserDefaults { UserDefaults(suiteName: "test.\(UUID().uuidString)")! }

    func testRecordAndLoad() {
        let url = freshFileURL(); let defaults = freshDefaults()
        DriftCaptureStore.record(rawMessage: "weird bank msg", senderId: "BankMuscat", bankId: "bank-muscat",
                                 consented: true, fileURL: url, defaults: defaults)
        let messages = DriftCaptureStore.load(fileURL: url, legacyDefaults: defaults)
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?.rawMessage, "weird bank msg")
        XCTAssertEqual(messages.first?.bankId, "bank-muscat")
        XCTAssertEqual(messages.first?.displayName, "Bank Muscat")
    }

    func testDedupeByTextAndTrim() {
        let url = freshFileURL(); let defaults = freshDefaults()
        DriftCaptureStore.record(rawMessage: "  same message  ", senderId: nil, bankId: nil,
                                 consented: true, fileURL: url, defaults: defaults)
        DriftCaptureStore.record(rawMessage: "same message", senderId: nil, bankId: nil,
                                 consented: true, fileURL: url, defaults: defaults)
        XCTAssertEqual(DriftCaptureStore.load(fileURL: url, legacyDefaults: defaults).count, 1)
    }

    func testEmptyMessageIsNotRecorded() {
        let url = freshFileURL(); let defaults = freshDefaults()
        DriftCaptureStore.record(rawMessage: "   ", senderId: nil, bankId: nil,
                                 consented: true, fileURL: url, defaults: defaults)
        XCTAssertTrue(DriftCaptureStore.load(fileURL: url, legacyDefaults: defaults).isEmpty)
    }

    func testCappedAtMax() {
        let url = freshFileURL(); let defaults = freshDefaults()
        for i in 0..<(DriftCaptureStore.maxCount + 10) {
            DriftCaptureStore.record(rawMessage: "message \(i)", senderId: nil, bankId: nil,
                                     consented: true, fileURL: url, defaults: defaults)
        }
        XCTAssertEqual(DriftCaptureStore.load(fileURL: url, legacyDefaults: defaults).count, DriftCaptureStore.maxCount)
    }

    /// #24: with no consent the raw message is never retained.
    func testNotRecordedWithoutConsent() {
        let url = freshFileURL(); let defaults = freshDefaults()
        DriftCaptureStore.record(rawMessage: "no consent", senderId: nil, bankId: nil,
                                 consented: false, fileURL: url, defaults: defaults)
        XCTAssertTrue(DriftCaptureStore.load(fileURL: url, legacyDefaults: defaults).isEmpty)
    }

    /// #24: retention is governed by the dedicated Settings toggle, default ON (absent ⇒ retained);
    /// turning it off stops further capture.
    func testRetentionToggleDefaultsOnAndCanOptOut() {
        let url = freshFileURL(); let defaults = freshDefaults()
        // Key absent ⇒ default ON ⇒ capture allowed.
        DriftCaptureStore.record(rawMessage: "default on", senderId: nil, bankId: nil,
                                 fileURL: url, defaults: defaults)
        XCTAssertEqual(DriftCaptureStore.load(fileURL: url, legacyDefaults: defaults).count, 1)
        // User turns retention OFF ⇒ no further capture.
        defaults.set(false, forKey: DriftCaptureStore.retainRawMessagesKey)
        DriftCaptureStore.record(rawMessage: "after opt-out", senderId: nil, bankId: nil,
                                 fileURL: url, defaults: defaults)
        XCTAssertEqual(DriftCaptureStore.load(fileURL: url, legacyDefaults: defaults).map(\.rawMessage), ["default on"])
    }

    /// #26: a capture older than the 90-day TTL is purged; a recent one survives.
    func testExpiredCapturesArePruned() {
        let url = freshFileURL(); let defaults = freshDefaults()
        let old = Date().addingTimeInterval(-(DriftCaptureStore.retention + 86_400))   // > 90 days ago
        DriftCaptureStore.record(rawMessage: "stale", senderId: nil, bankId: nil,
                                 at: old, consented: true, fileURL: url, defaults: defaults)
        DriftCaptureStore.record(rawMessage: "fresh", senderId: nil, bankId: nil,
                                 consented: true, fileURL: url, defaults: defaults)
        let messages = DriftCaptureStore.load(fileURL: url, legacyDefaults: defaults)
        XCTAssertEqual(messages.map(\.rawMessage), ["fresh"])
    }

    /// #23: a legacy UserDefaults plist is migrated into the protected file, then the plist copy is purged.
    func testLegacyPlistIsMigratedAndPurged() {
        let url = freshFileURL(); let defaults = freshDefaults()
        let legacy = [DriftMessage(rawMessage: "legacy msg", senderId: "BM", bankId: "bank-muscat")]
        defaults.set(try! JSONEncoder().encode(legacy), forKey: DriftCaptureStore.legacyStorageKey)
        let messages = DriftCaptureStore.load(fileURL: url, legacyDefaults: defaults)
        XCTAssertEqual(messages.map(\.rawMessage), ["legacy msg"])
        XCTAssertNil(defaults.data(forKey: DriftCaptureStore.legacyStorageKey))   // unprotected copy purged
    }

    @MainActor func testInstanceRemovePersists() {
        let url = freshFileURL(); let defaults = freshDefaults()
        DriftCaptureStore.record(rawMessage: "m1", senderId: nil, bankId: nil,
                                 consented: true, fileURL: url, defaults: defaults)
        let store = DriftCaptureStore(fileURL: url)
        XCTAssertEqual(store.messages.count, 1)
        store.remove(store.messages[0])
        XCTAssertTrue(store.messages.isEmpty)
        XCTAssertTrue(DriftCaptureStore.load(fileURL: url, legacyDefaults: defaults).isEmpty)
    }
}
