// SEC-358 — one central place to turn a raw `Error` into a safe, user-facing message.
//
// The problem: UI error banners across the app print `error.localizedDescription` verbatim. That string
// is written for developers, not users — it can leak internal paths, URLs, SQL/keychain domain codes,
// decoder key names, and provider identifiers into a screen the user (or someone shoulder-surfing) can
// read. For a finance app that also handles backup/sync/crypto errors, that is an information-disclosure
// surface, not just a polish problem.
//
// The rule: never surface a raw system/error string. Map the error into one of a small set of stable,
// non-technical categories and return a calm, bilingual (English + Modern Standard Arabic) sentence.
// This intentionally throws away detail — the developer-facing detail belongs in logs, never on screen.
//
// This helper only changes the *presentation* string. It does not catch, rethrow, or reclassify errors,
// and it does not alter any control flow. Call sites keep their existing throw/catch; they swap
// `error.localizedDescription` for `UserFacingError.message(for: error)` at the display line.
import Foundation

/// Maps a raw `Error` to a safe, non-leaky, bilingual user-facing message.
///
/// Pure and deterministic (given a fixed `locale`), so it is unit-testable without any UI. Language is
/// chosen the same way as the rest of the app's runtime bilingual copy (`WalletPassBuilder`,
/// `CalendarSyncPlanner`): Arabic when the active locale's language is `ar`, English otherwise.
enum UserFacingError {

    /// The safe, non-technical buckets a raw error collapses into. Deliberately coarse — the whole point
    /// is that the user sees *what kind of thing went wrong*, never the internal detail of *why*.
    enum Category {
        case network          // no connection, timeout, host unreachable
        case cancelled        // the user (or the system) cancelled the operation
        case fileAccess       // could not read/write a file, out of space, permission denied
        case dataFormat       // decode/encode/parse failure on some payload
        case generic          // anything we do not specifically recognise
    }

    /// A safe user-facing message for `error`. Never contains `error.localizedDescription`.
    /// - Parameters:
    ///   - error: the raw thrown error. Its internal description is intentionally discarded.
    ///   - locale: active locale; defaults to `.current`. Injectable for tests.
    static func message(for error: Error, locale: Locale = .current) -> String {
        message(for: category(of: error), locale: locale)
    }

    /// A safe user-facing message for a known `Category`. Exposed so call sites that already know the
    /// nature of a failure (and never had a raw `Error`) can produce consistent copy.
    static func message(for category: Category, locale: Locale = .current) -> String {
        let isArabic = locale.language.languageCode?.identifier == "ar"
        switch category {
        case .network:
            return isArabic
                ? "تعذّر الاتصال. تحقّق من اتصالك بالإنترنت وحاول مرة أخرى."
                : "Couldn’t connect. Check your internet connection and try again."
        case .cancelled:
            return isArabic
                ? "تم إلغاء العملية."
                : "The operation was cancelled."
        case .fileAccess:
            return isArabic
                ? "تعذّر الوصول إلى الملف. تأكّد من وجود مساحة كافية والأذونات اللازمة، ثم حاول مرة أخرى."
                : "Couldn’t access the file. Make sure there’s enough space and the right permissions, then try again."
        case .dataFormat:
            return isArabic
                ? "تعذّرت معالجة البيانات لأنها بصيغة غير متوقّعة."
                : "Couldn’t process the data because it was in an unexpected format."
        case .generic:
            return isArabic
                ? "حدث خطأ ما. يُرجى المحاولة مرة أخرى."
                : "Something went wrong. Please try again."
        }
    }

    /// Classifies a raw error into a safe `Category`. Matches by error *domain/code*, never by the
    /// human-readable message, so it stays stable across locales and OS versions.
    static func category(of error: Error) -> Category {
        // Swift structured concurrency cancellation.
        if error is CancellationError {
            return .cancelled
        }

        // URL loading (network) errors.
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled:
                return .cancelled
            default:
                return .network
            }
        }

        let nsError = error as NSError
        switch nsError.domain {
        case NSURLErrorDomain:
            return nsError.code == NSURLErrorCancelled ? .cancelled : .network
        case NSCocoaErrorDomain:
            if nsError.code == NSUserCancelledError {
                return .cancelled
            }
            // File read/write domains and coding (decode/encode) errors both live in Cocoa.
            if isFileError(code: nsError.code) {
                return .fileAccess
            }
            if isCodingError(code: nsError.code) {
                return .dataFormat
            }
            return .generic
        case NSPOSIXErrorDomain:
            // ECANCELED (POSIX 89) is the only cancellation we treat specially; the rest are I/O-ish.
            return nsError.code == 89 ? .cancelled : .fileAccess
        default:
            return .generic
        }
    }

    // MARK: - Cocoa error-code ranges

    /// Cocoa file-handling errors occupy the 0..<4096 validation/file band. We treat the file-read
    /// (256..<512) and file-write (512..<768) sub-bands, plus no-such-file, as file-access problems.
    private static func isFileError(code: Int) -> Bool {
        (256..<768).contains(code) || code == NSFileNoSuchFileError || code == NSFileWriteOutOfSpaceError
    }

    /// Cocoa property-list / coding errors occupy the 3840..<4096 band; `Codable` decode failures also
    /// surface as `NSCocoaErrorDomain` 4864 (`DecodingError` bridged). Treat these as data-format issues.
    private static func isCodingError(code: Int) -> Bool {
        (3840..<4096).contains(code) || code == 4864 || code == 4866
    }
}
