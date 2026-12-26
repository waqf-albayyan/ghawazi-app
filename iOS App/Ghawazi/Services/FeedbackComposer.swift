// In-app feedback / contact (#129): builds a mail (mailto:) and a share payload from the user's message,
// with NO server. Pure value logic — the body, subject, recipient, and the diagnostic footer are all
// assembled here and unit-tested; the UI just hands the result to Mail or a share sheet.
//
// Privacy: the payload carries ONLY what the user typed plus non-identifying app/device metadata
// (version, OS, language). It never includes transactions, amounts, balances, or message text. The user
// always sees the composed body in Mail/Share before anything is sent — nothing leaves the device
// automatically.
import Foundation

/// What the user is contacting us about — sets the subject tag so triage is easy. Bilingual labels for
/// the picker.
public enum FeedbackKind: String, CaseIterable, Sendable, Identifiable {
    case bug
    case idea
    case question
    case other

    public var id: String { rawValue }

    public var label: LocalizedText {
        switch self {
        case .bug:      return LocalizedText(en: "Something's broken", ar: "هناك خلل")
        case .idea:     return LocalizedText(en: "An idea or request", ar: "فكرة أو طلب")
        case .question: return LocalizedText(en: "A question", ar: "سؤال")
        case .other:    return LocalizedText(en: "Something else", ar: "شيء آخر")
        }
    }

    /// Short stable English tag used in the email subject (so server-side triage doesn't depend on the
    /// user's language).
    var subjectTag: String {
        switch self {
        case .bug:      return "Bug"
        case .idea:     return "Idea"
        case .question: return "Question"
        case .other:    return "Feedback"
        }
    }
}

/// Non-identifying app/device context appended to a report so we can reproduce issues. Injectable so the
/// pure builder is testable with fixed values (no `Bundle`/`UIDevice` reads in the test).
public struct AppDiagnostics: Equatable, Sendable {
    public let appVersion: String
    public let build: String
    public let osVersion: String
    public let deviceModel: String
    public let language: String

    public init(appVersion: String, build: String, osVersion: String, deviceModel: String, language: String) {
        self.appVersion = appVersion
        self.build = build
        self.osVersion = osVersion
        self.deviceModel = deviceModel
        self.language = language
    }

    /// Read the live app/device diagnostics. UI calls this; tests inject a literal value instead.
    public static func current(bundle: Bundle = .main, locale: Locale = .current) -> AppDiagnostics {
        let info = bundle.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "—"
        let build = info?["CFBundleVersion"] as? String ?? "—"
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let osString = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        let model = ProcessInfo.processInfo.machineModelIdentifier
        let lang = locale.language.languageCode?.identifier ?? "—"
        return AppDiagnostics(appVersion: version, build: build, osVersion: osString,
                              deviceModel: model, language: lang)
    }
}

private extension ProcessInfo {
    /// Hardware model identifier (e.g. "iPhone16,2"). Falls back to a generic token off-device.
    var machineModelIdentifier: String {
        if let simulator = environment["SIMULATOR_MODEL_IDENTIFIER"] { return simulator }
        var size = 0
        sysctlbyname("hw.machine", nil, &size, nil, 0)
        guard size > 0 else { return "Unknown" }
        var machine = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.machine", &machine, &size, nil, 0)
        return String(cString: machine)
    }
}

/// The assembled, ready-to-send feedback. Holds the recipient, subject, plain-text body, and the
/// pre-built `mailto:` URL. Pure data — no UIKit — so it is fully unit-testable.
public struct FeedbackPayload: Equatable, Sendable {
    public let recipient: String
    public let subject: String
    /// The user's message plus a clearly-separated diagnostics footer.
    public let body: String
    /// A `mailto:` URL with subject + body percent-encoded, for the no-MFMailComposeViewController path
    /// when this fork has configured a support address.
    public let mailtoURL: URL?

    public init(recipient: String, subject: String, body: String, mailtoURL: URL?) {
        self.recipient = recipient
        self.subject = subject
        self.body = body
        self.mailtoURL = mailtoURL
    }
}

/// Builds a `FeedbackPayload` from the user's input. Stateless and pure (PROJECT_DESCRIPTION: deterministic
/// before anything else), so the assembly + encoding is unit-tested without any UI.
public struct FeedbackComposer: Sendable {

    public static let supportEmail = ForkConfiguration.value("GhawaziSupportEmail") ?? ""

    public let recipient: String

    public init(recipient: String = FeedbackComposer.supportEmail) {
        self.recipient = recipient
    }

    /// Assemble the payload. The body is the user's message, then a separator, then a labelled diagnostics
    /// block — never any financial data. The subject is `Ghawazi <Tag>: <first line>` (trimmed).
    public func makePayload(kind: FeedbackKind, message: String, diagnostics: AppDiagnostics) -> FeedbackPayload {
        let trimmedMessage = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let subject = "Ghawazi \(kind.subjectTag): \(subjectSummary(from: trimmedMessage))"
        let body = composeBody(message: trimmedMessage, diagnostics: diagnostics)
        return FeedbackPayload(
            recipient: recipient,
            subject: subject,
            body: body,
            mailtoURL: Self.mailtoURL(recipient: recipient, subject: subject, body: body)
        )
    }

    /// A short subject summary — the first line of the message, capped, with a fallback when empty.
    private func subjectSummary(from message: String) -> String {
        let firstLine = message.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let trimmed = firstLine.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return "Feedback" }
        return trimmed.count > 60 ? String(trimmed.prefix(60)) + "…" : trimmed
    }

    /// Body = the user's text, a divider, then a plain "Diagnostics" block. The divider/label stay in
    /// English so triage tooling is language-stable; the user's own text is verbatim in their language.
    private func composeBody(message: String, diagnostics d: AppDiagnostics) -> String {
        let userPart = message.isEmpty ? "(no message)" : message
        return """
        \(userPart)

        — — —
        Diagnostics (no financial data)
        App: \(d.appVersion) (\(d.build))
        OS: \(d.osVersion)
        Device: \(d.deviceModel)
        Language: \(d.language)
        """
    }

    /// Build a `mailto:` URL for a single mailbox. An unset address leaves the share sheet available.
    static func mailtoURL(recipient: String, subject: String, body: String) -> URL? {
        let mailbox = #"^[A-Za-z0-9.!#$%&'*+/=?^_{|}~-]+@[A-Za-z0-9.-]+$"#
        guard recipient.range(of: mailbox, options: .regularExpression) != nil,
              !recipient.contains(where: \.isWhitespace) else { return nil }
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = recipient
        // URLQueryItem leaves a literal "+" unescaped, which a mail client reads as a space. Encode "+"
        // at the value level (add it to the disallowed set for each value) rather than a global replace
        // on the finished query, so only genuine "+" literals in subject/body are escaped.
        func encodedValue(_ value: String) -> String? {
            var allowed = CharacterSet.urlQueryAllowed
            allowed.remove("+")
            return value.addingPercentEncoding(withAllowedCharacters: allowed)
        }
        components.percentEncodedQueryItems = [
            URLQueryItem(name: "subject", value: encodedValue(subject)),
            URLQueryItem(name: "body", value: encodedValue(body))
        ]
        return components.url
    }
}
