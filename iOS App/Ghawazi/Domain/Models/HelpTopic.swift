// Static, localized help content (#127 help center, #132 bilingual glossary). Pure value types with
// NO Apple-UI or storage dependency, so the catalog is trivially unit-testable and reusable on Android.
//
// Arabic is a first-class language (PROJECT_DESCRIPTION): every topic and glossary term carries BOTH an
// English and an Arabic string by construction — there is no way to author one without the other — and
// `localized(...)` resolves by the active language code exactly like `UpgradePrompt.title(locale:)`.
// All content is bundled and works fully offline; nothing here makes a network call.
import Foundation

/// A bilingual string pair. Mirrors the en/ar fields on `UpgradePrompt`: the type system forces both
/// languages to be supplied, so a help topic can never ship English-only.
public struct LocalizedText: Equatable, Hashable, Sendable {
    public let en: String
    public let ar: String

    public init(en: String, ar: String) {
        self.en = en
        self.ar = ar
    }

    /// Arabic when the active language is Arabic, English otherwise — same rule the entitlement prompts use.
    public func resolved(_ locale: Locale = .current) -> String {
        locale.language.languageCode?.identifier == "ar" ? ar : en
    }
}

/// One article in the in-app help center: a titled, sectioned answer to a common question. `id` is a
/// stable slug (not a UUID) so deep links and "seen" markers survive across launches and translations.
public struct HelpTopic: Equatable, Hashable, Sendable, Identifiable {

    /// Coarse grouping for the browse list. Raw values are stable slugs used for analytics/deep-links.
    public enum Category: String, CaseIterable, Sendable, Identifiable {
        case gettingStarted
        case parsing
        case privacy
        case localEdition
        case troubleshooting

        public var id: String { rawValue }

        /// Section header copy, bilingual.
        public var title: LocalizedText {
            switch self {
            case .gettingStarted:  return LocalizedText(en: "Getting started", ar: "البداية")
            case .parsing:         return LocalizedText(en: "Reading messages", ar: "قراءة الرسائل")
            case .privacy:         return LocalizedText(en: "Privacy & data", ar: "الخصوصية والبيانات")
            case .localEdition:         return LocalizedText(en: "On this iPhone", ar: "على هذا الآيفون")
            case .troubleshooting: return LocalizedText(en: "Troubleshooting", ar: "حل المشكلات")
            }
        }
    }

    public let id: String
    public let category: Category
    /// SF Symbol for the row icon — flat, monochrome (brand discipline: no gradients/glows).
    public let systemImage: String
    public let title: LocalizedText
    /// The article body. Plain text with `\n\n` paragraph breaks; rendered as stacked paragraphs.
    public let body: LocalizedText

    public init(id: String, category: Category, systemImage: String,
                title: LocalizedText, body: LocalizedText) {
        self.id = id
        self.category = category
        self.systemImage = systemImage
        self.title = title
        self.body = body
    }
}

/// The bundled help-center catalog. Static, offline, deterministic — the single source of truth the
/// browse UI renders. Ordered within each category for a stable, hand-curated reading order.
public enum HelpCatalog {

