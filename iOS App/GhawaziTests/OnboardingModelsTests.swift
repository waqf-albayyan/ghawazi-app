// Tasks 70/73/76 — pure onboarding model tests: the bank catalog filter, the setup checklist
// derivation, the guided-parse engine, and the migration summary aggregation.
import XCTest
import SwiftUI
@testable import Ghawazi

final class OnboardingModelsTests: XCTestCase {

    // MARK: - Task 70 — Bank catalog

    func testBankCatalogIsOmanFirstAndAlwaysOffersOther() {
        let banks = BankCatalog.omanBanks
        XCTAssertEqual(banks.first?.id, "bank-muscat", "launch priority leads with Bank Muscat")
        XCTAssertEqual(banks.last?.id, "other", "an Other option always closes the list")
    }

    func testBankCatalogFilterMatchesEitherLanguageAndKeepsOther() {
        let muscatOnly = BankCatalog.filtered(by: "muscat")
        XCTAssertTrue(muscatOnly.contains { $0.id == "bank-muscat" })
        XCTAssertTrue(muscatOnly.contains { $0.id == "other" }, "Other is never filtered out")

        let arabic = BankCatalog.filtered(by: "نزوى")
        XCTAssertTrue(arabic.contains { $0.id == "bank-nizwa" }, "Arabic query matches the Arabic name")
    }

    func testBankOptionLocalizedName() {
        let muscat = BankCatalog.option(id: "bank-muscat")!
        XCTAssertEqual(muscat.name(locale: Locale(identifier: "ar")), "بنك مسقط")
        XCTAssertEqual(muscat.name(locale: Locale(identifier: "en")), "Bank Muscat")
    }

    // MARK: - Task 73 — Setup checklist

    func testChecklistAllIncomplete() {
        let checklist = SetupChecklist()
        let state = SetupState()
        let progress = checklist.progress(for: state)
        XCTAssertEqual(progress.completed, 0)
        XCTAssertEqual(progress.total, SetupStep.allCases.count)
        XCTAssertEqual(checklist.nextStep(for: state), .pickBank)
        XCTAssertFalse(checklist.isFinished(for: state))
    }

    func testChecklistCompletionTracksState() {
        let checklist = SetupChecklist()
        var state = SetupState()
        state.hasPickedBank = true
        state.accountCount = 1
        XCTAssertTrue(checklist.isComplete(.pickBank, state: state))
        XCTAssertTrue(checklist.isComplete(.addAccount, state: state))
        XCTAssertFalse(checklist.isComplete(.firstTransaction, state: state))
        XCTAssertEqual(checklist.nextStep(for: state), .firstTransaction)
    }

    func testChecklistFinishesWhenEverythingDone() {
        let checklist = SetupChecklist()
        let state = SetupState(
            hasPickedBank: true, accountCount: 2, transactionCount: 5,
            shortcut: ShortcutProgress(stage: .notOffered, lastCapture: Date()), hasImportedHistory: true
        )
        XCTAssertTrue(checklist.isFinished(for: state))
        XCTAssertNil(checklist.nextStep(for: state))
    }


    func testShortcutRemainsAvailableUntilReceiptEvenAfterInstructions() {
        let checklist = SetupChecklist()
        for stage in ShortcutProgress.Stage.allCases {
            let state = SetupState(hasPickedBank: true, accountCount: 1, transactionCount: 1,
                                   shortcut: ShortcutProgress(stage: stage), hasImportedHistory: true)
            XCTAssertEqual(checklist.nextStep(for: state), .enableAutoInput)
            XCTAssertEqual(checklist.items(for: state).count, SetupStep.allCases.count)
        }
    }

    func testBankLookupArabicVariantsAndTokenPrefixes() {
        for (query, id) in [("مسقط", "bank-muscat"), ("مَسْقَط", "bank-muscat"),
                            ("مسـقط", "bank-muscat"), ("نزوي", "bank-nizwa"), ("نزوى", "bank-nizwa"),
                            ("العز الاسلامي", "alizz"), ("العز الإسلامي", "alizz"),
                            ("بنك MuS", "bank-muscat"), ("BANK-نز", "bank-nizwa"),
                            ("صحار inter", "sohar-international"), ("BankMuscat", "bank-muscat")] {
            XCTAssertEqual(BankCatalog.filtered(by: query).map(\.id), [id, "other"], query)
        }
        XCTAssertGreaterThan(BankCatalog.filtered(by: "بنك").count, 2)
        XCTAssertEqual(BankCatalog.filtered(by: "uscat").map(\.id), ["other"])
        XCTAssertEqual(BankCatalog.filtered(by: "سقط").map(\.id), ["other"])
        let variant = BankOption(id: "fixture", nameEn: "Fixture", nameAr: "آفاق المالية")
        XCTAssertEqual(BankCatalog.filtered(by: "افاق الماليه", in: [variant]), [variant])
    }

