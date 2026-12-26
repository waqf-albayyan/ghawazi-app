// Deterministic settlement evidence prevents advisory extraction from turning attempts/bills into money movements.
import Foundation

public enum SettlementEvidence {
    public static func nonMovementStatus(in raw: String) -> TransactionStatus? {
        let text = TemplateRegex.foldArabicForMatch(TemplateRegex.normalize(raw))
        // Match the event's own refusal sentence, not an unrelated footer or historical reference.
        let refusal = #"^\s*(?:card\b(?:(?!\b(?:used successfully|approved|successful)\b)[^\n]){0,180}\bdeclined\s+due\s+to\b|(?:your\s+)?transaction\s+(?:was|has been)\s+declined\b|تم\s+رفض\s+(?:معامله|معاملة|عمليه|عملية|طلب|بطاقه|بطاقة))"#
        if TemplateRegex.contains(text, pattern: refusal, alreadyNormalized: true) {
            return .declined
        }
        let issued = TemplateRegex.contains(text, pattern: #"\byour\s+bill\b[^\n.]{0,100}\bhas\s+been\s+issued\b(?!\s+(?:previously|last))|تم\s+اصدار\s+فاتور"#, alreadyNormalized: true)
        let due = TemplateRegex.contains(text, pattern: #"\b(?:total\s+)?amount\s+due\b|المبلغ\s+المستحق"#, alreadyNormalized: true)
        let paid = TemplateRegex.contains(text, pattern: #"\b(?:this\s+bill\s+(?:is|has been)\s+paid|your\s+bill\s+(?:is|has been)\s+paid|payment\s+(?:received|successful)\s+for\s+(?:this|your)\s+bill)\b|تم\s+سداد\s+(?:هذه|فاتورتك)"#, alreadyNormalized: true)
        let waterReminder = TemplateRegex.contains(
            text, pattern: #"^\s*(?:عزيزي المشترك[،,]\s*)?نذكركم بسداد مستحقات المياه\s+للحساب\b"#,
            alreadyNormalized: true
        )
        if (issued && due || waterReminder) && !paid { return .unpaid }
        return nil
    }

    /// These passive alerts describe a hold release or a plan activation instead of a posted movement.
    static func isAdvisoryAlert(_ raw: String, source: ImportSource) -> Bool {
        let text = TemplateRegex.normalize(raw)
        let holdRelease = #"^\s*OMR\s+[\d,.]+\s+was used from your (?:debit|credit) card\b[^\n]{0,200}\bat\s+[^\n.]{0,70}\btemporary hold\s+has been reversed[.!]?\s+new available balance\b"#
        if TemplateRegex.contains(text, pattern: holdRelease, alreadyNormalized: true) { return true }
        return source == .shortcutsSMS && TemplateRegex.contains(
            text,
            pattern: #"(?is)^\s*(?:ooredoo\s+)?thank you for choosing[\s\S]{0,480}https://app\.ooredoo\.om/"#,
            alreadyNormalized: true
        )
    }

    /// Keep known provider receipts as evidence in Review. The receipt proves a payment to the
    /// provider, while the bank alert proves a movement on an account. Avoid an order-dependent
    /// duplicate by withholding direction until the user checks the corresponding bank ledger.
    static func providerReceipt(_ raw: String, source: ImportSource) -> (name: String, amount: Money)? {
        guard source == .shortcutsSMS else { return nil }
        let text = TemplateRegex.normalize(raw)
        let formats = [
            ("Vodafone", #"(?is)^\s*marhaba,\s+your payment of \#(TemplateRegex.amountBody) OMR is submitted successfully\.[\s\S]{0,160}https://(?:w{2,3}\.)?vodafone\.om/billing\b"#),
            ("Awasr", #"(?is)^\s*dear awasr customer,?\s+your payment of OMR \#(TemplateRegex.amountBody) for account number\b[^.!?]{1,130}\bwas successfully received\b"#),
            ("Ooredoo", #"(?is)^\s*thank you for your payment of RO \#(TemplateRegex.amountBody) for[\s\S]{0,480}(?:https://app\.ooredoo\.om/|\booredoo oman app\b)"#)
        ]
        for (name, pattern) in formats {
            if let amount = TemplateRegex.money(in: text, pattern: pattern, currency: .omr, alreadyNormalized: true) {
                return (name, amount)
            }
        }
        return nil
    }

    /// Preserve the historical row and source; settlement corrections never invent an attempted amount.
    public static func corrected(_ transaction: Transaction) -> Transaction {
        guard let raw = transaction.rawMessage,
              let status = nonMovementStatus(in: raw), transaction.status != status else { return transaction }
        var copy = transaction
        copy.status = status
        copy.confidence = .low
        copy.fieldProvenance = (copy.fieldProvenance ?? [:]).merging(
            ["status": FieldProvenanceEntry(source: "user", score: 1)], uniquingKeysWith: { _, new in new })
        return copy
    }
}
