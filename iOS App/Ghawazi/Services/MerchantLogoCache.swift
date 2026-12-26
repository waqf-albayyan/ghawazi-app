// Task 46 (MODIFIED) — on-device merchant logo PACK cache: fetched once from a configurable Ghawazi URL,
// stored file-protected in Application Support (like DriftCapture), served offline thereafter, with a
// deterministic monogram/SF-Symbol fallback. NO icons are bundled in the app package, and NO per-merchant
// third-party lookups are made — the whole pack comes from Ghawazi's own server only.
//
// PRIVACY POSTURE: the only network call is a single GET of the whole pack manifest+images from Ghawazi's
// configured URL — no merchant name, amount, or any user data is ever sent (it's a static asset fetch).
// Offline-first: once cached, the app never needs the network; an offline first-run simply uses monograms
// until a future online launch warms the cache. Free-tier safe: no AI, no PII.
import Foundation
import SwiftUI
import ImageIO
#if canImport(UIKit)
import UIKit
#endif

/// PE-057 / PE-058 — a shared, bounded decode cache for merchant logo images.
///
/// `MerchantLogoChip.loadImage` previously did `Data(contentsOf:)` + `UIImage(data:)` on *every* body
/// eval, so the disk read AND full PNG decode re-ran per scroll frame for each chip. This cache decodes
/// each logo at most once per (url, target-pixel) and serves the already-decoded `UIImage` thereafter.
///
/// PE-058: the decode goes through `CGImageSourceCreateThumbnailAtIndex` with
/// `kCGImageSourceThumbnailMaxPixelSize` so a 512px brand PNG is never fully decoded for a 40pt chip —
/// it's downsampled to the chip's pixel size, cutting decode CPU and resident bitmap roughly 10×.
///
/// Deterministic + offline-first: no network here, purely a local decode cache; a cache miss falls back to
/// the monogram exactly as before.
public final class MerchantLogoCache: @unchecked Sendable {

    /// Process-wide shared instance used by `MerchantLogoChip`.
    public static let shared = MerchantLogoCache()

    /// Bounded NSCache keyed by the cache key (file URL + target pixel size). NSCache evicts under memory
    /// pressure automatically, so the resident bitmap set stays bounded during long scrolls.
    private let cache: NSCache<NSString, UIImage>

    /// SVC-08 — negative cache of keys that failed to decode (missing/corrupt file). Without it, every
    /// SwiftUI body eval for a broken logo re-runs the disk-read + ImageIO decode on each scroll frame —
    /// the exact per-frame cost PE-057 removed for the success case. Guarded by `lock` and dropped on
    /// `clear()` so a re-downloaded pack gets a fresh decode attempt.
    private var knownNil: Set<NSString> = []
    private let lock = NSLock()

    public init(countLimit: Int = 256, totalCostLimit: Int = 24 * 1024 * 1024) {
        let nsCache = NSCache<NSString, UIImage>()
        nsCache.countLimit = countLimit          // cap distinct cached logos
        nsCache.totalCostLimit = totalCostLimit  // ~24MB of decoded bitmaps, then evict LRU-ish
        self.cache = nsCache
        registerMemoryPressureResponder()
    }

