// The AI client surface + on-device availability detection.
import Foundation
import CryptoKit
import Security

// MARK: - Networking: tight timeouts (PERF-27) + TLS SPKI pinning (SEC-31)

/// A `URLSessionDelegate` that pins the server's leaf public key (SPKI SHA-256, base64) for the
/// Supabase host (SEC-31). Construct it with one or more base64 SPKI hashes — keep at least one BACKUP
/// pin for rotation. When the pin set is EMPTY it falls back to the system's default trust evaluation,
/// so the app never bricks before operators have published pins; turning pinning on is a config change,
/// not a code change. The same delegate is intended to be injected into AuthService / SyncService /
/// CloudAIClient so the bearer JWT and financial data can't be read by a trusted-root MITM proxy.
// `@unchecked Sendable`: the only stored state is an immutable `Set<String>`, and the delegate methods
// are invoked on URLSession's delegate queue — there is no mutable shared state to race on.
public final class PinnedSessionDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    /// Base64-encoded SHA-256 hashes of the server certificates' SubjectPublicKeyInfo to pin against.
    /// The delegate walks the WHOLE validated chain and accepts the connection if ANY chain cert's SPKI
    /// hash is in this set — so the set may hold leaf hashes, issuer/CA hashes, or both (SH-054). Include
    /// a backup key for rotation. Empty = pinning disabled (system default trust).
    private let pinnedSPKIHashes: Set<String>
    public init(pinnedSPKIHashes: Set<String> = []) {
        self.pinnedSPKIHashes = pinnedSPKIHashes
    }

    /// SH-054: build a pin set from a STABLE issuer/CA SPKI as the primary pin, with an OPTIONAL leaf pin
    /// as a tightener. Pinning the issuer survives an ACME / short-lived leaf reissue (which rotates the
    /// leaf key and would silently invalidate a leaf-only pin, locking users out until an app update);
    /// the leaf pin, when supplied, only narrows trust further and should itself be rotated before the
    /// cert expires. Empty / whitespace hashes are dropped. Prefer this over hand-rolling the set so the
    /// "issuer-primary, leaf-optional" intent is explicit at the call site.
    public static func pinSet(issuerSPKIHashes: [String], leafSPKIHashes: [String] = []) -> Set<String> {
        let clean: (String) -> String = { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        return Set((issuerSPKIHashes + leafSPKIHashes).map(clean).filter { !$0.isEmpty })
    }

    public func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        // With system trust, URLSession retains normal certificate and ATS validation.
        if pinnedSPKIHashes.isEmpty {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        // Require normal trust validation before matching a pinned key.
        guard SecTrustEvaluateWithError(trust, nil),
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate] else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        for certificate in chain {
            if let hash = Self.spkiSHA256Base64(of: certificate), pinnedSPKIHashes.contains(hash) {
                completionHandler(.useCredential, URLCredential(trust: trust))
                return
            }
        }
        completionHandler(.cancelAuthenticationChallenge, nil)
    }

    /// Follow only same-origin HTTPS redirects. Requests without a bearer header can still carry
    /// an API key, sign-in assertion, or request body, so they use the same origin restriction.
    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let original = task.originalRequest?.url,
              let destination = request.url,
              original.scheme?.lowercased() == "https",
              destination.scheme?.lowercased() == "https",
              let host = original.host?.lowercased(),
              destination.host?.lowercased() == host,
              (destination.port ?? 443) == (original.port ?? 443),
              destination.user == nil, destination.password == nil else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    /// SHA-256 over the certificate's full SubjectPublicKeyInfo (SPKI) DER — matching the base64 pins
    /// produced by standard tooling (`openssl x509 -pubkey | openssl pkey -pubin -outform DER | openssl
    /// dgst -sha256 | base64`). `SecKeyCopyExternalRepresentation` returns only the bare key bits (the EC
    /// point / PKCS#1 RSA key), so we prepend the fixed ASN.1 SPKI header for the key's type+size before
    /// hashing. (Bug fix: the old code hashed the bare key and so never matched a real SPKI pin.)
    /// Returns `nil` if the key can't be extracted or its type/size is unrecognised (that cert is skipped).
    static func spkiSHA256Base64(of certificate: SecCertificate) -> String? {
        guard let publicKey = SecCertificateCopyKey(certificate),
              let keyData = SecKeyCopyExternalRepresentation(publicKey, nil) as Data?,
              let attrs = SecKeyCopyAttributes(publicKey) as? [CFString: Any],
              let header = spkiHeader(type: attrs[kSecAttrKeyType] as? String,
                                      sizeInBits: attrs[kSecAttrKeySizeInBits] as? Int)
        else { return nil }
        var spki = Data(header)
        spki.append(keyData)
        return Data(SHA256.hash(data: spki)).base64EncodedString()
    }

    /// Fixed ASN.1 SPKI headers for EC P-256/P-384 and RSA 2048/4096.
    private static func spkiHeader(type: String?, sizeInBits: Int?) -> [UInt8]? {
        guard let type, let sizeInBits else { return nil }
        let ec = kSecAttrKeyTypeECSECPrimeRandom as String
        let rsa = kSecAttrKeyTypeRSA as String
        switch (type, sizeInBits) {
        case (ec, 256):
            return [0x30,0x59,0x30,0x13,0x06,0x07,0x2A,0x86,0x48,0xCE,0x3D,0x02,0x01,
                    0x06,0x08,0x2A,0x86,0x48,0xCE,0x3D,0x03,0x01,0x07,0x03,0x42,0x00]
        case (ec, 384):
            return [0x30,0x76,0x30,0x10,0x06,0x07,0x2A,0x86,0x48,0xCE,0x3D,0x02,0x01,
                    0x06,0x05,0x2B,0x81,0x04,0x00,0x22,0x03,0x62,0x00]
        case (rsa, 2048):
            return [0x30,0x82,0x01,0x22,0x30,0x0D,0x06,0x09,0x2A,0x86,0x48,0x86,0xF7,0x0D,0x01,0x01,
                    0x01,0x05,0x00,0x03,0x82,0x01,0x0F,0x00]
        case (rsa, 4096):
            return [0x30,0x82,0x02,0x22,0x30,0x0D,0x06,0x09,0x2A,0x86,0x48,0x86,0xF7,0x0D,0x01,0x01,
                    0x01,0x05,0x00,0x03,0x82,0x02,0x0F,0x00]
        default:
            return nil
        }
    }
}

/// Shared builder for the dedicated URLSession used by edge-function calls. A SHORT
/// `timeoutIntervalForRequest` (PERF-27) makes a stalled connection on a flaky Oman mobile link fail
/// fast to the deterministic path instead of hanging the calling task for the 60s default; the optional
/// `delegate` adds TLS pinning (SEC-31). Inject the same session into AuthService / SyncService.
public enum EdgeFunctionSession {
    /// 12s per-request timeout — tight enough to fail fast, loose enough for a normal cloud round-trip.
    public static let requestTimeout: TimeInterval = 12

    public static func make(pinningDelegate: PinnedSessionDelegate? = nil) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        if LocalAcceptancePolicy.isEnabled { configuration.protocolClasses = [LocalAcceptanceDenyNetwork.self] }
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration, delegate: pinningDelegate ?? PinnedSessionDelegate(), delegateQueue: nil)
    }
}

// MARK: - SH-062: distinguish a pin/TLS failure from "offline" + one-time warn (counts-only, opt-in)

/// SH-062: classify why a server call failed so the app can tell an ACTIVE-MITM / botched-pin-rotation
/// situation apart from an ordinary offline connection. Callers already `try?` the request to `nil` for
/// offline-first correctness — that MUST NOT change. This classifier is purely advisory: it inspects the
/// thrown error, and only a *pinning/TLS-trust* failure (server cert untrusted, secure connection failed,
/// or a SecTrust-cancelled handshake) is treated as a candidate active-MITM signal. A plain
/// not-connected / timed-out / cannot-find-host error is "offline" and is never surfaced.
public enum TLSFailureClassifier {
    public enum Outcome: Equatable, Sendable {
        /// A genuine connectivity problem (offline, timeout, DNS) — expected on flaky Oman links; silent.
        case offline
        /// The TLS handshake / pin check failed — the cert was untrusted or the secure connection could
        /// not be established. On a PINNED host this is the active-MITM / bad-rotation signal worth a
        /// one-time warning. Off a pinned host it can still be a transient proxy interstitial, so the
        /// warning is advisory and never blocks the deterministic path.
        case tlsTrustFailure
        /// Some other error (or success) — not a trust failure, not classified as offline-vs-MITM.
        case other
    }

    /// Classify a thrown `Error` from a `URLSession` call. Pure and synchronous so it is trivially
    /// testable and safe to call from any caller's `catch`/`try?` site.
    public static func classify(_ error: Error?) -> Outcome {
        guard let error else { return .other }
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return .other }
        switch nsError.code {
        case NSURLErrorServerCertificateUntrusted,
             NSURLErrorServerCertificateHasBadDate,        // covers expired AND not-yet-valid leaf certs
             NSURLErrorServerCertificateHasUnknownRoot,
             NSURLErrorClientCertificateRejected,
             NSURLErrorSecureConnectionFailed,
             NSURLErrorCancelled: // a delegate `.cancelAuthenticationChallenge` (pin miss) surfaces here
            return .tlsTrustFailure
        case NSURLErrorNotConnectedToInternet,
             NSURLErrorTimedOut,
             NSURLErrorCannotFindHost,
             NSURLErrorCannotConnectToHost,
             NSURLErrorNetworkConnectionLost,
             NSURLErrorDataNotAllowed,
             NSURLErrorInternationalRoamingOff:
            return .offline
        default:
            return .other
        }
    }
}

/// SH-062: a one-time, COUNTS-ONLY, OPT-IN record of suspected pin/TLS-trust failures. Privacy posture
/// mirrors `Telemetry`: stores only an integer count + a "warned once" flag in `UserDefaults`, never any
/// host, URL, message, or identifier — the type literally cannot hold PII. It is OFF by default and every
/// `record*` call is a no-op until `setConsented(true)` (a SEPARATE consent from on-device/cloud AI and
/// from analytics telemetry; surfaced wherever the security warning UI lives). `shouldWarnOnce()` lets the
/// UI raise a single trust warning per install (until reset) without ever blocking the deterministic path.
///
/// `@unchecked Sendable`: only state is a thread-safe `UserDefaults` guarded by a lock for the
/// read-modify-write increment, so it is safe to share across the networking callers.
public final class PinFailureTelemetry: @unchecked Sendable {

