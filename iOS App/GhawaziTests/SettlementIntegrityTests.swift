import XCTest
@testable import Ghawazi

@MainActor
final class SettlementIntegrityTests: XCTestCase {
    private let account = UUID()
    private let refusal = "Card ending 1234 at BKG*SAMPLE at Booking.c on 04/10/2026 declined due to insufficient funds in A/C ending 321. Available balance: OMR 16.006."
    private let bill = "Dear customer, your bill for 12345678, has been issued. Your total amount due is OMR 45.649 on 24/10/26. You can check and pay your bill."

    func testDeclineAndIssuedBillCannotBecomeSettledMovement() async throws {
        let parser = ParsingEngine(templates: [])
        for (text, status) in [(refusal, TransactionStatus.declined), (bill, .unpaid)] {
            let parsed = try await parser.parse(rawMessage: text, senderId: nil, source: .manual)
            XCTAssertEqual(parsed?.status, status)
            XCTAssertNil(parsed?.amount.value)
            XCTAssertNil(parsed?.direction.value)
        }
    }

    func testSuccessfulReceiptAndHistoricalRefusalDoNotTriggerGuard() {
        XCTAssertNil(SettlementEvidence.nonMovementStatus(in: "Payment received successfully for OMR 18.640. Your bill has been issued previously. Amount due is zero."))
        XCTAssertNil(SettlementEvidence.nonMovementStatus(in: "Card ending 1234 used successfully for OMR 5.000. Contact support if your previous transaction was declined."))
        XCTAssertNil(SettlementEvidence.nonMovementStatus(in: "Transaction OMR 3.000 approved at Shop. Your transaction yesterday was declined."))
        XCTAssertEqual(SettlementEvidence.nonMovementStatus(in: bill + " Payment received last month."), .unpaid)
        XCTAssertEqual(SettlementEvidence.nonMovementStatus(in: "تم رفض عملية بطاقة بسبب عدم كفاية الرصيد"), .declined)
    }

    func testWaterReminderIsUnpaidAndSuccessfulBankDebitIsRecognized() {
        let reminder = "عزيزي المشترك، نذكركم بسداد مستحقات المياه للحساب: (112233) بإجمالي: OMR 26.500. يرجى تجاهل الرسالة في حالة السداد."
        let paid = "تم خصم ر.ع 26.500 من حسابك رقم WATER UTILITY في 03-DEC , 09:10:00 الرصيد المتوفر هو 80.250 ر.ع"
        XCTAssertEqual(SettlementEvidence.nonMovementStatus(in: reminder), .unpaid)
        XCTAssertNil(SettlementEvidence.nonMovementStatus(in: paid))
        XCTAssertFalse(SettlementEvidence.isAdvisoryAlert(paid, source: .shortcutsSMS))
    }

    func testProviderSMSAndExplicitHoldReleaseNeverReachMoneyExtraction() async throws {
        let parser = ParsingEngine(templates: [])
        let provider = [
            "Marhaba, your payment of 1.250 OMR is submitted successfully.\nUse My Vodafone App: https://ww.vodafone.om/billing",
            "Dear AWASR Customer,\nYour payment of OMR 19.250 for account number 123456 was successfully received.",
            "Thank you for your payment of RO 12.750 for 123456, account number 654321. Use the Ooredoo Oman App.",
            "Ooredoo\nThank you for choosing a 4 OMR addon from Ooredoo! For more: https://app.ooredoo.om/usage"
        ]
        let hold = "OMR 0.100 was used from your Debit Card of a/c 0301XXXXXXXX4455 at SAMPLE *TEMPORARY HOLD has been reversed. New Available Balance is OMR 10.000."
        for (index, raw) in provider.enumerated() {
            let result = try await parser.parse(rawMessage: raw, senderId: nil, source: .shortcutsSMS)
            if index < 3 {
                XCTAssertNotNil(result?.amount.value)
                XCTAssertNil(result?.direction.value)
                XCTAssertTrue(result?.missingFields.contains(.direction) == true)
            } else {
                XCTAssertNil(result)
            }
        }
        let release = try await parser.parse(rawMessage: hold, senderId: nil, source: .shortcutsSMS)
        XCTAssertNil(release)
        XCTAssertNil(SettlementEvidence.providerReceipt(provider[1], source: .receiptScan))
        let refund = "OMR 0.100 was used from your Debit Card of a/c 0301XXXXXXXX4455 at SAMPLE STORE has been reversed. New Available Balance is OMR 10.000."
        XCTAssertFalse(SettlementEvidence.isAdvisoryAlert(refund, source: .shortcutsSMS))
    }

    func testProviderReceiptAndBankAlertProduceOneMovementInEitherOrder() async throws {
        let bank = "Card of a/c 0301XXXXXXXX4455 used for OMR 12.750 at OOREDOO on 02 DEC 2026 16:24. Avl Bal OMR 80.100."
        let receipt = "Thank you for your payment of RO 12.750 for 123456, account number 654321. Use the Ooredoo Oman App."
        for texts in [[bank, receipt], [receipt, bank]] {
            for single in [true, false] {
                let repo = InMemoryTransactionRepository()
                let account = self.account
                let service = IngestionService(parser: ParsingEngine(templates: [BankMuscatTemplate()]),
                                               repository: repo, resolveAccountId: { _ in account })
                if single {
                    for text in texts { _ = try await service.ingest(rawMessage: text) }
                } else {
                    _ = try await service.ingest(messages: texts, senderId: nil, source: .shortcutsSMS)
                }
                let rows = try await repo.fetchAll()
                XCTAssertEqual(rows.map(\.rawMessage), [bank])
            }
        }
    }

