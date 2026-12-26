// Islamic finance — seasonal spending envelopes (Ramadan, Eid al-Fitr, Eid al-Adha) with progress.
import Foundation

/// A well-known Islamic season an envelope can anchor to, so its date range is derived from the Hijri
/// calendar rather than hand-typed. `custom` lets the user set arbitrary dates for anything else.
public enum EnvelopeSeason: String, Codable, CaseIterable, Sendable, Identifiable {
    case ramadan
    case eidAlFitr
    case eidAlAdha
    case custom

    public var id: String { rawValue }

    public var displayNameEn: String {
        switch self {
        case .ramadan:   return "Ramadan"
        case .eidAlFitr: return "Eid al-Fitr"
        case .eidAlAdha: return "Eid al-Adha"
        case .custom:    return "Custom"
        }
    }

    public var displayNameAr: String {
        switch self {
        case .ramadan:   return "رمضان"
        case .eidAlFitr: return "عيد الفطر"
        case .eidAlAdha: return "عيد الأضحى"
        case .custom:    return "مخصص"
        }
    }

    public func displayName(locale: Locale = .current) -> String {
        locale.language.languageCode?.identifier == "ar" ? displayNameAr : displayNameEn
    }

    /// The Hijri month/day anchor for the season, or `nil` for `.custom`. Ramadan = month 9 (day 1 →
    /// end of month 9); Eid al-Fitr = 1 Shawwal (month 10); Eid al-Adha = 10 Dhu al-Hijjah (month 12).
    var hijriAnchor: (month: Int, day: Int)? {
        switch self {
        case .ramadan:   return (9, 1)
        case .eidAlFitr: return (10, 1)
        case .eidAlAdha: return (12, 10)
        case .custom:    return nil
        }
    }
}

/// A budget "envelope" for a season: a target amount the user sets aside, against which giving/spend is
/// tracked. `target` and `currency` define the goal; the live spent/saved figure is supplied by the
/// caller (summed from linked transactions or sadaqah). Integer minor units throughout. Free feature.
public struct SpendingEnvelope: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var season: EnvelopeSeason
    public var name: String
    public var target: Money
    /// Inclusive date window the envelope covers (for `.custom`, set directly; for a season, derive via
    /// `EnvelopeScheduler.dateRange`).
    public var startDate: Date
    public var endDate: Date
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        season: EnvelopeSeason,
        name: String,
        target: Money,
        startDate: Date,
        endDate: Date,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.season = season
        self.name = name
        self.target = target
        self.startDate = startDate
        self.endDate = endDate
        self.createdAt = createdAt
    }

    /// Inclusive date span as a range (clamped so start ≤ end).
    public var dateRange: ClosedRange<Date> {
        startDate <= endDate ? startDate...endDate : endDate...startDate
    }

    /// Whether `date` falls inside the envelope window.
    public func covers(_ date: Date) -> Bool { dateRange.contains(date) }
}

/// Progress of an envelope against a known committed amount. Pure value type; integer minor units.
public struct EnvelopeProgress: Hashable, Sendable {
    public let envelope: SpendingEnvelope
    /// Amount already committed (spent or set aside) toward this envelope, same currency as the target.
    public let committed: Money
    public let remaining: Money
    /// Progress as basis points (0…10000 = 0…100%), integer so no `Double` enters the model. Caps at
    /// 10000 for display, but `isOverBudget` still flags an overrun.
    public let progressBasisPoints: Int
    public let isOverBudget: Bool

    public init(envelope: SpendingEnvelope, committed: Money) {
        self.envelope = envelope
        self.committed = committed
        let targetMinor = envelope.target.amountMinor
        let remainingMinor = targetMinor - committed.amountMinor
        self.remaining = Money(amountMinor: remainingMinor, currency: envelope.target.currency)
        if targetMinor > 0 {
            let bp = Int((committed.amountMinor * 10_000) / targetMinor)
            self.progressBasisPoints = min(10_000, max(0, bp))
            self.isOverBudget = committed.amountMinor > targetMinor
        } else {
            self.progressBasisPoints = 0
            self.isOverBudget = false
        }
    }
}