    /// PERF-305 — trim the decode caches on a system memory warning. `NSCache` evicts its bitmaps under
    /// pressure on its own, but the `knownNil` negative set is a plain `Set` that `NSCache` doesn't touch;
    /// `clear()` drops both so a fresh decode is attempted after the warning. Registered on the shared
    /// instance for the process lifetime (no removal needed — the observer dies with the process).
    #if canImport(UIKit)
    private func registerMemoryPressureResponder() {
        // Foundation-qualified: the app declares its own `protocol NotificationCenter` (NotificationService.swift)
        // which otherwise shadows Foundation's class in this module.
        Foundation.NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.clear()
        }
    }
    #else
    private func registerMemoryPressureResponder() {}
    #endif

    /// Cache key folds the file URL with the requested max-pixel bucket so the same logo at two chip sizes
    /// caches independently (a 40pt list chip vs a 56pt detail chip).
    private func key(for url: URL, maxPixel: Int) -> NSString {
        "\(url.absoluteString)#\(maxPixel)" as NSString
    }

    /// Returns the downsampled, decode-cached `UIImage` for `url` sized to fit `maxPixel` pixels on its
    /// longest edge, or `nil` if the file can't be read/decoded (caller then shows the monogram).
    ///
    /// PE-057: a hit skips both the disk read and the decode. PE-058: a miss downsamples rather than
    /// fully decoding.
    public func image(for url: URL, maxPixel: Int) -> UIImage? {
        let bucket = max(1, maxPixel)
        let cacheKey = key(for: url, maxPixel: bucket)
        if let hit = cache.object(forKey: cacheKey) { return hit }
        // SVC-08: short-circuit keys already known to fail so a missing/corrupt logo doesn't re-decode
        // (disk read + ImageIO) on every scroll frame.
        lock.lock()
        let isKnownNil = knownNil.contains(cacheKey)
        lock.unlock()
        if isKnownNil { return nil }
        guard let decoded = Self.downsample(url: url, maxPixel: bucket) else {
            lock.lock()
            knownNil.insert(cacheKey)
            lock.unlock()
            return nil
        }
        cache.setObject(decoded, forKey: cacheKey, cost: Self.cost(of: decoded))
        return decoded
    }

    /// Approximate resident bitmap cost (bytes) for NSCache eviction accounting: 4 bytes/pixel.
    private static func cost(of image: UIImage) -> Int {
        let pixels = Int(image.size.width * image.scale) * Int(image.size.height * image.scale)
        return max(1, pixels * 4)
    }

    /// PE-058 — downsample at decode time via ImageIO so a large source PNG is never fully realized in
    /// memory. `CGImageSourceCreateThumbnailAtIndex` with `kCGImageSourceThumbnailMaxPixelSize` decodes
    /// straight to the requested pixel size.
    static func downsample(url: URL, maxPixel: Int) -> UIImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else { return nil }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixel)
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cg)
    }

    /// Drop all cached bitmaps (e.g. when the pack is cleared/reset). SVC-08: also clears the negative
    /// cache so a re-downloaded pack re-attempts decodes that previously failed.
    public func clear() {
        cache.removeAllObjects()
        lock.lock()
        knownNil.removeAll()
        lock.unlock()
    }
}

/// The manifest the Ghawazi logo-pack endpoint returns: a version plus per-merchant logo entries keyed by
/// the FOLDED canonical merchant name (so lookup matches `MerchantNormalizer.fold`).
public struct MerchantLogoManifest: Codable, Hashable, Sendable {
    public struct Entry: Codable, Hashable, Sendable {
        /// Folded canonical key (via `MerchantNormalizer.fold`) — e.g. "LULU HYPERMARKET".
        public let key: String
        /// File name of the image inside the pack (PNG/SVG-as-PNG), relative to the pack directory.
        public let file: String
        public init(key: String, file: String) { self.key = key; self.file = file }

        /// SVC-09 — the manifest is fetched over the network and is unsigned, so `file` is untrusted.
        /// Return the file name safe to join under the pack directory: the last path component only, and
        /// only if it contains no path separators or `..` traversal. `nil` (⇒ skip the entry) for anything
        /// that would escape the pack directory (e.g. "../../Library/Preferences/x.plist").
        public var safeFileName: String? {
            let name = (file as NSString).lastPathComponent
            guard !name.isEmpty,
                  name != ".", name != "..",
                  !name.contains("/"),
                  !name.contains("\\"),
                  !file.contains("..") else { return nil }
            return name
        }
    }
    public let version: Int
    public let entries: [Entry]
    public init(version: Int, entries: [Entry]) { self.version = version; self.entries = entries }
}