    // MARK: - Task 74 — Guided first parse

    func testGuidedParseEmptyIsUnrecognized() {
        XCTAssertEqual(GuidedFirstParse.parse("   "), .unrecognized)
    }

    func testGuidedParseGibberishIsUnrecognized() {
        XCTAssertEqual(GuidedFirstParse.parse("hello how are you today"), .unrecognized)
    }

    // MARK: - The preview must accept exactly what ingestion stores (amount + direction)
    //
    // `IngestionService.makeTransaction` requires ONLY amount + direction; institution, date, balance,
    // account and merchant are all optional. The preview used to demand amount + direction + date AND
    // to stop at the generic template, so a message with no institution — the very case the layered
    // heuristic exists for — was previewed as unreadable and then stored fine by the next tap.

    /// Locale-pinned so the assertions read the same figures under CI's en/US and ar/OM legs alike
    /// (`displayString` renders Arabic-Indic digits under ar).
    private static let posix = Locale(identifier: "en_US_POSIX")

    func testBuiltInAlertShowsItsInventedPurchaseAmount() {
        guard case .parsed(let fields) = GuidedFirstParse.parse(GuidedMessageDraft.sampleMessage,
                                                                locale: Self.posix) else {
            return XCTFail("The built-in alert must preview as parsed.")
        }
        let expected = Money(amountMinor: 6_325, currency: .omr).displayString(locale: Self.posix, showCode: true)
        XCTAssertTrue(fields.contains { $0.value == expected })
    }

    /// No bank name, no currency-adjacent anchor, no date: only the layered heuristic can read this.
    func testGuidedParseReadsInstitutionLessMessageWithNoDate() {
        guard case .parsed(let fields) = GuidedFirstParse.parse("Spent 12.500 at LULU HYPERMARKET",
                                                                locale: Self.posix) else {
            return XCTFail("an amount + direction message must preview as parsed, institution or not")
        }
        let expected = Money(amountMinor: 12_500, currency: .omr).displayString(locale: Self.posix, showCode: true)
        XCTAssertTrue(fields.contains { $0.value == expected }, "the amount is shown")
        XCTAssertEqual(fields.count, 4, "amount, direction, assumed date, merchant")
    }

    /// The Arabic equivalent — a bare debit sentence naming no bank and carrying no date.
    func testGuidedParseReadsArabicInstitutionLessMessage() {
        guard case .parsed(let fields) = GuidedFirstParse.parse("تم خصم 5.500 من حسابك",
                                                                locale: Self.posix) else {
            return XCTFail("an Arabic amount + direction message must preview as parsed")
        }
        let expected = Money(amountMinor: 5_500, currency: .omr).displayString(locale: Self.posix, showCode: true)
        XCTAssertTrue(fields.contains { $0.value == expected })
    }

    /// A dateless alert still previews, and says so — the preview shows the receipt time ingestion will
    /// actually store, marked assumed, rather than hiding the row and leaving the user to guess.
    func testGuidedParseMarksAnAbsentDateAsAssumed() {
        guard case .parsed(let fields) = GuidedFirstParse.parse("Spent 12.500 at LULU HYPERMARKET", locale: Self.posix),
              let date = dateField(in: fields)
        else {
            return XCTFail("a dateless alert previews with an assumed date row")
        }
        XCTAssertTrue(date.contains("("), "an inferred date is marked, never passed off as parsed")
    }

    /// A parsed date is shown as-is, with no assumed marker.
    func testGuidedParseShowsAParsedDateUnmarked() {
        guard case .parsed(let fields) = GuidedFirstParse.parse("Spent 12.500 at LULU HYPERMARKET on 16/06/2026", locale: Self.posix),
              let date = dateField(in: fields)
        else {
            return XCTFail("a dated alert previews with its own date")
        }
        XCTAssertTrue(date.contains("2026"), "the message's own date is shown")
        XCTAssertFalse(date.contains("("), "a real parsed date carries no assumed marker")
    }

    private func dateField(in fields: [GuidedParseOutcome.Field]) -> String? {
        let label = NSLocalizedString("onboarding.firstParse.field.date", comment: "")
        return fields.first { $0.label == label }?.value
    }

    /// The other direction: the fuzzy tiers must not turn marketing copy into a transaction. The live
    /// engine rejects this before any fuzzy tier runs; the preview now applies the same gate.
    func testGuidedParseRejectsPromoMessage() {
        XCTAssertEqual(
            GuidedFirstParse.parse("Congratulations! You have won up to OMR 5.000 — apply now"),
            .unrecognized
        )
    }

    // MARK: - Feature #10 — SetupAutomationWizard step model

