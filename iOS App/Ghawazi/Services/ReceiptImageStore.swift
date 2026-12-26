// S14-6 — on-device receipt image storage with file protection + automatic retention purge.
//
// Receipt images are stored ONLY on the device (Application Support, file-protected) — never on
// Ghawazi's server. They are deliberately left INCLUDED in the user's own iCloud device backup (the
// "saved locally or on iCloud, not on server" requirement): the only hard guarantee is that no network
// code ever uploads them to our backend. Lifetime is governed by `ReceiptRetentionPolicy`; a sweep on
// launch / scene-phase deletes both expired files and orphans (no matching transaction).
//
// (The receipt CAPTURE flow — visual-LLM/OCR, premium — is a separate, later build. This is the storage
// + retention + settings layer it will write through.)
import Foundation
import ImageIO
import UIKit

@MainActor
public final class ReceiptImageStore: ObservableObject {

    public static let shared = ReceiptImageStore()

    public init() {}

    /// `…/Application Support/Ghawazi/receipts/` in the app container.
    nonisolated public static var directory: URL {
        resolvedBase().appendingPathComponent("Ghawazi", isDirectory: true)
            .appendingPathComponent("receipts", isDirectory: true)
    }

    // MARK: - SH-011 — never silently fall back to the unprotected temp dir

    /// Set whenever `resolvedBase()` could not reach Application Support and had to use a degraded base.
    /// Surfaced (read-only) so a privacy/diagnostics surface can warn instead of silently shipping
    /// receipts into a non-backup-excluded, possibly less-protected location. Default `false`.
    nonisolated(unsafe) public private(set) static var didFallBackToDegradedDirectory = false

    /// The most recent error that prevented Application Support resolution, for diagnostics. Never thrown
    /// from the legacy `directory` accessor (kept non-throwing for the callers that rely on it); callers
    /// that want a hard failure use `directoryOrThrow()`.
    nonisolated(unsafe) public private(set) static var lastDirectoryResolutionError: Error?

