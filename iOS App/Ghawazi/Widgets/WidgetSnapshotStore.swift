// FB1-60 — read/write the widget snapshot through the shared App Group container.
//
// Shared by the app (writer) and the widget extension (reader). The snapshot carries real cleartext
// balances + today-spend, so it must NOT sit in an unprotected, backup-captured plist.
//
// SH-004 / SH-009 / SH-010: the snapshot is stored as a **file in the App-Group container** with a
// data-protection class (`.completeFileProtectionUntilFirstUserAuthentication`) and **excluded from
// iCloud/iTunes backup** — mirroring the DriftCapture / SwiftData-store at-rest posture. The protection
// floor still lets the widget extension read after first unlock (which is the only time it has anything
// meaningful to show; before first unlock it renders `.placeholder`), preserving offline rendering.
// A one-time migration moves any legacy `UserDefaults`-suite snapshot into the protected file and PURGES
// the unprotected plist copy so the fix is real, not merely additive.
//
// If the App Group is unavailable (not yet configured in signing), it falls back to the app-container
// Application Support dir so the snapshot is still protected; cross-process sharing simply won't occur
// until the group is registered.
import Foundation

public enum WidgetSnapshotStore {
    /// The App Group identifier. Must be registered on BOTH the app and the widget App IDs (Apple
    /// Developer portal) and declared in each target's entitlements for cross-process sharing to work.
    public static let appGroupIdentifier: String? = {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "GhawaziAppGroup") as? String,
              value.hasPrefix("group."), value.count > "group.".count,
              !value.contains("$(") else { return nil }
        return value
    }()

    /// Legacy UserDefaults key (pre-SH-004). Read once for migration, then purged.
    private static let legacyKey = "ghawazi.widget.snapshot"

    private static let fileName = "widget-snapshot.json"

    // PE-085: the widget extension's timeline provider reads this on every refresh and the app writes it
    // per publish. Allocating a fresh `JSONEncoder`/`JSONDecoder` and re-resolving the App-Group suite /
    // container URL on every access is pure per-call churn. Hoist the coders to `static let` (they're
    // stateless and thread-safe for our default config) and resolve the suite + container ONCE.
    private static let encoder = JSONEncoder()
    private static let decoder = JSONDecoder()

    /// The App-Group `UserDefaults` suite — used only to migrate/purge the legacy cleartext copy.
    /// Resolved once (PE-085); falls back to `.standard` only if the suite can't be created.
    private static let legacyDefaults: UserDefaults =
        appGroupIdentifier.flatMap { UserDefaults(suiteName: $0) } ?? .standard

    /// The protected snapshot file. Lives in the App-Group container so the widget extension can read it;
    /// falls back to the app's Application Support dir when the group isn't configured. Either home is a
    /// file we control, so the protection class + backup-exclusion below apply.
    ///
    /// PE-085: `containerURL(forSecurityApplicationGroupIdentifier:)` (and the Application-Support lookup)
    /// are filesystem round-trips whose result is stable for the process lifetime, so resolve once into a
    /// `static let` instead of recomputing on every read/write.
    public static let fileURL: URL = {
        let base = appGroupIdentifier.flatMap {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0)
        } ?? (try? FileManager.default.url(
                for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Ghawazi", isDirectory: true)
            .appendingPathComponent(fileName)
    }()

    /// J5-12: reports whether a snapshot was actually written to disk this call — `true` on a fresh write
    /// (or the PERF-270 unchanged-content skip, which is not a failure), `false` only when the encode or
    /// the file write itself failed. `@discardableResult` so every existing call site (which ignored the
    /// old `Void` return) keeps compiling unchanged; callers that care (e.g. `publishDecoyMask`, J5-12) can
    /// now react to a failed mask write instead of silently leaving stale real figures on disk.
    @discardableResult
    public static func write(_ snapshot: WidgetSnapshot) -> Bool {
        guard let data = try? encoder.encode(snapshot) else { return false }
        let url = fileURL
        let fm = FileManager.default
        // PERF-270: skip the disk write (and legacy purge) when the glance content is unchanged. The
        // widget only re-renders on a timeline reload, so re-persisting an identical snapshot is churn.
        // `updatedAt` is deliberately excluded from the comparison — it ticks on every publish and would
        // defeat the guard; only a change in the figures/flags the widget actually shows should write.
        //
        // J5-10: EXCEPT when the snapshot's own reporting day has advanced since the existing file was
        // written — `todaySpend`/`todayCount` are "today's" figures, and a fresh, IDENTICAL-content publish
        // that crosses a day boundary (e.g. the last spend of yesterday, still the newest content, republished
        // after midnight with nothing new today) must still write so `updatedAt` (and the widget's own
        // midnight-rollover check) reflect the new day — otherwise the skip freezes a stale `updatedAt` and
        // the widget can go on showing yesterday's "today" figures.
        if let existingData = try? Data(contentsOf: url),
           let existing = try? decoder.decode(WidgetSnapshot.self, from: existingData),
           isContentUnchanged(existing, snapshot),
           !crossedDayBoundary(from: existing.updatedAt, to: snapshot.updatedAt) {
            return true
        }
        do {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            // `.completeFileProtectionUntilFirstUserAuthentication`: encrypted at rest, but readable by the
            // widget process after the first post-boot unlock — matching the offline-render requirement
            // without leaving balances in the clear on a powered-off/never-unlocked stolen device.
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            return false
        }
        excludeFromBackup(url)
        // The protected file is now the source of truth — drop any legacy unprotected plist copy.
        legacyDefaults.removeObject(forKey: legacyKey)
        return true
    }

    /// J5-09/J5-10: the SAME Muscat reporting calendar `ReportingService.reportCalendar` (App target) and
    /// `WidgetSnapshotWriter` stamp `todaySpend`/`todayCount` against. Duplicated as a local constant
    /// (rather than referencing `ReportingService`) because THIS file compiles into the widget extension
    /// target too (see project.yml), which does not — and must not — link the app's full Services layer;
    /// keeping the extension's compile surface minimal is this file's own design note above.
    private static let muscatCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Muscat") ?? .gmt
        return calendar
    }()

    /// J5-10 — true when `to` falls on a different calendar day than `from`, using the reporting calendar
    /// above, so the boundary this check honors is the one the figures were actually computed on, not the
    /// device's local calendar.
    private static func crossedDayBoundary(from: Date, to: Date, calendar: Calendar = muscatCalendar) -> Bool {
        !calendar.isDate(from, inSameDayAs: to)
    }

    /// J5-12 / D-07 — remove the snapshot file outright (no snapshot on disk ⇒ the widget's provider reads
    /// `nil` and renders its safe `.placeholder`, never stale figures). Used when a mask write fails
    /// (`WidgetSnapshotWriter.publishDecoyMask`) and by account-erasure (`LocalDataWiper`).
    public static func removeSnapshotFile() {
        try? FileManager.default.removeItem(at: fileURL)
    }

    public static func read() -> WidgetSnapshot? {
        migrateLegacyIfNeeded()
        guard let data = try? Data(contentsOf: fileURL),
              let snapshot = try? decoder.decode(WidgetSnapshot.self, from: data) else { return nil }
        return snapshot
    }

    /// One-time move of a legacy `UserDefaults`-suite snapshot into the protected file, then PURGE the
    /// unprotected, backup-captured plist copy (SH-009) so the at-rest fix is real and not additive.
    private static func migrateLegacyIfNeeded() {
        let defaults = legacyDefaults
        guard let legacyData = defaults.data(forKey: legacyKey) else { return }
        // Don't clobber a newer protected snapshot if one already exists.
        if (try? Data(contentsOf: fileURL)) == nil,
           let legacy = try? decoder.decode(WidgetSnapshot.self, from: legacyData) {
            write(legacy)   // write() also purges the legacy key
        } else {
            defaults.removeObject(forKey: legacyKey)
        }
    }

    /// PERF-270: content equality that ignores `updatedAt`. `WidgetSnapshot` isn't `Equatable` (and lives
    /// in a file shared with the widget target, so we don't widen its API here); compare the fields the
    /// widget actually renders. `WidgetMoney` is `Hashable`, so its arrays compare by value.
    private static func isContentUnchanged(_ lhs: WidgetSnapshot, _ rhs: WidgetSnapshot) -> Bool {
        lhs.balance == rhs.balance
            && lhs.todaySpend == rhs.todaySpend
            && lhs.todayCount == rhs.todayCount
            && lhs.scopeLabel == rhs.scopeLabel
            && lhs.isBalanceHidden == rhs.isBalanceHidden
            && lhs.tierRaw == rhs.tierRaw
    }

    /// Best-effort exclusion of the snapshot file from device/iCloud backups (SH-009).
    private static func excludeFromBackup(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}