    /// A step with no bullets (every step but the troubleshooting one) keeps the default empty array,
    /// so `SetupAutomationWizard.stepView` renders the original centered single-paragraph layout.
    func testWizardStepDefaultsToNoBullets() {
        let step = WizardStep(systemImage: "message.fill",
                               title: "setupAutomation.step.trigger.title",
                               body: "setupAutomation.step.trigger.body")
        XCTAssertTrue(step.bullets.isEmpty)
    }

    /// The troubleshooting step is the one place bullets are supplied; it must carry exactly the five
    /// checkable fixes for the setup's five common failure modes (disabled automation, missing Run
    /// Immediately, wrong trigger, an accidental Message Contains filter, and Shortcuts notifications
    /// off) — verified against a real recorded run of the setup.
    func testWizardStepCanCarryTroubleshootingBullets() {
        let bullets: [LocalizedStringKey] = [
            "setupAutomation.step.troubleshoot.bullet.disabled",
            "setupAutomation.step.troubleshoot.bullet.confirmEveryTime",
            "setupAutomation.step.troubleshoot.bullet.wrongTrigger",
            "setupAutomation.step.troubleshoot.bullet.filterTooNarrow",
            "setupAutomation.step.troubleshoot.bullet.notificationsOff"
        ]
        let step = WizardStep(systemImage: "checklist",
                               title: "setupAutomation.step.troubleshoot.title",
                               body: "setupAutomation.step.troubleshoot.body",
                               bullets: bullets)
        XCTAssertEqual(step.bullets.count, 5)
    }

    // MARK: - Task 76 — Migration summary

    func testMigrationSummaryAggregatesNetPerCurrency() throws {
        let acct = Account(name: "A", type: .debit, currency: .omr)
        let rows: [CSVImportPreview.Row] = [
            .init(id: 1, rawLine: "a", status: .valid, transaction:
                Transaction(accountId: acct.id, amount: Money(amountMinor: 12_500, currency: .omr), direction: .debit, date: Date())),
            .init(id: 2, rawLine: "b", status: .valid, transaction:
                Transaction(accountId: acct.id, amount: Money(amountMinor: 450_000, currency: .omr), direction: .credit, date: Date())),
            .init(id: 3, rawLine: "c", status: .duplicate, transaction: nil),
            .init(id: 4, rawLine: "d", status: .invalid("bad"), transaction: nil)
        ]
        let preview = CSVImportPreview(rows: rows)
        let commitSummary = CSVImportSummary(imported: 2, skippedDuplicates: 1, invalid: 1)
        let summary = MigrationSummary.from(preview: preview, summary: commitSummary, origin: .ofx)

        XCTAssertEqual(summary.origin, .ofx)
        XCTAssertEqual(summary.imported, 2)
        XCTAssertEqual(summary.skippedDuplicates, 1)
        XCTAssertEqual(summary.invalid, 1)
        XCTAssertFalse(summary.importedNothing)
        // Net OMR: +450.000 credit − 12.500 debit = +437.500 → 437500 baisa.
        let net = try XCTUnwrap(summary.netByCurrency["OMR"])
        XCTAssertEqual(net.amountMinor, 437_500)
        XCTAssertEqual(net.currency.minorUnitScale, 3)
    }

    func testMigrationSummaryNeverCrossesCurrencies() throws {
        let acct = Account(name: "A", type: .debit, currency: .omr)
        let rows: [CSVImportPreview.Row] = [
            .init(id: 1, rawLine: "a", status: .valid, transaction:
                Transaction(accountId: acct.id, amount: Money(amountMinor: 1_000, currency: .omr), direction: .debit, date: Date())),
            .init(id: 2, rawLine: "b", status: .valid, transaction:
                Transaction(accountId: acct.id, amount: Money(amountMinor: 500, currency: .usd), direction: .debit, date: Date()))
        ]
        let preview = CSVImportPreview(rows: rows)
        let summary = MigrationSummary.from(
            preview: preview,
            summary: CSVImportSummary(imported: 2, skippedDuplicates: 0, invalid: 0),
            origin: .csv
        )
        XCTAssertEqual(summary.netByCurrency.count, 2, "one entry per currency, no implicit FX")
        XCTAssertEqual(summary.netByCurrency["OMR"]?.amountMinor, -1_000)
        XCTAssertEqual(summary.netByCurrency["USD"]?.amountMinor, -500)
    }

    func testMigrationSummaryImportedNothing() {
        let summary = MigrationSummary.from(
            preview: CSVImportPreview(rows: []),
            summary: CSVImportSummary(imported: 0, skippedDuplicates: 3, invalid: 0),
            origin: .qif
        )
        XCTAssertTrue(summary.importedNothing)
        XCTAssertTrue(summary.netByCurrency.isEmpty)
    }
}