    /// Resolve the container base.
    ///
    /// SEC-226 / SH-011: the old code did `(try? …applicationSupport…) ?? temporaryDirectory`, which
    /// silently dropped backup-exclusion + at-rest protection on the receipts folder when Application
    /// Support was unreachable. We now (1) record the failure, then (2) fall back ONLY to other locations
    /// that still live inside the app's own file-protected container — `Library/Caches` then `Documents`
    /// — and NEVER to `temporaryDirectory`. If even those are unreachable (effectively never on iOS) we
    /// derive a path UNDER the sandbox `Library/` (`NSHomeDirectory()/Library`), which is still inside the
    /// data-protected container, rather than the world-readable, non-backup-excluded temp dir. Each
    /// candidate is covered by the app's data-protection entitlement, so `.completeFileProtection` on the
    /// written file remains meaningful.
    nonisolated private static func resolvedBase() -> URL {
        let fm = FileManager.default
        do {
            let url = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                 appropriateFor: nil, create: true)
            didFallBackToDegradedDirectory = false
            return url
        } catch {
            lastDirectoryResolutionError = error
            didFallBackToDegradedDirectory = true
            // Still inside the protected app container — preferred over the temp dir.
            for domain in [FileManager.SearchPathDirectory.cachesDirectory, .documentDirectory] {
                if let url = try? fm.url(for: domain, in: .userDomainMask,
                                         appropriateFor: nil, create: true) {
                    return url
                }
            }
            // Last resort: a path inside the sandbox `Library/` (still data-protected, still
            // backup-scoped) — NEVER the unprotected temp dir (SEC-226/SEC-231).
            return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library", isDirectory: true)
        }
    }

    /// Strict variant of `directory` that throws instead of silently degrading (SH-011). Use this from
    /// any new write path that must guarantee a backup-excludable, file-protected location; if Application
    /// Support is unreachable it surfaces the underlying error rather than landing receipts in a degraded
    /// directory.
    nonisolated public static func directoryOrThrow() throws -> URL {
        let fm = FileManager.default
        let base = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                              appropriateFor: nil, create: true)
        didFallBackToDegradedDirectory = false
        return base.appendingPathComponent("Ghawazi", isDirectory: true)
            .appendingPathComponent("receipts", isDirectory: true)
    }

    /// `<transaction-id>.jpg` — the file is keyed by the transaction it belongs to.
    nonisolated public static func url(for transactionId: UUID) -> URL {
        directory.appendingPathComponent(transactionId.uuidString.lowercased() + ".jpg")
    }

    // MARK: - PE-067 — pre-sized receipt thumbnail variant

    /// Longest-edge target (px) for the sibling thumbnail written next to each full receipt JPEG.
    public static let thumbnailMaxDimension: CGFloat = 240

    /// `<transaction-id>-thumb.jpg` — a small (~240px) sibling of the full receipt image so list/grid
    /// rows decode a cheap file instead of the ≤2000px original (PE-067).
    nonisolated public static func thumbnailURL(for transactionId: UUID) -> URL {
        directory.appendingPathComponent(transactionId.uuidString.lowercased() + "-thumb.jpg")
    }

    /// Whether a pre-generated thumbnail exists for a transaction. Callers may still fall back to the full
    /// image (and lazily backfill via `generateThumbnailIfNeeded`) when this is `false`.
    nonisolated public static func hasThumbnail(for transactionId: UUID) -> Bool {
        FileManager.default.fileExists(atPath: thumbnailURL(for: transactionId).path)
    }

    /// Whether a receipt image exists for a transaction.
    nonisolated public static func hasReceipt(for transactionId: UUID) -> Bool {
        FileManager.default.fileExists(atPath: url(for: transactionId).path)
    }

    // MARK: - Save / remove

    /// Persist a receipt image for a transaction. Downscales + JPEG re-encodes so a high-res capture
    /// can't bloat the protected container, writes atomically with complete file protection, and keeps
    /// the file out of any server path (there is none). Throws on encode/write failure.
    @discardableResult
    public func save(_ image: UIImage, for transactionId: UUID,
                     maxDimension: CGFloat = 2000, quality: CGFloat = 0.8) throws -> URL {
        let prepared = Self.downscaled(image, maxDimension: maxDimension)
        guard let encoded = prepared.jpegData(compressionQuality: quality) else {
            throw CocoaError(.fileWriteUnknown)
        }
        // SEC-232 — strip GPS/EXIF at SAVE time (not just before any later upload). `jpegData` already
        // drops most metadata, but re-encode through ImageIO with the GPS/EXIF/TIFF dictionaries
        // explicitly removed so a stored receipt can never leak the location it was captured at.
        let data = Self.strippingLocationMetadata(from: encoded) ?? encoded
        let fm = FileManager.default
        try fm.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        let fileURL = Self.url(for: transactionId)
        // Foreground capture only → `.complete` (strongest at-rest protection). Left in backup so the
        // user's own iCloud device backup can carry it ("locally or on iCloud, not on server").
        try data.write(to: fileURL, options: [.atomic, .completeFileProtection])
        // PE-067 — write a small sibling thumbnail so list/grid rows never decode the full JPEG.
        // Best-effort: a thumbnail failure must not fail the (successful) full-image save.
        Self.writeThumbnail(from: prepared, for: transactionId, quality: quality)
        return fileURL
    }

    // MARK: - PE-067 — thumbnail generation

    /// Downscale the (already-prepared) image to `thumbnailMaxDimension` and write the `-thumb.jpg`
    /// sibling with the same `.completeFileProtection`. Best-effort: silently no-ops on encode/write
    /// failure so it can never break a successful full-image save.
    @discardableResult
    nonisolated static func writeThumbnail(from prepared: UIImage, for transactionId: UUID,
                                           quality: CGFloat = 0.8) -> URL? {
        let thumb = downscaled(prepared, maxDimension: thumbnailMaxDimension)
        guard let encoded = thumb.jpegData(compressionQuality: quality) else { return nil }
        // SEC-232 — the sibling thumbnail must be as metadata-clean as the full image.
        let data = strippingLocationMetadata(from: encoded) ?? encoded
        let url = thumbnailURL(for: transactionId)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            return url
        } catch {
            return nil
        }
    }

    /// Lazily backfill a thumbnail for a transaction whose full image predates PE-067 (or whose thumb was
    /// removed). Returns the thumbnail URL if one exists or was just created, else `nil`. Cheap when a
    /// thumbnail is already present.
    @discardableResult
    public func generateThumbnailIfNeeded(for transactionId: UUID, quality: CGFloat = 0.8) -> URL? {
        if Self.hasThumbnail(for: transactionId) { return Self.thumbnailURL(for: transactionId) }
        let fullURL = Self.url(for: transactionId)
        guard let data = try? Data(contentsOf: fullURL), let image = UIImage(data: data) else { return nil }
        return Self.writeThumbnail(from: image, for: transactionId, quality: quality)
    }

    /// Remove the receipt for a transaction (e.g. when the transaction is deleted, or on "clear receipts"
    /// in the privacy dashboard).
    nonisolated public static func remove(for transactionId: UUID) {
        try? FileManager.default.removeItem(at: url(for: transactionId))
        // PE-067 — keep the sibling thumbnail in lockstep with its full image.
        try? FileManager.default.removeItem(at: thumbnailURL(for: transactionId))
    }

    /// Delete every stored receipt (privacy dashboard / erasure).
    nonisolated public static func clear() {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Retention purge (pure, testable)

    /// SYS-24 — grace window in which a freshly-written receipt is exempt from ORPHAN deletion. Long enough
    /// to cover a background-context insert becoming visible to the `fetchAll` that builds `validIds`, short
    /// enough that a genuinely orphaned file is reaped on a later sweep. Does not affect age-based expiry.
    static let orphanGracePeriod: TimeInterval = 5 * 60

    /// Delete files that are (a) orphans — no transaction id in `validIds` — or (b) past the retention
    /// window. `now` and `fileManager` are injectable so the rule is unit-testable against temp files.
    /// Returns the number of files deleted. Best-effort and tolerant of a missing directory; safe to run
    /// off the main actor.
    @discardableResult
    nonisolated public static func purge(
        policy: ReceiptRetentionPolicy,
        validIds: Set<UUID>,
        now: Date = Date(),
        directory: URL = ReceiptImageStore.directory,
        fileManager: FileManager = .default
    ) -> Int {
        guard let files = try? fileManager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]
        ) else { return 0 }

        // SYS-21: an EMPTY `validIds` almost always means the caller's transaction fetch failed or hasn't
        // loaded — not that the user genuinely has zero transactions (a receipt only exists because it was
        // attached to one). Treating every file as an orphan then would wipe the whole receipt store on a
        // transient glitch. So when the set is empty, skip orphan deletion entirely and only expire by age.
        let orphanDeletionEnabled = !validIds.isEmpty

        var deleted = 0
        for file in files where file.pathExtension.lowercased() == "jpg" {
            // PE-067 — `<id>.jpg` and `<id>-thumb.jpg` both resolve to the owning transaction id, so a
            // thumbnail is purged exactly when its full image would be (and never mistaken for an orphan).
            let id = transactionId(forFileName: file.deletingPathExtension().lastPathComponent)
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            let age = now.timeIntervalSince(modified ?? now)
            let isExpired = policy.isExpired(age: max(0, age))

            // SYS-24 — the orphan check races transaction insertion: a receipt saved for a just-inserted
            // transaction can be reaped before that id is visible to the `fetchAll` that built `validIds`.
            // Skip orphan deletion for files written within the grace window (a freshly `save()`d file has a
            // just-now modification date), so an in-flight insert isn't lost. Expiry is unaffected — a
            // genuinely old receipt still purges.
            let recentlyWritten = modified.map { now.timeIntervalSince($0) < orphanGracePeriod } ?? false
            let isOrphan = orphanDeletionEnabled && !recentlyWritten
                && (id.map { !validIds.contains($0) } ?? true)   // unparseable name ⇒ orphan

            if isOrphan || isExpired {
                if (try? fileManager.removeItem(at: file)) != nil { deleted += 1 }
            }
        }
        return deleted
    }

    /// Map a receipt file's base name (`<id>` or `<id>-thumb`) back to its owning transaction id.
    nonisolated static func transactionId(forFileName base: String) -> UUID? {
        let core = base.hasSuffix("-thumb") ? String(base.dropLast("-thumb".count)) : base
        return UUID(uuidString: core)
    }

    // MARK: - SEC-232 — metadata stripping

    /// Re-encode a JPEG payload with location/identifying metadata removed. Explicitly drops the GPS,
    /// EXIF and TIFF dictionaries (GPS carries capture coordinates; EXIF/TIFF can carry device, timestamp
    /// and lens data) while preserving pixel orientation. Runs at SAVE time so a receipt never persists
    /// the place it was photographed. Returns `nil` if ImageIO can't parse/re-encode (caller then keeps
    /// the already-`jpegData`-encoded bytes, which are themselves largely metadata-free).
    nonisolated static func strippingLocationMetadata(from jpeg: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let type = CGImageSourceGetType(source) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type, 1, nil) else { return nil }
        // Remove GPS/EXIF/TIFF; passing kCFNull as the value tells ImageIO to delete the property.
        let stripped: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: kCFNull as Any,
            kCGImagePropertyExifDictionary: kCFNull as Any,
            kCGImagePropertyTIFFDictionary: kCFNull as Any
        ]
        CGImageDestinationAddImageFromSource(destination, source, 0, stripped as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    // MARK: - Image preparation

    // PERF-251 — a single scale-1 renderer format reused across every downscale (full image + thumbnail)
    // instead of allocating and configuring `UIGraphicsImageRendererFormat.default()` per call. It is
    // configured once and never mutated afterwards, so it is safe to share read-only across the
    // `nonisolated` callers (`UIGraphicsImageRenderer` does not mutate the format it is handed).
    private static let downscaleFormat: UIGraphicsImageRendererFormat = {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return format
    }()

    /// Resize so the longest edge is at most `maxDimension`, preserving aspect ratio. No-op if already
    /// within bounds. Keeps the protected container small and the JPEG cheap to encode.
    nonisolated static func downscaled(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let longest = max(image.size.width, image.size.height)
        guard longest > maxDimension, longest > 0 else { return image }
        let scale = maxDimension / longest
        let target = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        return UIGraphicsImageRenderer(size: target, format: downscaleFormat).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }
}
