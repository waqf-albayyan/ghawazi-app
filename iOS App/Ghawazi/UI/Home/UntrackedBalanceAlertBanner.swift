// Feature surface for "bank balance supersedes ledger" (founder requirement, 2026-07-31): the REQUIRED,
// persistent, dismissible in-app signal for "an untracked transaction has affected the balance of
// <account>". Self-contained — reads `BalanceAdjustmentAlertStore` directly, so embedding this view is
// all HomeView needs to do; no HomeViewModel plumbing required. A push notification is the OPTIONAL
// counterpart (see `NotificationService.notifyUntrackedBalanceChange`); this banner is the one surface
// that must always be there regardless of notification opt-in/permission.
import Foundation
import SwiftUI

@MainActor
final class UntrackedBalanceAlertBannerModel: ObservableObject {
    @Published private(set) var alerts: [BalanceAdjustmentAlert] = []
    private let fileURL: URL

    init(fileURL: URL = BalanceAdjustmentAlertStore.defaultFileURL) {
        self.fileURL = fileURL
    }

    func reload() {
        alerts = BalanceAdjustmentAlertStore.active(fileURL: fileURL)
    }

    func dismiss(_ alert: BalanceAdjustmentAlert) {
        BalanceAdjustmentAlertStore.dismiss(alert.id, fileURL: fileURL)
        reload()
    }
}

/// Renders zero or more dismissible warnings for accounts whose bank-stated balance disagreed with
/// Ghawazi's own ledger — newest first. Each carries its own dismiss action so several concurrent
/// warnings (different accounts) never force an all-or-nothing dismissal. Renders nothing when there is
/// nothing to warn about (the common case).
struct UntrackedBalanceAlertBanner: View {
    let accounts: [Account]
    /// v0.10.2 stealth parity: while balances are hidden, mask the amount here too (the account name and
    /// the fact that *something* changed still show — matching how the balance-confirm row behaves).
    var isBalanceHidden: Bool = false
    @StateObject private var model: UntrackedBalanceAlertBannerModel

    /// `fileURL` is injectable (test-only override) so a preview/test never touches the real on-device
    /// store — mirrors the pattern the balance/history/ledger stores already use.
    init(accounts: [Account], isBalanceHidden: Bool = false, fileURL: URL = BalanceAdjustmentAlertStore.defaultFileURL) {
        self.accounts = accounts
        self.isBalanceHidden = isBalanceHidden
        _model = StateObject(wrappedValue: UntrackedBalanceAlertBannerModel(fileURL: fileURL))
    }

    var body: some View {
        Group {
            if !model.alerts.isEmpty {
                VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
                    ForEach(model.alerts) { alert in
                        row(for: alert)
                    }
                }
            }
        }
        .task { model.reload() }
    }

    @ViewBuilder
    private func row(for alert: BalanceAdjustmentAlert) -> some View {
        HStack(alignment: .top, spacing: ThemeTokens.spaceSM) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(ThemeTokens.semanticWarning)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                Text(message(for: alert))
                    .font(ThemeTokens.fontCallout)
                    .foregroundStyle(ThemeTokens.textPrimary)
                Text(dateCaption(for: alert))
                    .font(ThemeTokens.fontCaption)
                    .foregroundStyle(ThemeTokens.textSecondary)
            }
            Spacer(minLength: ThemeTokens.spaceSM)
            Button {
                model.dismiss(alert)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(ThemeTokens.textSecondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "home.untrackedBalance.dismiss"))
        }
        .padding(ThemeTokens.spaceMD)
        .background(MuscatTone.honey.fill, in: RoundedRectangle(cornerRadius: ThemeTokens.cornerLG))
        .accessibilityElement(children: .combine)
    }

    private func accountName(for accountId: UUID) -> String {
        accounts.first { $0.id == accountId }?.displayNameWithReference
            ?? String(localized: "notif.account.unknown")
    }

    private func message(for alert: BalanceAdjustmentAlert) -> String {
        let deltaText = isBalanceHidden ? StealthMask.mask(alert.delta) : alert.delta.displayString(showCode: true)
        let key = alert.moneyArrived ? "home.untrackedBalance.arrived" : "home.untrackedBalance.left"
        return String(format: String(localized: String.LocalizationValue(key)), deltaText, accountName(for: alert.accountId))
    }

    private func dateCaption(for alert: BalanceAdjustmentAlert) -> String {
        String(format: String(localized: "home.untrackedBalance.asOf"),
               alert.messageDate.formatted(date: .abbreviated, time: .omitted))
    }
}