/// Resolves a merchant to either a cached logo image path or a deterministic fallback. Pure over a given
/// manifest + cache directory, so it's testable without the network. The actual fetch lives in
/// `MerchantLogoCacheStore`.
public struct MerchantLogoResolver: Sendable {
    private let fileByKey: [String: String]
    private let packDirectory: URL

    public init(manifest: MerchantLogoManifest?, packDirectory: URL) {
        var map: [String: String] = [:]
        // SVC-09: only index entries whose file name is safe to join under the pack directory; a hostile
        // manifest cannot make `logoURL(for:)` resolve to a path outside the pack.
        for entry in manifest?.entries ?? [] {
            if let safe = entry.safeFileName { map[entry.key] = safe }
        }
        self.fileByKey = map
        self.packDirectory = packDirectory
    }

    /// The on-disk file URL of `merchant`'s cached logo, or `nil` if the pack has no logo for it (caller
    /// then shows the monogram fallback). `merchant` may be raw or canonical — it's folded before lookup.
    public func logoURL(for merchant: String) -> URL? {
        let key = MerchantNormalizer.fold(merchant)
        guard !key.isEmpty, let file = fileByKey[key] else { return nil }
        let url = packDirectory.appendingPathComponent(file)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// A deterministic 1–2 letter monogram for the fallback chip — first letters of the first two
    /// words, uppercased ASCII. Never empty for a non-empty merchant.
    public static func monogram(for merchant: String) -> String {
        let words = merchant
            .folding(options: .diacriticInsensitive, locale: nil)
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        let letters = words.prefix(2).compactMap { $0.first }.map { String($0).uppercased() }
        let joined = letters.joined()
        return joined.isEmpty ? "#" : joined
    }

    /// A stable brand-tinted hue index (0–9) for the monogram chip, derived deterministically from the
    /// folded name so the same merchant always gets the same swatch.
    public static func swatchIndex(for merchant: String) -> Int {
        let key = MerchantNormalizer.fold(merchant)
        var hash: UInt64 = 1469598103934665603
        for byte in key.utf8 { hash = (hash ^ UInt64(byte)) &* 1099511628211 }
        return Int(hash % 10)
    }
}

/// Configuration for the logo pack fetch. The base URL is injected (configurable) so it points at
/// Ghawazi's own server; when nil, the cache is purely fallback-monogram (no network at all).
public struct MerchantLogoConfig: Sendable {
    /// A fork's pack endpoint, e.g. https://fork.example.invalid/assets/logo-pack/manifest.json. The
    /// images are fetched relative to this manifest's directory. nil ⇒ no fetch (monogram-only).
    public let manifestURL: URL?
    public init(manifestURL: URL?) { self.manifestURL = manifestURL }

    /// MONOGRAM-ONLY (v1 ship decision) — ALWAYS returns `manifestURL: nil`, so no logo pack is ever
    /// fetched and every merchant renders the deterministic monogram chip.
    ///
    /// Why: shipping third-party brand logos (even from our own server) exposes us to logo/trademark
    /// review on the App Store. For v1 we deliberately ship monogram-only to avoid that exposure. This is
    /// a product decision, not a technical limitation.
    ///
    /// The full fetch implementation (manifest + image download, file-protected caching) is still present
    /// below in `MerchantLogoCacheStore.warmCacheIfNeeded` — it simply no-ops while `manifestURL` is nil.
    /// A pristine copy of this file is preserved at `archive/logo-fetch/MerchantLogoCache.swift.original`.
    /// To re-enable fetching later, restore reading `GhawaziLogoPackURL` from Info.plist here (see the
    /// archived original) and wire the pack URL.
    public static func live() -> MerchantLogoConfig {
        // Deliberately ignore the `GhawaziLogoPackURL` Info.plist key in v1; force monogram-only.
        return MerchantLogoConfig(manifestURL: nil)
    }
}

/// Fetches + caches the whole logo pack ONCE, then serves it offline. `@MainActor ObservableObject` so the
/// UI observes `resolver`; the fetch is a detached, best-effort network call gated to run at most once per
/// pack version. Cache lives file-protected + backup-excluded in Application Support, exactly like
/// `DriftCaptureStore`.
@MainActor
public final class MerchantLogoCacheStore: ObservableObject {