    public static let consentKey = "ghawazi.security.pinFailureTelemetry.consented"
    private static let countKey   = "ghawazi.security.pinFailureTelemetry.count"
    private static let warnedKey  = "ghawazi.security.pinFailureTelemetry.warnedOnce"

    private let defaults: UserDefaults
    private let lock = NSLock()

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    /// OPT-IN: no upload and no warning surfacing happens until the user explicitly consents (default off).
    public var isConsented: Bool { defaults.bool(forKey: Self.consentKey) }
    public func setConsented(_ on: Bool) { defaults.set(on, forKey: Self.consentKey) }

    /// Suspected pin/TLS-trust failure count (counts only; no host/URL ever stored).
    public var failureCount: Int {
        lock.lock(); defer { lock.unlock() }
        return defaults.integer(forKey: Self.countKey)
    }

    /// Record one suspected pin/TLS-trust failure. A no-op while not consented (privacy-first). Returns
    /// `true` the FIRST time it should drive a user-facing one-time warning (i.e. the warned-once flag was
    /// not yet set), `false` afterwards — so callers can surface a single trust warning without spamming.
    @discardableResult
    public func recordTLSFailureAndShouldWarn() -> Bool {
        guard isConsented else { return false }
        lock.lock(); defer { lock.unlock() }
        defaults.set(defaults.integer(forKey: Self.countKey) + 1, forKey: Self.countKey)
        if defaults.bool(forKey: Self.warnedKey) { return false }
        defaults.set(true, forKey: Self.warnedKey)
        return true
    }

    /// Classify a thrown error and, if it is a TLS-trust failure, record it. Convenience for a caller's
    /// `catch` that already has the error in hand. Returns whether a one-time warning should be shown.
    @discardableResult
    public func noteError(_ error: Error?) -> Bool {
        guard TLSFailureClassifier.classify(error) == .tlsTrustFailure else { return false }
        let shouldWarn = recordTLSFailureAndShouldWarn()
        if shouldWarn {
            // Public, low-cardinality, PII-free: a count event only (matches AppLog privacy posture).
            AppLog.auth.warning("Pin/TLS trust failure detected (count=\(self.failureCount, privacy: .public)) — possible MITM or pin-rotation issue")
        }
        return shouldWarn
    }

    /// Clear counters + the warned-once flag (e.g. a "reset security warnings" debug action). Leaves the
    /// consent preference untouched.
    public func reset() {
        lock.lock(); defer { lock.unlock() }
        defaults.removeObject(forKey: Self.countKey)
        defaults.removeObject(forKey: Self.warnedKey)
    }
}

/// Why on-device (or, later, cloud) AI cannot run right now. Each case is a *reportable* reason the
/// app uses to degrade gracefully — never a crash, never a silent override of the deterministic path.
///
/// String raw values are stable so they can be logged/persisted without churn.
public enum AIUnavailableReason: String, Equatable, Sendable, CaseIterable {
    /// Historical reason for an unavailable hosted service. Never used to gate local AI.
    case requiresPremium
    /// The device/OS cannot run the on-device model (e.g. no Apple Intelligence support).
    case deviceUnsupported
    /// AI is supported and allowed, but the user has switched it off.
    case disabledByUser
    /// AI is supported but not ready yet (model assets still downloading / warming up).
    case modelNotReady
}

/// FIX-1 (audit): the on-device model's REAL, queryable capability — distinct from
/// `OnDeviceAIClient.deviceMeetsOSFloor`, which is only an OS-VERSION compile-time floor (`#available(iOS
/// 26, *)`). The floor alone cannot tell "iOS 26 device with Apple Intelligence ready" apart from "iOS 26
/// device with Apple Intelligence unsupported/disabled" or "iOS 26 device still downloading the model" —
/// so routing on the floor alone made every one of those report `.available`, and every extraction on
/// them silently returned `nil`. This type is what `OnDeviceModelCapabilityProbe.current()`
/// (`OnDeviceAIExtractor.swift`) resolves from `SystemLanguageModel.default.availability`, and what
/// `OnDeviceAIClient.resolve(userEnabled:deviceCapable:)` maps onto `AIAvailability`.
public enum OnDeviceModelCapability: Equatable, Sendable {
    /// The model is present and can run inference right now.
    case available
    /// Apple Intelligence is supported and enabled, but the model assets are still downloading/warming.
    /// Maps to `AIUnavailableReason.modelNotReady`.
    case notReady
    /// The OS/hardware cannot run it at all (below the floor, an ineligible device, Apple Intelligence
    /// switched off in system Settings, or the SDK isn't linked on this build). Maps to
    /// `AIUnavailableReason.deviceUnsupported`.
    case unsupported
}

/// Whether AI augmentation is currently usable, and if not, why.
///
/// This is the single value every caller checks before invoking any AI step. The deterministic
/// pipeline (Stages 2–6) never consults it — it runs regardless — so when AI is unavailable the
/// free-tier path is literally unchanged.
public enum AIAvailability: Equatable, Sendable {
    case available
    case unavailable(AIUnavailableReason)

    /// `true` only in the `.available` case — the one check callers need before an AI step.
    public var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }

    /// The reason AI is off, or `nil` when it is available. Convenience for UI/logging.
    public var unavailableReason: AIUnavailableReason? {
        if case .unavailable(let reason) = self { return reason }
        return nil
    }
}

/// AI's advisory category for a parsed transaction: which category, and how sure it is.
///
/// It is a **suggestion** — the engine applies it only to improve an absent/low-confidence category
/// and never overrides a category the deterministic path (or a learned rule) was already confident
/// about. `confidence` lets the caller decide how loudly to surface it (e.g. route to review).
public struct CategorySuggestion: Equatable, Sendable {
    public let categoryId: UUID
    public let confidence: Confidence

    public init(categoryId: UUID, confidence: Confidence) {
        self.categoryId = categoryId
        self.confidence = confidence
    }
}

/// AI's **extraction fallback** result: the transaction fields AI recovered from a raw message the
/// deterministic templates could not parse, plus its self-assessed `confidence`.
///
/// Unlike `ExtractionValidation` (value-free, advisory — it only nudges confidence on an existing
/// regex parse), this carries **values**, because it runs *only* when regex produced nothing: there
/// is no deterministic result to override, so AI is filling a gap rather than contradicting the
/// transparent path. The engine still treats it cautiously — an AI extraction is never accepted as
/// high confidence, and below a threshold it is routed to the review queue (see `ParsingEngine`).
public struct AIExtraction: Equatable, Codable, Sendable {
    public let amount: Money?
    public let direction: TransactionDirection?
    public let date: Date?
    public let merchant: String?
    /// AI's own confidence in this extraction (0…1). Drives the accept-vs-review decision.
    public let confidence: Confidence

    public init(
        amount: Money?,
        direction: TransactionDirection?,
        date: Date?,
        merchant: String? = nil,
        confidence: Confidence
    ) {
        self.amount = amount
        self.direction = direction
        self.date = date
        self.merchant = merchant
        self.confidence = confidence
    }

    /// True only when all three transaction-defining fields are present — the minimum for the engine
    /// to build a transaction from the fallback at all.
    public var hasRequiredFields: Bool { amount != nil && direction != nil && date != nil }
}

public extension AIExtraction {

    /// Build an extraction from a model's **raw string** fields (pure, offline, testable) — the bridge
    /// the on-device extractor uses to turn the LLM's guided output into typed values. Reuses the same
    /// deterministic money/date/direction parsing the rest of the app uses, so the model only has to
    /// *locate* fields, never format them. Returns `nil` if the required amount/direction/date can't be
    /// made sense of (so a junk completion degrades to "unreadable", never a wrong transaction).
    ///
    /// `rawMessage` (optional, additive) lets the caller pass the original bank message so currency
    /// detection (ACC-05) can see a currency token that sits outside the model's `amount` slot. When
    /// absent, currency is detected from the `amount` string alone, defaulting to OMR.
    ///
    /// `confidenceLabel` (optional, additive) carries the server/model's own low/medium/high verdict so
    /// a genuinely uncertain extraction scores `.low` and routes to review instead of every extraction
    /// being pinned to medium (ACC-23). When absent, the legacy numeric `confidence` is used.
    static func fromModel(amount: String, direction: String, date: String,
                          merchant: String? = nil, confidence: Double = 0.7,
                          rawMessage: String? = nil, confidenceLabel: String? = nil) -> AIExtraction? {
        guard let money = Self.firstMoney(in: amount, rawMessage: rawMessage), money.amountMinor > 0,
              let dir = Self.direction(fromText: direction),
              let when = Self.flexibleDate(date) else { return nil }
        let cleanMerchant = merchant?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = Self.resolveConfidence(label: confidenceLabel, fallbackScore: confidence)
        return AIExtraction(
            amount: money, direction: dir, date: when,
            merchant: (cleanMerchant?.isEmpty == false) ? cleanMerchant : nil,
            confidence: resolved
        )
    }

    /// AI-1: the known-aware bridge — `known` always wins over the corresponding `reply*` string, since
    /// `known` came from a trusted deterministic parse and `reply*` is (at best) the model's own guess at
    /// a field it was explicitly asked to fill. A field that is neither known nor answered falls through
    /// as an empty string, exactly like a malformed/blank model field always has — `fromModel` then
    /// degrades gracefully (`nil` if a required field is still unresolvable). `known.currency` is folded
    /// into the amount text (`"OMR 5.000"`) so `firstMoney`'s existing currency-token detection resolves
    /// it without any separate currency-handling path.
    static func fromModel(
        known: AIContract.AIKnownFields,
        replyAmount: String, replyDirection: String, replyDate: String, replyMerchant: String,
        confidence: Double = 0.7, rawMessage: String? = nil, confidenceLabel: String? = nil
    ) -> AIExtraction? {
        let amountText: String
        if let knownAmount = known.amount {
            amountText = known.currency.map { "\($0) \(knownAmount)" } ?? knownAmount
        } else {
            amountText = replyAmount
        }
        return fromModel(
            amount: amountText,
            direction: known.direction ?? replyDirection,
            date: known.date ?? replyDate,
            merchant: known.merchant ?? replyMerchant,
            confidence: confidence, rawMessage: rawMessage, confidenceLabel: confidenceLabel
        )
    }