/// Derives season date windows from the Hijri calendar and computes envelope progress. Pure & Sendable.
public struct EnvelopeScheduler: Sendable {

    public init() {}

    /// The Hijri calendar used to resolve season windows (Umm al-Qura, Asia/Muscat) — shared with
    /// `HawlClock` so all lunar-date math agrees.
    public static let hijriCalendar = HawlClock.hijriCalendar

    /// The next Gregorian date range for a season, on or after `reference`. For Ramadan this spans the
    /// whole of Hijri month 9; for the two Eids it is the single feast day (1-day window). Returns `nil`
    /// for `.custom` (the user supplies dates). Result dates are at the start of day in the calendar's
    /// time zone.
    public func dateRange(
        for season: EnvelopeSeason,
        onOrAfter reference: Date = Date(),
        calendar: Calendar = EnvelopeScheduler.hijriCalendar
    ) -> ClosedRange<Date>? {
        guard let anchor = season.hijriAnchor else { return nil }
        // Find the Hijri year whose anchor date is ≥ reference; try the current Hijri year then the next.
        let refYear = calendar.component(.year, from: reference)
        for yearOffset in 0...1 {
            var comps = DateComponents()
            comps.year = refYear + yearOffset
            comps.month = anchor.month
            comps.day = anchor.day
            guard let start = calendar.date(from: comps) else { continue }
            let startOfDay = calendar.startOfDay(for: start)
            let end: Date
            if season == .ramadan {
                // End = last day of Hijri month 9 (start of next month minus one second), inclusive.
                var next = DateComponents(); next.year = refYear + yearOffset; next.month = 10; next.day = 1
                if let monthStart = calendar.date(from: next) {
                    end = monthStart.addingTimeInterval(-1)
                } else {
                    end = calendar.date(byAdding: .day, value: 29, to: startOfDay) ?? startOfDay
                }
            } else {
                // Single feast day → end of that day.
                end = calendar.date(byAdding: .day, value: 1, to: startOfDay)?.addingTimeInterval(-1) ?? startOfDay
            }
            if end >= reference { return startOfDay...end }
        }
        return nil
    }

    /// Build an envelope for a season with its date window auto-resolved (Ramadan/Eid). Returns `nil`
    /// for `.custom` (no anchor) — the caller constructs `SpendingEnvelope` directly with chosen dates.
    public func makeEnvelope(
        season: EnvelopeSeason,
        name: String,
        target: Money,
        onOrAfter reference: Date = Date()
    ) -> SpendingEnvelope? {
        guard let range = dateRange(for: season, onOrAfter: reference) else { return nil }
        return SpendingEnvelope(season: season, name: name, target: target,
                                startDate: range.lowerBound, endDate: range.upperBound)
    }

    /// Sum committed amount toward an envelope from transactions (debits in the envelope window and
    /// currency) plus any explicitly-linked sadaqah, and return progress. Only same-currency debits are
    /// counted (no implicit FX), mirroring `ReportingService`.
    public func progress(
        for envelope: SpendingEnvelope,
        transactions: [Transaction] = [],
        sadaqah: [SadaqahEntry] = []
    ) -> EnvelopeProgress {
        let currency = envelope.target.currency
        var minor: Int64 = 0
        for tx in transactions where tx.direction == .debit
            && tx.amount.currency == currency
            && !tx.excludedFromReports && tx.status.affectsBalance
            && envelope.covers(tx.date) {
            minor += tx.amount.amountMinor
        }
        for s in sadaqah where s.amount.currency == currency && envelope.covers(s.date) {
            minor += s.amount.amountMinor
        }
        return EnvelopeProgress(envelope: envelope, committed: Money(amountMinor: minor, currency: currency))
    }
}

// MARK: - NF-054 — Generalized monthly (non-seasonal) envelopes -----------------------------------
//
// A free, deterministic alternative to premium budgets for beginners: a plain user-defined recurring
// envelope (groceries, fuel) that resets every calendar month. It deliberately reuses the SAME
// `EnvelopeProgress` basis-point engine as the seasonal envelopes — only the date window differs,
// being derived from the calendar month containing the reference date rather than a Hijri season.
// Kept as a SEPARATE value type so `EnvelopeSeason.allCases` and the persisted seasonal-envelope
// schema are untouched (additive-only).