    func testProviderReceiptCannotBePromotedToPostedMovement() async throws {
        let raw = "Thank you for your payment of RO 12.750 for 123456, account number 654321. Use the Ooredoo Oman App."
        let parser = ParsingEngine(templates: [])
        let result = try await parser.parse(rawMessage: raw, senderId: nil, source: .shortcutsSMS)
        let pending = PendingParse(parseResult: try XCTUnwrap(result), source: .shortcutsSMS)
        let repo = InMemoryTransactionRepository()
        let account = self.account
        let service = IngestionService(parser: parser, repository: repo, resolveAccountId: { _ in account })
        let completion = try await service.completeStaged(pending, direction: .debit)
        XCTAssertNil(completion)
        let count = try await repo.fetchAll().count
        XCTAssertEqual(count, 0)
    }

    func testHistoricalCorrectionPreservesEvidenceAndIsIdempotent() async throws {
        let repo = InMemoryTransactionRepository()
        let original = Transaction(accountId: account, amount: Money(amountMinor: 16006, currency: .omr), direction: .debit, date: Date(), rawMessage: refusal)
        try await repo.insert(original)
        let service = LedgerIntegrityService(repository: repo)
        let proposals = try await service.settlementProposals()
        XCTAssertEqual(proposals.count, 1)
        try await service.apply(proposals[0])
        try await service.apply(proposals[0])
        let fetched = try await repo.fetch(id: original.id)
        let corrected = try XCTUnwrap(fetched)
        XCTAssertEqual(corrected.id, original.id)
        XCTAssertEqual(corrected.rawMessage, refusal)
        XCTAssertEqual(corrected.amount, original.amount, "Imported evidence survives; no attempted charge is invented")
        XCTAssertEqual(corrected.status, .declined)
        XCTAssertEqual(corrected.signedAmountMinor, 0)
        XCTAssertTrue(corrected.hasUnconfirmedAttemptAmount)
        XCTAssertFalse(TransactionShareText.make(for: corrected, accountName: nil).contains("16.006"))
        let remaining = try await service.settlementProposals()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testPendingBillAffectsNeitherBalanceNorSpendingAndRoundTrips() throws {
        let transaction = Transaction(accountId: account, amount: Money(amountMinor: 45649, currency: .omr), direction: .debit, date: Date(), status: .unpaid)
        let bank = Account(id: account, name: "Synthetic", type: .debit, currency: .omr)
        XCTAssertEqual(BalanceService().balance(for: .combinedAll, accounts: [bank], transactions: [transaction]).amount(in: .omr).amountMinor, 0)
        XCTAssertEqual(BalanceService().availableBalance(for: bank, transactions: [transaction]).available.amountMinor, 0, "An issued invoice is not a card authorization hold")
        XCTAssertTrue(ReportingService().spendingCurrencies(in: [transaction]).isEmpty)
        XCTAssertEqual(try JSONDecoder().decode(Transaction.self, from: JSONEncoder().encode(transaction)).status, .unpaid)
    }

    func testTransferCorrectionRetainsSignedMovementAndDoesNotTouchSameAmountExpense() async throws {
        let repo = InMemoryTransactionRepository()
        let transfer = Transaction(accountId: account, amount: Money(amountMinor: 450000, currency: .omr), direction: .debit, date: Date())
        let expense = Transaction(accountId: account, amount: transfer.amount, direction: .debit, date: transfer.date)
        try await repo.insert(transfer); try await repo.insert(expense)
        try await LedgerIntegrityService(repository: repo).confirmInternalTransfer(id: transfer.id)
        let fetched = try await repo.fetch(id: transfer.id)
        let corrected = try XCTUnwrap(fetched)
        XCTAssertTrue(corrected.excludedFromReports)
        XCTAssertEqual(corrected.signedAmountMinor, -450000)
        let untouched = try await repo.fetch(id: expense.id)
        XCTAssertEqual(untouched, expense)
    }

    func testQueueCountsWholeBacklogAndPagesPastSnoozedRows() async throws {
        let repo = InMemoryTransactionRepository()
        for index in 0..<122 {
            try await repo.insert(Transaction(accountId: account, amount: Money(amountMinor: 1000, currency: .omr), direction: .debit, date: Date(timeIntervalSince1970: Double(index)), confidence: .low))
        }
        let model = ReviewQueueViewModel(repository: repo, accounts: [], pageSize: 50)
        await model.load()
        XCTAssertEqual(model.pendingCount, 122)
        XCTAssertEqual(model.rows.count, 50)
        XCTAssertEqual(model.remainingCount, 72)
        model.skip(id: try XCTUnwrap(model.rows.first).id)
        await model.load()
        XCTAssertEqual(model.pendingCount, 121)
        XCTAssertEqual(model.rows.count, 50)
        XCTAssertEqual(model.remainingCount, 71)
        await model.confirmAll()
        XCTAssertEqual(model.pendingCount, 0)
        let count = try await repo.count(query: TransactionQuery(maxConfidenceLevel: .low))
        XCTAssertEqual(count, 1, "Snoozed row is preserved")
    }
}