    /// Map a server confidence label (`low`/`medium`/`high`) to a `Confidence`. An unknown/missing label
    /// falls back to the legacy numeric score (ACC-23). An unrecognised non-empty label is logged as an
    /// anomaly rather than silently downgraded (ACC-31), so contract drift is detectable.
    static func resolveConfidence(label: String?, fallbackScore: Double) -> Confidence {
        if let label = label?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !label.isEmpty {
            switch label {
            case "high":   return Confidence(level: .high, score: 0.9)
            case "medium": return Confidence(level: .medium, score: 0.6)
            case "low":    return Confidence(level: .low, score: 0.3)
            default:
                // Contract drift: an unexpected label is treated as low, but loudly, not silently (INF#91).
                AppLog.ai.warning("AIExtraction: unknown confidence label \(label, privacy: .public), treating as .low")
                return Confidence(level: .low, score: 0.3)
            }
        }
        let score = min(max(fallbackScore, 0), 1)
        return Confidence(level: score >= 0.5 ? .medium : .low, score: score)
    }

    /// The first money amount in a string like "OMR 12.500" / "12.5" / "1,200".
    ///
    /// Currency is detected the same way `HeuristicParser.currency` does — from the amount string, and
    /// from `rawMessage` when supplied — so an AI-recovered "$50.00" / "AED 50.00" is scaled with the
    /// right per-currency decimals instead of OMR's 3 (ACC-05). Defaults to OMR when no token is present.
    static func firstMoney(in text: String, rawMessage: String? = nil) -> Money? {
        let normalized = TemplateRegex.normalize(text)
        let currency = Self.detectCurrency(amount: normalized, rawMessage: rawMessage)
        if let decimal = HeuristicParser.decimalNumbers(in: normalized).first {
            // MA-05: an ambiguous comma (`1,50`) must be rejected, not silently stripped.
            guard TemplateRegex.commaGroupingIsUnambiguous(decimal) else { return nil }
            return try? Money(decimalString: decimal.replacingOccurrences(of: ",", with: ""), currency: currency)
        }
        // ACC-25: drop the bare whole-number fallback for AI-sourced amounts UNLESS a currency token sits
        // next to the integer. The strict preamble tells the model to leave amount empty when absent; a
        // stray integer (account suffix, reference, OTP-like run) echoed into the amount slot must NOT be
        // fabricated into a transaction. A `/` or `:` (a mis-routed date/time) also means "not an amount".
        guard !normalized.contains("/"), !normalized.contains(":") else { return nil }
        guard Self.hasCurrencyToken(normalized) else { return nil }
        if let whole = TemplateRegex.firstGroup(in: normalized, pattern: #"(\d[\d,]*)"#) {
            // MA-05: same ambiguous-comma guard.
            guard TemplateRegex.commaGroupingIsUnambiguous(whole) else { return nil }
            return try? Money(decimalString: whole.replacingOccurrences(of: ",", with: ""), currency: currency)
        }
        return nil
    }

    /// Detect the currency for an AI-recovered amount: prefer a token in the amount string, then one in
    /// the original message, then default to OMR (ACC-05). Mirrors `HeuristicParser.currency`.
    static func detectCurrency(amount: String, rawMessage: String?) -> Currency {
        let fromAmount = HeuristicParser.currency(in: amount)
        if fromAmount.code != "OMR" { return fromAmount }
        if let raw = rawMessage { return HeuristicParser.currency(in: TemplateRegex.normalize(raw)) }
        return fromAmount
    }

    /// Whether the amount field carries an explicit currency token (ISO code, symbol, or Arabic mark) —
    /// the corroborating evidence ACC-25 requires before accepting a bare whole number as an amount.
    static func hasCurrencyToken(_ text: String) -> Bool {
        if TemplateRegex.firstGroup(in: text, pattern: #"\b(OMR|USD|AED|SAR|EUR|GBP|KWD|BHD|QAR|RO)\b"#) != nil { return true }
        for mark in ["€", "£", "$", "ر.ع", "د.إ", "ر.س", "د.ك", "د.ب", "ر.ق"] where text.contains(mark) { return true }
        return false
    }

    static func direction(fromText text: String) -> TransactionDirection? {
        if text.range(of: "credit", options: .caseInsensitive) != nil { return .credit }
        if text.range(of: "debit", options: .caseInsensitive) != nil { return .debit }
        return HeuristicParser.direction(in: TemplateRegex.normalize(text))
    }

    /// Parse a date string in any of the formats the app recognises (slash dates + the custom-template
    /// date shapes).
    static func flexibleDate(_ text: String) -> Date? {
        let normalized = TemplateRegex.normalize(text)
        if let viaSlash = HeuristicParser.date(in: normalized) { return viaSlash }
        // Token-extract each known shape (so a model field like "on 16 JUN 2026" still parses, rather
        // than feeding the whole string — with surrounding words — to one formatter).
        for shape in CustomTemplate.dateShapes {
            if let token = TemplateRegex.firstGroup(in: normalized, pattern: "(\(shape.body))"),
               let date = TemplateRegex.parseDate(token, formats: shape.formats) {
                return date
            }
        }
        return nil
    }
}

/// A required parse field AI validation can speak to. Limited to the three fields that gate a valid
/// transaction (and therefore review routing) — merchant / balance / accountRef do not change
/// validity, so validation does not touch them.
public enum ValidatedField: String, Hashable, Sendable, CaseIterable {
    case amount
    case direction
    case date
}

/// AI's verdict on the regex extraction — **value-free and advisory**, so AI can never silently
/// overwrite what regex (or the user) produced. The engine maps it to *confidence* changes only:
///   - `disagreements` → lower that field's confidence to low, dropping `overallConfidence` so the
///     transaction is routed to review (never trusted, never rewritten).
///   - `confirmations` → may raise an already-extracted, not-yet-high field's confidence.
/// A field appearing in both is treated as a disagreement (safety first).
public struct ExtractionValidation: Equatable, Sendable {
    public let disagreements: Set<ValidatedField>
    public let confirmations: Set<ValidatedField>

    public init(disagreements: Set<ValidatedField> = [], confirmations: Set<ValidatedField> = []) {
        self.disagreements = disagreements
        self.confirmations = confirmations
    }

    /// True when the verdict carries no opinion — the engine then leaves confidence untouched.
    public var isEmpty: Bool { disagreements.isEmpty && confirmations.isEmpty }
}

/// The AI client interface the parsing/review pipeline talks to.
///
/// v0.7.0 defined the seam + capability reporting. Each later Stage-7 microstage adds its augmentation
/// call as a protocol requirement **with a no-op default**, so wiring AI into `ParsingEngine`
/// can never change behaviour on the free tier or when AI is unavailable:
///   - v0.7.1 categorization assist (`suggestCategory`)
///   - v0.7.2 extraction validation (`validateExtraction`) — advisory only, AI never overrides regex.
///     FIX-5 (audit): no conformer implements this for real today — `CloudAIClient`'s implementation
///     posted to a server endpoint (`ai-validate`) that does not exist and was deleted; every client now
///     answers via the no-op default below.
///   - v0.7.4 explainability text
///   - v0.7.6 cloud fallback via the server (keys never touch the device)
///
/// Inject an `AIClient` where AI is needed. The default everywhere is `UnavailableAIClient`, which
/// keeps the deterministic path untouched until a capable client is supplied.
public protocol AIClient: Sendable {
    /// Current AI capability for this device + tier. Checked before any AI step is attempted.
    var availability: AIAvailability { get }

    /// Suggest a category for a parsed transaction, chosen from `categories` (the frozen catalog).
    /// Bounding the choice to the candidate set keeps AI inside known categories — it can't invent
    /// one. A conforming client should respect the transaction's direction (a debit never gets an
    /// income category). Returns `nil` when it has no useful suggestion.
    ///
    /// Default: returns `nil`. So a client that only reports availability (v0.7.0) — or any AI-off
    /// client — leaves categorization exactly as the deterministic path produced it.
    func suggestCategory(for result: ParseResult, from categories: [Category]) async -> CategorySuggestion?

    /// Validate the regex-extracted required fields. Returns a **value-free** verdict (which fields
    /// look wrong / confirmed) the engine maps to confidence changes only, or `nil` when the client
    /// has no opinion. AI never returns replacement values, so it cannot silently override extraction.
    ///
    /// Default: returns `nil` — extraction confidence stays exactly as regex set it.
    func validateExtraction(_ result: ParseResult) async -> ExtractionValidation?

    /// **Extraction fallback**: attempt to recover a transaction from a raw message the deterministic
    /// templates could **not** parse. Called by the engine only after `parseDeterministically` returns
    /// `nil`, so it never competes with or overrides regex — it rescues messages that would otherwise
    /// be "unreadable". Returns `nil` when AI also finds no transaction (e.g. an OTP). The engine caps
    /// the result's trust and routes low-confidence extractions to review.
    ///
    /// Default: returns `nil` — no fallback, so a regex miss stays a regex miss (free-tier behaviour
    /// and any AI-off build are unchanged).
    func extractTransaction(rawMessage: String, senderId: String?) async -> AIExtraction?

    /// AI-1: the same extraction fallback as `extractTransaction(rawMessage:senderId:)`, but additionally
    /// told which fields the deterministic parse already recovered (`known`) and which still need
    /// recovering (`missing`, a subset of `ParsedFieldKind.aiExtractable`) — letting a capable conformer
    /// (`CloudAIClient`) constrain the SERVER's reply to exactly the gap, so the model cannot contradict a
    /// field the app already trusts. `known`/`missing` are advisory: a conformer that ignores them (the
    /// default below, and `UnavailableAIClient`) still behaves correctly, it just re-derives everything.
    ///
    /// Default: delegates to `extractTransaction(rawMessage:senderId:)`, ignoring `known`/`missing` — so
    /// every existing conformer (including every test double that only overrides the two-argument method)
    /// keeps compiling and behaving identically. Prefer this ADDITIVE overload for new call sites that
    /// have a partial parse to hand in; the two-argument method stays the plain "nothing known" case.
    func extractTransaction(
        rawMessage: String, senderId: String?, known: AIContract.AIKnownFields, missing: Set<ParsedFieldKind>
    ) async -> AIExtraction?

