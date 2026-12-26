// Last-4 assist (founder feature request, 2026-07-31): "add a last-4-digits field to assist the parser
// in parsing and sorting". Deterministic — no AI — matching of a parsed card/account reference against
// the last-4 (or IBAN tail) the user typed on an `Account` (NF-038's `Account.maskedReference`/`ibanTail`
// + `referenceMatches`, which existed but had no production caller before this).
import Foundation

/// Best-effort last-4 → account attribution, used ONLY as a fallback UNDER `AccountMapper`'s existing
/// sender→account mapping — see the precedence note on `IngestionComposition`'s wiring of this type for
/// why the explicit mapping always wins when the two disagree. This type only ever runs for a message
/// `AccountMapper` left in the shared "unassigned" inbox (no mapping exists yet), so it can never override
/// an explicit, user-confirmed mapping.
///
/// TRAPS this exists to handle (see call site for the balance-safety argument):
///  1. Same last-4 at DIFFERENT banks — scoped by `Institution` so a "****1234" at Bank Muscat never
///     matches a same-account-tail card at Alizz.
///  2. Same last-4 at the SAME bank — genuinely ambiguous. Returns `nil`, never a guess: more than one
///     candidate after scoping means the message stays unattributed (routed to the unassigned inbox /
///     review), exactly like today's "sender not yet mapped" behavior.
enum AccountReferenceAttributor {

    /// Only a labelled account/card identifier can move an inbox transaction. Unsupported
    /// institutions, unknown senders on shared rails, and payment references stay in the inbox.
    static func attribute(result: ParseResult, accounts: [Account]) -> Account? {
        let institution = Institution.resolve(bankId: result.bankId)
        let labels: String
        switch institution {
        case .bankMuscat, .meethaq:
            labels = #"\b(?:a/c|account|card)\s+([0-9Xx*#]+)(?![\w*#])"#
        case .bankNizwa:
            labels = #"(?:حساب(?:ك)? رقم|\bA/C|\bcard)\s+([0-9Xx*#]+)(?![\w*#])"#
        default:
            return nil
        }
        guard let token = TemplateRegex.firstGroup(in: result.rawMessage, pattern: labels),
              let parsed = result.accountRef.value else { return nil }
        let trailing = Account.trailingDigits(token)
        guard trailing.count >= 4 else { return nil }
        let reference = String(trailing.suffix(4))
        guard reference == Account.trailingDigits(TemplateRegex.normalize(parsed)).suffix(4) else { return nil }
        // Some Arabic alerts print a three-digit tail first and a five-digit prefix last.
        // Those masked strings do not supply four trustworthy trailing account digits.
        if institution == .bankNizwa,
           TemplateRegex.contains(token, pattern: #"^[0-9]{1,3}[Xx*#]+[0-9]{5}$"#) { return nil }
        return attribute(institution: institution, accountRef: reference, accounts: accounts)
    }

    /// Returns the single account whose stored last-4/IBAN-tail matches `accountRef`, scoped to
    /// `institution`. `nil` (never a guess) when:
    ///   - `institution` didn't resolve (`.unknown`/`.other`) — can't safely scope by bank.
    ///   - `accountRef` is nil/blank.
    ///   - zero accounts match.
    ///   - more than one account matches (trap 2 — same last-4, same bank).
    ///
    /// Archived accounts are excluded — matching a message to a closed/hidden account would be a worse
    /// outcome than leaving it unattributed.
    static func attribute(institution: Institution, accountRef: String?, accounts: [Account]) -> Account? {
        guard institution != .unknown, institution != .other else { return nil }
        guard let accountRef, !accountRef.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        // Defensively fold Arabic-Indic/Persian/full-width digits to Latin here too (the SAME fold
        // `TemplateRegex.normalize` already applies to raw message text before template extraction runs,
        // so `accountRef` is normally already Latin-only by the time it gets here) — this makes the match
        // correct even for a caller that hands in a not-yet-normalized reference. Idempotent: a no-op on
        // already-normalized text.
        let normalizedRef = TemplateRegex.normalize(accountRef)
        let candidates = accounts.filter { account in
            !account.isArchived
                && Institution.resolve(accountBankName: account.bankName) == institution
                && account.referenceMatches(normalizedRef)
        }
        return candidates.count == 1 ? candidates.first : nil
    }
}