    /// SEC-116: bound the logo-pack manifest and each pack image before allocation, so a hostile/compromised
    /// server can't OOM the client. Both are far above any legitimate pack asset.
    static let maxManifestBytes = 2 * 1024 * 1024
    static let maxImageBytes = 2 * 1024 * 1024

    /// The current resolver — updated after a successful fetch. Always non-nil; before any cache exists it
    /// resolves every merchant to the monogram fallback.
    @Published public private(set) var resolver: MerchantLogoResolver

    private let config: MerchantLogoConfig
    private let packDirectory: URL
    private let session: URLSession
    private var didAttemptFetch = false

    /// SEC-110 — the logo-pack warm must NOT run on the process-wide `URLSession.shared`, which is
    /// unpinned and shares cookies/cache/credentials with every other consumer. Default instead to a
    /// dedicated hardened session (tight timeout, ephemeral config) built by `EdgeFunctionSession.make`,
    /// with an injectable `PinnedSessionDelegate` slot so the Ghawazi asset host can be TLS-pinned before
    /// the fetch is ever re-enabled. A `nil` delegate keeps system-default trust (matching the rest of the
    /// app's "empty pin set ⇒ default trust, never bricks pre-publish" posture); callers can pass a
    /// logo-host pin delegate to engage pinning without any signature change here.
    public init(config: MerchantLogoConfig = .live(),
                packDirectory: URL = MerchantLogoCacheStore.defaultPackDirectory,
                pinningDelegate: PinnedSessionDelegate? = nil,
                session: URLSession? = nil) {
        let resolvedSession = session ?? EdgeFunctionSession.make(pinningDelegate: pinningDelegate)
        self.config = config
        self.packDirectory = packDirectory
        self.session = resolvedSession
        let manifest = Self.loadManifest(packDirectory: packDirectory)
        self.resolver = MerchantLogoResolver(manifest: manifest, packDirectory: packDirectory)
    }

