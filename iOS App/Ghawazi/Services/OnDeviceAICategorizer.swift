// Bridges the AI categorization assist to Apple's on-device model (FoundationModels).
//
// Mirrors `OnDeviceAIExtractor.swift` exactly: isolated behind `#if canImport(FoundationModels)` so the
// rest of the app needs no conditional compilation, and where the SDK/device has no FoundationModels
// support `suggest` returns nil and the assist is a no-op. Only the merchant name and the candidate
// category names are sent to the **on-device** model — nothing leaves the device.
//
// The model is asked only to PICK A NUMBER from a list the app built; it never returns an id, a name, or
// any other free-form value that could name a category the app doesn't have. Everything else — the
// direction filter, the number → `Category` mapping, the confidence mapping — is the app's own
// deterministic code, so the model cannot produce an invalid suggestion.
import Foundation

enum OnDeviceCategorySuggester {

    /// Pick one of `categories` for a transaction at `merchant`, or `nil` for "no useful suggestion".
    ///
    /// `direction` narrows the candidate list before the model ever sees it (see `candidates`), which is
    /// how this honours the `AIClient.suggestCategory` contract that "a debit never gets an income
    /// category" — the wrong-direction categories are not on the list to be picked.
    static func suggest(
        merchant: String,
        direction: TransactionDirection?,
        from categories: [Category]
    ) async -> CategorySuggestion? {
        let merchant = merchant.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !merchant.isEmpty else { return nil }
        let candidates = candidates(for: direction, from: categories)
        guard !candidates.isEmpty else { return nil }

        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            return await FoundationModelsCategorization.run(
                merchant: merchant, direction: direction, candidates: candidates
            )
        }
        #endif
        return nil
    }

    // MARK: - Pure helpers (testable without a device in any particular model state)

    /// The candidate categories a transaction in `direction` may be assigned, in the caller's order.
    ///
    /// A debit is spending, so it may take an `.expense` or a `.transfer` category; a credit is money in,
    /// so `.income` or `.transfer`; an explicit `.transfer` takes `.transfer` only. An unknown direction
    /// (`nil` — the parse didn't recover one) can't be narrowed, so every category stays a candidate and
    /// the model decides, exactly as the cloud path does.
    static func candidates(for direction: TransactionDirection?, from categories: [Category]) -> [Category] {
        guard let direction else { return categories }
        let allowed: Set<CategoryDirection>
        switch direction {
        case .debit:    allowed = [.expense, .transfer]
        case .credit:   allowed = [.income, .transfer]
        case .transfer: allowed = [.transfer]
        }
        return categories.filter { allowed.contains($0.direction) }
    }

    /// The numbered list the model picks from. 1-based so "0" is an unambiguous "none of these" —
    /// a plain `0`/empty reply can't be mistaken for a real choice the way index 0 could.
    static func numberedList(_ candidates: [Category]) -> String {
        candidates.enumerated()
            .map { "\($0.offset + 1). \($0.element.nameEn)" }
            .joined(separator: "\n")
    }

    /// Resolve the model's reply into a suggestion, or `nil` when it named nothing valid.
    ///
    /// Strict by construction: the number must parse, must be within the list we actually sent, and "0"
    /// (the explicit "none fit") returns `nil` so the deterministic categorization stands. This is the
    /// on-device counterpart of `CloudAIClient`'s "reject an id not in the candidate catalog" check.
    static func resolve(
        number: String, confidenceLabel: String, candidates: [Category]
    ) -> CategorySuggestion? {
        let trimmed = number.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let index = Int(trimmed), index >= 1, index <= candidates.count else { return nil }
        return CategorySuggestion(
            categoryId: candidates[index - 1].id,
            confidence: confidence(confidenceLabel)
        )
    }

    /// Map the model's coarse confidence label onto a `Confidence`. Mirrors `CloudAIClient.confidence`
    /// (and the server's `validConfidence`) so the two AI tiers band identically; an unrecognised label
    /// is treated as low, which routes the transaction to review rather than trusting a malformed reply.
    static func confidence(_ label: String) -> Confidence {
        switch label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "high":   return .high
        case "medium": return .medium
        default:       return .low
        }
    }
}

#if canImport(FoundationModels)
import FoundationModels

/// The guided-generation schema the on-device model fills. Strings only — the app converts them, matching
/// `TransactionDraft` in `OnDeviceAIExtractor.swift`.
@available(iOS 26.0, *)
@Generable
private struct CategoryDraft {
    @Guide(description: "The number of the single best matching category from the list. Use 0 if none fit.")
    var categoryNumber: String
    @Guide(description: "How confident you are in that choice: 'high', 'medium', or 'low'.")
    var confidence: String
}

@available(iOS 26.0, *)
private enum FoundationModelsCategorization {

    /// Bound the generation so a stalled or cold model can't hang ingestion. Shorter than the extractor's
    /// 12 s budget on purpose: extraction runs only when regex already failed, but categorization runs on
    /// EVERY parse whose category is still low-confidence, so its worst case is paid far more often — and
    /// falling through to cloud (or to "uncategorized", which the user can fix in review) costs little.
    private static let timeoutNanoseconds: UInt64 = 8_000_000_000

    static func run(
        merchant: String, direction: TransactionDirection?, candidates: [Category]
    ) async -> CategorySuggestion? {
        guard case .available = SystemLanguageModel.default.availability else { return nil }
        // Use the shared strict instruction (AIContract) — the same one the server's `ai-categorize`
        // function sends — so the on-device prompt and the cross-platform AI contract can never drift.
        let session = LanguageModelSession(instructions: AIContract.categorizeSystem)
        let prompt = Self.prompt(merchant: merchant, direction: direction, candidates: candidates)
        let draft: CategoryDraft? = await withTaskGroup(of: CategoryDraft?.self) { group in
            group.addTask { try? await session.respond(to: prompt, generating: CategoryDraft.self).content }
            group.addTask { try? await Task.sleep(nanoseconds: timeoutNanoseconds); return CategoryDraft?.none }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let draft else { return nil }
        return OnDeviceCategorySuggester.resolve(
            number: draft.categoryNumber, confidenceLabel: draft.confidence, candidates: candidates
        )
    }

    private static func prompt(
        merchant: String, direction: TransactionDirection?, candidates: [Category]
    ) -> String {
        var lines = ["Merchant: \(merchant)"]
        if let direction { lines.append("Direction: \(direction.rawValue)") }
        lines.append("Categories:")
        lines.append(OnDeviceCategorySuggester.numberedList(candidates))
        lines.append("Reply with the number of the best matching category, or 0 if none fit.")
        return lines.joined(separator: "\n")
    }
}
#endif