    /// **Batched extraction fallback** (AI-4): the same recovery as `extractTransaction`, but for MANY
    /// raw messages in ONE round-trip. `IngestionService.ingest(messages:)` collects every message in a
    /// batch that regex could not parse and calls this ONCE instead of making N sequential
    /// `extractTransaction` calls — the N-sequential-call site the AI-4 audit flagged. The returned
    /// array is 1:1 with `items` by index; a message AI has no opinion on maps to `nil` at its own
    /// index (mirrors `extractTransaction`'s per-message `nil`).
    ///
    /// Default: a SEQUENTIAL LOOP over `extractTransaction` — so every existing `AIClient` conformer
    /// (including every test double that only overrides the single-message method) keeps compiling and
    /// behaving unchanged. Only `CloudAIClient` overrides this with a real batched HTTP call.
    func extractTransactions(_ items: [(rawMessage: String, senderId: String?)]) async -> [AIExtraction?]
}

public extension AIClient {
    /// Convenience mirror of `availability.isAvailable`.
    var isAvailable: Bool { availability.isAvailable }

    /// No-op default (see protocol): no AI suggestion, deterministic categorization stands.
    func suggestCategory(for result: ParseResult, from categories: [Category]) async -> CategorySuggestion? {
        nil
    }

    /// No-op default (see protocol): no validation, deterministic extraction confidence stands.
    func validateExtraction(_ result: ParseResult) async -> ExtractionValidation? {
        nil
    }

    /// No-op default (see protocol): no extraction fallback, so a regex miss stays a regex miss.
    func extractTransaction(rawMessage: String, senderId: String?) async -> AIExtraction? {
        nil
    }

    /// AI-1 default (see protocol): delegates to the two-argument method, ignoring `known`/`missing` —
    /// keeps every existing conformer's behaviour unchanged.
    func extractTransaction(
        rawMessage: String, senderId: String?, known: AIContract.AIKnownFields, missing: Set<ParsedFieldKind>
    ) async -> AIExtraction? {
        await extractTransaction(rawMessage: rawMessage, senderId: senderId)
    }

    /// Default (see protocol): a sequential loop over `extractTransaction`, so a conformer that only
    /// overrides the single-message method keeps behaving identically for a batch — just N calls
    /// instead of one. `CloudAIClient` is the only conformer that overrides this for a real batched call.
    func extractTransactions(_ items: [(rawMessage: String, senderId: String?)]) async -> [AIExtraction?] {
        var results: [AIExtraction?] = []
        results.reserveCapacity(items.count)
        for item in items {
            results.append(await extractTransaction(rawMessage: item.rawMessage, senderId: item.senderId))
        }
        return results
    }
}

/// Explicitly disabled client for deterministic processing. The reason is a legacy default.
public struct UnavailableAIClient: AIClient {
    public let availability: AIAvailability

    public init(reason: AIUnavailableReason = .requiresPremium) {
        self.availability = .unavailable(reason)
    }
}

/// Local extraction and categorization require user preference and model availability.
public struct OnDeviceAIClient: AIClient {
    public let availability: AIAvailability

    /// Inject a precomputed availability (used by the factory below and by tests).
    public init(availability: AIAvailability) {
        self.availability = availability
    }

    /// Local categorization keeps the merchant name on the device.
    /// Returns `nil` when the device/SDK has no FoundationModels support, when the model declines or
    /// times out, or when the reply doesn't name a candidate from `categories` — in every case the
    /// deterministic categorization stands, and `CompositeAIClient` may still try cloud.
    public func suggestCategory(for result: ParseResult, from categories: [Category]) async -> CategorySuggestion? {
        guard isAvailable else { return nil }
        return await OnDeviceCategorySuggester.suggest(
            merchant: result.merchant.value ?? "",
            direction: result.direction.value,
            from: categories
        )
    }

    /// Extraction fallback via Apple's on-device model (v0.7.10). Runs only when AI is available
    /// (capable device + user toggle); the raw SMS never leaves the device. Returns `nil`
    /// when the device/SDK has no FoundationModels support (the build degrades to no-fallback), or when
    /// the model declines — so a regex miss safely stays a miss.
    public func extractTransaction(rawMessage: String, senderId: String?) async -> AIExtraction? {
        await extractTransaction(rawMessage: rawMessage, senderId: senderId, known: .none,
                                 missing: ParsedFieldKind.aiExtractable)
    }

    /// AI-1: on-device honours `known`/`missing` two ways — (a) the prompt tells the model which fields
    /// are already confirmed, so it spends its guided-generation effort only on the gap, and (b) `known`
    /// is asserted back over whatever the (fixed 4-field `@Generable`) draft returned before this hands
    /// back an extraction — the on-device schema can't be narrowed the way the cloud endpoint's
    /// structured-output schema is (`@Generable` always fills all four fields), so the merge is what makes
    /// "a known field is never silently overwritten" hold here too.
    public func extractTransaction(
        rawMessage: String, senderId: String?, known: AIContract.AIKnownFields, missing: Set<ParsedFieldKind>
    ) async -> AIExtraction? {
        guard isAvailable else { return nil }
        return await OnDeviceTransactionExtractor.extract(rawMessage, known: known)
    }

    /// Local AI follows the user's explicit preference and the current model capability.
    public static func system(
        userEnabled: Bool = true,
        deviceCapable: OnDeviceModelCapability = OnDeviceModelCapabilityProbe.current()
    ) -> OnDeviceAIClient {
        OnDeviceAIClient(availability: resolve(
            userEnabled: userEnabled, deviceCapable: deviceCapable
        ))
    }

    /// Pure resolution of the inputs → availability. Separated out so it is trivially unit-testable.
    static func resolve(userEnabled: Bool, deviceCapable: OnDeviceModelCapability) -> AIAvailability {
        guard userEnabled else { return .unavailable(.disabledByUser) }
        switch deviceCapable {
        case .available:   return .available
        case .notReady:    return .unavailable(.modelNotReady)
        case .unsupported: return .unavailable(.deviceUnsupported)
        }
    }

    /// Conservative OS floor for Apple's on-device generative models. Deployment target is iOS 17,
    /// so this runtime check is meaningful.
    ///
    /// FIX-1 (audit): this is a COMPILE-TIME OS-version gate only — it says nothing about whether Apple
    /// Intelligence is actually supported/enabled on THIS device, or whether the model has finished
    /// downloading. It is no longer used as the availability answer (see `resolve`/`system` above, which
    /// consult `OnDeviceModelCapabilityProbe.current()` instead). Kept public for callers that only need
    /// a cheap, synchronous "could this OS conceivably run it at all" pre-check — e.g. deciding whether
    /// to even show the on-device-AI toggle in Settings (`FeatureFlags.onDeviceAISupported`) — where a
    /// coarse floor is the right question to ask.
    public static var deviceMeetsOSFloor: Bool {
        if #available(iOS 26, *) { return true }
        return false
    }
}

// MARK: - FIX-2b: local, opt-in, counts-only AI routing observability

/// FIX-2b (audit): every AI failure used to return `nil` invisibly, so there was no way to tell — even in
/// production — that a premium user's AI never actually fired. This records which TIER ran (on-device vs
/// cloud) and the coarse outcome for each attempt, so that question is answerable from the device itself.
///
/// PRIVACY POSTURE — mirrors `PinFailureTelemetry` exactly: **off by default**, a no-op until the user
/// explicitly consents (a SEPARATE opt-in from the on-device/cloud AI toggles and from `Telemetry`'s
/// analytics opt-in), and every record is an integer counter keyed by a fixed (tier, outcome) pair —
/// never message text, amounts, merchants, or any identifier. This is **not a new upload path**: nothing
/// here is ever transmitted anywhere; it is purely local (`UserDefaults`) and inspectable via
/// `snapshot()` (a debug screen) or the one-line `AppLog.ai` note each record also emits.
public final class AIRoutingTelemetry: @unchecked Sendable {

    /// Which AI tier an attempt/outcome describes.
    public enum Tier: String, CaseIterable, Sendable { case onDevice, cloud }

    /// The coarse outcome of one tier's attempt within a single AI call.
    public enum Outcome: String, CaseIterable, Sendable {
        /// This tier was never attempted (unavailable, disabled by the user, or no consent/session).
        case skipped
        /// This tier ran and returned a usable result.
        case succeeded
        /// This tier ran (available, attempted) but returned no result — a miss, a thrown error
        /// (swallowed to `nil` at the client boundary), or a bounded timeout all surface identically here,
        /// since the `AIClient` protocol itself never distinguishes them past `nil`.
        case fellThrough
    }

    public static let consentKey = "ghawazi.ai.routingTelemetry.consented"
    private static let prefix = "ghawazi.ai.routingTelemetry."

    private let defaults: UserDefaults
    private let lock = NSLock()

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    /// OPT-IN: no recording happens until the user explicitly consents (default off).
    public var isConsented: Bool { defaults.bool(forKey: Self.consentKey) }
    public func setConsented(_ on: Bool) { defaults.set(on, forKey: Self.consentKey) }

    private static func key(_ tier: Tier, _ outcome: Outcome) -> String {
        prefix + tier.rawValue + "." + outcome.rawValue
    }

    /// Record one tier's outcome for one AI call. A no-op while not consented (privacy-first).
    public func record(_ tier: Tier, _ outcome: Outcome) {
        guard isConsented else { return }
        let key = Self.key(tier, outcome)
        lock.lock()
        defaults.set(defaults.integer(forKey: key) + 1, forKey: key)
        lock.unlock()
        // Public, low-cardinality, PII-free: a (tier, outcome) count only — matches AppLog's posture
        // elsewhere in this file (e.g. `PinFailureTelemetry`).
        AppLog.ai.info("AI routing: \(tier.rawValue, privacy: .public) \(outcome.rawValue, privacy: .public)")
    }