    /// `…/Application Support/Ghawazi/logo-pack/` — app-managed, backup-excluded (like drift captures).
    nonisolated public static var defaultPackDirectory: URL {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )) ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Ghawazi", isDirectory: true)
            .appendingPathComponent("logo-pack", isDirectory: true)
    }

    private static var manifestFileURL: (URL) -> URL { { $0.appendingPathComponent("manifest.json") } }

    nonisolated static func loadManifest(packDirectory: URL) -> MerchantLogoManifest? {
        let url = packDirectory.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(MerchantLogoManifest.self, from: data) else { return nil }
        return decoded
    }

    /// Warm the cache: if no manifest URL is configured, or a pack is already cached at the current version,
    /// do nothing. Otherwise fetch the manifest + each image ONCE from the Ghawazi server and write them
    /// file-protected. Best-effort: any failure leaves the monogram fallback in place and is retried next
    /// launch. Call at launch / when the merchant UI first appears.
    public func warmCacheIfNeeded() async {
        guard !LocalAcceptancePolicy.isEnabled else { return }
        guard !didAttemptFetch, let manifestURL = config.manifestURL else { return }
        didAttemptFetch = true
        do {
            let (data, response) = try await session.data(from: manifestURL)
            // SEC-116: cap the manifest before decode so a hostile response can't OOM the client with a
            // giant entry list. 2 MB is well above a real logo-pack manifest.
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  data.count <= Self.maxManifestBytes,
                  let manifest = try? JSONDecoder().decode(MerchantLogoManifest.self, from: data) else { return }
            // Already cached at this version? nothing to do.
            if let existing = Self.loadManifest(packDirectory: packDirectory), existing.version >= manifest.version {
                return
            }
            try? FileManager.default.createDirectory(at: packDirectory, withIntermediateDirectories: true)
            let baseDir = manifestURL.deletingLastPathComponent()
            // PE-060 — prefetch the pack images concurrently instead of one serial round-trip per entry.
            // A 100-logo pack was 100 sequential `await session.data` calls on first warm; bound a TaskGroup
            // to a small window (6) so the one-time warm finishes far sooner without flooding the connection
            // pool. Still exactly one warm, still no per-merchant fetch — offline-first posture is unchanged.
            await Self.downloadPack(entries: manifest.entries,
                                    baseDir: baseDir,
                                    packDirectory: packDirectory,
                                    session: session,
                                    maxConcurrent: 6)
            // SVC-10: a new pack version can drop merchants an earlier version included; delete any image
            // files no longer referenced by the new manifest so removed logos don't accumulate on disk
            // across upgrades. Keyed on the sanitized (safe) file names, matching what fetchAndWrite writes.
            Self.pruneOrphanImages(keeping: manifest.entries, packDirectory: packDirectory)
            // Write the manifest last so a half-written pack is never read as complete.
            let manifestDest = packDirectory.appendingPathComponent("manifest.json")
            if let manifestData = try? JSONEncoder().encode(manifest) {
                try? manifestData.write(to: manifestDest, options: [.atomic, .completeFileProtectionUnlessOpen])
                Self.excludeFromBackup(manifestDest)
            }
            Self.excludeFromBackup(packDirectory)
            // SVC-07: a new pack version overwrites images at the same `entry.file` paths, but the shared
            // decode cache keys on path (+ pixel size), so drop it here — otherwise the old decoded bitmap
            // (and any negative-cache miss) keeps being served until the process restarts.
            MerchantLogoCache.shared.clear()
            self.resolver = MerchantLogoResolver(manifest: manifest, packDirectory: packDirectory)
        } catch {
            // Best-effort: an offline / failed fetch leaves the monogram fallback in place; retried next launch.
        }
    }

    /// Drop the cached pack (privacy dashboard / storage reclaim).
    public func clear() {
        try? FileManager.default.removeItem(at: packDirectory)
        resolver = MerchantLogoResolver(manifest: nil, packDirectory: packDirectory)
        didAttemptFetch = false
        MerchantLogoCache.shared.clear()   // PE-057 — drop decoded bitmaps so a reset pack can't serve stale logos
    }

    /// PE-060 — fetch + write every pack image with at most `maxConcurrent` in flight at once. Each task
    /// is best-effort (a failed image is skipped, leaving the monogram fallback for that merchant), exactly
    /// like the previous serial loop, but the round-trips overlap so the one-time warm completes far sooner.
    nonisolated private static func downloadPack(entries: [MerchantLogoManifest.Entry],
                                                 baseDir: URL,
                                                 packDirectory: URL,
                                                 session: URLSession,
                                                 maxConcurrent: Int) async {
        let window = max(1, maxConcurrent)
        await withTaskGroup(of: Void.self) { group in
            var iterator = entries.makeIterator()
            var inFlight = 0
            // Prime the window.
            while inFlight < window, let entry = iterator.next() {
                group.addTask { await fetchAndWrite(entry: entry, baseDir: baseDir, packDirectory: packDirectory, session: session) }
                inFlight += 1
            }
            // As each finishes, enqueue the next so no more than `window` run concurrently.
            while await group.next() != nil {
                if let entry = iterator.next() {
                    group.addTask { await fetchAndWrite(entry: entry, baseDir: baseDir, packDirectory: packDirectory, session: session) }
                }
            }
        }
    }

    /// One pack image: GET it from the Ghawazi server and write it file-protected + backup-excluded.
    /// Best-effort — any failure is swallowed so a single bad image never aborts the warm.
    nonisolated private static func fetchAndWrite(entry: MerchantLogoManifest.Entry,
                                                  baseDir: URL,
                                                  packDirectory: URL,
                                                  session: URLSession) async {
        // SVC-09: reject unsigned-manifest entries whose file name would escape the pack directory
        // (path traversal via "/" or ".."). Only the sanitized last path component is ever written.
        guard let safeName = entry.safeFileName else { return }
        let remote = baseDir.appendingPathComponent(entry.file)
        guard let (imgData, imgResp) = try? await session.data(from: remote),
              let imgHttp = imgResp as? HTTPURLResponse, (200..<300).contains(imgHttp.statusCode),
              imgData.count <= maxImageBytes else { return }   // SEC-116: bound each pack image
        let dest = packDirectory.appendingPathComponent(safeName)
        try? imgData.write(to: dest, options: [.atomic, .completeFileProtectionUnlessOpen])
        excludeFromBackup(dest)
    }

    /// SVC-10 — remove image files in `packDirectory` that the new manifest no longer references. The kept
    /// set is the sanitized (`safeFileName`) names actually written by `fetchAndWrite`, plus `manifest.json`
    /// itself, so a version that drops a merchant doesn't leave its logo orphaned on disk. Best-effort: any
    /// enumeration/removal failure is swallowed (it only affects reclaimable disk, never correctness).
    nonisolated private static func pruneOrphanImages(keeping entries: [MerchantLogoManifest.Entry],
                                                      packDirectory: URL) {
        var keep = Set(entries.compactMap { $0.safeFileName })
        keep.insert("manifest.json")
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: packDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return }
        for url in contents where !keep.contains(url.lastPathComponent) {
            try? fm.removeItem(at: url)
        }
    }

    nonisolated private static func excludeFromBackup(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}

