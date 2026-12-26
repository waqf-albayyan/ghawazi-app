// [comp pilot] merge target: iOS App/Ghawazi/UI/Metrics/MetricExplainer.swift — implemented
//
// Feature #7 — per-metric "What is this?" explainers. This generalizes the per-insight explanation
// pattern already shipping in `InsightDetailView.explanationKey(for:)` (UI/Home/InsightCards.swift) to
// EVERY KPI tile shown across Home / Reports, keyed by a stable metric id.
//
// Design mirrors the bilingual, offline, deterministic catalogs the help system already uses
// (`HelpCatalog`, `Glossary`, `ContextualTips`): every entry carries BOTH English and Modern Standard
// Arabic (فصحى) copy by construction, so a metric can never ship one-language-only. Pure value types
// with NO Apple-UI dependency, so the catalog is trivially unit-testable and reusable on Android.
//
// Copy discipline (brand): plain-language, calm, honest. Definitions describe what the number IS;
// methodology describes exactly how it is derived (no "AI magic"); each entry closes with a single
// coaching sentence that is a fact, never a prediction or a nudge to spend. No emoji — SF Symbols only.
import Foundation

// merge-dep: `LocalizedText` (iOS App/Ghawazi/Domain/Models/HelpTopic.swift) — the shared en/ar pair used
// by HelpTopic / GlossaryTerm / ContextualTip. Reused (not re-declared) so this catalog joins that family
// at merge time without a redeclaration conflict.

/// Stable identifier for a KPI tile. Raw values are the ids used throughout the UI and in analytics/
/// deep-links, so renaming a tile's copy never breaks the mapping. Adding a case forces the catalog's
/// `explainer(for:)` switch to cover it (compile-time exhaustiveness — no silent gaps).
public enum MetricID: String, CaseIterable, Sendable, Identifiable {
    /// Sum of debits (real spending) in the selected period and currency.
    case totalSpend
    /// Total spend divided by days elapsed in the period.
    case dailyAverage
    /// The single biggest debit in the period.
    case largestExpense
    /// How many transactions were recorded in the period.
    case transactionCount
    /// Share of total spend taken by the largest category.
    case spendConcentration
    /// Straight-line estimate of where total spend lands by month end.
    case eomProjection
    /// How many days the known balance lasts at the recent daily pace.
    case budgetRunway
    /// An estimate of what's still safe to spend for the rest of the month at the recent pace.
    case safeToSpend
    /// What remains of the active budget period's plan (target minus committed).
    case whatsLeft

    public var id: String { rawValue }
}

/// One metric's plain-language explanation: a title, what it is, how it's calculated, and one honest
/// coaching line — each bilingual. `systemImage` is a flat, monochrome SF Symbol (brand discipline:
/// no gradients/glows, never emoji) so a tile and its explainer sheet can share one glyph.
public struct MetricExplainer: Equatable, Hashable, Sendable, Identifiable {
    /// Equals the owning `MetricID.rawValue`.
    public let id: String
    public let systemImage: String
    public let title: LocalizedText
    /// What the number is, in one plain sentence.
    public let definition: LocalizedText
    /// Exactly how the number is derived — deterministic, transparent, no hand-waving.
    public let methodology: LocalizedText
    /// A single calm, honest observation. A fact about reading the metric — never a prediction.
    public let coaching: LocalizedText

    public init(
        id: String,
        systemImage: String,
        title: LocalizedText,
        definition: LocalizedText,
        methodology: LocalizedText,
        coaching: LocalizedText
    ) {
        self.id = id
        self.systemImage = systemImage
        self.title = title
        self.definition = definition
        self.methodology = methodology
        self.coaching = coaching
    }
}

/// The bundled per-metric explainer catalog — the single source of truth the KPI "What is this?" sheet
/// renders. Static, offline, deterministic. Mirrors `HelpCatalog` / `Glossary`.
public enum MetricExplainerCatalog {

    /// The explainer for a metric. Total (every `MetricID` case is covered by the switch below), so this
    /// never fails — unlike a dictionary force-unwrap, a new case won't compile until it's given copy.
    public static func explainer(for id: MetricID) -> MetricExplainer {
        switch id {
        case .totalSpend:         return totalSpend
        case .dailyAverage:       return dailyAverage
        case .largestExpense:     return largestExpense
        case .transactionCount:   return transactionCount
        case .spendConcentration: return spendConcentration
        case .eomProjection:      return eomProjection
        case .budgetRunway:       return budgetRunway
        case .safeToSpend:        return safeToSpend
        case .whatsLeft:          return whatsLeft
        }
    }

    /// Lookup by the raw string id a tile carries at runtime. Returns nil for an unknown id, so a caller
    /// can simply omit the "What is this?" affordance rather than crash on a typo.
    public static func explainer(forID rawID: String) -> MetricExplainer? {
        MetricID(rawValue: rawID).map(explainer(for:))
    }

