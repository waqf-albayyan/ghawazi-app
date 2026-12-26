// Seed data powering SwiftUI previews and development builds (no real user data).
import SwiftUI

/// Static sample accounts, categories, and transactions for previews and dev builds.
///
/// IDs are deterministic so preview state is stable across rebuilds.
/// Amounts are in OMR (3-decimal baisa). The set covers mixed directions,
/// mixed confidence levels, and two accounts — enough to exercise every UI surface.
enum SampleData {

    // MARK: - Account IDs (stable across previews)

    static let bankMuscatDebitId = UUID(uuidString: "A0000001-0000-0000-0000-000000000001")!
    static let alizzCreditId     = UUID(uuidString: "A0000001-0000-0000-0000-000000000002")!
    static let cashWalletId      = UUID(uuidString: "A0000001-0000-0000-0000-000000000003")!

    // MARK: - Category IDs

    // The frozen canonical tree (v0.0.2). Keep ids/directions in lockstep with docs/categories.md
    // and server/supabase/seed/seed.sql — an id or direction change is a data migration.
    static let catFoodId           = UUID(uuidString: "A0000002-0000-0000-0000-000000000001")!
    static let catGroceryId        = UUID(uuidString: "A0000002-0000-0000-0000-000000000002")!
    static let catTransportId      = UUID(uuidString: "A0000002-0000-0000-0000-000000000003")!
    static let catSalaryId         = UUID(uuidString: "A0000002-0000-0000-0000-000000000004")!
    static let catShoppingId       = UUID(uuidString: "A0000002-0000-0000-0000-000000000005")!
    static let catMedicalId        = UUID(uuidString: "A0000002-0000-0000-0000-000000000006")!
    static let catHousingId        = UUID(uuidString: "A0000002-0000-0000-0000-000000000007")!
    static let catElectricityId    = UUID(uuidString: "A0000002-0000-0000-0000-000000000008")!
    static let catPhoneId          = UUID(uuidString: "A0000002-0000-0000-0000-000000000009")!
    static let catInternetId       = UUID(uuidString: "A0000002-0000-0000-0000-000000000010")!
    static let catTravelId         = UUID(uuidString: "A0000002-0000-0000-0000-000000000011")!
    static let catEntertainmentId  = UUID(uuidString: "A0000002-0000-0000-0000-000000000012")!
    static let catFitnessId        = UUID(uuidString: "A0000002-0000-0000-0000-000000000013")!
    static let catEducationId      = UUID(uuidString: "A0000002-0000-0000-0000-000000000014")!
    static let catReimbursementId  = UUID(uuidString: "A0000002-0000-0000-0000-000000000015")!
    static let catInvestmentId     = UUID(uuidString: "A0000002-0000-0000-0000-000000000016")!
    static let catLoansId          = UUID(uuidString: "A0000002-0000-0000-0000-000000000017")!
    static let catATMId            = UUID(uuidString: "A0000002-0000-0000-0000-000000000018")!

    // MARK: - Accounts

    static let accounts: [Account] = [
        Account(
            id: bankMuscatDebitId,
            name: "Bank Muscat Current",
            bankName: "Bank Muscat",
            type: .debit,
            currency: .omr
        ),
        Account(
            id: alizzCreditId,
            name: "Alizz Credit Card",
            bankName: "Alizz Islamic Bank",
            type: .credit,
            currency: .omr
        ),
        Account(
            id: cashWalletId,
            name: "Cash Wallet",
            bankName: nil,        // cash has no institution
            type: .cash,
            currency: .omr
        ),
    ]

    // MARK: - Categories

