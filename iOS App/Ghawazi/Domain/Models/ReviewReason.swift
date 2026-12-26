// A short, human-readable explanation of WHY a transaction is in review — derived, never stored.
import Foundation

/// Computes a one-line reason a parsed transaction needs a look, from data already on the stored
/// `Transaction` (plus its account's currency). It is **derived**, so it never drifts out of sync with
/// the confidence and needs no persistence/migration. Returns `nil` for a fully trusted (high-confidence)
/// transaction, mirroring the "quiet by default" contract used by `ConfidenceBadge`/`StatusPill`.
///
/// This is the *coarse* reason available from the persisted row. The richer "AI disagreed on the date"
/// reasons live only on the transient `ParseResult` at ingestion time and are out of scope here.
enum ReviewReason {

    /// A short reason string, or `nil` when nothing needs flagging.
    /// - Parameters:
    ///   - confidence: the transaction's overall confidence.
    ///   - amountCurrency: the currency the amount was parsed in.
    ///   - accountCurrency: the owning account's currency, if known.
    ///   - needsDeclineConfirmation: true when the source message read like it might describe a
    ///     DECLINED/FAILED attempt somewhere outside the parsed transaction clause
    ///     (`ParseResult.needsDeclineConfirmation`, set by the layered heuristic's `KeywordLayer` — FIX
    ///     7(b)). Pass `reviewItem.parseResult.needsDeclineConfirmation` at any call site that still has
    ///     the originating `ReviewItem` in hand. Takes priority over the confidence-based reasons below:
    ///     `IngestionService.storeAndClassify` routes such a parse to review regardless of confidence
    ///     (deliberately leaving `transaction.confidence` untouched), so a clean/high-confidence parse of
    ///     an ambiguous decline message still needs the user's eyes, and confidence alone would say
    ///     nothing is wrong.
    ///
    ///     Cross-file note: neither `Transaction` nor the transaction store persists this flag past
    ///     ingestion today — the `ReviewItem` `IngestionService` builds is never saved — so a call site
    ///     that only has a `Transaction` fetched back out of the store (as `ReviewQueueView` and
    ///     `TransactionDetailView` do) has no `true` to pass here yet. This parameter is ready the moment
    ///     that persistence gap is closed (reported separately; out of this file's ownership).
    static func text(confidence: Confidence, amountCurrency: Currency, accountCurrency: Currency?,
                      needsDeclineConfirmation: Bool = false) -> String? {
        if needsDeclineConfirmation {
            return String(
                localized: "review.reason.declineConfirmation",
                defaultValue: "This message may describe a declined or failed transaction — please confirm it actually happened before it's recorded."
            )
        }
        if confidence.level == .high { return nil }

        // A currency that differs from the account's home currency (or from the user's home currency when
        // the account is unknown) is the most actionable reason — an FX amount can be mis-scaled, so the
        // user verifies it. DOM-18: compare the *full* currency (code + minor-unit scale), not just the
        // code — a same-code amount with a mis-derived scale (the ACC-18 1000x hazard) must still flag.
        // The fallback home comes from the user's HomeCurrency, not a hardcoded OMR, so a USD-home user
        // doesn't get a spurious "unusual currency (USD)" hint on low-confidence rows.
        let home = accountCurrency ?? HomeCurrency.current()
        if amountCurrency != home {
            return "Unusual currency (\(amountCurrency.code)) — please verify the amount."
        }

        switch confidence.level {
        case .low:    return "Imported with low confidence — please check the date and details."
        case .medium: return "Imported with medium confidence — tap to inspect."
        case .high:   return nil
        }
    }

    /// Convenience over a stored `Transaction` + its `Account`.
    static func text(for transaction: Transaction, account: Account?,
                      needsDeclineConfirmation: Bool = false) -> String? {
        text(confidence: transaction.confidence,
             amountCurrency: transaction.amount.currency,
             accountCurrency: account?.currency,
             needsDeclineConfirmation: needsDeclineConfirmation)
    }

