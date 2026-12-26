// NF-037 — credit-card utilization (outstanding ÷ limit) for the "what I owe" credit-health signal.
//
// Purely deterministic and free-tier-safe: no AI, no network. Given a credit account with a
// `creditLimit` and its current outstanding balance, this produces the figures a utilization
// ring/bar renders from, plus a coarse health band the UI can colour. All currency-mismatch and
// missing-limit cases collapse to `nil` rather than guessing — there is no implicit FX here.
import Foundation

public enum CreditUtilizationService {

    /// A coarse utilization band for colouring/labelling. Thresholds follow the common
    /// credit-health rule of thumb (≤30% healthy, ≤50% moderate, ≤90% high, else maxed).
    public enum Band: String, Sendable, Equatable {
        case healthy    // 0–30%
        case moderate   // 31–50%
        case high       // 51–90%
        case maxedOut   // 91%+ (including over-limit)

        public init(fraction: Double) {
            switch fraction {
            case ..<0.0:        self = .healthy        // defensive: negative ⇒ treat as none used
            case 0.0...0.30:    self = .healthy
            case 0.30...0.50:   self = .moderate
            case 0.50...0.90:   self = .high
            default:            self = .maxedOut
            }
        }

        /// Band derived from the *rounded whole-number percent* the UI displays, so the coloured
        /// band and the "NN%" label never disagree at a boundary (e.g. fraction 0.904 rounds to 90%
        /// → `.high`, not `.maxedOut`). Thresholds mirror the fraction bands in percent terms.
        public init(percent: Int) {
            switch percent {
            case ..<0:      self = .healthy        // defensive: negative ⇒ treat as none used
            case 0...30:    self = .healthy
            case 31...50:   self = .moderate
            case 51...90:   self = .high
            default:        self = .maxedOut
            }
        }
    }

    /// The computed utilization for one credit account, or `nil` when it can't be computed
    /// (no limit, non-credit account, or a currency mismatch).
    public struct Utilization: Sendable, Equatable {
        public let accountId: UUID
        public let outstanding: Money
        public let limit: Money
        public let available: Money       // limit − outstanding, floored at zero
        public let fraction: Double       // 0...1+ (over-limit can exceed 1)
        public let percent: Int           // rounded whole-number percent
        public let band: Band

        public init(
            accountId: UUID,
            outstanding: Money,
            limit: Money,
            available: Money,
            fraction: Double,
            percent: Int,
            band: Band
        ) {
            self.accountId = accountId
            self.outstanding = outstanding
            self.limit = limit
            self.available = available
            self.fraction = fraction
            self.percent = percent
            self.band = band
        }
    }

    /// Compute utilization for a single account given its current outstanding balance.
    /// Returns `nil` when the account isn't a credit card, has no positive limit, or the
    /// outstanding currency doesn't match the limit currency.
    public static func utilization(for account: Account, outstanding: Money) -> Utilization? {
        guard let fraction = account.utilizationFraction(outstanding: outstanding),
              let limit = account.creditLimit,
              let available = account.availableCredit(outstanding: outstanding) else {
            return nil
        }
        let percent = Int((fraction * 100).rounded())
        return Utilization(
            accountId: account.id,
            outstanding: outstanding,
            limit: limit,
            available: available,
            fraction: fraction,
            percent: percent,
            band: Band(percent: percent)   // derive band from the displayed percent so they agree
        )
    }

    /// Aggregate utilization across several cards that share one currency: total outstanding ÷
    /// total limit. Cards whose currency differs from `currency`, or that have no limit, are
    /// skipped. Returns `nil` when no eligible card contributes a positive limit.
    ///
    /// `outstandingByAccount` maps an account id to its current outstanding balance.
    public static func aggregateFraction(
        accounts: [Account],
        outstandingByAccount: [UUID: Money],
        currency: Currency
    ) -> Double? {
        var totalLimit: Int64 = 0
        var totalOutstanding: Int64 = 0
        for account in accounts where account.isCreditCard && !account.isArchived {
            guard let limit = account.creditLimit,
                  limit.currency == currency, limit.amountMinor > 0 else { continue }
            let outstanding = outstandingByAccount[account.id]
            // Only count outstanding that matches the currency; skip mismatches. A non-positive
            // outstanding means nothing owed (paid off / in credit) — contribute 0, never an
            // `abs`'d phantom owed amount.
            if let outstanding, outstanding.currency == currency {
                totalOutstanding += Swift.max(0, outstanding.amountMinor)
            }
            totalLimit += limit.amountMinor
        }
        guard totalLimit > 0 else { return nil }
        return Double(totalOutstanding) / Double(totalLimit)
    }
}