    /// The frozen canonical category tree (v0.0.2). Mirror of docs/categories.md — flat (no
    /// subcategories yet). Used by previews/dev builds and injected into the category picker until a
    /// real category store exists.
    static let categories: [Category] = [
        Category(id: catFoodId,          nameEn: "Food & Drink",   nameAr: "مأكل ومشرب", direction: .expense),
        Category(id: catGroceryId,       nameEn: "Grocery",        nameAr: "بقالة",       direction: .expense),
        Category(id: catTransportId,     nameEn: "Transportation", nameAr: "مواصلات",     direction: .expense),
        Category(id: catSalaryId,        nameEn: "Salaries",       nameAr: "رواتب",       direction: .income),
        Category(id: catShoppingId,      nameEn: "Shopping",       nameAr: "تسوق",        direction: .expense),
        Category(id: catMedicalId,       nameEn: "Medical",        nameAr: "طبي",         direction: .expense),
        Category(id: catHousingId,       nameEn: "Housing",        nameAr: "سكن",         direction: .expense),
        Category(id: catElectricityId,   nameEn: "Electricity",    nameAr: "كهرباء",      direction: .expense),
        Category(id: catPhoneId,         nameEn: "Phone",          nameAr: "هاتف",        direction: .expense),
        Category(id: catInternetId,      nameEn: "Internet",       nameAr: "إنترنت",      direction: .expense),
        Category(id: catTravelId,        nameEn: "Travel",         nameAr: "سفر",         direction: .expense),
        Category(id: catEntertainmentId, nameEn: "Entertainment",  nameAr: "ترفيه",       direction: .expense),
        Category(id: catFitnessId,       nameEn: "Fitness",        nameAr: "لياقة",       direction: .expense),
        Category(id: catEducationId,     nameEn: "Education",      nameAr: "تعليم",       direction: .expense),
        Category(id: catReimbursementId, nameEn: "Reimbursement",  nameAr: "استرداد",     direction: .income),
        Category(id: catInvestmentId,    nameEn: "Investment",     nameAr: "استثمار",     direction: .transfer),
        Category(id: catLoansId,         nameEn: "Loans",          nameAr: "قروض",        direction: .transfer),
        Category(id: catATMId,           nameEn: "ATM",            nameAr: "صراف آلي",    direction: .transfer),
    ]

    // MARK: - Transactions