    /// Current counts keyed `"<tier>.<outcome>"` — for a debug screen. Counts only; never message content.
    public func snapshot() -> [String: Int] {
        var out: [String: Int] = [:]
        for tier in Tier.allCases {
            for outcome in Outcome.allCases {
                out["\(tier.rawValue).\(outcome.rawValue)"] = defaults.integer(forKey: Self.key(tier, outcome))
            }
        }
        return out
    }

    /// Clear every counter (e.g. a "reset diagnostics" debug action). Leaves the consent preference
    /// untouched, matching `PinFailureTelemetry.reset()`.
    public func reset() {
        lock.lock(); defer { lock.unlock() }
        for tier in Tier.allCases {
            for outcome in Outcome.allCases {
                defaults.removeObject(forKey: Self.key(tier, outcome))
            }
        }
    }
}

// MARK: - FIX-2: runtime (not construction-time) on-device → cloud fallback

/// FIX-2 (audit): `EntitlementService.makeAIClient` used to pick on-device OR cloud **once, at
/// construction time**, based only on nominal `availability` — never retrying at the point of an actual
/// call. So a device that nominally reports on-device as available, but whose extractor returns `nil` on
/// a given message (model declined, a transient error `try?`-swallowed to `nil`, or the extractor's own
/// bounded ~12s timeout in `OnDeviceTransactionExtractor`/`FoundationModelsExtraction`), got NOTHING —
/// cloud was never tried, even though it might have answered.
///
/// `CompositeAIClient` fixes this by trying on-device first on EVERY call and falling through to cloud
/// only when on-device was unavailable OR ran and returned no result. This preserves every existing gate:
/// - The live cloud client verifies the signed-in account and active grant on every request.
/// - **Each tier's own user switch** is honoured by that tier's `availability`, checked here before it is
///   called: the on-device toggle (`ghawazi.aiOnDevice`) makes `OnDeviceAIClient` report
///   `.disabledByUser`, and the separate cloud opt-in (`ghawazi.aiCloudConsent`, default OFF) does the
///   same for `CloudAIClient`. The two are independent, exactly as Settings presents them — turning
///   on-device off no longer silences a cloud tier the user explicitly enabled.
/// - **Cloud's own gates** (signed-in session, explicit cloud-AI consent, offline) are untouched — they
///   live inside `CloudAIClient` itself (`availability`, `post`'s guards) and are checked here via
///   `cloud.isAvailable` before ever calling into it, so an offline/consent-withheld/signed-out cloud
///   client is simply skipped, exactly as before.
/// - **Confidence capping/review-routing** stays entirely in `ParsingEngine` — this type only decides
///   WHICH client's result to hand back, never touches confidence.
public struct CompositeAIClient: AIClient {
    let onDevice: AIClient
    let cloud: AIClient?
    /// Local, opt-in, counts-only routing observability (FIX-2b). Defaults to a live recorder that is
    /// itself a no-op until the user consents — so wiring this in adds no behavior by default.
    let telemetry: AIRoutingTelemetry

    public init(onDevice: AIClient, cloud: AIClient?, telemetry: AIRoutingTelemetry = AIRoutingTelemetry()) {
        self.onDevice = onDevice
        self.cloud = cloud
        self.telemetry = telemetry
    }

    /// Reports available whenever EITHER tier can currently serve. When neither can, the on-device
    /// reason is surfaced (not a generic failure) so callers keep showing an actionable explanation —
    /// matching the prior construction-time behaviour's exact copy (`CloudAIFallbackTests`).
    public var availability: AIAvailability {
        if onDevice.isAvailable { return .available }
        if let cloud, cloud.isAvailable { return .available }
        return onDevice.availability
    }

    public func suggestCategory(for result: ParseResult, from categories: [Category]) async -> CategorySuggestion? {
        if onDevice.isAvailable {
            if let suggestion = await onDevice.suggestCategory(for: result, from: categories) {
                telemetry.record(.onDevice, .succeeded)
                return suggestion
            }
            telemetry.record(.onDevice, .fellThrough)
        } else {
            telemetry.record(.onDevice, .skipped)
        }
        guard let cloud, cloud.isAvailable else {
            telemetry.record(.cloud, .skipped)
            return nil
        }
        let suggestion = await cloud.suggestCategory(for: result, from: categories)
        telemetry.record(.cloud, suggestion == nil ? .fellThrough : .succeeded)
        return suggestion
    }

    public func extractTransaction(rawMessage: String, senderId: String?) async -> AIExtraction? {
        await extractTransaction(rawMessage: rawMessage, senderId: senderId, known: .none,
                                 missing: ParsedFieldKind.aiExtractable)
    }

    public func extractTransaction(
        rawMessage: String, senderId: String?, known: AIContract.AIKnownFields, missing: Set<ParsedFieldKind>
    ) async -> AIExtraction? {
        if onDevice.isAvailable {
            if let extraction = await onDevice.extractTransaction(
                rawMessage: rawMessage, senderId: senderId, known: known, missing: missing
            ) {
                telemetry.record(.onDevice, .succeeded)
                return extraction
            }
            // On-device ran (available) but produced nothing — a genuine "no transaction here" miss, a
            // declined/errored generation, or the extractor's own bounded timeout are indistinguishable
            // past this `nil` (the `AIClient` protocol never surfaces which); either way, give cloud a
            // chance rather than stopping here, which is exactly the runtime gap FIX-2 closes.
            telemetry.record(.onDevice, .fellThrough)
        } else {
            telemetry.record(.onDevice, .skipped)
        }
        guard let cloud, cloud.isAvailable else {
            telemetry.record(.cloud, .skipped)
            return nil
        }
        let extraction = await cloud.extractTransaction(
            rawMessage: rawMessage, senderId: senderId, known: known, missing: missing
        )
        telemetry.record(.cloud, extraction == nil ? .fellThrough : .succeeded)
        return extraction
    }

    /// Batched extraction fallback (AI-4): on-device has no batch API (it only ever overrides the
    /// per-message method), so this mirrors the protocol default's sequential loop, but over
    /// `self.extractTransaction` — which already does the per-message on-device→cloud fallback above —
    /// rather than looping directly over a single fixed client.
    public func extractTransactions(_ items: [(rawMessage: String, senderId: String?)]) async -> [AIExtraction?] {
        var results: [AIExtraction?] = []
        results.reserveCapacity(items.count)
        for item in items {
            results.append(await extractTransaction(rawMessage: item.rawMessage, senderId: item.senderId))
        }
        return results
    }

    // `validateExtraction` is intentionally NOT overridden: neither tier implements it for real (FIX-5
    // deleted the only implementation, `CloudAIClient`'s dead `ai-validate` call), so the protocol's
    // no-op default — extraction confidence stays exactly as regex set it — is correct here too.
}

// MARK: - Cloud AI client

/// Live composition supplies credentials only for the verified account with a current grant.
/// Separate cloud consent also applies to cache reads and every transmission.
public struct CloudAIClient: AIClient {

    private let config: SupabaseConfig
    private let accessToken: @Sendable () -> String?
    private let session: URLSession
    private let cloudConsent: @Sendable () -> Bool
    /// SH-062: optional, opt-in, counts-only recorder for suspected pin/TLS-trust failures. Injected so
    /// the cloud-AI path can distinguish an active-MITM / botched-pin-rotation handshake failure from a
    /// plain offline link and surface a one-time warning — WITHOUT changing the offline-first contract
    /// (every call still degrades to the deterministic path on failure). `nil` = no recording (default).
    private let pinFailureTelemetry: PinFailureTelemetry?
    /// SEC-132: the on-device "what leaves my phone" ledger. When injected, EVERY cloud-AI egress is
    /// recorded deterministically at the call site — at the moment the request is actually dispatched —
    /// rather than opportunistically elsewhere, so the ledger is the honest single source of truth. The
    /// ledger stores only a coarse kind + PII-free descriptor, never the transmitted payload. `nil` =
    /// no recording (default), so existing callers/tests are unaffected.
    private let egressLedger: DataEgressLedger?
    /// AI-3: on-device dedup/LRU cache for extraction results, consulted by `extractTransaction` before
    /// any network call and populated after a successful one. `nil` (default) disables caching, so
    /// existing callers/tests are unaffected. File-backed, outside the `UserDefaults` domain — see
    /// `AIResultCache`'s own doc comment for the at-rest and right-to-erasure posture.
    private let resultCache: AIResultCache?
    private let cacheScope: String
    /// AI-2: fired (possibly more than once) from the `post` chokepoint right before it sleeps for a
    /// bounded backoff after a 429 — the only signal a caller gets that a call is being retried, so a UI
    /// surface (currently `ParseTestDriveView.askAI`) can show a transient "busy/retrying" state instead
    /// of just sitting on its spinner. `nil` (default) is a no-op: the automatic ingestion path
    /// (`ForwardMessageIntent`) has nobody watching, so it retries silently, which is the point.
    private let onRetryWait: (@Sendable () -> Void)?

    /// `session` defaults to a dedicated, tightly-timed (PERF-27) session so a stalled edge-function call
    /// fails fast to the deterministic path. Inject a TLS-pinned session (SEC-31) — built via
    /// `EdgeFunctionSession.make(pinningDelegate:)` — for production. AI calls stay single-shot on a HARD
    /// failure (no retry) so a transient failure degrades to the deterministic path immediately, as the
    /// doc requires; the ONE exception is a 429, where the `post` chokepoint honours the server's
    /// `retry_after` with a small, bounded number of attempts before giving up to the same `nil` path
    /// (AI-2) — the deterministic path is still never blocked, just given a brief, capped chance to clear.
    ///
    /// `cloudConsent` (SEC-12) is the user's EXPLICIT, SEPARATE opt-in for sending data off-device — the
    /// raw bank message (extract / suggest-regex) and merchant+amount (categorize / normalize) only ever
    /// leave the device when this returns `true`. It defaults to `{ false }`: on-device-AI consent must
    /// NEVER silently authorise cloud transmission, so a missing wire-up means cloud AI stays off, not on.
    /// AppEnvironment injects the real toggle (distinct from the on-device AI toggle).
    public init(config: SupabaseConfig,
                accessToken: @escaping @Sendable () -> String?,
                session: URLSession = EdgeFunctionSession.make(),
                cloudConsent: @escaping @Sendable () -> Bool = { false },
                pinFailureTelemetry: PinFailureTelemetry? = nil,
                egressLedger: DataEgressLedger? = nil,
                resultCache: AIResultCache? = nil,
                cacheScope: String? = nil,
                onRetryWait: (@Sendable () -> Void)? = nil) {
        self.config = config
        self.accessToken = accessToken
        self.session = session
        self.cloudConsent = cloudConsent
        self.pinFailureTelemetry = pinFailureTelemetry
        self.egressLedger = egressLedger
        self.resultCache = resultCache
        self.cacheScope = cacheScope.map { $0 + "\u{0}" } ?? ""
        self.onRetryWait = onRetryWait
    }

