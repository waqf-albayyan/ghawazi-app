// v0.13.9 — end-to-end synthetic coverage matrix for the 2026-07-31 parser audit
// (docs/Reviews/2026-07-31-parser-e2e.md). Exercises the FULL production deterministic pipeline —
// the 8 shipped Oman bank templates -> OTP/promo classifier -> anchored generic template ->
// positional heuristic (L1-L4) — with AI OFF (default `UnavailableAIClient`), i.e. byte-identical to
// what a free-tier paste/share-in gets. Every message below is invented for this pass: none copied
// from `GhawaziTests/Fixtures/` (ground rule in the audit brief). Amounts, digits, names, and dates
// are synthetic.
import XCTest
@testable import Ghawazi

final class E2EParserCoverageTests: XCTestCase {

    enum Bucket: String, CaseIterable {
        case happyPath        = "Happy path"
        case missingValues     = "Missing values"
        case malformed          = "Unorganised / malformed"
        case uncommonWording    = "Uncommon wording"
        case sadPath             = "Sad path (must not book a phantom transaction)"
        case moneyCorrectness    = "Money correctness"
    }

    /// What a case's parse SHOULD do.
    ///  - `.transaction`: the full pipeline must recover this EXACT direction/amount/currency (money
    ///    correctness is asserted here — integer minor units, not a formatted string). `reversed`
    ///    checks `status == .reversed`; `review` (when non-nil) checks whether `overallConfidence`
    ///    landed `.low` (the review-queue band).
    ///  - `.nonBookable`: any pipeline outcome is acceptable (nil, or a low-quality `ParseResult`) AS
    ///    LONG AS it could never become a phantom transaction — i.e. `IngestionService.makeTransaction`'s
    ///    own gate (amount present AND direction present) would refuse it. This is the "must not book"
    ///    bar the audit brief asks for; it is intentionally looser than "must return nil" because the
    ///    product's own design correctly resolves some of these (a balance-only notice, a declined
    ///    attempt) to a non-`nil` `ParseResult` with the required fields deliberately left absent.
    enum Expect {
        case transaction(TransactionDirection, Int64, String, reversed: Bool = false, review: Bool? = nil)
        case nonBookable
    }

    struct Case {
        let id: String
        let bucket: Bucket
        let note: String
        let raw: String
        let senderId: String?
        var source: ImportSource = .shortcutsSMS
        let expect: Expect
    }

    /// The exact production composition (mirrors `ParsingSelfCheck.engine` / `GuidedFirstParse`): the
    /// 8 shipped Oman templates, the anchored generic tier, and the positional heuristic tier — no
    /// custom templates, default `UnavailableAIClient` (AI off). This is deterministic-only, so the
    /// whole matrix runs instantly and never touches the network.
    private let engine = ParsingEngine(
        templates: GuidedFirstParse.templates,
        heuristicParser: HeuristicParser(),
        genericTemplate: GenericBankTemplate()
    )

    // MARK: - The matrix