    static let transactions: [Transaction] = {
        let cal = Calendar.current
        let now = Date()
        func ago(_ days: Int) -> Date { cal.date(byAdding: .day, value: -days, to: now)! }
        let omr = Currency.omr

        return [
            // Salary credit — high confidence, triggers no review
            Transaction(
                id: UUID(uuidString: "A0000003-0000-0000-0000-000000000001")!,
                accountId: bankMuscatDebitId,
                amount: Money(amountMinor: 450_000, currency: omr), // OMR 450.000
                direction: .credit,
                date: ago(1),
                merchantName: "Employer",
                categoryId: catSalaryId,
                confidence: .high
            ),
            // ── Today's spending — so "Spent today" reads a real figure ──
            Transaction(
                id: UUID(uuidString: "A0000003-0000-0000-0000-000000000101")!,
                accountId: bankMuscatDebitId,
                amount: Money(amountMinor: 8_750, currency: omr), // OMR 8.750
                direction: .debit,
                date: ago(0),
                merchantName: "Lulu Hypermarket",
                categoryId: catGroceryId,
                confidence: .high
            ),
            Transaction(
                id: UUID(uuidString: "A0000003-0000-0000-0000-000000000102")!,
                accountId: bankMuscatDebitId,
                amount: Money(amountMinor: 2_400, currency: omr), // OMR 2.400
                direction: .debit,
                date: ago(0),
                merchantName: "Café Amazon",
                categoryId: catFoodId,
                confidence: .high
            ),
            Transaction(
                id: UUID(uuidString: "A0000003-0000-0000-0000-000000000103")!,
                accountId: bankMuscatDebitId,
                amount: Money(amountMinor: 5_500, currency: omr), // OMR 5.500
                direction: .debit,
                date: ago(0),
                merchantName: "OmanOil",
                categoryId: catTransportId,
                confidence: .high
            ),
            Transaction(
                id: UUID(uuidString: "A0000003-0000-0000-0000-000000000104")!,
                accountId: alizzCreditId,
                amount: Money(amountMinor: 14_900, currency: omr), // OMR 14.900
                direction: .debit,
                date: ago(0),
                merchantName: "Talabat",
                categoryId: catFoodId,
                confidence: .medium
            ),
            // ── A little more recent activity, for a fuller feed ──
            Transaction(
                id: UUID(uuidString: "A0000003-0000-0000-0000-000000000105")!,
                accountId: bankMuscatDebitId,
                amount: Money(amountMinor: 19_500, currency: omr), // OMR 19.500
                direction: .debit,
                date: ago(2),
                merchantName: "Centrepoint",
                categoryId: catShoppingId,
                confidence: .high
            ),
            Transaction(
                id: UUID(uuidString: "A0000003-0000-0000-0000-000000000106")!,
                accountId: bankMuscatDebitId,
                amount: Money(amountMinor: 6_300, currency: omr), // OMR 6.300
                direction: .debit,
                date: ago(4),
                merchantName: "Ooredoo",
                categoryId: catPhoneId,
                confidence: .high
            ),
            // Grocery debit — high confidence
            Transaction(
                id: UUID(uuidString: "A0000003-0000-0000-0000-000000000002")!,
                accountId: bankMuscatDebitId,
                amount: Money(amountMinor: 12_450, currency: omr), // OMR 12.450
                direction: .debit,
                date: ago(3),
                merchantName: "Carrefour",
                categoryId: catGroceryId,
                confidence: .high
            ),
            // Restaurant debit — medium confidence (category uncertain)
            Transaction(
                id: UUID(uuidString: "A0000003-0000-0000-0000-000000000003")!,
                accountId: bankMuscatDebitId,
                amount: Money(amountMinor: 4_200, currency: omr), // OMR 4.200
                direction: .debit,
                date: ago(5),
                merchantName: "Al Reef Restaurant",
                categoryId: catFoodId,
                confidence: .medium
            ),
            // Fuel debit — high confidence
            Transaction(
                id: UUID(uuidString: "A0000003-0000-0000-0000-000000000004")!,
                accountId: bankMuscatDebitId,
                amount: Money(amountMinor: 8_000, currency: omr), // OMR 8.000
                direction: .debit,
                date: ago(7),
                merchantName: "OmanOil",
                categoryId: catTransportId,
                confidence: .high
            ),
            // Unknown merchant — low confidence, surfaces review badge
            Transaction(
                id: UUID(uuidString: "A0000003-0000-0000-0000-000000000005")!,
                accountId: alizzCreditId,
                amount: Money(amountMinor: 23_900, currency: omr), // OMR 23.900
                direction: .debit,
                date: ago(10),
                merchantName: nil,
                categoryId: catShoppingId,
                confidence: .low
            ),
            // Pharmacy debit — high confidence
            Transaction(
                id: UUID(uuidString: "A0000003-0000-0000-0000-000000000006")!,
                accountId: bankMuscatDebitId,
                amount: Money(amountMinor: 3_500, currency: omr), // OMR 3.500
                direction: .debit,
                date: ago(12),
                merchantName: "Life Pharmacy",
                categoryId: catMedicalId,
                confidence: .high
            ),
            // ATM withdrawal — bank→cash transfer (F4/F6): categorized as ATM (a transfer category) so it
            // is not counted as spending in reports/insights.
            Transaction(
                id: UUID(uuidString: "A0000003-0000-0000-0000-000000000007")!,
                accountId: bankMuscatDebitId,
                amount: Money(amountMinor: 50_000, currency: omr), // OMR 50.000
                direction: .debit,
                date: ago(14),
                merchantName: "ATM Withdrawal",
                categoryId: catATMId,
                confidence: .high
            ),
            // Cash on hand from that withdrawal — credit to the cash wallet, so combined-cash is non-zero
            Transaction(
                id: UUID(uuidString: "A0000003-0000-0000-0000-000000000008")!,
                accountId: cashWalletId,
                amount: Money(amountMinor: 50_000, currency: omr), // OMR 50.000
                direction: .credit,
                date: ago(14),
                merchantName: "Cash Withdrawal",
                categoryId: catATMId,
                confidence: .high
            ),
        ].map { tx in
            // Fabricated-data honesty flag: every row this generator produces is sample/demo data, never
            // a real transaction. Set post-hoc (rather than on every literal above) so the flag can never
            // drift out of sync with a newly-added sample row — see `Transaction.isSampleData`.
            var flagged = tx
            flagged.isSampleData = true
            return flagged
        }
    }()

