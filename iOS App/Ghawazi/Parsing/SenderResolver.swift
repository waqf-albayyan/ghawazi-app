// Identifies which bank/template a raw incoming message belongs to, by SMS sender id.
import Foundation

/// Routes an incoming message to the bank template that should parse it.
///
/// Resolution is **sender-based and exact** (case-insensitive, whitespace-trimmed):
/// a message is matched to a template only when its originating sender id is one the
/// template claims via `BankTemplate.senderIds`. Sender ids cover SMS sender names and
/// (for future email templates) originating domains alike — both live in `senderIds`.
///
/// The resolver deliberately **never guesses from message content**. An unrecognised
/// sender returns `nil` so the engine can route the message to review rather than
/// mis-attribute it to the wrong bank — a wrong guess silently corrupts the user's data,
/// which is worse than no guess.
///
/// Content/keyword-based detection is intentionally out of scope here; if a fallback for
/// unknown senders is ever wanted, it belongs to the parsing engine (`v0.2.2`), which can
/// try templates' `extract` and accept a match only at sufficient confidence.
public struct SenderResolver: Sendable {

    /// The templates this resolver can route to, in priority order (first match wins).
    public let templates: [BankTemplate]

    /// PERF-14/PERF-103: normalized sender key → index of the **first** template that claims it, built
    /// once at init. Resolution is then an O(1) dictionary lookup of one normalized key instead of
    /// re-normalizing every sender of every template per resolve (~30 String allocs for a known sender).
    /// First-match-wins is preserved: keys are inserted in template order and never overwritten.
    private let templateIndexBySenderKey: [String: Int]

    /// NF-023: normalized email **domain** key → index of the single template that claims that domain,
    /// built once at init. Used **only** by the email From-domain fallback (`resolve(forEmailFrom:)`),
    /// never by SMS sender resolution. A domain is recorded here **only when exactly one template** lists
    /// an address on it: a domain shared by two banks (e.g. `bankmuscat.com`, which both Bank Muscat and
    /// Meethaq email from) is **ambiguous** and is deliberately excluded, so domain routing can never
    /// guess between them — it returns `nil` and the message goes to review instead of being mis-attributed.
    private let templateIndexByEmailDomain: [String: Int]

    /// PARSE-13: normalized **full email-address** key → index of the first template that enumerates that
    /// address, built once at init from only those `senderIds` that are email addresses (contain `@`).
    /// This is a **separate key space** from `templateIndexBySenderKey`: `normalizedKey` strips `@`/`.`, so
    /// an SMS sender id could otherwise normalize to the same run as an enumerated address and collide in
    /// the shared map. Used **only** by the email From exact-match step (`resolve(forEmailFrom:)`), so an
    /// email address is never resolvable via the SMS path and vice versa. First-match-wins by template order.
    private let templateIndexByExactEmail: [String: Int]

    public init(templates: [BankTemplate]) {
        self.templates = templates
        var index: [String: Int] = [:]
        // PARSE-13: email addresses are indexed in their own key space, separate from SMS sender keys, so a
        // punctuation-stripped SMS sender can never collide with an enumerated email address.
        var exactEmail: [String: Int] = [:]
        // Per-domain bookkeeping: the first template claiming a domain, and whether more than one does.
        // Domains claimed by >1 template are dropped (ambiguous) so the fallback never disambiguates by guess.
        var domainOwner: [String: Int] = [:]
        var domainIsAmbiguous: Set<String> = []
        for (i, template) in templates.enumerated() {
            for sender in template.senderIds {
                // PARSE-13: an email-address sender (`foo@bank.com`) is routed only through the email path.
                // Index its full-address key in the dedicated email map (not the SMS map) and also index its
                // domain for the unambiguous-domain fallback. A bare SMS sender id has no `@` and is indexed
                // in `templateIndexBySenderKey` as before.
                if let domainKey = Self.emailDomainKey(sender) {
                    let addrKey = BankTemplateSender.normalizedKey(sender)
                    if !addrKey.isEmpty, exactEmail[addrKey] == nil { exactEmail[addrKey] = i }

                    // NF-023: index this address's domain — unless another template already claimed the same
                    // domain, in which case mark it ambiguous.
                    if let owner = domainOwner[domainKey], owner != i {
                        domainIsAmbiguous.insert(domainKey)
                    } else if domainOwner[domainKey] == nil {
                        domainOwner[domainKey] = i
                    }
                    continue
                }

                let key = BankTemplateSender.normalizedKey(sender)
                if key.isEmpty { continue }
                if index[key] == nil { index[key] = i }   // first template wins, matching `first { … }`
            }
        }
        for ambiguous in domainIsAmbiguous { domainOwner.removeValue(forKey: ambiguous) }
        self.templateIndexBySenderKey = index
        self.templateIndexByExactEmail = exactEmail
        self.templateIndexByEmailDomain = domainOwner
    }