/// A small, brand-consistent logo chip: the cached pack image when available, else a deterministic monogram
/// on a flat brand-tinted swatch (NO gradients). Size is caller-controlled.
public struct MerchantLogoChip: View {
    public let merchant: String
    public let resolver: MerchantLogoResolver
    public var size: CGFloat = 40

    /// Display scale for sizing the downsample target (PE-058). Read from the environment so it's
    /// isolation-clean and correct per-display (no `UIScreen.main` main-actor access).
    @Environment(\.displayScale) private var displayScale

    public init(merchant: String, resolver: MerchantLogoResolver, size: CGFloat = 40) {
        self.merchant = merchant
        self.resolver = resolver
        self.size = size
    }

    public var body: some View {
        Group {
            if let url = resolver.logoURL(for: merchant), let image = loadImage(url) {
                image
                    .resizable()
                    .scaledToFit()
                    .padding(size * 0.12)
            } else {
                Text(MerchantLogoResolver.monogram(for: merchant))
                    .font(.system(size: size * 0.4, weight: .semibold, design: .rounded))
                    .foregroundStyle(ThemeTokens.brand)
            }
        }
        .frame(width: size, height: size)
        .background(ThemeTokens.brand.opacity(0.12))   // flat, no gradient
        .clipShape(RoundedRectangle(cornerRadius: ThemeTokens.cornerSM, style: .continuous))
        .accessibilityLabel(merchant)
    }

    // PE-057 / PE-058 — resolve through the shared decode cache so each logo decodes once and is
    // downsampled to the chip's pixel size, instead of a full disk-read + full PNG decode on every body
    // eval. The image fills a `size`-pt square frame; request `size * displayScale` pixels on the longest
    // edge (`.padding(size*0.12)` shrinks it slightly, so this is a safe upper bound that still avoids a
    // full-resolution decode).
    private func loadImage(_ url: URL) -> Image? {
        let scale = displayScale > 0 ? displayScale : 2
        let maxPixel = Int((size * scale).rounded(.up))
        guard let ui = MerchantLogoCache.shared.image(for: url, maxPixel: maxPixel) else { return nil }
        return Image(uiImage: ui)
    }
}