/// How a generalized envelope's spending window repeats. Calendar-month is the default; the others
/// mirror `RecurrenceFrequency` so the same set-aside target can pace a fuel card weekly or a yearly
/// charity pledge. String raw values are persisted — do not change them.
public enum EnvelopePeriod: String, Codable, CaseIterable, Sendable, Identifiable {
    case weekly
    case monthly
    case quarterly
    case yearly

    public var id: String { rawValue }

    public var displayNameEn: String {
        switch self {
        case .weekly:    return "Weekly"
        case .monthly:   return "Monthly"
        case .quarterly: return "Quarterly"
        case .yearly:    return "Yearly"
        }
    }

    public var displayNameAr: String {
        switch self {
        case .weekly:    return "أسبوعي"
        case .monthly:   return "شهري"
        case .quarterly: return "ربع سنوي"
        case .yearly:    return "سنوي"
        }
    }

    public func displayName(locale: Locale = .current) -> String {
        locale.language.languageCode?.identifier == "ar" ? displayNameAr : displayNameEn
    }

    /// The `Calendar.Component` and step that define one period, used to roll the window forward.
    var step: (component: Calendar.Component, value: Int) {
        switch self {
        case .weekly:    return (.weekOfYear, 1)
        case .monthly:   return (.month, 1)
        case .quarterly: return (.month, 3)
        case .yearly:    return (.year, 1)
        }
    }

    /// The inclusive Gregorian window of the period that *contains* `reference`. Anchored to natural
    /// calendar boundaries (start of week / month / quarter / year) so two devices agree. Pure.
    /// Defaults to `ReportingService.reportCalendar` (Gregorian/Asia-Muscat, week starts Saturday) so the
    /// window boundaries match every spend aggregation the envelope is compared against.
    public func window(containing reference: Date = Date(), calendar: Calendar = ReportingService.reportCalendar) -> ClosedRange<Date> {
        let start: Date
        let end: Date
        switch self {
        case .weekly:
            let interval = calendar.dateInterval(of: .weekOfYear, for: reference)
            start = interval?.start ?? calendar.startOfDay(for: reference)
            end = (interval?.end ?? calendar.date(byAdding: .day, value: 7, to: start) ?? start).addingTimeInterval(-1)
        case .monthly:
            let interval = calendar.dateInterval(of: .month, for: reference)
            start = interval?.start ?? calendar.startOfDay(for: reference)
            end = (interval?.end ?? calendar.date(byAdding: .month, value: 1, to: start) ?? start).addingTimeInterval(-1)
        case .quarterly:
            let month = calendar.component(.month, from: reference)
            let quarterStartMonth = ((month - 1) / 3) * 3 + 1
            var comps = calendar.dateComponents([.year], from: reference)
            comps.month = quarterStartMonth
            comps.day = 1
            let qStart = calendar.date(from: comps) ?? calendar.startOfDay(for: reference)
            start = qStart
            end = (calendar.date(byAdding: .month, value: 3, to: qStart) ?? qStart).addingTimeInterval(-1)
        case .yearly:
            let interval = calendar.dateInterval(of: .year, for: reference)
            start = interval?.start ?? calendar.startOfDay(for: reference)
            end = (interval?.end ?? calendar.date(byAdding: .year, value: 1, to: start) ?? start).addingTimeInterval(-1)
        }
        return start <= end ? start...end : end...start
    }
}