    /// The first template that recognises `senderId`, or `nil` if none do.
    ///
    /// `nil`, empty, and whitespace-only senders all resolve to `nil`, as do unknown
    /// senders — never a wrong guess.
    public func resolve(senderId: String?) -> BankTemplate? {
        guard let senderId else { return nil }
        let trimmed = senderId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // PERF-14/PERF-103: one normalized-key lookup vs scanning every template's sender list. The key
        // computation is identical to `BankTemplate.recognises`, so routing is byte-for-byte unchanged.
        guard let i = templateIndexBySenderKey[BankTemplateSender.normalizedKey(trimmed)] else { return nil }
        return templates[i]
    }

    /// Convenience: the resolved bank id (the value stored on `ParseResult.bankId`),
    /// or `nil` when the sender is unknown.
    public func bankId(forSenderId senderId: String?) -> String? {
        resolve(senderId: senderId)?.bankId
    }

    // MARK: - NF-023 — email From-address routing (additive)

    /// Route an **email** `From:` address to its bank template, by exact address first and then by
    /// unambiguous domain. This is the email counterpart to `resolve(senderId:)` and is **purely
    /// additive** — it does not alter SMS sender resolution in any way.
    ///
    /// Resolution order (deliberately conservative, to never mis-attribute an email):
    ///   1. **Exact full-address match** — the address is looked up in the dedicated email key space
    ///      (`templateIndexByExactEmail`, PARSE-13), *not* the SMS map, so a punctuation-stripped SMS
    ///      sender can never satisfy an email exact-match and vice versa. An enumerated address (e.g.
    ///      `MeethaqNotifications@bankmuscat.com`) still routes exactly, *before* any domain logic runs.
    ///      This is what preserves the Meethaq email's routing: it shares the `bankmuscat.com` domain with
    ///      Bank Muscat, but its full address is claimed by Meethaq, so the exact match wins and domain
    ///      disambiguation is never consulted.
    ///   2. **Unambiguous-domain fallback** — for an address whose full form no template enumerates,
    ///      route by its `@domain` **only when a single template** owns that domain. A domain shared by
    ///      two banks is excluded from the index entirely, so a not-yet-enumerated `@bankmuscat.com`
    ///      address resolves to `nil` (→ review) rather than guessing Bank Muscat over Meethaq.
    ///
    /// `nil`, empty, whitespace-only, and addresses that are neither enumerated nor on a uniquely-owned
    /// domain all resolve to `nil` — never a wrong guess.
    public func resolve(forEmailFrom emailFrom: String?) -> BankTemplate? {
        guard let emailFrom else { return nil }
        let trimmed = emailFrom.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 1) Exact full-address match — PARSE-13: look the address up in the dedicated email key space, not
        //    the SMS map, so a punctuation-stripped SMS sender can never satisfy an email exact-match (and
        //    vice versa). An enumerated email address still routes exactly (this is the Meethaq-preserving
        //    step); only the namespace it is looked up in changed.
        if let i = templateIndexByExactEmail[BankTemplateSender.normalizedKey(trimmed)] { return templates[i] }

        // 2) Unambiguous-domain fallback — only fires for addresses no template enumerates, and only when
        //    exactly one template owns the domain (shared domains were dropped at init).
        guard let domainKey = Self.emailDomainKey(trimmed),
              let i = templateIndexByEmailDomain[domainKey] else { return nil }
        return templates[i]
    }

    /// The bank id for an email `From:` address (NF-023), or `nil` when it routes to no template. The
    /// email counterpart of `bankId(forSenderId:)`.
    public func bankId(forEmailFrom emailFrom: String?) -> String? {
        resolve(forEmailFrom: emailFrom)?.bankId
    }

    /// The normalized **domain** key of an email-address sender entry, or `nil` when `sender` is not an
    /// email address (no `@`, or no domain after it). Normalization matches `normalizedKey` (uppercase,
    /// non-alphanumerics stripped) so `"bankmuscat.com"` and `"BankMuscat.com"` compare equal and the
    /// domain key is consistent with how addresses are normalized elsewhere. A bare SMS sender id
    /// (`"BankMuscat"`, `"مدفوعات"`) has no `@` and yields `nil`, so it is never indexed as a domain.
    static func emailDomainKey(_ sender: String) -> String? {
        guard let atIndex = sender.lastIndex(of: "@") else { return nil }
        let domain = sender[sender.index(after: atIndex)...]
        let key = BankTemplateSender.normalizedKey(String(domain))
        return key.isEmpty ? nil : key
    }

    /// Whether any template recognises this sender — i.e. it is one of our launch banks.
    ///
    /// Used to tell **drift** apart from a genuine non-bank message: when ingestion fails to parse a
    /// message *and* its sender is known, that is a known bank whose format drifted (capture it for
    /// re-tuning, v0.12.2); when the sender is unknown, it is simply not one of our banks.
    /// Matching is the same drift-tolerant comparison `resolve` uses.
    public func isKnownSender(_ senderId: String?) -> Bool {
        resolve(senderId: senderId) != nil
    }
}