    // MARK: - LP-5: review-row focus

    /// Priority order for "which one field should the review row draw the eye to" — a missing institution
    /// routes to the account-mapping picker (spec §5: "this is also what the Stage-17 account attention
    /// badge keys off — reuse it, do not build a second surface"), then direction (a bare debit/credit
    /// toggle), then amount, then date — the two fields a staged `PendingParse` is ever actually missing —
    /// then the remaining, non-blocking fields (a low-confidence but already-complete transaction may still
    /// carry a weak accountRef/balance/merchant worth a glance).
    static let focusPriority: [ParsedFieldKind] = [.institution, .direction, .amount, .date, .accountRef, .balance, .merchant]

    /// The single field a review row should focus, given the set the parse could not recover. `nil` when
    /// nothing is missing (nothing to focus).
    static func focusField(missingFields: Set<ParsedFieldKind>) -> ParsedFieldKind? {
        focusPriority.first { missingFields.contains($0) }
    }

    /// A short, localized "missing X" label for the review row, or `nil` when nothing is missing.
    /// Resolves through `ParsedFieldKind.localizationKey` (`parse.missing.<kind>`) — the catalog entries
    /// every case must carry (spec §2.2; `scripts/check-localization.sh` is a hard CI gate on parity).
    static func focusLabel(missingFields: Set<ParsedFieldKind>) -> String? {
        guard let field = focusField(missingFields: missingFields) else { return nil }
        return String(localized: String.LocalizationValue(field.localizationKey))
    }

    /// The weakest-provenance field on an already-stored, complete `Transaction` — the field whose value
    /// came from the least trustworthy source (`salvage` < `positional` < `heuristic`/`ai` < `template` <
    /// `user`), for the detail view's "which field to double-check" hint. Supplementary display data only
    /// (LP-5 design decision B) — never used for banding, which stays `transaction.confidence`. `nil` when
    /// the transaction carries no provenance snapshot (manual entry, legacy row, CSV/OFX import) or every
    /// recorded field is already user-confirmed.
    static func weakestProvenanceField(_ transaction: Transaction) -> (kind: ParsedFieldKind, entry: FieldProvenanceEntry)? {
        guard let provenance = transaction.fieldProvenance, !provenance.isEmpty else { return nil }
        let weakest = provenance
            .compactMap { key, entry -> (ParsedFieldKind, FieldProvenanceEntry)? in
                guard let kind = ParsedFieldKind(rawValue: key), entry.source != FieldProvenanceEntry.userSource else { return nil }
                return (kind, entry)
            }
            .min { $0.1.score < $1.1.score }
        return weakest
    }

    /// Plain, already-localized field-name label, reused from each field's own existing catalog entry
    /// ("Amount", "Merchant", …) rather than minting a parallel set of single-word keys.
    private static func displayName(for kind: ParsedFieldKind) -> String {
        switch kind {
        case .amount:      return String(localized: "Amount")
        case .direction:   return String(localized: "Direction")
        case .date:        return String(localized: "Date")
        case .merchant:    return String(localized: "Merchant")
        case .accountRef:  return String(localized: "Account")
        case .balance:     return String(localized: "Balance")
        case .institution: return String(localized: "Bank")
        }
    }

    /// A short "least certain: X" hint for the detail view's Source section (LP-5 design decision B) —
    /// supplementary display data only, sourced from `Transaction.fieldProvenance`; never a second source
    /// of truth for review-queue banding, which stays exactly `confidence`/`confidence.level`. `nil` when
    /// the transaction carries no provenance snapshot, or every recorded field is already user-confirmed.
    static func weakestProvenanceHint(_ transaction: Transaction) -> String? {
        guard let weakest = weakestProvenanceField(transaction) else { return nil }
        return String(localized: "Least certain: \(displayName(for: weakest.kind))")
    }
}
