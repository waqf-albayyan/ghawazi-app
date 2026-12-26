// The canonical on-disk locations of the sync-adjacent JSON files, named in ONE place so the code that
// writes them and the code that erases them cannot drift apart.
import Foundation

/// Where the sync engine's Application-Support files live.
///
/// This exists because the mirror and recovery files are not incidental scratch state — they hold the user's actual
/// ledger:
///
/// - `SyncState` persists the full `[Account]` / `[Transaction]` baseline (merchants, amounts, dates) so
///   a pull can resolve conflicts against what the server last agreed to.
/// - `RecoverableDeletions` stages rows deleted at a sync choke point, so an accidental delete is
///   reversible within the SEC-100 window.
///
/// The separate recovery marker binds the ledger to a verified identity and reset generation.
/// All sit OUTSIDE the UserDefaults domain and the SwiftData store that `LocalDataWiper.wipeAll()`
/// clears, so unless erasure purges them explicitly (D-07), "delete my account" and the duress wipe both
/// leave a complete copy of the ledger readable on disk. Keeping the names here — rather than private to
/// whoever happens to construct the store — is what makes that purge maintainable.
enum SyncFileLocations {
    static let syncStateFileName = "ghawazi-sync-state.json"
    static let recoveryFileName = "ghawazi-sync-recovery.json"
    static let recoverableDeletionsFileName = "ghawazi-recoverable-deletions.json"

    /// Every file this enum names. `LocalDataWiper.purgeSyncFiles()` iterates this — so a NEW sync-adjacent
    /// file is erased by adding its name here, and nowhere else.
    static var allFileNames: [String] { [syncStateFileName, recoverableDeletionsFileName, recoveryFileName] }

    /// Never fall back to a disposable path for a protected or unavailable store. Readers and
    /// writers must see the same suspension marker after a restart or a device unlock.
    static func applicationSupportFile(_ name: String) -> URL {
        URL.applicationSupportDirectory.appendingPathComponent(name)
    }

    static var allFileURLs: [URL] { allFileNames.map(applicationSupportFile) }
}
