// Structured, privacy-aware logging via the unified logging system (os.Logger).
//
// INF#91: before this, the app had ZERO structured logging — production parsing/sync failures were
// invisible (two stray `print()`s aside), so the Stage-11 TestFlight could not see why a parse or sync
// broke on a real device. `os.Logger` writes to the unified log, which is readable post-hoc from a
// device sysdiagnose / Console.app without bundling a third-party crash SDK, and it persists across the
// crash that a `print()` to a dead stdout never survives.
//
// PRIVACY (matches the trust pillar): `os.Logger` treats every interpolated value as `.private` by
// default — it is redacted to `<private>` in logs unless explicitly marked `.public`. We rely on that:
// pass identifiers/counts/enum cases (never message text, amounts, merchants, or account numbers), and
// only mark non-sensitive, low-cardinality values (`.public`) — error *types*, bank ids, counts.
import Foundation
import os

/// App-wide loggers, one per subsystem area. Use the most specific category at each call site so the
/// unified log can be filtered by `subsystem:net.albayyan.ghawazi category:Sync` during triage.
enum AppLog {
    private static let subsystem = "net.albayyan.ghawazi"

    static let parsing   = Logger(subsystem: subsystem, category: "Parsing")
    static let ingestion = Logger(subsystem: subsystem, category: "Ingestion")
    static let sync      = Logger(subsystem: subsystem, category: "Sync")
    static let backup    = Logger(subsystem: subsystem, category: "Backup")
    static let auth      = Logger(subsystem: subsystem, category: "Auth")
    static let ai        = Logger(subsystem: subsystem, category: "AI")
    static let general   = Logger(subsystem: subsystem, category: "General")
}