    public static let topics: [HelpTopic] = [
        HelpTopic(
            id: "add-transaction-manually",
            category: .gettingStarted,
            systemImage: "square.and.pencil",
            title: LocalizedText(en: "Add a transaction manually",
                                 ar: "إضافة معاملة يدويًا"),
            body: LocalizedText(
                en: "Tap the add button on the Transactions screen, then enter the amount, choose debit or credit, pick the account, and save. Manual entry always works — even fully offline — so you are never blocked from recording money in or out.",
                ar: "اضغط على زر الإضافة في شاشة المعاملات، ثم أدخل المبلغ، واختر سحبًا أو إيداعًا، وحدد الحساب، ثم احفظ. الإدخال اليدوي يعمل دائمًا — حتى بدون اتصال بالإنترنت — لذلك لا شيء يمنعك من تسجيل دخول أو خروج الأموال.")
        ),
        HelpTopic(
            id: "automatic-input",
            category: .gettingStarted,
            systemImage: "bolt.badge.automatic",
            title: LocalizedText(en: "Record transactions automatically",
                                 ar: "تسجيل المعاملات تلقائيًا"),
            body: LocalizedText(
                en: "Use Shortcuts to pass bank alerts to Ghawazi on this iPhone. Existing automations still work. Check uncertain results in Settings ▸ Tools ▸ Review queue, or enter transactions manually.",
                ar: "استخدم تطبيق الاختصارات لتمرير تنبيهات البنك إلى غوازي على هذا الآيفون. تستمر الأتمتة التي أعددتها سابقًا في العمل. راجع النتائج غير المؤكدة في الإعدادات ◂ الأدوات ◂ قائمة المراجعة، أو أدخل المعاملات يدويًا.")
        ),
        HelpTopic(
            id: "how-parsing-works",
            category: .parsing,
            systemImage: "text.magnifyingglass",
            title: LocalizedText(en: "How Ghawazi reads a message",
                                 ar: "كيف يقرأ غوازي الرسالة"),
            body: LocalizedText(
                en: "Ghawazi reads bank messages with on-device patterns first — no internet, no AI. It pulls the amount, whether it is a debit or credit, the account, the date, the balance, and the merchant. When it isn't sure, the transaction is sent to your review queue so you can confirm or correct it.",
                ar: "يقرأ غوازي رسائل البنك باستخدام أنماط على الجهاز أولًا — بدون إنترنت وبدون ذكاء اصطناعي. يستخرج المبلغ، وما إذا كان سحبًا أو إيداعًا، والحساب، والتاريخ، والرصيد، والتاجر. وعندما لا يكون متأكدًا، تُرسل المعاملة إلى قائمة المراجعة لتؤكدها أو تصححها.")
        ),
        HelpTopic(
            id: "teach-new-format",
            category: .parsing,
            systemImage: "wand.and.stars",
            title: LocalizedText(en: "Teach Ghawazi a new message format",
                                 ar: "علّم غوازي صيغة رسالة جديدة"),
            body: LocalizedText(
                en: "If a message wasn't read correctly, open Settings ▸ Capture & Automation ▸ Test the parser, paste the message, and correct the fields. Ghawazi learns the layout and reads that format on its own next time. You can also save an unread message on your phone to teach it later.",
                ar: "إذا لم تُقرأ رسالة بشكل صحيح، افتح الإعدادات ◂ الالتقاط والأتمتة ◂ اختبر المحلّل، والصق الرسالة، وصحّح الحقول. يتعلم غوازي التنسيق ويقرأ تلك الصيغة بنفسه في المرة القادمة. يمكنك أيضًا حفظ الرسالة على هاتفك لتعليم غوازي صيغتها لاحقًا.")
        ),
        HelpTopic(
            id: "review-queue",
            category: .parsing,
            systemImage: "tray.full",
            title: LocalizedText(en: "Review low-confidence transactions",
                                 ar: "مراجعة المعاملات منخفضة الثقة"),
            body: LocalizedText(
                en: "When Ghawazi isn't fully sure about a parsed transaction, it lands in the review queue (Settings ▸ Tools ▸ Review queue) instead of being accepted silently. Confirm the ones that look right and correct the rest — your corrections make future reading more accurate.",
                ar: "عندما لا يكون غوازي متأكدًا تمامًا من معاملة مُحلّلة، تظهر في قائمة المراجعة (الإعدادات ◂ الأدوات ◂ قائمة المراجعة) بدلًا من قبولها بصمت. أكّد ما يبدو صحيحًا وصحّح الباقي — تصحيحاتك تجعل القراءة المستقبلية أدق.")
        ),
        HelpTopic(
            id: "where-data-lives",
            category: .privacy,
            systemImage: "lock.shield",
            title: LocalizedText(en: "Where your data is stored",
                                 ar: "أين تُخزَّن بياناتك"),
            body: LocalizedText(
                en: "Ghawazi keeps your ledger on this iPhone. You can lock the app and choose whether to keep unreadable messages and when to delete receipt images in Settings. Encrypted backups and files you share can exist outside the app. Keep those copies safe.",
                ar: "يحتفظ غوازي بسجلّك المالي على هذا الآيفون. يمكنك قفل التطبيق والتحكّم في حفظ الرسائل التي تعذّرت قراءتها ومدة الاحتفاظ بصور الإيصالات من الإعدادات. احمِ النسخ الاحتياطية المشفّرة والملفات التي تشاركها، فقد تُحفظ خارج التطبيق.")
        ),
        HelpTopic(
            id: "offline-first",
            category: .privacy,
            systemImage: "wifi.slash",
            title: LocalizedText(en: "Using Ghawazi offline",
                                 ar: "استخدام غوازي دون اتصال"),
            body: LocalizedText(
                en: "Enter transactions, read bank messages, scan receipts, import supported PDF statements and view reports offline. Opening support links or accessing files in iCloud Drive may need an internet connection.",
                ar: "يمكنك إدخال المعاملات وقراءة رسائل البنك ومسح الإيصالات واستيراد كشوف الحساب المدعومة بصيغة PDF وعرض التقارير دون اتصال. قد تحتاج إلى الإنترنت لفتح روابط الدعم أو الوصول إلى الملفات في آي كلاود.")
        ),
        HelpTopic(
            id: "app-switcher-blur",
            category: .privacy,
            systemImage: "eye.slash",
            title: LocalizedText(en: "Hide Ghawazi in the app switcher",
                                 ar: "إخفاء غوازي في مبدّل التطبيقات"),
            body: LocalizedText(
                en: "By default Ghawazi covers its screen in the app switcher and when it detects screen recording or mirroring. This cannot prevent screenshots. Check Hide in app switcher in Settings ▸ Privacy & Security before sharing your screen.",
                ar: "يخفي غوازي محتوى الشاشة افتراضيًا في مبدّل التطبيقات وعند اكتشاف تسجيل الشاشة أو عكسها. لا يمنع ذلك التقاط صور للشاشة. قبل مشاركة شاشتك، تحقّق من خيار الإخفاء في مبدّل التطبيقات ضمن الإعدادات ◂ الخصوصية والأمان.")
        ),
        HelpTopic(
            id: "local-edition",
            category: .localEdition,
            systemImage: "iphone",
            title: LocalizedText(en: "What changed for existing customers?",
                                 ar: "ما الذي تغيّر للعملاء الحاليين؟"),
            body: LocalizedText(
                en: "Ghawazi is free and runs on your iPhone without a Ghawazi account or subscription. Existing records on this phone stay here. Ghawazi no longer syncs between devices. Before changing phones, open Settings ▸ Data & Backup ▸ Export data and save a complete encrypted backup. For previous account or data requests, open Settings ▸ Help & Support.",
                ar: "غوازي مجاني ويعمل على الآيفون دون حساب في غوازي أو اشتراك. تبقى السجلات الموجودة على هذا الهاتف فيه. توقفت المزامنة بين الأجهزة عبر غوازي. قبل تغيير هاتفك، افتح الإعدادات ◂ البيانات والنسخ الاحتياطي ◂ تصدير البيانات واحفظ نسخة احتياطية كاملة ومشفّرة. لطلبات تخص حسابًا سابقًا أو بياناته، افتح الإعدادات ◂ المساعدة والدعم.")
        ),
        HelpTopic(
            id: "ai-on-free",
            category: .localEdition,
            systemImage: "sparkles",
            title: LocalizedText(en: "How does Ghawazi use AI?",
                                 ar: "كيف يستخدم غوازي الذكاء الاصطناعي؟"),
            body: LocalizedText(
                en: "Ghawazi checks local patterns first. On supported devices, on-device AI starts enabled and respects your earlier choice. To change it, open Settings ▸ Capture & Automation. Messages and corrections are never uploaded for training.",
                ar: "يفحص غوازي الأنماط المحلية أولًا. يعمل الذكاء الاصطناعي على الجهاز افتراضيًا في الأجهزة المدعومة، ويحترم اختيارك السابق. لتغيير اختيارك افتح الإعدادات ◂ الالتقاط والأتمتة. لا يرفع غوازي رسائلك أو تصحيحاتك للتدريب.")
        ),
        HelpTopic(
            id: "message-not-read",
            category: .troubleshooting,
            systemImage: "exclamationmark.bubble",
            title: LocalizedText(en: "A message wasn't read",
                                 ar: "لم تُقرأ رسالة"),
            body: LocalizedText(
                en: "In Help & feedback, choose Save an unread message to keep it on your device. Then open Settings ▸ Capture & Automation ▸ Test the parser to paste and correct it — Ghawazi will learn the format. You can also run the parsing self-check (Advanced) to confirm reading is working on known samples.",
                ar: "من المساعدة والملاحظات، اختر «حفظ رسالة تعذّرت قراءتها» لحفظها على جهازك. ثم افتح الإعدادات ◂ الالتقاط والأتمتة ◂ اختبر المحلّل للصقها وتصحيحها — وسيتعلم غوازي التنسيق. يمكنك أيضًا تشغيل الفحص الذاتي للتحليل (متقدم) للتأكد من أن القراءة تعمل على العينات المعروفة.")
        ),
        HelpTopic(
            id: "wrong-amount-or-balance",
            category: .troubleshooting,
            systemImage: "dollarsign.circle",
            title: LocalizedText(en: "An amount or balance looks wrong",
                                 ar: "مبلغ أو رصيد يبدو خاطئًا"),
            body: LocalizedText(
                en: "Open the transaction and tap to edit any field. Amounts are stored to the currency's exact precision (the Omani rial uses three decimals), so editing keeps full accuracy. If many messages read the same field wrong, teach the format in Settings ▸ Capture & Automation ▸ Test the parser.",
                ar: "افتح المعاملة واضغط لتعديل أي حقل. تُخزَّن المبالغ بدقة العملة الكاملة (يستخدم الريال العُماني ثلاث خانات عشرية)، لذا يحافظ التعديل على الدقة الكاملة. وإذا قرأت رسائل كثيرة الحقل نفسه بشكل خاطئ، فعلّم التنسيق في الإعدادات ◂ الالتقاط والأتمتة ◂ اختبر المحلّل.")
        )
    ]