/// A free, user-defined recurring envelope (e.g. "Groceries 120 OMR/month", "Fuel 40 OMR/week").
/// Unlike `SpendingEnvelope` it has no fixed start/end: its live window is *derived* from the period
/// containing the date being evaluated, so it rolls forward automatically. Integer minor units. Free.
public struct RecurringEnvelope: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var name: String
    /// The set-aside / spend cap for one period.
    public var target: Money
    public var period: EnvelopePeriod
    /// Optional category this envelope tracks; when set, only debits in this category count (the caller
    /// applies the filter — kept here so the binding persists). `nil` = track all debits.
    public var categoryId: UUID?
    /// NF-064 — how unspent/overspent amounts move between consecutive periods. Default `.none`.
    public var rolloverPolicy: EnvelopeRolloverPolicy
    public var isActive: Bool
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        target: Money,
        period: EnvelopePeriod = .monthly,
        categoryId: UUID? = nil,
        rolloverPolicy: EnvelopeRolloverPolicy = .none,
        isActive: Bool = true,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.target = target
        self.period = period
        self.categoryId = categoryId
        self.rolloverPolicy = rolloverPolicy
        self.isActive = isActive
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id, name, target, period, categoryId, rolloverPolicy, isActive, createdAt
    }

    /// Additive-tolerant decode so older backups (without `rolloverPolicy`/`categoryId`) still load.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.target = try c.decode(Money.self, forKey: .target)
        self.period = try c.decodeIfPresent(EnvelopePeriod.self, forKey: .period) ?? .monthly
        self.categoryId = try c.decodeIfPresent(UUID.self, forKey: .categoryId)
        self.rolloverPolicy = try c.decodeIfPresent(EnvelopeRolloverPolicy.self, forKey: .rolloverPolicy) ?? .none
        self.isActive = try c.decodeIfPresent(Bool.self, forKey: .isActive) ?? true
        self.createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
    }

    /// The inclusive window of the period that contains `date` (defaults to now, report calendar).
    public func window(containing date: Date = Date(), calendar: Calendar = ReportingService.reportCalendar) -> ClosedRange<Date> {
        period.window(containing: date, calendar: calendar)
    }

    /// Materialize the current period as a concrete `SpendingEnvelope` so it can reuse every seasonal
    /// helper (`covers`, `EnvelopeScheduler.progress`, UI rows). The bridged envelope is `.custom`.
    public func asSpendingEnvelope(reference: Date = Date(), calendar: Calendar = ReportingService.reportCalendar) -> SpendingEnvelope {
        let w = window(containing: reference, calendar: calendar)
        return SpendingEnvelope(id: id, season: .custom, name: name, target: target,
                                startDate: w.lowerBound, endDate: w.upperBound, createdAt: createdAt)
    }
}

extension EnvelopeScheduler {
    /// Progress for a `RecurringEnvelope` in the period containing `reference`, reusing the exact same
    /// basis-point engine as seasonal envelopes. When the envelope is category-scoped, only debits in
    /// that category are counted; otherwise all same-currency debits in the window. Free, deterministic.
    public func progress(
        for envelope: RecurringEnvelope,
        transactions: [Transaction] = [],
        reference: Date = Date(),
        carriedBalance: Money? = nil,
        calendar: Calendar = ReportingService.reportCalendar
    ) -> EnvelopeProgress {
        let bridged = envelope.asSpendingEnvelope(reference: reference, calendar: calendar)
        let currency = envelope.target.currency
        var minor: Int64 = 0
        for tx in transactions where tx.direction == .debit
            && tx.amount.currency == currency
            && !tx.excludedFromReports && tx.status.affectsBalance
            && bridged.covers(tx.date)
            && (envelope.categoryId == nil || tx.categoryId == envelope.categoryId) {
            minor += tx.amount.amountMinor
        }
        // NF-064 — a positive carried balance from last period raises the effective cap (carry-forward);
        // a negative one (borrow) lowers it. Modeled by adjusting the bridged target, not the spend.
        var effective = bridged
        if let carried = carriedBalance, carried.currency == currency, carried.amountMinor != 0 {
            effective.target = Money(amountMinor: bridged.target.amountMinor + carried.amountMinor, currency: currency)
        }
        return EnvelopeProgress(envelope: effective, committed: Money(amountMinor: minor, currency: currency))
    }
}

// MARK: - NF-064 — Envelope rollover & overspend handling -----------------------------------------
//
// `EnvelopeProgress` already computes `isOverBudget`; this closes the half-built feature by modeling
// what happens to the leftover (or overrun) when a period ends. All integer minor units, deterministic,
// free. Nothing here moves real money — it produces an EXPLICIT transfer entry the caller can show or
// apply to the next period's effective cap.