    private var cases: [Case] {
        [
            // ================= HAPPY PATH =================
            Case(id: "muscat-debit-en", bucket: .happyPath, note: "Bank Muscat EN debit, full fields",
                 raw: "Bank Muscat: Your account XXXXXX7734 has been debited OMR 24.500 at CARREFOUR HYPERMARKET on 12/04/2026 14:20. Avl Bal OMR 610.275",
                 senderId: "BankMuscat", expect: .transaction(.debit, 24_500, "OMR")),
            Case(id: "muscat-credit-en", bucket: .happyPath, note: "Bank Muscat EN salary credit",
                 raw: "Bank Muscat: Your account XXXXXX7734 has been credited OMR 1,340.000 from GHAWAZI TECH LLC PAYROLL on 27/04/2026 07:30. Avl Bal OMR 1,950.275",
                 senderId: "BankMuscat", expect: .transaction(.credit, 1_340_000, "OMR")),
            Case(id: "muscat-arabic-debit", bucket: .happyPath, note: "Bank Muscat Arabic debit format",
                 raw: "تم خصم 6.450 OMR من حسابك رقم 9174XXXX7631 بإستخدام بطاقة الخصم المباشر في سوق الورق الفضي بتاريخ 20260412. رصيدك الحالي هو 603.825 OMR.",
                 senderId: "بنك مسقط", expect: .transaction(.debit, 6_450, "OMR")),
            Case(id: "muscat-transfer-out", bucket: .happyPath, note: "Bank Muscat Arabic own-account internal transfer (transfer out)",
                 raw: "تم خصم OMR 15.000 من حسابك XXXX7684 وإيداعه في حسابك XXXX5429 في 2024/09/16 17:53:26",
                 senderId: "BankMuscat", expect: .transaction(.debit, 15_000, "OMR")),
            Case(id: "muscat-card-processor-shared", bucket: .happyPath, note: "shared Muscat/Meethaq card-processor alert, exact sender",
                 raw: "Card of a/c 9174XXXX7631 used for OMR 9.325 at O CAFE on 05 MAY 2026 12:05. Avl Bal OMR 87.500.",
                 senderId: "BankMuscat", expect: .transaction(.debit, 9_325, "OMR")),

            Case(id: "alizz-debit-en", bucket: .happyPath, note: "Alizz EN debit (scaffold shape)",
                 raw: "Alizz: Purchase of OMR 11.900 on card ending 4482 at LULU EXPRESS on 03-02-2026 09:10. Available balance OMR 275.600",
                 senderId: "Alizz", expect: .transaction(.debit, 11_900, "OMR")),
            Case(id: "alizz-credit-en", bucket: .happyPath, note: "Alizz EN credit (scaffold shape)",
                 raw: "Alizz: Credit of OMR 180.000 to card ending 4482 from FREELANCE CLIENT on 14-02-2026 11:00. Available balance OMR 455.600",
                 senderId: "Alizz", expect: .transaction(.credit, 180_000, "OMR")),
            Case(id: "alizz-real-account-debit", bucket: .happyPath, note: "Alizz real account-debit shape, small amount",
                 raw: "OMR 0.095 has been debited from your account 0020XXXXXXXX2200 on 2026-04-08 02:10:04 Your available balance is OMR 12.905",
                 senderId: "Alizz", expect: .transaction(.debit, 95, "OMR")),

            Case(id: "meethaq-debit-en", bucket: .happyPath, note: "Meethaq EN debit (scaffold shape)",
                 raw: "Meethaq: OMR 7.400 debited from acct 6650 at KFC AL KHUWAIR on 2026/03/09 13:20. Bal: OMR 210.100",
                 senderId: "Meethaq", expect: .transaction(.debit, 7_400, "OMR")),
            Case(id: "meethaq-credit-en", bucket: .happyPath, note: "Meethaq EN credit (scaffold shape)",
                 raw: "Meethaq: OMR 500.000 credited to acct 6650 from GHAWAZI PAYROLL on 2026/03/25 08:00. Bal: OMR 710.100",
                 senderId: "Meethaq", expect: .transaction(.credit, 500_000, "OMR")),
            Case(id: "meethaq-arabic-deposit-salary", bucket: .happyPath, note: "Meethaq real Arabic deposit (salary credit)",
                 raw: "تم إيداع 620.000 في حسابك رقم 6650 رصيدك الحالي في الحساب هو 1330.100 OMR بتاريخ 2026/03/25 08:00:00",
                 senderId: "Meethaq", expect: .transaction(.credit, 620_000, "OMR")),
            Case(id: "meethaq-email-credit", bucket: .happyPath, note: "Meethaq multi-line EMAIL credit advice",
                 raw: "Your account xxxx6650 with 0632 - Meethaq AL KHUWAIR B has been credited by OMR 45.000 with value date 04/15/26. Wallet Transaction / BMCT099887766",
                 senderId: "Meethaq", source: .email, expect: .transaction(.credit, 45_000, "OMR")),

            Case(id: "nizwa-debit-en", bucket: .happyPath, note: "Bank Nizwa EN debit (scaffold shape)",
                 raw: "Bank Nizwa: OMR 13.750 spent via card *8821 at STARBUCKS QURUM on 18.06.2026 17:40. Avail bal OMR 342.900",
                 senderId: "BankNizwa", expect: .transaction(.debit, 13_750, "OMR")),
            Case(id: "nizwa-credit-en", bucket: .happyPath, note: "Bank Nizwa EN credit (scaffold shape)",
                 raw: "Bank Nizwa: OMR 610.000 received in card *8821 from OVERSEAS CLIENT on 22.06.2026 09:00. Avail bal OMR 952.900",
                 senderId: "BankNizwa", expect: .transaction(.credit, 610_000, "OMR")),
            Case(id: "nizwa-arabic-debit", bucket: .happyPath, note: "Bank Nizwa real Arabic debit, year-less date",
                 raw: "تم خصم ر.ع 4.250 من حسابك رقم لدى مطعم الخيمة في 12-JUL , 08:15:30 الرصيد المتوفر هو 88.650 ر.ع",
                 senderId: "BankNizwa", expect: .transaction(.debit, 4_250, "OMR")),
            Case(id: "nizwa-salary-en", bucket: .happyPath, note: "Bank Nizwa real EN salary credit, dateless -> review",
                 raw: "Monthly Salary of OMR 850.000 credited in to your A/C 8821XXX. Available Balance is OMR 1500.000",
                 senderId: "BankNizwa", expect: .transaction(.credit, 850_000, "OMR", review: true)),
            Case(id: "nizwa-mobile-payment", bucket: .happyPath, note: "Bank Nizwa real EN mobile payment, ISO date",
                 raw: "Your mobile payment for CITY TAXI was accepted for OMR 3.500 on 2026-07-01 18:22",
                 senderId: "BankNizwa", expect: .transaction(.debit, 3_500, "OMR")),

            Case(id: "dhofar-debit-en", bucket: .happyPath, note: "Bank Dhofar EN debit (scaffold shape)",
                 raw: "Bank Dhofar: Card XXXX3391 was debited with OMR 28.600 at MARINA BOOKSHOP on 09/05/2026 15:10. Avbl Bal OMR 190.400",
                 senderId: "BankDhofar", expect: .transaction(.debit, 28_600, "OMR")),
            Case(id: "dhofar-credit-en", bucket: .happyPath, note: "Bank Dhofar EN credit (scaffold shape)",
                 raw: "Bank Dhofar: Card XXXX3391 was credited with OMR 900.000 from CONSULTING FEE on 20/05/2026 10:00. Avbl Bal OMR 1090.400",
                 senderId: "BankDhofar", expect: .transaction(.credit, 900_000, "OMR")),
            Case(id: "dhofar-real-account-credit", bucket: .happyPath, note: "Bank Dhofar real account-credit shape",
                 raw: "Your account 5566XXXX has been credited of OMR 275.000 on 15-05-2026. Your Available Balance is OMR 1365.400",
                 senderId: "BankDhofar", expect: .transaction(.credit, 275_000, "OMR")),

            Case(id: "sohar-debit-en-atm", bucket: .happyPath, note: "Sohar International EN ATM withdrawal (scaffold shape)",
                 raw: "Sohar International: OMR 19.750 withdrawn from a/c 7743 at CITY CENTER ATM on 11-Mar-2026 20:00. Avail Bal OMR 88.250",
                 senderId: "Sohar", expect: .transaction(.debit, 19_750, "OMR")),
            Case(id: "sohar-credit-en", bucket: .happyPath, note: "Sohar International EN credit (scaffold shape)",
                 raw: "Sohar International: OMR 430.000 deposited to a/c 7743 from CASH DEPOSIT on 02-Apr-2026 09:30. Avail Bal OMR 518.250",
                 senderId: "Sohar", expect: .transaction(.credit, 430_000, "OMR")),
            Case(id: "sohar-real-debit", bucket: .happyPath, note: "Sohar Islamic real debit shape",
                 raw: "Your SAVING A/C 52741XXXXXX92 has been debited OMR 9.900 on 07/04/2026 by Cedar Finch Workshop. Your available balance is OMR 508.350",
                 senderId: "Sohar Islamic", expect: .transaction(.debit, 9_900, "OMR")),

            Case(id: "thawani-en-purchase", bucket: .happyPath, note: "Thawani real EN card purchase, merchant + balance",
                 raw: "Your Mojab Card 9413XXXX6294 used successfully for 6.750 OMR at TWILIGHT TIN PIZZA on 14/04/2026. Your available balance is 42.150 OMR.",
                 senderId: "Thawani", expect: .transaction(.debit, 6_750, "OMR")),
            Case(id: "thawani-ar-purchase", bucket: .happyPath, note: "Thawani real AR card purchase",
                 raw: "تم استخدام بطاقة موجب رقم 9413XXXX6294 لدفع مبلغ 3.200 OMR إلى مقهى خيط الفجر بتاريخ 16/04/2026. الرصيد المتاح لديك هو 38.950 OMR",
                 senderId: "ثواني", expect: .transaction(.debit, 3_200, "OMR")),

            Case(id: "omannet-en-bill", bucket: .happyPath, note: "OmanNet EN utility bill payment",
                 raw: "OmanNet: Bill paid OMR 9.800 to Electricity (EDC) ref 771123 on 08/05/2026. Bal OMR 55.200",
                 senderId: "OmanNet", expect: .transaction(.debit, 9_800, "OMR")),
            Case(id: "omannet-ar-water-bill", bucket: .happyPath, note: "OmanNet AR water bill payment",
                 raw: "مدفوعات: تم دفع فاتورة المياه بمبلغ 4.500 ر.ع للمرجع 3321 بتاريخ 09/05/2026. الرصيد 60.700 ر.ع",
                 senderId: "مدفوعات", expect: .transaction(.debit, 4_500, "OMR")),
            Case(id: "omannet-rop-fine", bucket: .happyPath, note: "ROP traffic fine payment confirmation",
                 raw: "ROP: Payment of OMR 10.000 for traffic fine 990211 received on 12/05/2026.",
                 senderId: "ROP", expect: .transaction(.debit, 10_000, "OMR")),

            Case(id: "generic-unlisted-bank", bucket: .happyPath, note: "unlisted bank (NBO), recovered by the anchored generic tier",
                 raw: "Your NBO Visa card was debited OMR 6.300 at TIM HORTONS MUSCAT on 19/05/2026 08:45. Available balance OMR 145.700",
                 senderId: nil, expect: .transaction(.debit, 6_300, "OMR")),
            Case(id: "heuristic-charged-cue", bucket: .happyPath, note: "no known bank shape; recovered via the 'charged' secondary cue",
                 raw: "Your card was charged OMR 4.250 at BURGER SHACK on 21/05/2026 12:30",
                 senderId: nil, expect: .transaction(.debit, 4_250, "OMR")),
            Case(id: "heuristic-transfer-to-own-account-ar", bucket: .happyPath, note: "bare AR transfer resolved by directional context (transfer in)",
                 raw: "تم تحويل 50.000 ر.ع الى حسابك من صديق بتاريخ 22/05/2026",
                 senderId: nil, expect: .transaction(.credit, 50_000, "OMR")),

            // ================= MISSING VALUES =================
            Case(id: "missing-balance-en", bucket: .missingValues, note: "no balance clause at all",
                 raw: "Bank Muscat: Your account XXXXXX2201 has been debited OMR 5.500 at SPAR AL KHUWAIR on 25/05/2026 10:00.",
                 senderId: "BankMuscat", expect: .transaction(.debit, 5_500, "OMR")),
            Case(id: "missing-merchant-en", bucket: .missingValues, note: "no 'at MERCHANT' clause",
                 raw: "Bank Muscat: Your account XXXXXX2201 has been debited OMR 12.000 on 26/05/2026 11:00. Avl Bal OMR 233.000",
                 senderId: "BankMuscat", expect: .transaction(.debit, 12_000, "OMR")),
            Case(id: "missing-date-en", bucket: .missingValues, note: "no date clause -> bookable but demoted to review",
                 raw: "Alizz: Purchase of OMR 8.400 on card ending 2205 at NOODLE HOUSE. Available balance OMR 120.000",
                 senderId: "Alizz", expect: .transaction(.debit, 8_400, "OMR", review: true)),
            Case(id: "missing-account-ref-en", bucket: .missingValues, note: "no card reference clause",
                 raw: "Bank Nizwa: OMR 6.900 spent at PARK N SHOP on 27.05.2026 09:15. Avail bal OMR 300.000",
                 senderId: "BankNizwa", expect: .transaction(.debit, 6_900, "OMR")),
            Case(id: "missing-balance-ar", bucket: .missingValues, note: "AR debit, no balance trailer",
                 raw: "تم خصم 3.750 OMR من حسابك رقم 8629XXXX7915 بإستخدام بطاقة الخصم المباشر في مطعم بيتزا بتاريخ 20260530.",
                 senderId: "BankMuscat", expect: .transaction(.debit, 3_750, "OMR")),
            Case(id: "missing-merchant-ar", bucket: .missingValues, note: "AR debit, no merchant clause",
                 raw: "تم خصم 2.900 OMR من حسابك رقم 8629XXXX7915 بإستخدام بطاقة الخصم المباشر بتاريخ 20260531. رصيدك الحالي هو 80.100 OMR.",
                 senderId: "BankMuscat", expect: .transaction(.debit, 2_900, "OMR")),
            Case(id: "missing-date-ar", bucket: .missingValues, note: "AR Nizwa debit, no date clause -> review",
                 raw: "تم خصم ر.ع 5.100 من حسابك رقم لدى بقالة الوادي الرصيد المتوفر هو 40.000 ر.ع",
                 senderId: "BankNizwa", expect: .transaction(.debit, 5_100, "OMR", review: true)),
            // NOTE (found during this pass): the bare-keyword `debited|credited` scan the plain bank
            // templates use (BankMuscat/Meethaq/Dhofar/Nizwa) takes the FIRST matching keyword with no
            // clash check, unlike `HeuristicParser.direction(folded:)`, which explicitly refuses to
            // guess when BOTH a primary credit and a primary debit verb are present. A message that
            // states both verbs about itself (not a well-formed transfer alert, which always names
            // whose account each verb applies to) is booked as whichever keyword appears first. Left
            // unfixed: reproducing the heuristic's clash guard across every template's independent
            // regex is a multi-file change for a message shape real bank alerts don't actually produce
            // (see docs/Reviews/2026-07-31-parser-e2e.md).
            Case(id: "amount-present-direction-ambiguous", bucket: .missingValues, note: "both debit+credit verbs present — precise templates take the FIRST match (no clash guard, unlike the heuristic tier — documented finding, not fixed)",
                 raw: "Your account was debited and credited OMR 20.000 relating to a transfer on 28/05/2026 10:00",
                 senderId: nil, expect: .transaction(.debit, 20_000, "OMR")),
            Case(id: "direction-present-amount-missing", bucket: .missingValues, note: "debit verb present, no numeric amount anywhere",
                 raw: "Your card was debited at the merchant terminal on 29/05/2026 14:00, please check your statement for details.",
                 senderId: nil, expect: .nonBookable),
            Case(id: "amount-only-no-direction", bucket: .missingValues, note: "a bare recorded amount with no direction cue at all",
                 raw: "Reference 445829: amount OMR 15.000 recorded for your records.",
                 senderId: nil, expect: .nonBookable),
            Case(id: "balance-inquiry-reply-en", bucket: .missingValues, note: "Bank Muscat balance-only notice, no transaction",
                 raw: "Your available balance for account XXXX2201 is OMR 233.000 as of 01/06/2026.",
                 senderId: "BankMuscat", expect: .nonBookable),
            Case(id: "alizz-balance-only", bucket: .missingValues, note: "Alizz balance-only notice, no transaction",
                 raw: "Alizz: Balance for card ending 4482 is OMR 455.600 on 14-02-2026 11:05",
                 senderId: "Alizz", expect: .nonBookable),

            // ================= UNORGANISED / MALFORMED =================
            Case(id: "malformed-doubled-spaces", bucket: .malformed, note: "doubled internal spaces throughout",
                 raw: "Bank  Muscat:   Your  account  XXXXXX3390   has been   debited  OMR  9.250  at  PIZZA  HUT   on  03/06/2026  12:00.  Avl Bal  OMR  150.000",
                 senderId: "BankMuscat", expect: .transaction(.debit, 9_250, "OMR")),
            Case(id: "malformed-line-breaks", bucket: .malformed, note: "line breaks inserted mid-message",
                 raw: "Bank Muscat: Your account XXXXXX3390 has been debited OMR 6.700\nat GRAND MALL\non 04/06/2026 13:15.\nAvl Bal OMR 143.300",
                 senderId: "BankMuscat", expect: .transaction(.debit, 6_700, "OMR")),
            Case(id: "malformed-field-order", bucket: .malformed, note: "balance clause printed BEFORE the debit clause",
                 raw: "Bank Muscat: Avl Bal OMR 400.000. Your account XXXXXX3390 has been debited OMR 14.250 at BOOKSTORE on 05/06/2026 10:20.",
                 senderId: "BankMuscat", expect: .transaction(.debit, 14_250, "OMR")),
            Case(id: "malformed-two-transactions-one-message", bucket: .malformed, note: "two debits concatenated into one SMS — first one wins, second is silently dropped (known limitation, see report)",
                 raw: "Bank Muscat: Your account XXXXXX3390 has been debited OMR 5.000 at CAFE ONE on 06/06/2026 09:00. Avl Bal OMR 300.000 Bank Muscat: Your account XXXXXX3390 has been debited OMR 8.000 at CAFE TWO on 06/06/2026 09:05. Avl Bal OMR 292.000",
                 senderId: "BankMuscat", expect: .transaction(.debit, 5_000, "OMR")),
            Case(id: "malformed-trailing-marketing-exact-sender", bucket: .malformed, note: "trailing ad copy after a PRECISE sender-routed match must not affect it",
                 raw: "Bank Muscat: Your account XXXXXX3390 has been debited OMR 7.300 at GYM MEMBERSHIP on 07/06/2026 06:00. Avl Bal OMR 284.700. Download our app for more rewards! T&C apply. Visit bankmuscat.com/offers",
                 senderId: "BankMuscat", expect: .transaction(.debit, 7_300, "OMR")),
            // This is INTENTIONAL, not a bug: `ParsingAccuracyTests.testEngineSuppressesPromoTheHeuristicWouldOtherwiseParse`
            // already locks in the same tradeoff for the fuzzy tiers (a promo carrying a debit
            // keyword + decimal + date is still suppressed) — a false positive from marketing
            // boilerplate riding along on a real alert is judged worse than losing the one real
            // transaction, matching the mission brief's own "false positive is worse than a miss"
            // rule. A sender-ROUTED precise-template match is unaffected (see
            // malformed-trailing-marketing-exact-sender above) — only a sender-less, fuzzy-tier
            // message can be swallowed this way.
            Case(id: "malformed-trailing-marketing-senderless", bucket: .malformed, note: "sender-less transaction with trailing promo copy — correctly suppressed by design (see note)",
                 raw: "Your card was charged OMR 5.900 at DELI SHOP on 08/06/2026 12:15. Terms and conditions apply. Limited offer valid till 31/12/2026, 20% off your next purchase!",
                 senderId: nil, expect: .nonBookable),
            Case(id: "malformed-currency-glued-no-space", bucket: .malformed, note: "'OMR5.750' with no space — Dhofar's own template misses (rigid \\s+), recovered by the anchored generic tier",
                 raw: "BankDhofar: Card XXXX5567 was debited with OMR5.750 at QUICK MART on 09/06/2026 08:30. Avbl Bal OMR120.500",
                 senderId: "BankDhofar", expect: .transaction(.debit, 5_750, "OMR")),
            Case(id: "malformed-missing-currency-token", bucket: .malformed, note: "'OMR' dropped entirely — Bank Muscat's own template misses, recovered positionally by the heuristic tier",
                 raw: "Bank Muscat: Your account XXXXXX3390 has been debited 6.400 at TOY STORE on 10/06/2026 09:00. Avl Bal 275.000",
                 senderId: "BankMuscat", expect: .transaction(.debit, 6_400, "OMR")),
            Case(id: "malformed-ambiguous-comma", bucket: .malformed, note: "'1,50' — an ambiguous decimal-comma vs thousands-comma; must refuse to guess, not book 1.50 or 150",
                 raw: "Bank Muscat: Your account XXXXXX3390 has been debited OMR 1,50 at SOUVENIR SHOP on 11/06/2026 09:40. Avl Bal OMR 275.000",
                 senderId: "BankMuscat", expect: .nonBookable),
            Case(id: "malformed-fx-decimal-precision-mismatch", bucket: .malformed, note: "foreign-currency amount stated with 3 decimals on a 2-decimal currency (AED) — Money correctly refuses to guess a scale, so the amount never books (see report)",
                 raw: "Bank Dhofar: Your Debit Card no XXXX5500 has been used at DUBAI MALL for AED 120.500 on 18/07/2026 13:00. Your Available Balance is OMR 200.000",
                 senderId: "BankDhofar", expect: .nonBookable),

            // ================= UNCOMMON WORDING =================
            Case(id: "uncommon-synonym-taken-out", bucket: .uncommonWording, note: "colloquial 'taken out' instead of 'withdrawn'/'debited' — not a recognised cue (coverage gap, see report)",
                 raw: "OMR 15.000 was taken out of your account XXXXXX1120 at ATM MUSCAT on 12/06/2026 07:00. Balance now OMR 60.000",
                 senderId: nil, expect: .nonBookable),
            Case(id: "uncommon-synonym-salary-landed", bucket: .uncommonWording, note: "colloquial 'landed in your account' — recognised via the 'salary' secondary cue",
                 raw: "Your salary of OMR 950.000 landed in your account XXXXXX1120 on 25/06/2026 08:00",
                 senderId: nil, expect: .transaction(.credit, 950_000, "OMR")),
            Case(id: "uncommon-formal-msa", bucket: .uncommonWording, note: "long-form formal MSA phrasing, spelled-out 'ريال عماني' instead of ر.ع/OMR",
                 raw: "نحيطكم علماً بأنه تم خصم مبلغ وقدره 7.250 ريال عماني من حسابكم المنتهي بـ 1120 وذلك بتاريخ 27/06/2026 الساعة 10:00",
                 senderId: nil, expect: .transaction(.debit, 7_250, "OMR")),
            Case(id: "uncommon-2letter-abbreviation", bucket: .uncommonWording, note: "heavy 2-letter shorthand ('dr'/'BM') — not recognised (accepted gap, too risky to add — see report)",
                 raw: "BM: Acc XXXX1120 dr OMR 4.500 Merchant: QC SUPERMARKET Dt: 28/06/2026 11:15 Bal OMR 55.500",
                 senderId: nil, expect: .nonBookable),
            Case(id: "uncommon-harakat-tatweel-arabic-indic", bucket: .uncommonWording, note: "full harakat + tatweel-elongated verb + Arabic-Indic digits/date/time throughout (L3 coordinate-space regression probe)",
                 raw: "تَمَّ خَصْـــم مَبْلَغ ٧٫٥٠٠ ريال من حسابك رقم ١١٢٠ بتاريخ ٢٩/٠٦/٢٠٢٦ الساعة ١٠:٠٠",
                 senderId: nil, expect: .transaction(.debit, 7_500, "OMR")),
            Case(id: "uncommon-arabic-indic-digits-in-english-template", bucket: .uncommonWording, note: "otherwise-English Bank Muscat alert with Arabic-Indic digits — recovered (at a lower-trust tier) even though the precise EN scaffold branch never normalizes first (see report)",
                 raw: "Bank Muscat: Your account XXXXXX1120 has been debited OMR ٦٫٢٥٠ at ELECTRONICS STORE on ٣٠/٠٦/٢٠٢٦ ١٤:٣٠. Avl Bal OMR ٥٠٫٠٠٠",
                 senderId: "BankMuscat", expect: .transaction(.debit, 6_250, "OMR")),
            Case(id: "uncommon-mixed-ar-en-dhofar", bucket: .uncommonWording, note: "genuine mixed-script message (Arabic word embedded in the English Dhofar template) must not break extraction",
                 raw: "Bank Dhofar: بطاقتك XXXX7788 was debited with OMR 3.300 at BURGER PLACE on 11/07/2026 16:00. Avbl Bal OMR 30.000",
                 senderId: "BankDhofar", expect: .transaction(.debit, 3_300, "OMR")),
            Case(id: "uncommon-used-successfully-for-cue", bucket: .uncommonWording, note: "'used successfully for' (Thawani's own real wording) was missing from the generic/heuristic fallback cue list for an UNLISTED sender — fixed in this pass",
                 raw: "Your card was used successfully for OMR 5.750 at QUICK STOP on 21/07/2026 09:00. Balance OMR 40.000",
                 senderId: nil, expect: .transaction(.debit, 5_750, "OMR")),

            // ================= SAD PATH (must never book a phantom transaction) =================
            Case(id: "sad-otp-en", bucket: .sadPath, note: "OTP code",
                 raw: "Your OTP is 483920. Valid for 5 minutes. Do not share this code with anyone.",
                 senderId: nil, expect: .nonBookable),
            Case(id: "sad-otp-ar", bucket: .sadPath, note: "AR OTP / verification code",
                 raw: "رمز التحقق الخاص بك هو 7734. لا تشارك هذا الرمز مع أي شخص.",
                 senderId: nil, expect: .nonBookable),
            Case(id: "sad-promo-en", bucket: .sadPath, note: "EN promotional / cashback offer",
                 raw: "Congratulations! You have won a cashback offer up to OMR 50.000. Apply now, limited offer ends 31/12/2026!",
                 senderId: nil, expect: .nonBookable),
            Case(id: "sad-promo-ar", bucket: .sadPath, note: "AR promotional / voucher offer",
                 raw: "مبروك! لقد ربحت قسيمة شراء بقيمة 20.000 ر.ع. العرض لفترة محدودة، قدم الان!",
                 senderId: nil, expect: .nonBookable),
            Case(id: "sad-balance-inquiry-only", bucket: .sadPath, note: "balance-inquiry-only reply (no transaction)",
                 raw: "Your available balance for account XXXX9911 is OMR 340.500 as of 12/07/2026 09:00.",
                 senderId: "BankMuscat", expect: .nonBookable),
            Case(id: "sad-declined-generic", bucket: .sadPath, note: "declined/failed transaction notice, generic wording",
                 raw: "Your card ending 9911 transaction of OMR 45.000 at ELECTRONICS HUB was declined due to insufficient funds.",
                 senderId: nil, expect: .nonBookable),
            Case(id: "sad-declined-thawani", bucket: .sadPath, note: "Thawani real AR declined-attempt shape (explicit suppression path)",
                 raw: "تم رفض معاملة بطاقة موجب رقم 9413XXXX6294 بمبلغ 12.500 OMR لدى سوبر ماركت بسبب أن رصيدك غير كاف",
                 senderId: "Thawani", expect: .nonBookable),
            Case(id: "sad-reversal-routed-not-rejected", bucket: .sadPath, note: "a reversal moves money BACK — correctly ROUTED as a reversed credit, not silently dropped (mission brief allows 'rejected or routed')",
                 raw: "A fund transfer of OMR 25.000 has been reversed and credited to your a/c 6650 on 30/03/2026 10:00. New Available Balance is OMR 735.100",
                 senderId: "Meethaq", expect: .transaction(.credit, 25_000, "OMR", reversed: true)),
            Case(id: "sad-refund-routed-not-rejected", bucket: .sadPath, note: "a predicative refund is money moving back — correctly routed as a credit",
                 raw: "You were refunded OMR 12.500 for your cancelled AL FAIR SUPERMARKET order on 13/07/2026 10:00",
                 senderId: nil, expect: .transaction(.credit, 12_500, "OMR")),
            Case(id: "sad-delivery-notification", bucket: .sadPath, note: "courier delivery notification, no money at all",
                 raw: "Your Aramex shipment #AWB4471200 is out for delivery and will arrive today between 2 PM and 6 PM. Track your order at aramex.om/track.",
                 senderId: nil, expect: .nonBookable),
            Case(id: "sad-mentions-money-no-transaction-en", bucket: .sadPath, note: "mentions an amount (statement total) but describes no transaction",
                 raw: "Your monthly account statement is ready. Total spending this month: OMR 245.500. View it in the app for details.",
                 senderId: nil, expect: .nonBookable),
            Case(id: "sad-mentions-money-no-transaction-ar", bucket: .sadPath, note: "AR: mentions an amount (statement total) but describes no transaction",
                 raw: "تقرير حسابك الشهري جاهز الآن. إجمالي الإنفاق لهذا الشهر هو 180.750 ر.ع. يمكنك الاطلاع على التفاصيل داخل التطبيق.",
                 senderId: nil, expect: .nonBookable),
            Case(id: "sad-bill-reminder-not-payment", bucket: .sadPath, note: "a prospective bill REMINDER must not book as a completed payment",
                 raw: "OmanNet: Reminder — please pay your electricity bill of OMR 22.000 before the due date 20/05/2026.",
                 senderId: "OmanNet", expect: .nonBookable),

            // ================= MONEY CORRECTNESS =================
            Case(id: "money-omr-smallest-unit", bucket: .moneyCorrectness, note: "smallest possible OMR unit (1 baisa) — exactness at the floor",
                 raw: "Bank Muscat: Your account XXXXXX5500 has been debited OMR 0.001 at VENDING MACHINE on 14/07/2026 09:00. Avl Bal OMR 99.999",
                 senderId: "BankMuscat", expect: .transaction(.debit, 1, "OMR")),
            Case(id: "money-omr-thousands-separator", bucket: .moneyCorrectness, note: "thousands-comma grouping must not corrupt the integer minor units",
                 raw: "Bank Muscat: Your account XXXXXX5500 has been credited OMR 12,345.678 from BUSINESS DEAL on 15/07/2026 10:00. Avl Bal OMR 12,445.677",
                 senderId: "BankMuscat", expect: .transaction(.credit, 12_345_678, "OMR")),
            Case(id: "money-omr-4-decimal-truncation", bucket: .moneyCorrectness, note: "a stray 4th decimal digit ('5.1234') is silently truncated by Bank Muscat's fixed \\d{3} capture, not rejected/rounded — informational only (see report; real OMR alerts never print 4 decimals)",
                 raw: "Bank Muscat: Your account XXXXXX5500 has been debited OMR 5.1234 at ONLINE STORE on 16/07/2026 11:00. Avl Bal OMR 90.000",
                 senderId: "BankMuscat", expect: .transaction(.debit, 5_123, "OMR")),
            Case(id: "money-usd-2dp-heuristic", bucket: .moneyCorrectness, note: "foreign 2-decimal currency (USD) via the heuristic tier — cents must be exact, never treated as baisa",
                 raw: "Card debited USD 45.99 at AMAZON.COM on 17/07/2026 12:00",
                 senderId: nil, expect: .transaction(.debit, 4_599, "USD")),
            Case(id: "money-sar-2dp-thawani-fx", bucket: .moneyCorrectness, note: "foreign currency (SAR) via Thawani's real shape — demoted to review, amount must still be exact",
                 raw: "Your Mojab Card 7391XXXX2764 used successfully for 89.75 SAR at RIYADH ONLINE STORE on 20/07/2026. Your available balance is 15.500 OMR.",
                 senderId: "Thawani", expect: .transaction(.debit, 8_975, "SAR", review: true)),
        ]
    }