    // MARK: - Liabilities

    /// Sample "what I owe" set: a credit-card outstanding linked to the Alizz card, plus an
    /// installment and a loan — mixed types under a single coherent owed total (all OMR).
    static let liabilities: [Liability] = {
        let cal = Calendar.current
        let now = Date()
        func ahead(_ days: Int) -> Date { cal.date(byAdding: .day, value: days, to: now)! }
        let omr = Currency.omr

        return [
            Liability(
                id: UUID(uuidString: "A0000004-0000-0000-0000-000000000001")!,
                accountId: alizzCreditId,
                name: "Alizz Card Outstanding",
                type: .creditCard,
                totalAmount: Money(amountMinor: 420_000, currency: omr),     // OMR 420.000
                remainingAmount: Money(amountMinor: 420_000, currency: omr),
                dueDate: ahead(12),
                aprBps: 1800,
                minimumPayment: Money(amountMinor: 21_000, currency: omr),
                statementDay: 1,
                dueDay: 25
            ),
            Liability(
                id: UUID(uuidString: "A0000004-0000-0000-0000-000000000002")!,
                name: "MacBook Installment",
                type: .installment,
                totalAmount: Money(amountMinor: 600_000, currency: omr),     // OMR 600.000
                remainingAmount: Money(amountMinor: 350_000, currency: omr), // partly paid
                dueDate: ahead(5),
                aprBps: nil,
                minimumPayment: Money(amountMinor: 50_000, currency: omr),
                termMonths: 12,
                totalRepayable: Money(amountMinor: 600_000, currency: omr)
            ),
            Liability(
                id: UUID(uuidString: "A0000004-0000-0000-0000-000000000003")!,
                name: "Car Loan",
                type: .loan,
                totalAmount: Money(amountMinor: 5_000_000, currency: omr),     // OMR 5000.000
                remainingAmount: Money(amountMinor: 3_200_000, currency: omr),
                dueDate: ahead(20),
                aprBps: 900,
                minimumPayment: Money(amountMinor: 95_000, currency: omr),
                termMonths: 60,
                totalRepayable: Money(amountMinor: 6_200_000, currency: omr)
            ),
        ]
    }()

    // MARK: - Recurring items

    /// Sample subscriptions/bills/income for the recurring screen. Within a 30-day window the due
    /// (debit) total is OMR 26.990 — Netflix + Electricity; salary is income (excluded) and the gym
    /// renews beyond the window (listed, not counted).
    static let recurringItems: [RecurringItem] = {
        let cal = Calendar.current
        let now = Date()
        func ahead(_ days: Int) -> Date { cal.date(byAdding: .day, value: days, to: now)! }
        let omr = Currency.omr

        return [
            RecurringItem(
                id: UUID(uuidString: "A0000005-0000-0000-0000-000000000001")!,
                name: "Netflix",
                amount: Money(amountMinor: 4_990, currency: omr),   // OMR 4.990
                frequency: .monthly,
                direction: .debit,
                accountId: bankMuscatDebitId,
                categoryId: catEntertainmentId,
                nextDueDate: ahead(5)
            ),
            RecurringItem(
                id: UUID(uuidString: "A0000005-0000-0000-0000-000000000002")!,
                name: "Electricity Bill",
                amount: Money(amountMinor: 22_000, currency: omr),  // OMR 22.000
                frequency: .monthly,
                direction: .debit,
                accountId: bankMuscatDebitId,
                categoryId: catElectricityId,
                nextDueDate: ahead(12)
            ),
            RecurringItem(
                id: UUID(uuidString: "A0000005-0000-0000-0000-000000000003")!,
                name: "Salary",
                amount: Money(amountMinor: 450_000, currency: omr), // OMR 450.000 — recurring income
                frequency: .monthly,
                direction: .credit,
                accountId: bankMuscatDebitId,
                categoryId: catSalaryId,
                nextDueDate: ahead(8)
            ),
            RecurringItem(
                id: UUID(uuidString: "A0000005-0000-0000-0000-000000000004")!,
                name: "Gym Membership",
                amount: Money(amountMinor: 60_000, currency: omr),  // OMR 60.000, renews yearly
                frequency: .yearly,
                direction: .debit,
                accountId: bankMuscatDebitId,
                categoryId: catFitnessId,
                nextDueDate: ahead(200)
            ),
        ]
    }()