    /// Every explainer, in `MetricID` declaration order (stable for a browse/QA list).
    public static let all: [MetricExplainer] = MetricID.allCases.map(explainer(for:))

    // MARK: - Entries

    static let totalSpend = MetricExplainer(
        id: MetricID.totalSpend.rawValue,
        systemImage: "sum",
        title: LocalizedText(en: "Total spend", ar: "إجمالي الإنفاق"),
        definition: LocalizedText(
            en: "The sum of everything that left your accounts in this period.",
            ar: "مجموع كل ما خرج من حساباتك خلال هذه الفترة."),
        methodology: LocalizedText(
            en: "Adds up every debit in the selected period and currency. Transfers between your own accounts and cash withdrawals are left out, so this reflects real spending — not money you simply moved.",
            ar: "يجمع كل عملية خصم في الفترة والعملة المحددتين. وتُستثنى التحويلات بين حساباتك والسحوبات النقدية، لذا يعكس هذا الرقم الإنفاق الفعلي — لا الأموال التي نقلتها فحسب."),
        coaching: LocalizedText(
            en: "It's the clearest single number for how much you're spending — worth checking before the month ends, not after.",
            ar: "إنه أوضح رقم منفرد لمقدار إنفاقك — يُفضَّل مراجعته قبل انتهاء الشهر لا بعده.")
    )

    static let dailyAverage = MetricExplainer(
        id: MetricID.dailyAverage.rawValue,
        systemImage: "chart.bar",
        title: LocalizedText(en: "Daily average", ar: "المتوسط اليومي"),
        definition: LocalizedText(
            en: "Your typical spending per day so far in this period.",
            ar: "إنفاقك المعتاد في اليوم حتى الآن خلال هذه الفترة."),
        methodology: LocalizedText(
            en: "Total spend divided by the number of days that have passed in the period. Early on, one large purchase can pull it up; it settles as more days go by.",
            ar: "إجمالي الإنفاق مقسومًا على عدد الأيام المنقضية في الفترة. وفي البداية قد ترفعه عملية شراء واحدة كبيرة، ثم يستقر مع مرور الأيام."),
        coaching: LocalizedText(
            en: "Multiply it by the days left to sense where the month is heading.",
            ar: "اضربه في عدد الأيام المتبقية لتستشعر إلى أين يتجه الشهر.")
    )

    static let largestExpense = MetricExplainer(
        id: MetricID.largestExpense.rawValue,
        systemImage: "creditcard",
        title: LocalizedText(en: "Largest expense", ar: "أكبر مصروف"),
        definition: LocalizedText(
            en: "Your single biggest purchase in this period.",
            ar: "أكبر عملية شراء منفردة في هذه الفترة."),
        methodology: LocalizedText(
            en: "The highest debit in the period and currency, with transfers and cash withdrawals excluded. Ties are broken the same way every time, so the same purchase is shown on each load.",
            ar: "أعلى عملية خصم في الفترة والعملة، مع استثناء التحويلات والسحوبات النقدية. وتُحسم الحالات المتساوية بالطريقة نفسها في كل مرة، فيظهر الشراء ذاته عند كل تحميل."),
        coaching: LocalizedText(
            en: "One large expense can define a month — it's worth knowing whether it was planned.",
            ar: "قد يحدد مصروف واحد كبير ملامح الشهر — ومن المفيد أن تعرف إن كان مخططًا له.")
    )

    static let transactionCount = MetricExplainer(
        id: MetricID.transactionCount.rawValue,
        systemImage: "number",
        title: LocalizedText(en: "Transactions", ar: "عدد المعاملات"),
        definition: LocalizedText(
            en: "How many transactions you recorded in this period.",
            ar: "عدد المعاملات التي سجّلتها في هذه الفترة."),
        methodology: LocalizedText(
            en: "Counts every transaction in the period — both money in and money out — across the accounts currently in view.",
            ar: "يحسب كل معاملة في الفترة — دخلًا كانت أم خرجًا — عبر الحسابات المعروضة حاليًا."),
        coaching: LocalizedText(
            en: "A rising count with steady totals usually just means smaller, more frequent purchases.",
            ar: "ارتفاع العدد مع ثبات الإجمالي يعني غالبًا مشتريات أصغر وأكثر تكرارًا.")
    )

    static let spendConcentration = MetricExplainer(
        id: MetricID.spendConcentration.rawValue,
        systemImage: "chart.pie",
        title: LocalizedText(en: "Spend concentration", ar: "تركّز الإنفاق"),
        definition: LocalizedText(
            en: "How much of your spending comes from your single largest purchase.",
            ar: "نسبة أكبر عملية شراء منفردة إلى إجمالي إنفاقك."),
        methodology: LocalizedText(
            en: "The largest purchase divided by total spending in this period, shown as a percentage. Transfers and unsettled events are excluded.",
            ar: "قيمة أكبر عملية شراء مقسومة على إجمالي الإنفاق في الفترة، كنسبة مئوية. تُستثنى التحويلات والمعاملات غير المسوّاة."),
        coaching: LocalizedText(
            en: "High concentration isn't bad in itself — it just shows where a change would matter most.",
            ar: "التركّز العالي ليس سيئًا بذاته — إنه يبيّن فقط أين يُحدث التغيير أكبر أثر.")
    )