    /// Available only when signed in (token present) AND the user has explicitly consented to cloud AI
    /// (SEC-12). Without consent the client reports `.disabledByUser`, so the engine never attempts any
    /// off-device call and the deterministic path is unchanged.
    public var availability: AIAvailability {
        guard accessToken() != nil else { return .unavailable(.requiresPremium) }
        guard cloudConsent() else { return .unavailable(.disabledByUser) }
        return .available
    }

    public func suggestCategory(for result: ParseResult, from categories: [Category]) async -> CategorySuggestion? {
        let merchant = (result.merchant.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // SEC-12: never send merchant+amount off-device without explicit cloud-AI consent.
        guard cloudConsent() else { return nil }
        guard !merchant.isEmpty, !categories.isEmpty, let token = accessToken() else { return nil }

        let body = RequestBody(
            merchant: merchant,
            direction: result.direction.value?.rawValue,
            amountMinor: result.amount.value?.amountMinor,
            currencyCode: result.amount.value?.currency.code,
            categories: categories.map {
                RequestBody.Cat(id: $0.id.uuidString, nameEn: $0.nameEn, nameAr: $0.nameAr, direction: $0.direction.rawValue)
            }
        )

        var request = URLRequest(url: Self.endpoint(config))
        request.httpMethod = "POST"
        // SH-058: financial/AI egress must not be cached or carry cookies (defense-in-depth on top of the
        // ephemeral session; the only protection if the session is ever swapped for a shared one).
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.setValue(config.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? Self.egressEncoder.encode(body)   // PERF-195: shared encoder

        // SEC-132: record the egress deterministically at the call site — right as the request is
        // dispatched — so the ledger reflects exactly what left the device (merchant + amount), not an
        // after-the-fact guess. PII-free: kind + coarse descriptor only, never the payload itself.
        egressLedger?.record(.cloudAICategorization,
                             detail: "merchant name + amount",
                             destination: "Ghawazi AI server")

        // SEC-353: do NOT swallow the network error with `try?` on this security-relevant egress. Mirror
        // the `post` chokepoint and classify the thrown error counts-only (SH-062) so a pin/TLS-trust
        // failure on this authed, financial-data call is surfaced (as a count) instead of being silently
        // ignored — WITHOUT changing offline-first: any failure still returns nil → the deterministic
        // categorization stands.
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            pinFailureTelemetry?.noteError(error)
            return nil
        }
        // SH-056: only decode a 2xx that declares a JSON body, so a captive-portal HTML 200 (common on
        // Oman hotel/mobile networks) is never parsed as a category suggestion. SEC-136: also bound the
        // body size before decode so a hostile server can't OOM the device. Any failure returns nil →
        // the deterministic categorization stands.
        guard cloudConsent(), accessToken() == token,
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              Self.isJSONResponse(http),
              Self.responseBodyWithinBounds(http, data: data),
              let decoded = try? Self.egressDecoder.decode(ResponseBody.self, from: data),   // PERF-195: shared decoder
              let idString = decoded.categoryId, let id = UUID(uuidString: idString) else {
            return nil
        }
        // SEC-133: validate the returned id against the LIVE candidate catalog we sent. The server schema
        // already constrains the enum, but a mismatched/stale/hostile reply must never silently apply a
        // category the app doesn't recognise — reject an unknown id (→ deterministic categorization stands).
        guard categories.contains(where: { $0.id == id }) else {
            AppLog.ai.warning("CloudAIClient: category suggestion id not in candidate catalog, rejecting")
            return nil
        }
        return CategorySuggestion(categoryId: id, confidence: Self.confidence(decoded.confidence))
    }

    // MARK: - Pure helpers (testable)

    /// SH-056: whether a 2xx response declares a JSON body. A present `Content-Type` must be `*/json` (or
    /// `*+json`); an absent header is tolerated so a lean edge response isn't wrongly rejected. Shared by
    /// every `CloudAIClient` decode path so a captive-portal HTML interstitial can't be read as an AI
    /// reply.
    static func isJSONResponse(_ http: HTTPURLResponse) -> Bool {
        guard let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() else { return true }
        return contentType.contains("application/json") || contentType.contains("+json")
    }

    /// The `ai-categorize` function URL under the Supabase gateway.
    static func endpoint(_ config: SupabaseConfig) -> URL {
        var base = config.url.absoluteString
        if base.hasSuffix("/") { base.removeLast() }
        return URL(string: base + "/functions/v1/ai-categorize") ?? config.url
    }

    /// Map the server's coarse confidence label onto a `Confidence`. An unrecognised label is treated as
    /// low but LOGGED as a contract anomaly (ACC-31) — the server now validates the enum, so an unknown
    /// value reaching the device means drift, not a normal low result, and must not be invisible.
    static func confidence(_ label: String) -> Confidence {
        switch label {
        case "high":   return .high
        case "medium": return .medium
        case "low":    return .low
        default:
            AppLog.ai.warning("CloudAIClient: unknown confidence label \(label, privacy: .public), treating as .low")
            return .low
        }
    }

    /// PERF-195: one `JSONEncoder`/`JSONDecoder` pair reused across every edge-function encode/decode
    /// instead of allocating a fresh instance per call. Request bodies are plain payloads (no deterministic
    /// key-order requirement), so the default configuration matches the previous per-call behaviour exactly.
    static let egressEncoder = JSONEncoder()
    static let egressDecoder = JSONDecoder()

    struct RequestBody: Encodable {
        let merchant: String
        let direction: String?
        let amountMinor: Int64?
        let currencyCode: String?
        let categories: [Cat]
        struct Cat: Encodable {
            let id: String
            let nameEn: String
            let nameAr: String
            let direction: String
        }
    }

    struct ResponseBody: Decodable {
        let categoryId: String?
        let confidence: String
    }
}

// MARK: - Cloud AI: extraction fallback, merchant normalization, regex suggestion (v0.13.7)

public extension CloudAIClient {

    /// Cloud **extraction fallback** (the `ai-extract` function) for devices without on-device AI. Overrides
    /// the protocol's no-op default, so an engine given a `CloudAIClient` recovers transactions a regex miss
    /// left behind. The model only locates string fields; the app converts them via `AIExtraction.fromModel`.
    /// AI-1: delegates to the known-aware overload with "nothing known, everything missing" — the exact
    /// pre-AI-1 request/schema.
    func extractTransaction(rawMessage: String, senderId: String?) async -> AIExtraction? {
        await extractTransaction(rawMessage: rawMessage, senderId: senderId, known: .none,
                                 missing: ParsedFieldKind.aiExtractable)
    }

    /// AI-1: the real implementation. Sends `known` + `missing` so the server can constrain its reply
    /// schema to exactly the gap (a known field is then not merely un-requested — the server's schema
    /// makes it impossible for the model to return one at all, see `docs/server-wire-contract.md`'s `v3`
    /// entry), decodes a reply whose value fields are conditionally absent, and MERGES `known` back over
    /// whatever the reply supplied before handing back an `AIExtraction` — `known` always wins, since it
    /// came from a trusted deterministic parse and the reply is (at best) the model's own guess at a field
    /// it was explicitly asked to fill.
    func extractTransaction(
        rawMessage: String, senderId: String?, known: AIContract.AIKnownFields, missing: Set<ParsedFieldKind>
    ) async -> AIExtraction? {
        struct Body: Encodable {
            let rawMessage: String; let senderId: String?
            let known: AIContract.AIKnownFields?; let missing: [String]?
        }
        // AI-1: conditionally absent — present only when that field was in `missing`, never echoing a
        // known field back. Also still carries the server's `confidence` (ACC-23); `AIContract.
        // ExtractionReply` is not owned here (see its own doc comment for why it stays a separate,
        // test-facing decode path).
        struct ExtractReply: Decodable {
            let amount: String?; let direction: String?; let date: String?; let merchant: String?
            let confidence: String?
            // noTransaction: true = message contains no transaction (OTP, promo, balance-only alert).
            // Distinct from a model failure (nil reply) — callers can skip review-queue surfacing.
            let noTransaction: Bool?
        }
        // The wire only understands the 4 `ai-extract`-recoverable fields; a caller-supplied `missing`
        // that (harmlessly) includes an out-of-scope kind — e.g. `.institution`, straight from
        // `ParseResult.missingFields` — is narrowed here before it ever reaches the server.
        let wireMissing = missing.intersection(ParsedFieldKind.aiExtractable)

        // SEC-127 + SEC-129: redact high-risk secrets (full PAN, CVV, OTP) AND bound the length before the
        // raw message leaves the device. Local processing below still uses the unredacted `rawMessage`
        // (currency/token detection).
        let sanitized = Self.sanitizeRawForEgress(rawMessage)

        // AI-3 + AI-1: dedupe identical extraction requests via the on-device cache before touching the
        // network. Keyed on the sanitized text `post` would send PLUS `known` — a "missing: [merchant]"
        // request and a "missing: everything" request for the same raw message are NOT interchangeable
        // results, so they must not collide in the cache (see `cacheKeyInput`). Gated by the SAME
        // consent+session checks `post` enforces below, so a signed-out or consent-revoked caller still
        // always gets `nil` — caching never widens when AI is "available".
        let cacheKey = AIResultCache.key(
            sanitizedRawMessage: cacheScope + Self.cacheKeyInput(sanitizedRawMessage: sanitized, known: known)
        )
        if cloudConsent(), accessToken() != nil, let cached = resultCache?.lookup(cacheKey) {
            // A hit means NO data left the device this time — record that explicitly (distinct from the
            // `cloudAIMessage` egress `post` records below) so "what leaves my phone" doesn't lie by
            // omission about a request that never actually went out.
            egressLedger?.record(.cloudAICacheHit, detail: "matched a cached result — not sent")
            switch cached {
            case .noTransaction: return nil
            case .extraction(let extraction): return extraction
            }
        }

        let body = Body(
            rawMessage: sanitized, senderId: senderId,
            known: known.isEmpty ? nil : known,
            missing: wireMissing.count == ParsedFieldKind.aiExtractable.count
                ? nil : wireMissing.map(\.rawValue).sorted()
        )
        guard let reply: ExtractReply = await post("ai-extract", body) else { return nil }
        // Server confirmed this message has no transaction — fall through to the deterministic path
        // without treating it as a parse miss. Cache the confirmation so a repeat of the same
        // (message, known) pair doesn't re-ask the server.
        if reply.noTransaction == true {
            resultCache?.store(cacheKey, outcome: .noTransaction)
            return nil
        }
        // AI-1: merge `known` over the (possibly partial) reply — pass the original message so currency
        // detection can see a token outside the amount slot (ACC-05), and the server confidence so an
        // uncertain extraction routes to review (ACC-23).
        let extraction = AIExtraction.fromModel(
            known: known,
            replyAmount: reply.amount ?? "", replyDirection: reply.direction ?? "",
            replyDate: reply.date ?? "", replyMerchant: reply.merchant ?? "",
            rawMessage: rawMessage, confidenceLabel: reply.confidence
        )
        if let extraction {
            resultCache?.store(cacheKey, outcome: .extraction(extraction))
        }
        return extraction
    }