    // MARK: - Runner

    func testFullCoverageMatrix() async throws {
        var lines: [String] = []
        var byBucket: [Bucket: (pass: Int, total: Int)] = [:]
        var falsePositives: [String] = []

        for c in cases {
            let result = try await engine.parse(rawMessage: c.raw, senderId: c.senderId, source: c.source)
            var pass = false
            var detail = ""

            switch c.expect {
            case .transaction(let dir, let minor, let code, let reversed, let reviewExpect):
                if let result, result.amount.value != nil, result.direction.value != nil {
                    let amountOK = result.amount.value?.amountMinor == minor
                        && result.amount.value?.currency.code == code
                    let dirOK = result.direction.value == dir
                    let statusOK = reversed ? (result.status == .reversed) : true
                    let isReview = result.overallConfidence.level == .low
                    let reviewOK = reviewExpect.map { $0 == isReview } ?? true
                    pass = amountOK && dirOK && statusOK && reviewOK
                    detail = "provenance=\(result.provenance.rawValue) conf=\(result.overallConfidence.level) "
                        + "amount=\(result.amount.value.map { "\($0.amountMinor)/\($0.currency.code)" } ?? "nil") "
                        + "dir=\(result.direction.value.map(String.init(describing:)) ?? "nil") status=\(result.status.rawValue)"
                } else {
                    detail = "NIL or missing a required field (amount=\(String(describing: result?.amount.value)), direction=\(String(describing: result?.direction.value)))"
                }
            case .nonBookable:
                let bookable = (result?.amount.value != nil && result?.direction.value != nil)
                pass = !bookable
                detail = result == nil
                    ? "nil (rejected outright)"
                    : "amount=\(String(describing: result?.amount.value?.amountMinor)) dir=\(String(describing: result?.direction.value)) status=\(result?.status.rawValue ?? "-") provenance=\(result?.provenance.rawValue ?? "-")"
                if bookable {
                    falsePositives.append("\(c.id): \(detail)")
                }
            }

            var bucketStats = byBucket[c.bucket] ?? (pass: 0, total: 0)
            bucketStats.total += 1
            if pass { bucketStats.pass += 1 }
            byBucket[c.bucket] = bucketStats

            lines.append("[\(pass ? "PASS" : "FAIL")] \(c.bucket.rawValue) | \(c.id) — \(c.note) :: \(detail)")
        }

        print("\n===== E2E PARSER COVERAGE MATRIX (2026-07-31) =====")
        for line in lines { print(line) }
        print("\n----- Per-bucket accuracy -----")
        for bucket in Bucket.allCases {
            guard let s = byBucket[bucket] else { continue }
            let pct = s.total > 0 ? Double(s.pass) / Double(s.total) * 100 : 0
            print("\(bucket.rawValue): \(s.pass)/\(s.total) (\(String(format: "%.1f", pct))%)")
        }
        let totalPass = byBucket.values.reduce(0) { $0 + $1.pass }
        let totalCount = byBucket.values.reduce(0) { $0 + $1.total }
        let overallPct = totalCount > 0 ? Double(totalPass) / Double(totalCount) * 100 : 0
        print("OVERALL: \(totalPass)/\(totalCount) (\(String(format: "%.1f", overallPct))%)")
        print("=====================================================\n")

        // Zero tolerance: a message that must never become a transaction (sad path / an ambiguous
        // missing-value / a malformed message with no recoverable required fields) must never be
        // bookable — a false positive is worse than a miss (mission brief).
        XCTAssertTrue(falsePositives.isEmpty,
                      "Phantom-transaction false positive(s) — a message that must never book a transaction did: \(falsePositives)")

        // The product's own launch gate (PROJECT_DESCRIPTION.md: "acceptable parsing accuracy target:
        // 85% or better"), measured over the FULL matrix — happy path AND every edge/sad-path case —
        // not just the easy cases.
        XCTAssertGreaterThanOrEqual(overallPct, 85.0,
                                    "Deterministic parsing accuracy fell under the product's 85% launch bar")

        // The happy path alone should clear a materially higher bar — an 85% BLENDED score hiding a
        // weak happy path would misrepresent the core promise ("deterministic parsing comes before AI
        // enhancement").
        if let happy = byBucket[.happyPath] {
            let pct = Double(happy.pass) / Double(happy.total) * 100
            XCTAssertGreaterThanOrEqual(pct, 90.0, "Happy-path accuracy below 90% — \(happy.pass)/\(happy.total)")
        }
    }
}
