// Opt-in sharing of ANONYMIZED parsing improvements: the learned/AI-suggested regex templates only.
//
// v0.13.6. When a user teaches the parser a new format (the test-drive, or the advanced-mode regex editor),
// the resulting `CustomTemplate` is a pure regex template — patterns + direction keywords + a date format —
// with **no** transaction data in it. Sharing these (keyed by bank + language + transaction type) lets the
// deterministic parser improve for everyone without any AI call at parse time. This service performs the
// **redaction** (CustomTemplate → a `RegexSuggestion` stripped of the device-local name/id/timestamp) and a
// best-effort, toggle-gated upload to the server's `share-template` function.
//
// PRIVACY (matches PROJECT_DESCRIPTION's trust pillar)
//  • The payload can ONLY hold regex patterns + bank/language/txn-type metadata — the type literally has no
//    field for an amount, balance, date value, merchant, account, or raw message.
//  • Opt-in, DEFAULT-OFF (FIX-3b: was previously default-on, contradicting the product's opt-in claim —
//    see `FeatureFlags.shareTrainingData`). `share(...)` returns `.disabled` and sends nothing unless the
//    user has explicitly turned the toggle on.
//  • Best-effort: a network failure is swallowed (`.failed`), never surfaced as an error to the user, and a
//    teach action succeeds regardless.
//
// SEC-198: this service has no UI of its own — its opt-in gate is the "Help improve Ghawazi" toggle in
// `SettingsView`, where a "What leaves my phone" link (SettingsView.whatLeavesMyPhoneLink) lets the user
// review the on-device egress ledger before this share fires. The egress itself is recorded via
// `DataEgressKind.trainingShare` at the ledger choke point.
import Foundation

struct TrainingShareService: Sendable {

    /// Where to send shared templates, and the credentials. `endpoint == nil` ⇒ the server side isn't
    /// configured yet, so `share` is an inert no-op (`.noEndpoint`) — the redaction + gating still run and
    /// are testable. Built from `SupabaseConfig` once the `share-template` function is deployed.
    struct Config: Sendable {
        var endpoint: URL?
        var anonKey: String?
        var accessToken: @Sendable () -> String?

        /// An unconfigured config — the default until the server endpoint exists.
        static let unconfigured = Config(endpoint: nil, anonKey: nil, accessToken: { nil })
    }

    enum Outcome: Equatable, Sendable {
        case disabled       // user turned sharing off
        case noEndpoint     // server side not configured (or not signed in)
        case invalid        // the redacted payload's patterns don't compile — never shared
        case uploaded
        case failed         // network/server error (swallowed; teach still succeeds)
    }

    let config: Config
    let session: URLSession
    /// D-09 — the on-device "what leaves my phone" ledger. When wired, a successful upload is recorded
    /// here (kind `.trainingShare`) at the ONE network choke point in `share()`, so the anonymized-
    /// template egress this service performs is honestly reflected in the trust ledger (previously this
    /// egress was never recorded at all — the header comment's claim was false). `nil` (default) records
    /// nothing, matching every existing call site until one is wired with a live ledger.
    let egressLedger: DataEgressLedger?

    /// SH-050 / SH-057: default to the dedicated edge session (`EdgeFunctionSession.make()`) rather than
    /// `URLSession.shared`. Both live call sites construct `TrainingShareService()` with no session arg, so
    /// the anonymized-template upload previously *always* traversed `URLSession.shared` — unpinned, no tight
    /// timeout, and riding a persistent on-disk `URLCache` + shared cookie store. The ephemeral edge session
    /// has no shared cache/cookies and a tight PERF-27 timeout, so even the bare-constructed default is now
    /// pin-capable and cache-free. For full TLS pinning (SEC-31), `AppEnvironment` should inject
    /// `EdgeFunctionSession.make(pinningDelegate:)` — see `hubNeeds` (SH-050): the two call sites and the
    /// environment wiring live in files this service can't reach.
    init(config: Config = .unconfigured, session: URLSession = EdgeFunctionSession.make(), egressLedger: DataEgressLedger? = nil) {
        self.config = config
        self.session = session
        self.egressLedger = egressLedger
    }

    /// SH-050 (production convenience): build the service with the app's shared **pinned** edge session.
    /// `AppEnvironment` owns the `PinnedSessionDelegate`; pass it here so the opt-in template upload is
    /// TLS-pinned rather than riding the bare default. Additive — existing `init` paths are unchanged.
    init(config: Config, pinningDelegate: PinnedSessionDelegate?, egressLedger: DataEgressLedger? = nil) {
        self.config = config
        self.session = EdgeFunctionSession.make(pinningDelegate: pinningDelegate)
        self.egressLedger = egressLedger
    }

    /// Build a live config under the Supabase gateway: `${url}/functions/v1/share-template`. Sharing
    /// requires an authenticated user (the token gates it), mirroring the cloud AI client.
    static func live(config supabase: SupabaseConfig, accessToken: @escaping @Sendable () -> String?) -> Config {
        var base = supabase.url.absoluteString
        if base.hasSuffix("/") { base.removeLast() }
        return Config(
            endpoint: URL(string: base + "/functions/v1/share-template"),
            anonKey: supabase.anonKey,
            accessToken: accessToken
        )
    }

