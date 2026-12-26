// Bridges the AI extraction fallback to Apple's on-device model (FoundationModels), v0.7.10.
//
// Isolated behind `#if canImport(FoundationModels)` so the rest of the app needs no conditional
// compilation: where the SDK/device has no FoundationModels, `extract` returns nil and the fallback is
// a no-op. The raw SMS is sent only to the **on-device** model — nothing leaves the device. The model
// is asked only to *locate* fields as strings; all money/date/direction parsing is the app's own
// deterministic code (`AIExtraction.fromModel`), so the model can never produce a malformed value.
import Foundation

/// FIX-1 (audit): the real, queryable on-device model capability, hoisted up to the routing decision.
///
/// Before this, `OnDeviceAIClient`'s routing used ONLY `deviceMeetsOSFloor` — `if #available(iOS 26, *)`
/// — as its availability answer. That is an OS-VERSION compile-time gate, not a capability read: an iOS
/// 26 device with Apple Intelligence unsupported (`deviceNotEligible`), switched off in system Settings
/// (`appleIntelligenceNotEnabled`), or with the model still downloading (`modelNotReady`) all satisfied
/// `#available(iOS 26, *)` and so were wrongly routed as "available" — every extraction on them then
/// silently returned `nil` while Settings still claimed on-device AI was supported.
///
/// `#available(iOS 26, *)` is still required (and used below) as the compile-time guard for importing
/// FoundationModels — that part of the audit's ask stays exactly as it was. It just no longer stands in
/// as the availability ANSWER: `current()` queries the real `SystemLanguageModel.default.availability`
/// and maps it onto `OnDeviceModelCapability`, which `OnDeviceAIClient.resolve`/`system` (AIClient.swift)
/// consume instead of a bare `Bool`.
public enum OnDeviceModelCapabilityProbe {
    public static func current() -> OnDeviceModelCapability {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            return OnDeviceModelCapabilityMapping.map(SystemLanguageModel.default.availability)
        }
        #endif
        return .unsupported
    }
}

enum OnDeviceTransactionExtractor {
    static func extract(_ rawMessage: String) async -> AIExtraction? {
        await extract(rawMessage, known: .none)
    }

    /// AI-1: `known` is folded into the prompt as context ("these fields are already confirmed, only fill
    /// in the rest") — but on-device guided generation (`@Generable`) always fills all four fields, so it
    /// cannot narrow the model's OWN output the way the cloud endpoint's structured-output schema does.
    /// The actual "never overwrite a known field" guarantee comes from the caller
    /// (`OnDeviceAIClient.extractTransaction`), which merges `known` back over whatever this returns.
    static func extract(_ rawMessage: String, known: AIContract.AIKnownFields) async -> AIExtraction? {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            return await FoundationModelsExtraction.run(rawMessage, known: known)
        }
        #endif
        return nil
    }
}

#if canImport(FoundationModels)
import FoundationModels

/// FIX-1 (audit): pure mapping from the SDK's `SystemLanguageModel.Availability` onto the app's own
/// `OnDeviceModelCapability` — kept separate from `OnDeviceModelCapabilityProbe.current()` (which reads
/// the LIVE model state) purely so this mapping is directly unit-testable by constructing each
/// `Availability` case, without needing a device/simulator actually in that state.
@available(iOS 26.0, *)
enum OnDeviceModelCapabilityMapping {
    static func map(_ availability: SystemLanguageModel.Availability) -> OnDeviceModelCapability {
        switch availability {
        case .available:
            return .available
        case .unavailable(.modelNotReady):
            return .notReady
        case .unavailable:
            // `.deviceNotEligible`, `.appleIntelligenceNotEnabled`, or any future reason the SDK adds —
            // all "not supported right now", distinct from the transient "still downloading" state above.
            return .unsupported
        @unknown default:
            return .unsupported
        }
    }
}

/// The guided-generation schema the on-device model fills. Strings only — the app converts them.
@available(iOS 26.0, *)
@Generable
private struct TransactionDraft {
    @Guide(description: "The transaction amount exactly as written, e.g. 12.500. Empty if none.")
    var amount: String
    @Guide(description: "'debit' if money left the account, 'credit' if money came in.")
    var direction: String
    @Guide(description: "The date and time exactly as written in the message.")
    var date: String
    @Guide(description: "The merchant or beneficiary name if present, otherwise empty.")
    var merchant: String
}

@available(iOS 26.0, *)
private enum FoundationModelsExtraction {
    static func run(_ message: String, known: AIContract.AIKnownFields = .none) async -> AIExtraction? {
        guard case .available = SystemLanguageModel.default.availability else { return nil }
        // Use the shared strict instruction (AIContract) so the on-device prompt and the cross-platform
        // AI contract can never drift apart. The @Generable schema below mirrors AIContract.extract.
        let session = LanguageModelSession(instructions: AIContract.extractSystemInstruction)
        let prompt = Self.prompt(for: message, known: known)
        // Bound the generation so a stalled/cold model can't hang the background ForwardMessageIntent.
        let draft: TransactionDraft? = await withTaskGroup(of: TransactionDraft?.self) { group in
            group.addTask { try? await session.respond(to: prompt, generating: TransactionDraft.self).content }
            group.addTask { try? await Task.sleep(nanoseconds: 12_000_000_000); return TransactionDraft?.none }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let draft else { return nil }
        // AI-1: merge `known` back over the draft — `known` always wins (it's the trusted deterministic
        // value); the model was only ever asked to fill the gap, but the fixed @Generable schema fills all
        // four fields regardless, so this merge is what makes "never overwrite a known field" hold here.
        return AIExtraction.fromModel(
            known: known,
            replyAmount: draft.amount, replyDirection: draft.direction,
            replyDate: draft.date, replyMerchant: draft.merchant
        )
    }

    /// AI-1: append an "already confirmed / only extract the rest" line when there's anything known, so
    /// the model doesn't waste its guided-generation effort re-deriving a field the caller already has.
    private static func prompt(for message: String, known: AIContract.AIKnownFields) -> String {
        let base = "Extract the transaction fields from this bank message:\n\(message)"
        guard !known.isEmpty else { return base }
        var parts: [String] = []
        if let amount = known.amount { parts.append("amount=\(amount)") }
        if let currency = known.currency { parts.append("currency=\(currency)") }
        if let direction = known.direction { parts.append("direction=\(direction)") }
        if let date = known.date { parts.append("date=\(date)") }
        if let merchant = known.merchant { parts.append("merchant=\(merchant)") }
        return base + "\nAlready confirmed, do not restate or contradict: \(parts.joined(separator: ", "))."
    }
}
#endif