    /// AI-3 + AI-1: composite cache-key input — `known` folded into the sanitized message text so a
    /// narrower/different `known` set for the same raw message can never collide with an unrelated cache
    /// entry. Implemented as an input to `AIResultCache.key(sanitizedRawMessage:)` (which just hashes
    /// whatever string it is given) rather than a new `AIResultCache` API, so that type stays untouched.
    /// Field order is fixed (not dictionary iteration order) so the same `known` always yields the same
    /// key. Empty `known` returns `sanitizedRawMessage` unchanged — the pre-AI-1 cache key, byte-identical.
    static func cacheKeyInput(sanitizedRawMessage: String, known: AIContract.AIKnownFields) -> String {
        guard !known.isEmpty else { return sanitizedRawMessage }
        let parts = [
            known.amount.map { "amount=\($0)" },
            known.currency.map { "currency=\($0)" },
            known.direction.map { "direction=\($0)" },
            known.date.map { "date=\($0)" },
            known.merchant.map { "merchant=\($0)" },
        ].compactMap { $0 }
        return sanitizedRawMessage + "|known:" + parts.joined(separator: "&")
    }

    /// AI-4: the server's per-request cap on batched extraction items (mirrors `MAX_BATCH_ITEMS` in
    /// `server/supabase/functions/ai-extract/index.ts` — keep in step). Chunking here means an oversized
    /// `ingest(messages:)` batch (up to `IngestionService.maxBatchMessages` = 1000) still gets the win —
    /// far fewer round-trips than one call per message — without ever sending a request the server would
    /// reject for exceeding its own cap.
    static let maxBatchExtractItems = 25

    /// AI-4: batched cloud extraction fallback — chunks `items` to `maxBatchExtractItems` and sends each
    /// chunk as ONE request to `ai-extract`'s batch shape, instead of one request per message. Overrides
    /// the protocol's sequential-loop default. Order-preserving: the result is 1:1 with `items` by index.
    func extractTransactions(_ items: [(rawMessage: String, senderId: String?)]) async -> [AIExtraction?] {
        guard !items.isEmpty else { return [] }
        var results = [AIExtraction?](repeating: nil, count: items.count)
        for chunkStart in stride(from: 0, to: items.count, by: Self.maxBatchExtractItems) {
            let chunkEnd = min(chunkStart + Self.maxBatchExtractItems, items.count)
            let chunk = Array(items[chunkStart..<chunkEnd])
            let chunkResults = await extractTransactionsChunk(chunk)
            for (offset, result) in chunkResults.enumerated() {
                results[chunkStart + offset] = result
            }
        }
        return results
    }

    /// One batched HTTP round-trip for up to `maxBatchExtractItems` messages (AI-4). Mirrors
    /// `extractTransaction`'s per-item redaction/cache/consent handling, but as ONE `post("ai-extract", …)`
    /// call whose body carries `items` instead of a single `rawMessage`. On ANY failure (no consent, no
    /// session, network error, malformed/mismatched-length reply) every item still needing a server call
    /// resolves to `nil` — a batch miss degrades exactly like a single miss, never a wrong transaction.
    private func extractTransactionsChunk(_ items: [(rawMessage: String, senderId: String?)]) async -> [AIExtraction?] {
        // AI-1: this (rawMessage, senderId) shape has no per-item partial parse to carry `known`/`missing`
        // from — every element reaching this chunker came from `IngestionService.ingest(messages:)`'s
        // collect-then-batch pass, which only batches messages where EVERY deterministic/heuristic tier
        // found nothing at all (mirrors `ParsingEngine.parse`'s single-message fallback gating). So every
        // wire item below carries "nothing known, everything missing" — still sent explicitly (rather than
        // omitted) so the batch element schema/shape is consistent with the single-item path and ready for
        // a future caller that DOES have a per-message partial parse to thread through.
        struct Item: Encodable {
            let rawMessage: String; let senderId: String?
            let known: AIContract.AIKnownFields?; let missing: [String]?
        }
        struct Body: Encodable { let items: [Item] }
        // AI-1: conditionally absent per the item's own `missing` — see the single-item `ExtractReply`.
        struct ExtractReplyItem: Decodable {
            let amount: String?; let direction: String?; let date: String?; let merchant: String?
            let confidence: String?
            let noTransaction: Bool?
        }
        struct BatchReply: Decodable { let items: [ExtractReplyItem] }

        // SEC-127 + SEC-129: redact + bound EVERY message before it leaves the device, same as the
        // single-item path.
        let sanitized = items.map { Self.sanitizeRawForEgress($0.rawMessage) }
        // AI-3 + AI-1: every element here has empty `known` (see above), so this cache key input is
        // identical to the sanitized text alone — `cacheKeyInput` is still routed through for consistency
        // with the single-item path and so a future known-carrying caller needs no change here.
        let cacheKeys = sanitized.map {
            AIResultCache.key(sanitizedRawMessage: cacheScope + Self.cacheKeyInput(sanitizedRawMessage: $0, known: .none))
        }

        var results = [AIExtraction?](repeating: nil, count: items.count)
        var resolvedFromCache = [Bool](repeating: false, count: items.count)

        // AI-3: reuse the SAME on-device cache the single-item path uses, keyed the same way — a message
        // already cached (e.g. repeated across two batches, or already asked about individually) never
        // leaves the device at all, even inside a batch.
        if cloudConsent(), accessToken() != nil {
            for index in items.indices {
                guard let cached = resultCache?.lookup(cacheKeys[index]) else { continue }
                egressLedger?.record(.cloudAICacheHit, detail: "matched a cached result — not sent")
                switch cached {
                case .noTransaction: results[index] = nil
                case .extraction(let extraction): results[index] = extraction
                }
                resolvedFromCache[index] = true
            }
        }

        let uncachedIndices = items.indices.filter { !resolvedFromCache[$0] }
        guard !uncachedIndices.isEmpty else { return results }

        // AI-1: `missing: nil` here (omitted from the wire) is the same "ask for everything" shape as
        // `missing: [amount, direction, date, merchant]` — server-side `sanitizeMissing` defaults an
        // absent `missing` to the full set — so this stays byte-identical to the pre-AI-1 batch request.
        let body = Body(items: uncachedIndices.map {
            Item(rawMessage: sanitized[$0], senderId: items[$0].senderId, known: nil, missing: nil)
        })
        // AI-4: the egress ledger must say how many messages actually left the device this call — the
        // `post` chokepoint's default "1 bank message" wording would understate a multi-item batch.
        let egressDetail = "\(uncachedIndices.count) bank message\(uncachedIndices.count == 1 ? "" : "s")"
        guard let reply: BatchReply = await post("ai-extract", body, egressDetail: egressDetail),
              reply.items.count == uncachedIndices.count else {
            // Mismatched/absent reply: nothing further to cache; every uncached item stays nil.
            return results
        }

        for (offset, index) in uncachedIndices.enumerated() {
            let replyItem = reply.items[offset]
            if replyItem.noTransaction == true {
                resultCache?.store(cacheKeys[index], outcome: .noTransaction)
                continue
            }
            // AI-1: routed through the known-aware bridge with `known: .none` (every element here has
            // nothing known — see the batch's own doc comment above) so this stays on the SAME merge path
            // the single-item method uses, rather than a second parallel conversion.
            let extraction = AIExtraction.fromModel(
                known: .none,
                replyAmount: replyItem.amount ?? "", replyDirection: replyItem.direction ?? "",
                replyDate: replyItem.date ?? "", replyMerchant: replyItem.merchant ?? "",
                rawMessage: items[index].rawMessage, confidenceLabel: replyItem.confidence
            )
            if let extraction { resultCache?.store(cacheKeys[index], outcome: .extraction(extraction)) }
            results[index] = extraction
        }
        return results
    }