    static let eomProjection = MetricExplainer(
        id: MetricID.eomProjection.rawValue,
        systemImage: "chart.line.uptrend.xyaxis",
        title: LocalizedText(en: "Month-end projection", ar: "توقّع نهاية الشهر"),
        definition: LocalizedText(
            en: "An estimate of where your total spend may land by the end of the month.",
            ar: "تقدير لِما قد يبلغه إجمالي إنفاقك بحلول نهاية الشهر."),
        methodology: LocalizedText(
            en: "Projects your current daily average across the days remaining in the month. It's a straight-line estimate from what you've spent so far — not a prediction of specific purchases.",
            ar: "يمدّ متوسطك اليومي الحالي على الأيام المتبقية من الشهر. وهو تقدير خطي مما أنفقته حتى الآن — لا تنبؤ بمشتريات بعينها."),
        coaching: LocalizedText(
            en: "Treat it as a direction of travel, not a promise — a quiet week brings it down.",
            ar: "اعتبره اتجاهًا لا وعدًا — فأسبوع هادئ يخفضه.")
    )

    static let budgetRunway = MetricExplainer(
        id: MetricID.budgetRunway.rawValue,
        systemImage: "hourglass",
        title: LocalizedText(en: "Budget runway", ar: "مدى الرصيد"),
        definition: LocalizedText(
            en: "How many days your money would last at your recent pace.",
            ar: "كم يومًا قد يدوم رصيدك إذا واصلت وتيرتك الأخيرة."),
        methodology: LocalizedText(
            en: "Divides your known balance by your recent average daily spending. It assumes that pace holds and doesn't count income you haven't received yet.",
            ar: "يقسم رصيدك المعروف على متوسط إنفاقك اليومي الأخير. ويفترض ثبات تلك الوتيرة، ولا يحتسب دخلًا لم تستلمه بعد."),
        coaching: LocalizedText(
            en: "It's a cushion check, not a countdown — income and a slower week both extend it.",
            ar: "إنه فحص لهامش الأمان لا عدٌّ تنازلي — فالدخل والأسبوع الأبطأ كلاهما يطيله.")
    )

    static let safeToSpend = MetricExplainer(
        id: MetricID.safeToSpend.rawValue,
        systemImage: "checkmark.shield",
        title: LocalizedText(en: "Safe to spend", ar: "المتاح للإنفاق"),
        definition: LocalizedText(
            en: "An estimate of what you can still spend for the rest of the month at your recent pace.",
            ar: "تقدير لما يمكنك إنفاقه لبقية الشهر وفق وتيرتك الأخيرة."),
        methodology: LocalizedText(
            en: "Starts from your balance and subtracts the spending you would expect over the days left, based on your recent daily average. It reads your own history, not a fixed budget, so it needs a few days of spending first.",
            ar: "يبدأ من رصيدك ويطرح الإنفاق المتوقع في الأيام المتبقية استنادًا إلى متوسطك اليومي الأخير. ويقرأ سجلك أنت لا ميزانية ثابتة، لذا يحتاج إلى بضعة أيام من الإنفاق أولًا."),
        coaching: LocalizedText(
            en: "It shifts as you spend and as income lands, so read it as a live guide, not a hard cap.",
            ar: "يتحرك مع إنفاقك ومع وصول الدخل، فاقرأه دليلًا حيًّا لا سقفًا صارمًا.")
    )

    static let whatsLeft = MetricExplainer(
        id: MetricID.whatsLeft.rawValue,
        systemImage: "wallet.pass",
        title: LocalizedText(en: "Left this period", ar: "المتبقي هذه الفترة"),
        definition: LocalizedText(
            en: "How much of the current budget period's plan you still have left to spend.",
            ar: "كم تبقّى لك من خطة الفترة الحالية لتنفقه."),
        methodology: LocalizedText(
            en: "Takes the target you set for the active period and subtracts what you have committed so far in it. It counts only the period whose dates cover today, so it reflects one plan at a time.",
            ar: "يأخذ الهدف الذي حددته للفترة النشطة ويطرح ما التزمت به فيها حتى الآن. ولا يحسب إلا الفترة التي تشمل تواريخها اليوم، فيعكس خطة واحدة في كل مرة."),
        coaching: LocalizedText(
            en: "A negative figure means you have gone past the plan for this period, not that your account is empty.",
            ar: "الرقم السالب يعني أنك تجاوزت خطة هذه الفترة، لا أن حسابك فارغ.")
    )
}