/// What to do with the gap between target and committed when a period closes.
public enum EnvelopeRolloverPolicy: String, Codable, CaseIterable, Sendable, Identifiable {
    /// No rollover — each period starts fresh at its target (default; matches today's behavior).
    case none
    /// Carry *unspent* surplus into next period's cap. Overspend is NOT carried (clamped at 0).
    case carryUnspent
    /// Carry unspent forward AND borrow from next period when overspent (a negative carry).
    case carryAndBorrow

    public var id: String { rawValue }

    public var displayNameEn: String {
        switch self {
        case .none:           return "No rollover"
        case .carryUnspent:   return "Carry unspent forward"
        case .carryAndBorrow: return "Carry & borrow"
        }
    }

    public var displayNameAr: String {
        switch self {
        case .none:           return "بدون ترحيل"
        case .carryUnspent:   return "ترحيل المتبقي"
        case .carryAndBorrow: return "ترحيل واقتراض"
        }
    }

    public func displayName(locale: Locale = .current) -> String {
        locale.language.languageCode?.identifier == "ar" ? displayNameAr : displayNameEn
    }
}

/// An explicit, signed transfer of value from one envelope period into the next, produced when a
/// period closes under a rollover policy. Positive = unspent surplus carried forward; negative = an
/// overspend borrowed from (reducing) the next period. Pure value type, integer minor units.
public struct EnvelopeRolloverEntry: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    /// The envelope (recurring or seasonal) this carry belongs to.
    public var envelopeId: UUID
    /// Signed carry: `+` surplus carried forward, `-` overrun borrowed from next period.
    public var amount: Money
    /// The policy that produced this entry, for audit/explainability.
    public var policy: EnvelopeRolloverPolicy
    /// The period boundary at which the carry was struck (end of the closing period).
    public var effectiveDate: Date
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        envelopeId: UUID,
        amount: Money,
        policy: EnvelopeRolloverPolicy,
        effectiveDate: Date,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.envelopeId = envelopeId
        self.amount = amount
        self.policy = policy
        self.effectiveDate = effectiveDate
        self.createdAt = createdAt
    }

    /// Human-readable sign for UI ("+12.000" carried, "-3.000" borrowed). Free of FX.
    public var isBorrow: Bool { amount.amountMinor < 0 }
    public var isCarryForward: Bool { amount.amountMinor > 0 }
}

extension EnvelopeProgress {
    /// The signed carry this period would hand to the next under `policy`. `+remaining` when under
    /// budget; `-overrun` when over (only if the policy borrows). `.none` → always zero. Pure.
    public func carryAmount(under policy: EnvelopeRolloverPolicy) -> Money {
        let currency = envelope.target.currency
        switch policy {
        case .none:
            return Money(amountMinor: 0, currency: currency)
        case .carryUnspent:
            // Surplus only; clamp overspend to 0 (no borrowing).
            let surplus = max(0, remaining.amountMinor)
            return Money(amountMinor: surplus, currency: currency)
        case .carryAndBorrow:
            // `remaining` is already signed (negative when overspent) — carry it as-is.
            return remaining
        }
    }

    /// Build the explicit `EnvelopeRolloverEntry` for closing this period under `policy`, or `nil` when
    /// the policy is `.none` or the carry is exactly zero (nothing to record). The entry's
    /// `effectiveDate` defaults to the envelope's `endDate` (the close-of-period boundary).
    public func rolloverEntry(
        under policy: EnvelopeRolloverPolicy,
        effectiveDate: Date? = nil
    ) -> EnvelopeRolloverEntry? {
        guard policy != .none else { return nil }
        let carry = carryAmount(under: policy)
        guard carry.amountMinor != 0 else { return nil }
        return EnvelopeRolloverEntry(
            envelopeId: envelope.id,
            amount: carry,
            policy: policy,
            effectiveDate: effectiveDate ?? envelope.endDate
        )
    }
}

