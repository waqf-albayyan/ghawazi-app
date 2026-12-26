// Cold-start merchant→category seed: gives the learning loop useful defaults before the user corrects anything.
import Foundation

/// A small, deterministic starter map from a canonical merchant name (the form `MerchantNormalizer`
/// produces) to a default category, used to **seed** the learning loop at first launch (v0.13.6).
///
/// Why this exists: the self-feeding pipeline only categorizes a merchant after the user has corrected
/// it `threshold` times — so a brand-new install categorizes nothing until the user does the work. That
/// is exactly the cold-start gap the product calls out ("improve the self-feeding learning pipeline
/// especially at startup"). Seeding promotes these mappings as **low-priority learned rules** so common
/// Oman/Gulf and global merchants categorize on day one, with **no AI and no network** — and a real user
/// correction (priority 0) always overrides a seed (priority `seedPriority`, below 0).
///
/// The map is keyed on the merchant's **canonical** name and the category's **English name** (not its
/// UUID), then resolved against the live catalog at seed time — so it can never drift out of sync with
/// the category id constants. Pairs whose category isn't present are skipped.
enum MerchantCategorySeed {

    /// Seeds sit just below user corrections so the user always wins. Negative on purpose.
    static let seedPriority = -1

    /// `(canonical merchant, category English name)`. The merchant names mirror `MerchantNormalizer`'s
    /// canonical outputs, so a noisy real merchant ("LULU HYPERMARKET BARKA OM") normalizes to the same
    /// key the seed is stored under and the lookup hits. Extend freely — this is config, not a contract.
    static let mappings: [(merchant: String, categoryEn: String)] = [
        // Grocery / hypermarkets
        ("Lulu Hypermarket", "Grocery"),
        ("Carrefour",        "Grocery"),
        ("Nesto",            "Grocery"),
        ("Spar",             "Grocery"),
        ("Sultan Center",    "Grocery"),
        ("Khimji's Mart",    "Grocery"),
        ("Al Meera",         "Grocery"),
        // Fuel / transport
        ("OmanOil",          "Transportation"),
        ("Shell",            "Transportation"),
        ("Al Maha",          "Transportation"),
        ("Careem",           "Transportation"),
        ("Uber",             "Transportation"),
        // Telco / connectivity
        ("Omantel",          "Phone"),
        ("Ooredoo",          "Phone"),
        ("Vodafone",         "Phone"),
        // Pharmacy / medical
        ("Life Pharmacy",    "Medical"),
        ("Muscat Pharmacy",  "Medical"),
        // Food delivery & dining
        ("Talabat",          "Food & Drink"),
        ("Marsool",          "Food & Drink"),
        ("Starbucks",        "Food & Drink"),
        ("KFC",              "Food & Drink"),
        ("McDonald's",       "Food & Drink"),
        ("Burger King",      "Food & Drink"),
        ("Pizza Hut",        "Food & Drink"),
        ("Domino's",         "Food & Drink"),
        ("Tim Hortons",      "Food & Drink"),
        ("Costa Coffee",     "Food & Drink"),
        ("Subway",           "Food & Drink"),
        ("Dunkin",           "Food & Drink"),
        ("Hardees",          "Food & Drink"),
        ("Papa Johns",       "Food & Drink"),
        ("Texas Chicken",    "Food & Drink"),
        ("Caribou Coffee",   "Food & Drink"),
        // Grocery (more Oman/Gulf)
        ("Grand Hyper",      "Grocery"),
        ("Al Fair",          "Grocery"),
        ("Safeer",           "Grocery"),
        // Shopping / marketplaces
        ("Amazon",           "Shopping"),
        ("Noon",             "Shopping"),
        ("SHEIN",            "Shopping"),
        ("AliExpress",       "Shopping"),
        ("Microsoft",        "Shopping"),
        ("Apple",            "Shopping"),
        ("Centrepoint",      "Shopping"),
        ("Jarir",            "Shopping"),
        ("Sharaf DG",        "Shopping"),
        ("Home Centre",      "Shopping"),
        ("Max Fashion",      "Shopping"),
        ("Babyshop",         "Shopping"),
        ("Namshi",           "Shopping"),
        // Medical
        ("Aster Pharmacy",   "Medical"),
        // Entertainment / subscriptions
        ("Netflix",          "Entertainment"),
        ("Spotify",          "Entertainment"),
        ("VOX Cinemas",      "Entertainment"),
        ("Novo Cinemas",     "Entertainment"),
        // Travel
        ("Oman Air",         "Travel"),
        ("SalamAir",         "Travel"),
        // F4 — cash machines are transfers, not spending: ATM = bank→cash (a debit), CDM = cash→bank
        // (a credit). Both map to the ATM (transfer) category so reports/insights exclude them. Canonical
        // English + Arabic forms the normalizer folds common bank-SMS merchant text to.
        ("ATM",                  "ATM"),
        ("ATM Withdrawal",       "ATM"),
        ("Cash Withdrawal",      "ATM"),
        ("CDM",                  "ATM"),
        ("Cash Deposit",         "ATM"),
        ("Cash Deposit Machine", "ATM"),
        ("صراف آلي",             "ATM"),
        ("سحب نقدي",             "ATM"),
        ("إيداع نقدي",           "ATM"),
    ]

    /// Resolve the map against `categories` into seed rules. A pair whose category name isn't in the
    /// catalog is dropped (so a trimmed catalog never crashes seeding).
    static func rules(categories: [Category], now: Date = Date()) -> [Rule] {
        mappings.compactMap { mapping in
            guard let category = categories.first(where: { $0.nameEn == mapping.categoryEn }) else { return nil }
            return Rule.learnedMerchantToCategory(
                merchant: mapping.merchant,
                categoryId: category.id,
                priority: seedPriority,
                createdAt: now
            )
        }
    }
}
