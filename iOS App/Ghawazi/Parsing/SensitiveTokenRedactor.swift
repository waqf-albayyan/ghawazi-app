// SEC-127 / SEC-215 — deterministic redaction of high-risk secret tokens from raw bank messages.
//
// Bank SMS/email bodies sometimes carry secrets the parser never needs: full PANs, card CVV/CVC codes,
// and one-time passcodes (OTP). These must NOT be transmitted to cloud AI (SEC-127) and must NOT be
// retained verbatim in the drift-capture corpus or shown in raw-message views (SEC-215). The parser only
// ever extracts amounts, dates, merchants, balances, and short account tails — none of which are the
// redacted tokens — so redaction is loss-free for parsing and teaching.
//
// The redaction is intentionally conservative to avoid corrupting amounts/balances: PANs are matched only
// as 13–19 digit runs (amounts, even in baisa, are far shorter), and CVV/OTP are matched only when
// adjacent to their keyword so a bare 3–4 digit number (which could be an amount) is never touched.
import Foundation

public enum SensitiveTokenRedactor {

    /// Redact full PANs, CVV/CVC codes, and OTP codes from `text`. Deterministic and idempotent.
    public static func redact(_ text: String) -> String {
        var result = text
        result = redactPANs(in: result)
        result = redactKeyedCodes(in: result)
        return result
    }

    // MARK: - PAN

    /// 13–19 digit card numbers, allowing single space/hyphen group separators (e.g. `4111 1111 1111 1111`).
    /// Keeps the last 4 digits, masks the rest. Anchored on non-digit boundaries so it can't eat into a
    /// longer numeric run.
    private static let panRegex = try! NSRegularExpression(
        pattern: #"(?<![0-9])(?:[0-9][ -]?){12,18}[0-9](?![0-9])"#
    )

    private static func redactPANs(in text: String) -> String {
        let ns = text as NSString
        var output = text
        // Replace from the end so earlier ranges stay valid.
        let matches = panRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        for match in matches.reversed() {
            let raw = ns.substring(with: match.range)
            let digits = raw.filter { $0.isNumber }
            guard digits.count >= 13, digits.count <= 19 else { continue }
            let last4 = String(digits.suffix(4))
            let masked = String(repeating: "•", count: digits.count - 4) + last4
            output = (output as NSString).replacingCharacters(in: match.range, with: masked)
        }
        return output
    }

    // MARK: - Keyed codes (CVV / OTP)

    /// A code (3–8 digits) immediately preceded by a CVV/OTP keyword — English or MSA Arabic. Only the
    /// keyed number is masked; a bare number elsewhere (an amount) is never matched.
    /// The `[^0-9\n]{0,8}?` gap tolerates short connectors ("is", ":", "-") between the keyword and the
    /// code (e.g. "OTP is 483920", "CVV: 123") without spanning a newline or reaching into a later number.
    private static let keyedCodeRegex = try! NSRegularExpression(
        pattern: #"(?i)(cvv|cvc|security code|otp|one[\s-]?time (?:pass)?code|passcode|verification code|رمز(?: التحقق)?|كلمة المرور لمرة واحدة)[^0-9\n]{0,8}?([0-9]{3,8})"#
    )

    private static func redactKeyedCodes(in text: String) -> String {
        let ns = text as NSString
        var output = text
        let matches = keyedCodeRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        for match in matches.reversed() where match.numberOfRanges >= 3 {
            let codeRange = match.range(at: 2)
            let code = ns.substring(with: codeRange)
            let masked = String(repeating: "•", count: code.count)
            output = (output as NSString).replacingCharacters(in: codeRange, with: masked)
        }
        return output
    }
}