// MARK: - NF-096 — Seasonal-envelope auto-suggest + Ramadan/Eid reminder ---------------------------
//
// `EnvelopeScheduler.dateRange(onOrAfter:)` already resolves the next Ramadan/Eid window, but nothing
// offers to create an envelope or reminds the user a season is approaching. This adds a pure suggestion
// model and a deterministic "is a season near?" check. Offline-first: all derived from the on-device
// Hijri calendar, no network. The caller (a UI banner or `NotificationDecisionEngine`) decides how to
// surface it; one-tap creation reuses the existing `makeEnvelope`.

/// A deterministic suggestion to create a seasonal envelope because its window is approaching. Pure,
/// `Sendable`; carries everything a banner or notification needs without re-running the scheduler.
public struct SeasonalEnvelopeSuggestion: Identifiable, Hashable, Sendable {
    public var season: EnvelopeSeason
    /// The resolved upcoming window for the season.
    public var window: ClosedRange<Date>
    /// Whole days from the reference date until the window opens (≥ 0; 0 = starts today).
    public var daysUntilStart: Int

    /// Stable id so a banner/notification de-dupes per season + start day.
    public var id: String { "\(season.rawValue)-\(Int(window.lowerBound.timeIntervalSince1970))" }

    public init(season: EnvelopeSeason, window: ClosedRange<Date>, daysUntilStart: Int) {
        self.season = season
        self.window = window
        self.daysUntilStart = daysUntilStart
    }

    /// `String(localized:)` argument helpers for a bilingual reminder ("Ramadan starts in N days —
    /// set a giving/spend envelope?"). The caller localizes; this only supplies the pieces.
    public var seasonNameEn: String { season.displayNameEn }
    public var seasonNameAr: String { season.displayNameAr }
}

extension EnvelopeScheduler {
    /// Default look-ahead (in days) before a season's start at which a suggestion should appear.
    public static let defaultSuggestionLeadDays = 30

    /// Suggest creating envelopes for seasons whose window opens within `leadDays` of `reference` and
    /// for which the user has no envelope yet. Deterministic, offline (Hijri calendar). Pass the user's
    /// existing envelopes so already-created seasons are skipped (matched by season + window overlap).
    ///
    /// Returns suggestions sorted by soonest start. `.custom` is never suggested (no derivable window).
    public func upcomingSeasonSuggestions(
        existing: [SpendingEnvelope] = [],
        onOrAfter reference: Date = Date(),
        leadDays: Int = EnvelopeScheduler.defaultSuggestionLeadDays,
        calendar: Calendar = .current
    ) -> [SeasonalEnvelopeSuggestion] {
        var out: [SeasonalEnvelopeSuggestion] = []
        for season in EnvelopeSeason.allCases where season != .custom {
            guard let window = dateRange(for: season, onOrAfter: reference) else { continue }
            // Already covered? Skip if the user has an envelope for this season overlapping the window.
            let alreadyHas = existing.contains { env in
                env.season == season && env.dateRange.overlaps(window)
            }
            if alreadyHas { continue }
            let startDay = calendar.startOfDay(for: window.lowerBound)
            let refDay = calendar.startOfDay(for: reference)
            let days = calendar.dateComponents([.day], from: refDay, to: startDay).day ?? 0
            // Only surface when the season is upcoming and within the lead window (or already running).
            guard days <= leadDays else { continue }
            out.append(SeasonalEnvelopeSuggestion(season: season, window: window, daysUntilStart: max(0, days)))
        }
        return out.sorted { $0.window.lowerBound < $1.window.lowerBound }
    }

    /// Accept a suggestion: build the envelope with the resolved window and the given target/name.
    /// Reuses `makeEnvelope` so date math stays in one place. Returns `nil` only for `.custom`.
    public func makeEnvelope(
        for suggestion: SeasonalEnvelopeSuggestion,
        name: String,
        target: Money,
        onOrAfter reference: Date = Date()
    ) -> SpendingEnvelope? {
        makeEnvelope(season: suggestion.season, name: name, target: target, onOrAfter: reference)
    }
}