    /// FIX-5 (audit): `validateExtraction` (the `ai-validate` function) was DELETED from here. The
    /// server has no `ai-validate` edge function (verified: `server/supabase/functions` has no such
    /// function) — every call 404ed into a silent `nil`, and the call site was only reachable in
    /// `.maximumAccuracy` parsing mode, which no UI can select. Rather than ship a dead 404 path,
    /// `CloudAIClient` now falls back to the `AIClient` protocol's no-op default (returns `nil`), exactly
    /// like `OnDeviceAIClient` already did — extraction confidence stays exactly as regex set it for
    /// every AI tier. If server-side validation is ever built, re-add the override here against a real
    /// endpoint rather than reviving this one.
    ///
    /// AI merchant normalization (the `ai-normalize-merchant` function): a canonical brand name for a noisy
    /// merchant string, or `nil`. Advisory — the caller applies it like the deterministic alias cleanup.
    func normalizeMerchant(_ merchant: String) async -> String? {
        struct Body: Encodable { let merchant: String }
        let trimmed = merchant.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let reply: AIContract.MerchantReply = await post("ai-normalize-merchant", Body(merchant: trimmed))
        else { return nil }
        let cleaned = reply.canonical.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// AI-suggested regex (the `ai-suggest-regex` function): an anchored `RegexSuggestion` learned from one
    /// confirmed example, or `nil`. The patterns are server-validated to compile; the caller turns it into a
    /// `CustomTemplate` via `RegexSuggestion.toCustomTemplate` (which re-checks).
    func suggestRegex(rawMessage: String, amountText: String, direction: TransactionDirection,
                      balanceText: String?, language: AIMessageLanguage, bankId: String?) async -> RegexSuggestion? {
        struct Body: Encodable {
            let rawMessage: String; let amountText: String; let direction: String
            let balanceText: String?; let language: String; let bankId: String?
        }
        return await post("ai-suggest-regex", Body(
            rawMessage: Self.sanitizeRawForEgress(rawMessage), amountText: amountText, direction: direction.rawValue,   // SEC-127 + SEC-129
            balanceText: balanceText, language: language.rawValue, bankId: bankId))
    }

    /// SEC-129: hard cap on the raw-message text egressed to any AI endpoint. A genuine bank SMS/email
    /// notification is a few hundred characters; anything far past that is over-collection (a pasted thread,
    /// a mail digest, an accidental large body) and must not be shipped wholesale. 4000 UTF-8-safe
    /// characters is generous for the longest legitimate bilingual notification while capping accidental
    /// bulk egress. Bounding by Character (grapheme) keeps Arabic/RTL text intact — never split a cluster.
    static let maxRawMessageEgressChars = 4000

    /// SEC-136: hard cap on an AI reply body we will buffer/decode. Every contract reply is a tiny JSON
    /// object (a category id, a few string fields); 256 KB is orders of magnitude of headroom yet closes
    /// the door on a hostile/mis-configured server streaming a huge body to exhaust memory. Applied to
    /// both the declared `Content-Length` (reject early) and the actual received byte count (defense
    /// against an absent/lying header) before the response is ever handed to `JSONDecoder`.
    static let maxResponseBodyBytes = 256 * 1024

    /// SEC-136: whether an HTTP response is safe to decode by size. Rejects any response whose declared
    /// `Content-Length` OR actually-received byte count exceeds `maxResponseBodyBytes`, so an oversized
    /// body is never fed to the decoder. Pure + static so it is trivially unit-testable.
    static func responseBodyWithinBounds(_ http: HTTPURLResponse, data: Data) -> Bool {
        if let declared = http.value(forHTTPHeaderField: "Content-Length"),
           let bytes = Int(declared), bytes > maxResponseBodyBytes {
            return false
        }
        return data.count <= maxResponseBodyBytes
    }

    /// SEC-127 + SEC-129: the single sanitizer every raw-message egress path runs before the text leaves
    /// the device — first redact high-risk secrets (PAN/CVV/OTP), then bound the length so an oversized
    /// input can't over-collect. Redaction happens BEFORE truncation so a secret near the tail is still
    /// scrubbed even if it would fall outside the bound. A trailing marker signals the truncation to the
    /// server (and to a reviewer) without adding meaningful length.
    static func sanitizeRawForEgress(_ raw: String) -> String {
        let redacted = SensitiveTokenRedactor.redact(raw)
        guard redacted.count > maxRawMessageEgressChars else { return redacted }
        return String(redacted.prefix(maxRawMessageEgressChars)) + "…[truncated]"
    }

    /// The `${url}/functions/v1/<name>` URL under the Supabase gateway.
    static func functionURL(_ config: SupabaseConfig, name: String) -> URL {
        var base = config.url.absoluteString
        if base.hasSuffix("/") { base.removeLast() }
        return URL(string: base + "/functions/v1/" + name) ?? config.url
    }

    /// AI-2: bounded retry policy for a 429 from this chokepoint. Total attempts INCLUDES the first try,
    /// so this is 2 retries beyond it — enough for a transient per-minute/daily-cap guard to clear without
    /// letting a foreground call (`ParseTestDriveView.askAI`) hang. `aiMaxRetryWaitSeconds` caps a single
    /// wait regardless of what the server reports, so a misbehaving/huge `retry_after` can't stall a call.
    static let aiMaxAttempts = 3
    static let aiMaxRetryWaitSeconds: Double = 5

    /// Minimal shape of a 429 body — decoded only to read the server's advisory `retry_after` (seconds);
    /// each caller's own `Out` type decodes the real success schema separately. `ai-extract` (and the
    /// other AI endpoints) emit this on `rate_limited` / `daily_cap_exceeded` / `ai_rate_limited` via
    /// `limits.ts` `rateLimitRetryAfterSeconds()` — see server/supabase/functions/ai-extract/index.ts.
    struct RateLimitedReply: Decodable {
        let retryAfter: Double?
        enum CodingKeys: String, CodingKey { case retryAfter = "retry_after" }
    }

    /// Best-effort parse of `retry_after` (seconds) from a 429 body. `nil` when absent, malformed, or
    /// negative — callers fall back to the exponential shape in `aiBackoff`, mirroring how
    /// `SyncService.backoff(attempt:)` behaves when there is no server hint to honour. Internal (not
    /// private) so `CloudAIClientEndpointTests` can exercise the parse directly, without a network stub.
    static func retryAfterSeconds(from data: Data) -> Double? {
        guard let reply = try? egressDecoder.decode(RateLimitedReply.self, from: data),
              let value = reply.retryAfter, value.isFinite, value >= 0 else { return nil }
        return value
    }

    /// Sleep before the next attempt: prefer the server's `retryAfter` hint, else the same exponential
    /// shape `SyncService.backoff(attempt:)` uses (~0.4s, 0.8s, 1.6s…). Both are capped at
    /// `aiMaxRetryWaitSeconds` so neither path can stall a foreground call indefinitely.
    private static func aiBackoff(attempt: Int, retryAfter: Double?) async {
        let seconds = min(retryAfter ?? (0.4 * pow(2, Double(attempt - 1))), aiMaxRetryWaitSeconds)
        try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
    }

    /// POST `body` as JSON to an edge function and decode the reply, or `nil` on any failure (no consent,
    /// no token, network error, non-2xx (after retries), decode mismatch). The server's extra `userId`
    /// field is ignored by the decoder. This is the single chokepoint for every raw-message-bearing cloud
    /// call (extract, validate, normalize, suggest-regex), so the SEC-12 consent gate here covers them all.
    ///
    /// `egressDetail`, when supplied, overrides the default per-call egress-ledger description (AI-4: a
    /// batched `ai-extract` call carries MORE than "1 bank message", so the ledger must say how many —
    /// see `CloudAIClient.extractTransactionsChunk`). `nil` (the default) keeps every existing caller's
    /// wording unchanged.
    private func post<In: Encodable, Out: Decodable>(_ name: String, _ body: In, egressDetail: String? = nil) async -> Out? {
        // SEC-12: no off-device transmission without explicit, separate cloud-AI consent.
        guard cloudConsent() else { return nil }
        guard let token = accessToken() else { return nil }
        var request = URLRequest(url: Self.functionURL(config, name: name))
        request.httpMethod = "POST"
        // SH-058: no caching, no cookies on the raw-message-bearing AI egress.
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.setValue(config.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? Self.egressEncoder.encode(body)   // PERF-195: shared encoder
        // SEC-132: record the egress deterministically at the call site — at the moment of dispatch, from
        // the single raw-message chokepoint — so extract/validate/suggest-regex are all captured. The
        // merchant-normalize call sends only a merchant string, so it is logged as categorization, not a
        // raw-message egress. PII-free: kind + coarse descriptor only, never the transmitted text.
        let carriesRawMessage = (name != "ai-normalize-merchant")
        egressLedger?.record(carriesRawMessage ? .cloudAIMessage : .cloudAICategorization,
                             detail: egressDetail ?? (carriesRawMessage ? "1 bank message" : "merchant name"),
                             destination: "Ghawazi AI server")

        var attempt = 0
        while true {
            attempt += 1
            // Revocation, account switch or expiry during a 429 wait cancels the retry.
            guard cloudConsent(), accessToken() == token else { return nil }
            // SH-062: classify the thrown error (offline vs pin/TLS-trust failure) so an active-MITM /
            // botched-pin-rotation handshake can be recorded + warned once, WITHOUT changing
            // offline-first: any failure still returns nil → the deterministic path is unchanged.
            // `pinFailureTelemetry` is itself opt-in (no-op until consented), so the default build
            // records nothing.
            let data: Data, response: URLResponse
            do {
                (data, response) = try await session.data(for: request)
            } catch {
                pinFailureTelemetry?.noteError(error)
                return nil
            }
            guard cloudConsent(), accessToken() == token,
                  let http = response as? HTTPURLResponse else { return nil }
            // AI-2: a 429 here is transient (this endpoint's own rate/daily-cap guard, or an upstream-429
            // passthrough) — honour the server's `retry_after` with a small, bounded backoff instead of
            // treating every 429 as terminal. `onRetryWait` lets a watching UI show a transient state;
            // the automatic ingestion path leaves it nil and retries silently (nobody is watching there).
            if http.statusCode == 429, attempt < Self.aiMaxAttempts {
                onRetryWait?()
                await Self.aiBackoff(attempt: attempt, retryAfter: Self.retryAfterSeconds(from: data))
                continue
            }
            // SH-056: only decode a JSON-declared 2xx; a captive-portal HTML 200 returns nil → the
            // deterministic path is unchanged. SEC-136: also bound the body size before decode so a
            // hostile server can't drive an out-of-memory with an oversized reply.
            guard (200..<300).contains(http.statusCode),
                  Self.isJSONResponse(http),
                  Self.responseBodyWithinBounds(http, data: data),
                  let decoded = try? Self.egressDecoder.decode(Out.self, from: data) else { return nil }   // PERF-195: shared decoder
            return decoded
        }
    }
}