    /// Topics for one category, in catalog order.
    public static func topics(in category: HelpTopic.Category) -> [HelpTopic] {
        topics.filter { $0.category == category }
    }

    /// Case-insensitive search across the title + body of BOTH languages, so an Arabic user can search
    /// in either language and an English query still finds an Arabic-only match. Empty query → all topics.
    public static func search(_ query: String) -> [HelpTopic] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return topics }
        return topics.filter { topic in
            [topic.title.en, topic.title.ar, topic.body.en, topic.body.ar]
                .contains { $0.lowercased().contains(q) }
        }
    }
}

/// One AR/EN finance term for the bilingual glossary (#132). A static, localized model — the term, its
/// translation, and a short plain-language definition in each language.
public struct GlossaryTerm: Equatable, Hashable, Sendable, Identifiable {
    /// Stable slug.
    public let id: String
    public let term: LocalizedText
    public let definition: LocalizedText

    public init(id: String, term: LocalizedText, definition: LocalizedText) {
        self.id = id
        self.term = term
        self.definition = definition
    }
}

/// The bundled bilingual finance glossary. Offline, deterministic, sorted on read by the active language.
public enum Glossary {

    public static let terms: [GlossaryTerm] = [
        GlossaryTerm(
            id: "debit",
            term: LocalizedText(en: "Debit", ar: "خصم"),
            definition: LocalizedText(
                en: "Money leaving your account — a purchase, withdrawal, or payment.",
                ar: "أموال تخرج من حسابك — عملية شراء أو سحب أو دفع.")
        ),
        GlossaryTerm(
            id: "credit",
            term: LocalizedText(en: "Credit", ar: "إيداع"),
            definition: LocalizedText(
                en: "Money coming into your account — salary, a refund, or a transfer in.",
                ar: "أموال تدخل إلى حسابك — راتب أو استرداد أو تحويل وارد.")
        ),
        GlossaryTerm(
            id: "balance",
            term: LocalizedText(en: "Balance", ar: "الرصيد"),
            definition: LocalizedText(
                en: "The amount of money currently in an account.",
                ar: "مقدار الأموال الموجودة حاليًا في الحساب.")
        ),
        GlossaryTerm(
            id: "available-balance",
            term: LocalizedText(en: "Available balance", ar: "الرصيد المتاح"),
            definition: LocalizedText(
                en: "The part of your balance you can spend right now, after holds and pending items.",
                ar: "الجزء من رصيدك الذي يمكنك إنفاقه الآن، بعد الحجوزات والعمليات المعلقة.")
        ),
        GlossaryTerm(
            id: "merchant",
            term: LocalizedText(en: "Merchant", ar: "التاجر"),
            definition: LocalizedText(
                en: "The store or business where a payment was made.",
                ar: "المتجر أو النشاط التجاري الذي تمت فيه عملية الدفع.")
        ),
        GlossaryTerm(
            id: "statement",
            term: LocalizedText(en: "Statement", ar: "كشف الحساب"),
            definition: LocalizedText(
                en: "A summary of all transactions on an account over a period.",
                ar: "ملخص لجميع المعاملات على الحساب خلال فترة زمنية.")
        ),
        GlossaryTerm(
            id: "minimum-payment",
            term: LocalizedText(en: "Minimum payment", ar: "الحد الأدنى للدفع"),
            definition: LocalizedText(
                en: "The smallest amount you must pay on a credit card by the due date to stay current.",
                ar: "أقل مبلغ يجب دفعه على بطاقة الائتمان قبل تاريخ الاستحقاق للبقاء منتظمًا.")
        ),
        GlossaryTerm(
            id: "due-date",
            term: LocalizedText(en: "Due date", ar: "تاريخ الاستحقاق"),
            definition: LocalizedText(
                en: "The day a bill or credit-card payment must be paid by.",
                ar: "اليوم الذي يجب فيه سداد فاتورة أو دفعة بطاقة ائتمان.")
        ),
        GlossaryTerm(
            id: "interest",
            term: LocalizedText(en: "Interest", ar: "الفائدة"),
            definition: LocalizedText(
                en: "The cost of borrowing money, usually a percentage charged over time.",
                ar: "تكلفة اقتراض المال، وعادةً نسبة مئوية تُحتسب بمرور الوقت.")
        ),
        GlossaryTerm(
            id: "profit-rate",
            term: LocalizedText(en: "Profit rate", ar: "معدل الربح"),
            definition: LocalizedText(
                en: "In Islamic banking, the agreed return on a financing product instead of interest.",
                ar: "في المصرفية الإسلامية، العائد المتفق عليه على منتج تمويلي بدلًا من الفائدة.")
        ),
        GlossaryTerm(
            id: "budget",
            term: LocalizedText(en: "Budget", ar: "الميزانية"),
            definition: LocalizedText(
                en: "A plan for how much you intend to spend in a category over a period.",
                ar: "خطة لمقدار ما تنوي إنفاقه في فئة معينة خلال فترة زمنية.")
        ),
        GlossaryTerm(
            id: "category",
            term: LocalizedText(en: "Category", ar: "الفئة"),
            definition: LocalizedText(
                en: "A label that groups similar spending, like groceries or transport.",
                ar: "تسمية تجمع الإنفاق المتشابه، مثل البقالة أو المواصلات.")
        ),
        GlossaryTerm(
            id: "transfer",
            term: LocalizedText(en: "Transfer", ar: "تحويل"),
            definition: LocalizedText(
                en: "Moving money from one account to another.",
                ar: "نقل الأموال من حساب إلى آخر.")
        ),
        GlossaryTerm(
            id: "baisa",
            term: LocalizedText(en: "Baisa", ar: "بيسة"),
            definition: LocalizedText(
                en: "The smallest unit of the Omani rial: 1,000 baisa make one rial, so OMR uses three decimals.",
                ar: "أصغر وحدة في الريال العُماني: 1000 بيسة تساوي ريالًا واحدًا، لذا يستخدم الريال العُماني ثلاث خانات عشرية.")
        )
    ]

    /// Terms sorted alphabetically by the active language's term label (Arabic uses a localized
    /// comparison so the order is correct in an RTL list).
    public static func sortedTerms(_ locale: Locale = .current) -> [GlossaryTerm] {
        terms.sorted {
            $0.term.resolved(locale).localizedCompare($1.term.resolved(locale)) == .orderedAscending
        }
    }

    /// Case-insensitive search across BOTH languages' term + definition. Empty query → sorted terms.
    public static func search(_ query: String, locale: Locale = .current) -> [GlossaryTerm] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return sortedTerms(locale) }
        return sortedTerms(locale).filter { term in
            [term.term.en, term.term.ar, term.definition.en, term.definition.ar]
                .contains { $0.lowercased().contains(q) }
        }
    }
}
