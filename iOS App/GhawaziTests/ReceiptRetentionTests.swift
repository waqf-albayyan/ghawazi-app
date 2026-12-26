// S14-6 — receipt retention policy + the storage purge sweep.
import XCTest
@testable import Ghawazi

final class ReceiptRetentionTests: XCTestCase {

    // MARK: - Policy

    func testMaxAgeMapping() {
        XCTAssertEqual(ReceiptRetentionPolicy.immediately.maxAge, 0)
        XCTAssertEqual(ReceiptRetentionPolicy.sevenDays.maxAge, 7 * 86_400)
        XCTAssertEqual(ReceiptRetentionPolicy.thirtyDays.maxAge, 30 * 86_400)
        XCTAssertEqual(ReceiptRetentionPolicy.ninetyDays.maxAge, 90 * 86_400)
        XCTAssertEqual(ReceiptRetentionPolicy.oneYear.maxAge, 365 * 86_400)
        XCTAssertNil(ReceiptRetentionPolicy.indefinitely.maxAge)
    }

    func testIsExpired() {
        XCTAssertTrue(ReceiptRetentionPolicy.immediately.isExpired(age: 0))      // purge on next sweep
        XCTAssertFalse(ReceiptRetentionPolicy.thirtyDays.isExpired(age: 10 * 86_400))
        XCTAssertTrue(ReceiptRetentionPolicy.thirtyDays.isExpired(age: 31 * 86_400))
        XCTAssertFalse(ReceiptRetentionPolicy.indefinitely.isExpired(age: 10_000 * 86_400))
    }

    func testCurrentDefaultAndReadback() {
        let defaults = UserDefaults(suiteName: "test.receipt.\(UUID().uuidString)")!
        XCTAssertEqual(ReceiptRetentionPolicy.current(defaults: defaults), .ninetyDays)
        defaults.set(ReceiptRetentionPolicy.thirtyDays.rawValue, forKey: ReceiptRetentionPolicy.storageKey)
        XCTAssertEqual(ReceiptRetentionPolicy.current(defaults: defaults), .thirtyDays)
    }

    // MARK: - Purge sweep (against temp files)

    /// Create `<id>.jpg` with a given modification age (seconds ago), in a fresh temp dir.
    private func makeDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("receipts-test-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @discardableResult
    private func writeFile(_ id: UUID, ageSeconds: TimeInterval, in dir: URL, now: Date) -> URL {
        let url = dir.appendingPathComponent(id.uuidString.lowercased() + ".jpg")
        try? Data([0xFF, 0xD8, 0xFF]).write(to: url)
        try? FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-ageSeconds)], ofItemAtPath: url.path)
        return url
    }

    func testPurgeDropsExpiredKeepsFresh() {
        let now = Date()
        let dir = makeDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let fresh = UUID(), old = UUID()
        writeFile(fresh, ageSeconds: 10 * 86_400, in: dir, now: now)   // 10 days
        writeFile(old, ageSeconds: 100 * 86_400, in: dir, now: now)    // 100 days

        let deleted = ReceiptImageStore.purge(policy: .ninetyDays, validIds: [fresh, old],
                                              now: now, directory: dir)
        XCTAssertEqual(deleted, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(fresh.uuidString.lowercased() + ".jpg").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent(old.uuidString.lowercased() + ".jpg").path))
    }

    func testPurgeDropsOrphanWithinWindow() {
        let now = Date()
        let dir = makeDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let kept = UUID(), orphan = UUID()
        writeFile(kept, ageSeconds: 1 * 86_400, in: dir, now: now)
        writeFile(orphan, ageSeconds: 1 * 86_400, in: dir, now: now)  // recent but no matching tx

        let deleted = ReceiptImageStore.purge(policy: .ninetyDays, validIds: [kept],
                                              now: now, directory: dir)
        XCTAssertEqual(deleted, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(kept.uuidString.lowercased() + ".jpg").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent(orphan.uuidString.lowercased() + ".jpg").path))
    }

    func testPurgeMissingDirectoryIsSafe() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("does-not-exist-\(UUID())")
        XCTAssertEqual(ReceiptImageStore.purge(policy: .ninetyDays, validIds: [], directory: dir), 0)
    }
}
