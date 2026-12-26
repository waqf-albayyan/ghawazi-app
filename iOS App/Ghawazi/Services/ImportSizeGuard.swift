// SEC-201 — bound the size of any user-supplied import file BEFORE it is read into memory, so a huge
// (accidental or hostile) CSV/OFX/QIF/statement/image can't OOM the app. The cap is generous: real bank
// exports and statements are well under it; it only stops pathological inputs.
import Foundation

public enum ImportSizeGuard {
    /// 25 MB. A year of dense CSV/OFX is a few MB; a scanned multi-page PDF statement a few MB more. Images
    /// are separately down-sampled after decode — this only caps the on-disk read.
    public static let maxFileBytes = 25 * 1024 * 1024

    /// `true` when the file at `url` is within the import cap (or its size can't be determined, in which
    /// case we let the read proceed and rely on downstream parsing bounds). `false` only when the size is
    /// known and over the cap.
    public static func isWithinLimit(_ url: URL) -> Bool {
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else { return true }
        return size <= maxFileBytes
    }
}

extension ImportSizeGuard {
    // Archive JSON includes base64 section payloads. Encryption adds another base64 layer.
    // Leave headroom for JSON slash escaping and already-issued files above the old 25 MiB cap.
    static let maxDecodedBytes = 32 * 1024 * 1024
    static let maxEncodedBytes = 48 * 1024 * 1024

    static func readBackup(_ url: URL, limit: Int = maxEncodedBytes) throws -> Data {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var result = Data()
        while true {
            try Task.checkCancellation()
            guard let chunk = try file.read(upToCount: min(65_536, limit - result.count + 1)),
                  !chunk.isEmpty else { return result }
            guard chunk.count <= limit - result.count else { throw BackupError.importTooLarge }
            result.append(chunk)
        }
    }
}