    // MARK: - Repository seeding

    /// Insert all sample transactions into `repository`. Idempotency is the caller's responsibility.
    static func seed(into repository: any TransactionRepository) async throws {
        for transaction in transactions {
            try await repository.insert(transaction)
        }
    }

    /// Insert all sample accounts into `repository`. Idempotency is the caller's responsibility.
    static func seedAccounts(into repository: any AccountRepository) async throws {
        for account in accounts {
            try await repository.insert(account)
        }
    }

    // MARK: - Redacted demo cohort (v0.11.1 — TestFlight)

    /// True for builds where seeding the demo cohort is appropriate: local **DEBUG** builds and
    /// **TestFlight** (its receipt is named `sandboxReceipt`). Never true for an App Store *release*
    /// build, so a shipped install always starts empty — the cohort is a tester convenience, not a
    /// product behaviour.
    static var isDemoCohortBuild: Bool {
        #if DEBUG
        return true
        #else
        return Bundle.main.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt"
        #endif
    }

    /// Seed the redacted demo cohort (sample accounts + transactions) into the live stores so a
    /// TestFlight tester immediately has realistic — but **redacted / synthetic** — data to explore.
    /// No real user data is ever bundled.
    ///
    /// **Idempotent:** seeds only when BOTH stores are empty, so it never duplicates on relaunch and
    /// never stomps a tester's own entries (once they add anything, seeding stops). Returns `true` if
    /// it seeded, `false` if it found existing data and did nothing.
    @discardableResult
    static func seedDemoCohort(
        accountRepository: any AccountRepository,
        transactionRepository: any TransactionRepository
    ) async throws -> Bool {
        let existingAccounts = (try? await accountRepository.fetchAll(includeArchived: true)) ?? []
        let existingTransactions = (try? await transactionRepository.fetchAll()) ?? []
        guard existingAccounts.isEmpty, existingTransactions.isEmpty else { return false }

        try await seedAccounts(into: accountRepository)
        try await seed(into: transactionRepository)
        return true
    }
}

// MARK: - Preview

#Preview("Sample Transactions") {
    NavigationStack {
        List(SampleData.transactions) { tx in
            HStack {
                VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                    Text(tx.merchantName ?? "Unknown merchant")
                        .font(ThemeTokens.fontBodyMedium)
                        .foregroundStyle(ThemeTokens.textPrimary)
                    Text(tx.date.formatted(date: .abbreviated, time: .omitted))
                        .font(ThemeTokens.fontCaption)
                        .foregroundStyle(ThemeTokens.textSecondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: ThemeTokens.spaceXS) {
                    Text((tx.direction == .credit ? "+" : "-") + tx.amount.formatted())
                        .font(ThemeTokens.fontBodyMedium)
                        .foregroundStyle(
                            tx.direction == .credit
                                ? ThemeTokens.selectedCredit
                                : ThemeTokens.selectedDebit
                        )
                    if tx.confidence.level == .low {
                        Text("Review")
                            .font(ThemeTokens.fontCaption)
                            .foregroundStyle(ThemeTokens.warningText)
                    }
                }
            }
            .padding(.vertical, ThemeTokens.spaceXS)
        }
        .navigationTitle("Sample Data")
    }
}
