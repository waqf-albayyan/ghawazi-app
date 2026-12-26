// D-07 — erasure must not leave the sync-adjacent ledger copies on disk.
import XCTest
@testable import Ghawazi

/// The sync baseline and the recovery store are the two places outside SwiftData that hold real
/// `Account`/`Transaction` rows. `LocalDataWiper.wipeAll()` clears the UserDefaults domain, the App-Group
/// suite, the Keychain items, and the SwiftData store — none of which touch these plain-JSON files in
/// Application Support. Without an explicit purge, "delete my account" and the duress wipe both leave a
/// full, readable copy of the user's ledger behind.
final class LocalDataWiperSyncFilesTests: XCTestCase {

    private func write(_ contents: String, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try contents.data(using: .utf8)!.write(to: url)
    }

    func testPurgeSyncFilesRemovesTheSyncBaselineAndRecoveryStore() throws {
        let urls = SyncFileLocations.allFileURLs
        XCTAssertFalse(urls.isEmpty, "SyncFileLocations must name the files erasure is responsible for")

        for url in urls {
            // Stand-in for the real contents: what matters is that a file at this path is destroyed.
            try write(#"{"accounts":[],"transactions":[]}"#, to: url)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "precondition: \(url.lastPathComponent) written")
        }

        LocalDataWiper.purgeSyncFiles()

        for url in urls {
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: url.path),
                "\(url.lastPathComponent) survived erasure — it holds real ledger rows"
            )
        }
    }

    func testPurgeSyncFilesIsIdempotentWhenNothingIsOnDisk() {
        LocalDataWiper.purgeSyncFiles()
        LocalDataWiper.purgeSyncFiles()   // must not throw or trap on an already-clean install
        for url in SyncFileLocations.allFileURLs {
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
    }

    /// Guards the wiring, not just the helper: the purge is only worth anything if `wipeAll()` calls it.
    /// `wipeAll(bundleId: nil)` skips the UserDefaults-domain removal so this test can't nuke the
    /// simulator's defaults for every other suite in the process.
    func testWipeAllPurgesTheSyncFiles() throws {
        for url in SyncFileLocations.allFileURLs {
            try write("{}", to: url)
        }

        LocalDataWiper.wipeAll(bundleId: nil)

        for url in SyncFileLocations.allFileURLs {
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: url.path),
                "wipeAll must reach \(url.lastPathComponent)"
            )
        }
    }

    /// The AppEnvironment construction sites and the wiper must agree on the paths, or erasure cleans a
    /// file nobody writes while the real one survives.
    @MainActor
    func testAppEnvironmentWritesToThePathsErasureCleans() {
        let erased = Set(SyncFileLocations.allFileURLs.map(\.path))
        XCTAssertTrue(erased.contains(AppEnvironment.syncStateFileURL().path))
        XCTAssertTrue(erased.contains(AppEnvironment.recoverableDeletionsFileURL().path))
    }
}