    /// Old preferences cannot activate a template upload in the local app.
    static func production() -> TrainingShareService {
        TrainingShareService(config: .unconfigured)
    }

    // MARK: - Redaction (pure, offline, testable)

    /// Turn a user's `CustomTemplate` into an anonymized, shareable `RegexSuggestion`. Drops the device-
    /// local `name`, `id`, and `createdAt` (which could carry user-chosen text or timing); keeps only the
    /// regex patterns, direction signal, and the derived bank/language/txn-type key.
    static func payload(from template: CustomTemplate, bankId: String?) -> RegexSuggestion {
        let transactionType = detectTransactionType(template)
        // 2026-07-31 audit fix: `server/supabase/functions/share-template`'s `validate()` rejects (400)
        // any `transfer` or `balanceOnly` payload that also carries a `defaultDirection`. A template with
        // BOTH a debit and a credit keyword — a perfectly normal thing to author for a bank that phrases
        // both directions with one pattern — always resolves to `.transfer` here, but the live editor
        // (`CustomRegexEditorView`) pins `defaultDirection` to a concrete `.debit`/`.credit` value (its
        // Picker never offers "none"), so every such share was silently rejected every time: the
        // fire-and-forget caller (`share(template:bankId:enabled:)`) never surfaces a non-2xx to the user,
        // so an opted-in user's legitimate dual-direction template could never actually reach the server.
        // Match the server's own contract by omitting the field exactly when it would be rejected, instead
        // of loosening the server-side guard.
        let sharedDirection: TransactionDirection? =
            (transactionType == .transfer || transactionType == .balanceOnly) ? nil : template.defaultDirection
        return RegexSuggestion(
            amountPattern: template.amountPattern,
            balancePattern: template.balancePattern,
            datePattern: template.datePattern,
            dateFormats: template.dateFormats,
            debitKeyword: template.debitKeyword,
            creditKeyword: template.creditKeyword,
            defaultDirection: sharedDirection,
            language: detectLanguage(template),
            transactionType: transactionType,
            bankId: bankId
        )
    }

    /// Derive the message language from the template's **literal** text — the direction keywords plus the
    /// non-regex literals of the patterns (regex tokens like `\d`/`\D` are stripped first, so the `d` in an
    /// escape is never mistaken for a Latin letter). Arabic if it carries Arabic-block characters, English
    /// if Latin letters, `mixed` if both.
    static func detectLanguage(_ template: CustomTemplate) -> AIMessageLanguage {
        let patternLiterals = [template.amountPattern, template.balancePattern, template.datePattern]
            .compactMap { $0 }.map(literalText).joined(separator: " ")
        let text = ([template.debitKeyword, template.creditKeyword].compactMap { $0 } + [patternLiterals])
            .joined(separator: " ")
        let hasArabic = text.unicodeScalars.contains { (0x0600...0x06FF).contains($0.value) }
        let hasLatin = text.contains { $0.isLetter && $0.isASCII }
        if hasArabic && hasLatin { return .mixed }
        return hasArabic ? .arabic : .english
    }

    /// Strip regex syntax from a pattern, leaving only its literal text: drop escaped tokens (`\d`, `\.`)
    /// and bracketed character classes (`[\d,]`), so only real label words (e.g. "used for", "خصم") remain.
    static func literalText(_ pattern: String) -> String {
        var s = pattern.replacingOccurrences(of: #"\\."#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\[[^\]]*\]"#, with: " ", options: .regularExpression)
        return s
    }

    /// Derive the transaction type from the template's direction signal: both keywords ⇒ a dual-polarity
    /// (transfer-style) template; one keyword ⇒ that polarity; else the fixed `defaultDirection`.
    static func detectTransactionType(_ template: CustomTemplate) -> AITransactionType {
        if template.debitKeyword != nil && template.creditKeyword != nil { return .transfer }
        if template.creditKeyword != nil { return .credit }
        if template.debitKeyword != nil { return .debit }
        switch template.defaultDirection {
        case .credit: return .credit
        case .transfer: return .transfer
        case .debit, .none: return .debit
        }
    }

    // MARK: - Upload (gated, best-effort)

    /// Share `template` if and only if `enabled`. Returns the outcome (used by tests / debug; the teach
    /// path fires-and-forgets it). Never throws.
    @discardableResult
    func share(template: CustomTemplate, bankId: String?, enabled: Bool) async -> Outcome {
        guard enabled else { return .disabled }
        guard let endpoint = config.endpoint, let token = config.accessToken() else { return .noEndpoint }

        let payload = Self.payload(from: template, bankId: bankId)
        guard payload.patternsAreValid else { return .invalid }   // never ship a pattern that won't compile

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        // SH-058: never cache this opt-in egress and don't attach/accept cookies (defense-in-depth — also
        // the only protection if a future caller routes the upload through a shared session).
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        if let anonKey = config.anonKey { request.setValue(anonKey, forHTTPHeaderField: "apikey") }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode(payload)

        guard let (_, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            return .failed
        }
        // D-09 — record the egress at its choke point: this IS the only place this service ever sends data
        // off-device, and only on a confirmed 2xx (so a network hiccup doesn't log a share that didn't
        // actually happen).
        egressLedger?.record(.trainingShare, detail: "Anonymized parsing template", destination: "Ghawazi share-template")
        return .uploaded
    }
}
