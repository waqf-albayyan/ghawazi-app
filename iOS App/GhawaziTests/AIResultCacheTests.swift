// AI-3 — on-device dedup/LRU cache for cloud AI extraction results. Tests inject a throwaway temp file
// URL per case so nothing touches the real on-device cache, mirroring DriftCaptureTests' pattern.
import XCTest
@testable import Ghawazi

final class AIResultCacheTests: XCTestCase {

    /// A unique, throwaway store file per test so cases don't share state.
    private func freshFileURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ai-result-cache-test-\(UUID().uuidString).json")
    }

    private func sampleExtraction(amountMinor: Int64 = 25_500, merchant: String = "LULU HYPERMARKET") -> AIExtraction {
        AIExtraction(
            amount: Money(amountMinor: amountMinor, currency: .omr),
            direction: .debit,
            date: Date(timeIntervalSince1970: 1_700_000_000),
            merchant: merchant,
            confidence: Confidence(level: .medium, score: 0.6)
        )
    }

    // MARK: - Key

    func testKeyIsStableForTheSameSanitizedText() {
        let a = AIResultCache.key(sanitizedRawMessage: "Bank Muscat: OMR 25.500 debited")
        let b = AIResultCache.key(sanitizedRawMessage: "Bank Muscat: OMR 25.500 debited")
        XCTAssertEqual(a, b)
    }

    func testKeyDiffersForDifferentText() {
        let a = AIResultCache.key(sanitizedRawMessage: "message one")
        let b = AIResultCache.key(sanitizedRawMessage: "message two")
        XCTAssertNotEqual(a, b)
    }

    // MARK: - Store / lookup roundtrip

    func testLookupMissReturnsNil() {
        let cache = AIResultCache(fileURL: freshFileURL())
        XCTAssertNil(cache.lookup(AIResultCache.key(sanitizedRawMessage: "never stored")))
    }

    func testStoreAndLookupExtraction() {
        let cache = AIResultCache(fileURL: freshFileURL())
        let key = AIResultCache.key(sanitizedRawMessage: "Bank Muscat: OMR 25.500 debited")
        let extraction = sampleExtraction()

        cache.store(key, outcome: .extraction(extraction))

        guard case .extraction(let cached) = cache.lookup(key) else {
            return XCTFail("expected a cached extraction")
        }
        XCTAssertEqual(cached, extraction)
    }

    func testStoreAndLookupNoTransaction() {
        let cache = AIResultCache(fileURL: freshFileURL())
        let key = AIResultCache.key(sanitizedRawMessage: "Your OTP is 123456")

        cache.store(key, outcome: .noTransaction)

        XCTAssertEqual(cache.lookup(key), .noTransaction)
    }

    /// Storing again under the same key replaces (not duplicates) the entry.
    func testStoreOverwritesExistingEntry() {
        let cache = AIResultCache(fileURL: freshFileURL())
        let key = AIResultCache.key(sanitizedRawMessage: "same message")

        cache.store(key, outcome: .noTransaction)
        cache.store(key, outcome: .extraction(sampleExtraction()))

        guard case .extraction = cache.lookup(key) else {
            return XCTFail("expected the second store to win")
        }
    }

    // MARK: - Eviction

    func testEvictKeyRemovesOnlyThatEntry() {
        let cache = AIResultCache(fileURL: freshFileURL())
        let keyA = AIResultCache.key(sanitizedRawMessage: "message A")
        let keyB = AIResultCache.key(sanitizedRawMessage: "message B")
        cache.store(keyA, outcome: .noTransaction)
        cache.store(keyB, outcome: .noTransaction)

        cache.evictKey(keyA)

        XCTAssertNil(cache.lookup(keyA))
        XCTAssertEqual(cache.lookup(keyB), .noTransaction)
    }

    func testEvictKeyOnMissingKeyIsANoOp() {
        let cache = AIResultCache(fileURL: freshFileURL())
        let key = AIResultCache.key(sanitizedRawMessage: "present")
        cache.store(key, outcome: .noTransaction)

        cache.evictKey(AIResultCache.key(sanitizedRawMessage: "absent"))

        XCTAssertEqual(cache.lookup(key), .noTransaction)
    }

    func testStaticEvictKeyWorksWithoutALiveInstance() {
        let url = freshFileURL()
        let cache = AIResultCache(fileURL: url)
        let key = AIResultCache.key(sanitizedRawMessage: "message")
        cache.store(key, outcome: .noTransaction)

        AIResultCache.evictKey(key, fileURL: url)

        XCTAssertNil(cache.lookup(key))
    }

    // MARK: - Clear / purge (right-to-erasure)

    func testClearWipesEverything() {
        let cache = AIResultCache(fileURL: freshFileURL())
        let key = AIResultCache.key(sanitizedRawMessage: "message")
        cache.store(key, outcome: .noTransaction)

        cache.clear()

        XCTAssertNil(cache.lookup(key))
    }

    func testPurgeAllWorksWithoutALiveInstance() {
        let url = freshFileURL()
        let cache = AIResultCache(fileURL: url)
        let key = AIResultCache.key(sanitizedRawMessage: "message")
        cache.store(key, outcome: .noTransaction)

        AIResultCache.purgeAll(fileURL: url)

        XCTAssertNil(cache.lookup(key))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testPurgeAllOnAMissingFileIsANoOp() {
        let url = freshFileURL()
        AIResultCache.purgeAll(fileURL: url)   // never written; must not throw or crash
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    // MARK: - LRU eviction

    func testStoreEvictsLeastRecentlyUsedBeyondMaxEntries() {
        let cache = AIResultCache(fileURL: freshFileURL())
        for i in 0..<AIResultCache.maxEntries {
            cache.store(AIResultCache.key(sanitizedRawMessage: "message \(i)"), outcome: .noTransaction)
        }
        // One more insert should evict the OLDEST (message 0), not any other entry.
        cache.store(AIResultCache.key(sanitizedRawMessage: "message overflow"), outcome: .noTransaction)

        XCTAssertNil(cache.lookup(AIResultCache.key(sanitizedRawMessage: "message 0")))
        XCTAssertEqual(cache.lookup(AIResultCache.key(sanitizedRawMessage: "message 1")), .noTransaction)
        XCTAssertEqual(cache.lookup(AIResultCache.key(sanitizedRawMessage: "message overflow")), .noTransaction)
    }

    /// True LRU (not just insertion order): re-accessing an old entry via `lookup` must protect it from
    /// eviction ahead of an entry that was inserted later but never looked up again.
    func testLookupRefreshesRecencyAndProtectsFromEviction() {
        let cache = AIResultCache(fileURL: freshFileURL())
        let keyA = AIResultCache.key(sanitizedRawMessage: "message A")
        cache.store(keyA, outcome: .noTransaction)
        for i in 0..<(AIResultCache.maxEntries - 1) {
            cache.store(AIResultCache.key(sanitizedRawMessage: "filler \(i)"), outcome: .noTransaction)
        }
        // Cache is now exactly at capacity. Touch A so it becomes the MOST recently used entry.
        XCTAssertEqual(cache.lookup(keyA), .noTransaction)

        // One more insert must evict "filler 0" (now the least-recently-used), not the just-touched A.
        cache.store(AIResultCache.key(sanitizedRawMessage: "newcomer"), outcome: .noTransaction)

        XCTAssertEqual(cache.lookup(keyA), .noTransaction, "a just-touched entry must survive eviction")
        XCTAssertNil(cache.lookup(AIResultCache.key(sanitizedRawMessage: "filler 0")))
    }

    // MARK: - Persistence across instances (simulates a relaunch)

    func testPersistsAcrossSeparateInstancesSharingAFile() {
        let url = freshFileURL()
        let key = AIResultCache.key(sanitizedRawMessage: "message")
        AIResultCache(fileURL: url).store(key, outcome: .extraction(sampleExtraction()))

        let reopened = AIResultCache(fileURL: url)
        guard case .extraction(let cached) = reopened.lookup(key) else {
            return XCTFail("expected the entry written by the first instance to survive")
        }
        XCTAssertEqual(cached, sampleExtraction())
    }

    // MARK: - At-rest posture

    func testStoredFileIsExcludedFromBackup() throws {
        let url = freshFileURL()
        let cache = AIResultCache(fileURL: url)
        cache.store(AIResultCache.key(sanitizedRawMessage: "message"), outcome: .noTransaction)

        let values = try url.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    /// Data-protection classes are only meaningfully enforced with a device passcode set; on this repo's
    /// default unsigned `CODE_SIGNING_ALLOWED=NO` simulator build the attribute silently reads back nil
    /// even though the app sets it correctly — the same environment limitation
    /// `DecoyDataIsolationTests.keychainPersistenceIsAvailable` documents for the Keychain. Probe once per
    /// test process rather than assume; it still runs for real on a signed build or passcode-set
    /// simulator, where this probe passes.
    private static let fileProtectionIsEnforced: Bool = {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("file-protection-probe-\(UUID().uuidString)")
        FileManager.default.createFile(
            atPath: url.path, contents: Data([1]),
            attributes: [.protectionKey: FileProtectionType.completeUnlessOpen]
        )
        defer { try? FileManager.default.removeItem(at: url) }
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.protectionKey] as? FileProtectionType) == .completeUnlessOpen
    }()

    func testStoredFileHasFileProtection() throws {
        try XCTSkipUnless(
            Self.fileProtectionIsEnforced,
            "File data-protection classes are not enforced in this build (unsigned simulator — mirrors "
                + "DecoyDataIsolationTests' Keychain-persistence limitation). Requires a signed build or "
                + "a passcode-set simulator to exercise this assertion for real."
        )
        let url = freshFileURL()
        let cache = AIResultCache(fileURL: url)
        cache.store(AIResultCache.key(sanitizedRawMessage: "message"), outcome: .noTransaction)

        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let protection = attributes[.protectionKey] as? FileProtectionType
        XCTAssertEqual(protection, .completeUnlessOpen)
    }
}
