import SwiftUI
import UniformTypeIdentifiers

/// Local settings and feature launchers. Sensitive tools are withheld in decoy mode.
struct SettingsHubView: View {
    @Environment(\.horizontalSizeClass) private var settingsWidth
    @ObservedObject var appLock: AppLockService
    let accounts: [Account]
    let categories: [Category]
    /// SEC-042 — decoy scope; withholds destructive/security-management surfaces (passed straight through
    /// to the groups that own those controls).
    var isDecoy: Bool = false

    /// "الأدوات / Tools" — the feature-launcher hub, presented as a sheet (ToolsHubView owns its own
    /// NavigationStack, so it must be sheet-presented, not pushed).
    @State private var showTools = false

    /// SH-014 — the one testable seam for the decoy gate on the More/feature hub. ToolsHubView's screens
    /// read live env stores (liabilities, goals, budgets, Zakat, salary) with no decoy variants, so the
    /// hub must never be reachable during a duress session. Covered by `DecoyDataIsolationTests`.
    static func showsMoreHub(isDecoy: Bool) -> Bool { !isDecoy }

    /// C-1 — a readable, LOCALIZED label for a report-timezone identifier, e.g. "Muscat (GMT+4)".
    ///
    /// Built from `TimeZone.localizedName(for: .generic, locale: .current)` rather than the raw
    /// `Asia/Muscat` identifier so the Arabic build shows Arabic city names — an English-only picker in
    /// the middle of an Arabic settings screen is precisely the leak the localization gate exists to
    /// prevent, and the gate cannot catch it because these strings come from the OS, not the catalog.
    /// Falls back to the identifier's last path component if the OS supplies no localized name.
    /// The GMT offset is appended because several zones share a city-ish name and the offset is the
    /// thing the user is actually choosing between.
    static func timeZoneDisplayName(_ identifier: String, locale: Locale = .current) -> String {
        guard let zone = TimeZone(identifier: identifier) else { return identifier }
        let city = zone.localizedName(for: .generic, locale: locale)
            ?? identifier.split(separator: "/").last.map(String.init)?.replacingOccurrences(of: "_", with: " ")
            ?? identifier
        // Whole-hour zones read better without the ":00" (GMT+4, not GMT+4:00); half-hour zones keep it.
        let seconds = zone.secondsFromGMT()
        let hours = seconds / 3600
        let minutes = abs(seconds % 3600) / 60
        let sign = seconds < 0 ? "-" : "+"
        let offset = minutes == 0
            ? String(format: "GMT%@%d", sign, abs(hours))
            : String(format: "GMT%@%d:%02d", sign, abs(hours), minutes)
        return "\(city) (\(offset))"
    }

    var body: some View {
        NavigationStack {
            Form {
                // الأدوات / Tools — the feature launchers (Goals, Budgets, Debts, Zakat, Travel, Business,
                // Income, Subscriptions, Review queue) moved out of the 7 config groups into their own hub.
                // Surfaced HERE as a clearly-labelled top row so nothing is hidden behind the Home icon alone.
                // UI-O: relabeled from "More" to "Tools", reusing ToolsHubView's own "tools.hub.title" key
                // (no new string) — Home's toolbar button into the SAME screen is already titled "Tools",
                // and "More" was a leftover from the pre-hub flat SettingsView this replaced.
                //
                // SH-014: those launcher screens read LIVE env stores (liabilities, goals, budgets, Zakat,
                // salary, subscriptions) that have no decoy counterparts, so the whole hub is withheld
                // under the decoy scope — otherwise a duress session would show the user's real debts and
                // goals. Same withholding posture as the SEC-042 rows below.
                if Self.showsMoreHub(isDecoy: isDecoy) {
                    Section {
                        Button {
                            showTools = true
                        } label: {
                            MuscatHubRow(
                                icon: "square.grid.2x2", tone: .mint,
                                title: String(localized: "tools.hub.title", defaultValue: "Tools"),
                                subtitle: String(localized: "settings.hub.more.subtitle", defaultValue: "Goals, budgets, debts, Zakat, travel, income & more")
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }

                Section {
                    NavigationLink {
                        AppearanceGroupView(categories: categories)
                    } label: {
                        MuscatHubRow(
                            icon: "paintbrush", tone: .iris,
                            title: String(localized: "settings.hub.appearance.title", defaultValue: "Appearance"),
                            subtitle: String(localized: "settings.hub.appearance.subtitle", defaultValue: "Accent, app icon, dashboard layout")
                        )
                    }

                    NavigationLink {
                        PreferencesRegionalGroupView()
                    } label: {
                        MuscatHubRow(
                            icon: "slider.horizontal.3", tone: .honey,
                            title: String(localized: "settings.hub.preferences.title", defaultValue: "Preferences & Regional"),
                            // U-06: the advanced-mode toggle lives in this group but the subtitle never
                            // mentioned it, so it wasn't discoverable from the Settings hub row alone.
                            subtitle: String(localized: "settings.hub.preferences.subtitle", defaultValue: "Calendar, notifications, receipts, advanced mode")
                        )
                    }

                    if !isDecoy {
                        NavigationLink {
                            CaptureAutomationGroupView()
                        } label: {
                            MuscatHubRow(
                                icon: "wand.and.stars", tone: .iris,
                                title: String(localized: "settings.hub.capture.title", defaultValue: "Capture & Automation"),
                                subtitle: String(localized: "settings.hub.capture.subtitle", defaultValue: "Bank messages and on-device AI")
                            )
                        }
                    }

                    NavigationLink {
                        PrivacySecurityGroupView(appLock: appLock, accounts: accounts, categories: categories, isDecoy: isDecoy)
                    } label: {
                        MuscatHubRow(
                            icon: "lock.shield", tone: .mint,
                            title: String(localized: "settings.hub.privacy.title", defaultValue: "Privacy & Security"),
                            subtitle: String(localized: "settings.hub.privacy.subtitle", defaultValue: "App lock, hidden balances, message retention")
                        )
                    }

                    if !isDecoy {
                        NavigationLink {
                            DataBackupGroupView(appLock: appLock, accounts: accounts, isDecoy: isDecoy)
                        } label: {
                            MuscatHubRow(
                                icon: "externaldrive", tone: .sky,
                                title: String(localized: "settings.hub.data.title", defaultValue: "Data & Backup"),
                                subtitle: String(localized: "settings.hub.data.subtitle", defaultValue: "Import, export, restore, clear history")
                            )
                        }
                    }

                    if !isDecoy {
                        NavigationLink {
                            IntegrationsGroupView()
                        } label: {
                            MuscatHubRow(
                                icon: "apple.logo", tone: .neutral,
                                title: String(localized: "settings.hub.integrations.title", defaultValue: "Integrations (Apple)"),
                                subtitle: String(localized: "settings.hub.integrations.subtitle", defaultValue: "Calendar and bill splitting")
                            )
                        }
                    }

                    NavigationLink {
                        HelpSupportGroupView(isDecoy: isDecoy)
                    } label: {
                        MuscatHubRow(
                            icon: "questionmark.circle", tone: .honey,
                            title: String(localized: "settings.hub.help.title", defaultValue: "Help & Support"),
                            subtitle: String(localized: "settings.hub.help.subtitle", defaultValue: "Setup tour, contact us, app version")
                        )
                    }
                }
            }
            // Leave a full tap target above the compact floating tab bar.
            // The support row is the final item even when larger type wraps it.
            .safeAreaPadding(.bottom, settingsWidth == .compact ? ThemeTokens.spaceXXL : 0)
            .navigationTitle(String(localized: "Settings"))
            .sheet(isPresented: $showTools) {
                ToolsHubView(accounts: accounts, categories: categories)
            }
        }
    }
}

// MARK: - Group 1: Appearance

/// Presentation choices only: app icon, personalization/accessibility, and the dashboard editor.
struct AppearanceGroupView: View {
    @EnvironmentObject private var env: AppEnvironment
    let categories: [Category]
    /// Drives Home Screen icon selection (Default + currency variants).
    @StateObject private var iconService = AppIconService()


    var body: some View {
        Form {
            Section {
                // merge-dep: AppIconPickerView (iOS App/Ghawazi/UI/Settings/AppIconPickerView.swift)
                NavigationLink {
                    AppIconPickerView(iconService: iconService)
                } label: {
                    LabeledContent("App icon", value: iconService.current.title)
                }
                // merge-dep: PersonalizationView (iOS App/Ghawazi/UI/Settings/PersonalizationView.swift)
                NavigationLink {
                    PersonalizationView(categories: categories)
                } label: {
                    Text("Personalization")
                }
                // merge-dep: DashboardEditorView (iOS App/Ghawazi/UI/Settings/DashboardEditorView.swift)
                NavigationLink {
                    DashboardEditorView()
                } label: {
                    Text("Customize dashboard")
                }
            } header: {
                Text("Appearance")
            } footer: {
                Text("Accent color, home headline, text size, and category colors live in Personalization.")
            }
        }
        .navigationTitle(String(localized: "settings.hub.appearance.title", defaultValue: "Appearance"))
    }
}

// MARK: - Group 2: Preferences & Regional

/// Non-capture app preferences: advanced mode, notifications, calendar, receipt retention, region-fill,
/// and the advanced-mode weekend picker.
struct PreferencesRegionalGroupView: View {
    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var featureFlags: FeatureFlags
    /// S14-6 — receipt retention window.
    @AppStorage(ReceiptRetentionPolicy.storageKey) private var receiptRetention: ReceiptRetentionPolicy = .ninetyDays

    var body: some View {
        Form {
            // EASE-007 — Advanced mode is a single free toggle that unlocks many power features (custom
            // regex, advanced charts/reports, payoff-planner tuning, spending rhythm, parser self-check).
            // Give it its own explanatory footer so it's discoverable, not a bare unlabelled switch.
            Section {
                Toggle("Advanced mode", isOn: $featureFlags.advancedMode)
            } footer: {
                // U-05: "spending-rhythm analytics" was dropped — that feature isn't implemented anywhere
                // in the app (no multi-window high/low-day surface exists), so the footer was promising a
                // capability advanced mode doesn't actually unlock.
                Text(String(localized: "settings.advancedMode.footer", defaultValue: "Unlocks free power features: custom parsing rules, advanced charts and reports, debt payoff tuning, and the parser self-check. Everyday screens stay calm and simple when it's off."))
            }

            Section {
                // merge-dep: NotificationSettingsView (iOS App/Ghawazi/UI/Settings/NotificationSettingsView.swift)
                NavigationLink {
                    NotificationSettingsView(preferences: env.notificationPreferences)
                } label: {
                    Label(String(localized: "notif.settings.title"), systemImage: "bell.badge")
                }
                // S14-4 — display calendar (Gregorian / Hijri Umm al-Qura / other variants).
                Picker("Calendar", selection: $featureFlags.calendarPreference) {
                    ForEach(CalendarPreference.allCases, id: \.self) { pref in
                        Text(pref.displayName()).tag(pref)
                    }
                }
                // C-1 (audit 2026-08-05) — the Stage-17 "calendar timezone" tunable. Advanced mode only:
                // it changes which day a late-night transaction is counted in, so it moves totals, and a
                // beginner should not have to reason about that. Everyone else keeps Asia/Muscat.
                if featureFlags.advancedMode {
                    Picker(String(localized: "settings.reportTimeZone.title",
                                  defaultValue: "Spending day starts in",
                                  comment: "Advanced-mode picker choosing the timezone that day/week/month spending boundaries are computed in"),
                           selection: $featureFlags.reportTimeZoneIdentifier) {
                        ForEach(ReportingService.selectableReportTimeZoneIdentifiers, id: \.self) { identifier in
                            Text(SettingsHubView.timeZoneDisplayName(identifier)).tag(identifier)
                        }
                    }
                }
            } header: {
                Text("Preferences")
            } footer: {
                // C-1: the old copy said spending periods are "always calculated on the Gulf calendar",
                // which stopped being true the moment the picker above shipped — and was already the only
                // place the pinning was disclosed at all.
                if featureFlags.advancedMode {
                    Text(String(localized: "settings.reportTimeZone.footer",
                                defaultValue: "Choose how dates are shown across Ghawazi. Spending days, weeks and months are counted in the timezone above — change it if you don't live on Gulf time, and every total recalculates.",
                                comment: "Footer explaining the display-calendar and report-timezone pickers when advanced mode is on"))
                } else {
                    Text(String(localized: "settings.preferences.footer.simple",
                                defaultValue: "Choose how dates are shown across Ghawazi. Spending days, weeks and months are counted on Gulf time (Muscat).",
                                comment: "Footer explaining the display-calendar picker when advanced mode is off"))
                }
            }

            Section {
                Picker("Auto-delete receipts", selection: $receiptRetention) {
                    ForEach(ReceiptRetentionPolicy.allCases, id: \.self) { policy in
                        Text(policy.displayName()).tag(policy)
                    }
                }
            } header: {
                Text("Receipts")
            } footer: {
                Text("settings.receipt.retention")
            }

            // FB2-51 — opt-in location fill from the device region (offline, no GPS).
            Section {
                Toggle("Fill location from my region", isOn: $featureFlags.fillLocationFromRegion)
            } header: {
                Text("Location")
            } footer: {
                Text("When a bank message has no location, label the transaction with your device's region — only when it matches the transaction's currency. Off by default; uses your region setting, not GPS, and nothing leaves your device.")
            }

            // FB2-41/43 — advanced-mode report tuning: configurable weekend days.
            if featureFlags.advancedMode {
                Section {
                    ForEach(Self.weekdayOptions, id: \.number) { option in
                        Toggle(option.name, isOn: weekendBinding(option.number))
                    }
                } header: {
                    Text("Reports")
                } footer: {
                    Text("Choose which days count as the weekend, shown in Advanced reports. Set your payday in Income & salary to also view spending by pay cycle.")
                }
            }
        }
        .navigationTitle(String(localized: "settings.hub.preferences.title", defaultValue: "Preferences & Regional"))
    }

    /// FB2-43 — localized weekday options (Calendar numbering: 1=Sunday … 7=Saturday), built once.
    static let weekdayOptions: [(number: Int, name: String)] = {
        let symbols = Calendar(identifier: .gregorian).weekdaySymbols   // index 0 = Sunday
        return (1...7).map { (number: $0, name: symbols[$0 - 1]) }
    }()

    /// Toggle one weekday's weekend membership; never allows an empty weekend.
    private func weekendBinding(_ weekday: Int) -> Binding<Bool> {
        Binding(
            get: { featureFlags.weekendDays.contains(weekday) },
            set: { isOn in
                var days = featureFlags.weekendDays
                if isOn { days.insert(weekday) } else if days.count > 1 { days.remove(weekday) }
                featureFlags.weekendDays = days
            }
        )
    }
}

// MARK: - Group 3: Capture & Automation

/// Local message parsing, categorization and on-device AI.
struct CaptureAutomationGroupView: View {
    @EnvironmentObject private var featureFlags: FeatureFlags
    /// Category 6 (Task 50) — UI default for "apply category to future transactions".
    @AppStorage(AutoCategorizePreference.defaultsKey) private var autoCategorizeFuture = false
    /// On-device custom parser templates, shared with the background ingestion path via UserDefaults.
    @StateObject private var customTemplateStore = CustomTemplateStore()


    var body: some View {
        Form {
            Section {
                Toggle("Auto-categorize future transactions", isOn: $autoCategorizeFuture)
            } header: {
                Text("Categorization")
            }

            Section {
                Toggle("On-device AI", isOn: onDeviceAIBinding)
                    .disabled(!FeatureFlags.onDeviceAISupported)
            } header: {
                Text("On-device AI")
            } footer: {
                if !FeatureFlags.onDeviceAISupported {
                    Text("This device doesn’t support on-device AI.")
                } else {
                    Text("Suggests categories, and reads bank messages the deterministic parser can’t. It runs entirely on your device — nothing is sent off it.")
                }
            }

            Section {
                // merge-dep: ParseTestDriveView (iOS App/Ghawazi/UI/Onboarding/ParseTestDriveView.swift)
                NavigationLink("Test the parser") {
                    ParseTestDriveView(store: customTemplateStore)
                }
                if featureFlags.advancedMode {
                    // merge-dep: CustomRegexEditorView (iOS App/Ghawazi/UI/Settings/CustomRegexEditorView.swift)
                    NavigationLink("Custom regex") {
                        CustomRegexEditorView(store: customTemplateStore)
                    }
                }
            } header: {
                Text("Parser")
            } footer: {
                Text(featureFlags.advancedMode
                     ? "Paste a message to see what Ghawazi reads — teach it new formats, or write custom regex by hand."
                     : "Paste a message to see what Ghawazi reads from it — and teach it new formats. Nothing is saved to your transactions.")
            }

            // Only expose modes that differ in local processing.
            if featureFlags.advancedMode {
                Section {
                    Picker(String(localized: "settings.parsingMode.title", defaultValue: "Parsing mode"),
                           selection: $featureFlags.parsingMode) {
                        Text(String(localized: "settings.parsingMode.fast", defaultValue: "Fast")).tag(ParsingMode.fast)
                        Text(String(localized: "settings.parsingMode.balanced", defaultValue: "Balanced")).tag(ParsingMode.balanced)
                    }
                } header: {
                    Text(String(localized: "settings.parsingMode.title", defaultValue: "Parsing mode"))
                } footer: {
                    Text("settings.parsingMode.footer")
                }
            }
        }
        .navigationTitle(String(localized: "settings.hub.capture.title", defaultValue: "Capture & Automation"))
    }

    private var onDeviceAIBinding: Binding<Bool> {
        Binding(
            get: { FeatureFlags.onDeviceAISupported && featureFlags.aiOnDevice },
            set: { if FeatureFlags.onDeviceAISupported { featureFlags.aiOnDevice = $0 } }
        )
    }
}

// MARK: - Group 4: Privacy & Security

struct PrivacySecurityGroupView: View {
    @EnvironmentObject private var env: AppEnvironment
    @ObservedObject var appLock: AppLockService
    let accounts: [Account]
    let categories: [Category]
    var isDecoy: Bool = false

    @AppStorage("ghawazi.stealthBalance") private var stealthBalances = false
    @AppStorage("ghawazi.security.hideInAppSwitcher") private var hideInAppSwitcher = true
    @AppStorage(DriftCaptureStore.retainRawMessagesKey) private var retainRawMessages = true
    /// FIX-8: turning this OFF is destructive (wipes the raw-message corpus AND every learned
    /// categorization rule/alias/account-mapping derived from it — see `DriftCaptureStore.purgeAll`).
    /// Intercepted via `retainRawMessagesToggleBinding` so the confirmation below can name exactly what
    /// is about to be deleted before the write actually happens, instead of purging silently on toggle.
    @State private var pendingRawRetentionDisable = false
    /// The learned-rule count to show in the FIX-8 confirmation, captured at the moment the user taps
    /// the toggle off (not read again after purging, when it would show 0).
    @State private var pendingLearnedRuleCount = 0

    var body: some View {
        Form {
            Section {
                Toggle("Require Face ID on reopen", isOn: faceIDLockBinding)
                    .disabled(isDecoy || (!appLock.isEnabled && !appLock.canUseBiometrics))
                Toggle("Hide balances (stealth)", isOn: $stealthBalances)
                Toggle("Hide in app switcher", isOn: $hideInAppSwitcher)
                // SEC-042: Privacy & trust manages real + decoy PINs — withheld under the decoy scope.
                if !isDecoy {
                    // merge-dep: PrivacyTrustView (iOS App/Ghawazi/UI/Security/PrivacyTrustView.swift)
                    NavigationLink("Privacy & trust") {
                        PrivacyTrustView(
                            hiddenAccounts: env.hiddenAccounts,
                            categoryLocks: env.categoryLocks,
                            pinService: env.duressPIN,
                            egressLedger: env.egressLedger,
                            exportService: env.makeLocalDataExportService(),
                            accounts: accounts,
                            categories: categories
                        )
                    }
                }
            } header: {
                Text("Security")
            } footer: {
                if !appLock.canUseBiometrics {
                    Text("Set up Face ID, Touch ID, or a device passcode to enable the lock.")
                }
            }

            if !isDecoy {
                rawMessageRetentionSection
                Section { whatLeavesMyPhoneLink }
            }
        }
        .navigationTitle(String(localized: "settings.hub.privacy.title", defaultValue: "Privacy & Security"))
    }

    /// Turning off retention purges live data, so this control is withheld in decoy mode.
    private var rawMessageRetentionSection: some View {
        Section {
            // FIX-8: turning this OFF is destructive — `DriftCaptureStore.purgeAll` (deliberately,
            // see its header comment on consent-withdrawal integrity) also wipes every learned
            // categorization rule, merchant alias merge, and account/sender mapping, since those are
            // all derivatives of the raw corpus. That coupling is intended, but it previously fired
            // with NO confirmation and no mention in this screen's copy — a user could lose months of
            // learned rules in one silent tap. Intercept the toggle-off via a plain (non-persisting)
            // binding so the destructive write only happens after the user confirms, having been told
            // exactly what disappears.
            Toggle("Keep unreadable bank messages", isOn: retainRawMessagesToggleBinding)
        } header: {
            Text("Raw message retention")
        } footer: {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                Text("When Ghawazi can’t read a message from a known bank, it keeps the message text on this device — encrypted, never uploaded, and deleted automatically after 90 days — so you can teach it to read that format. Turn off to keep nothing.")
                // FIX-8: the part of the consequence that isn't obvious from the sentence above —
                // turning this off doesn't just stop future retention, it also erases what the app
                // has already learned from past corrections.
                Text(String(
                    localized: "settings.rawRetention.wipeWarning",
                    defaultValue: "Turning this off also deletes learned category rules, merchant aliases and links between accounts and senders.",
                    comment: "Footer note under 'Keep unreadable bank messages' warning that disabling it also wipes learned rules"
                ))
                .foregroundStyle(ThemeTokens.textSecondary)
            }
        }
        .confirmationDialog(
            Text(String(
                localized: "settings.rawRetention.confirmTitle",
                defaultValue: "Turn off message retention?",
                comment: "Title of the FIX-8 confirmation shown before disabling raw-message retention"
            )),
            isPresented: $pendingRawRetentionDisable,
            titleVisibility: .visible
        ) {
            Button(role: .destructive) {
                retainRawMessages = false
                IngestionComposition.skippedDuplicates.clear()
                PendingParseStore().clear()
                // SEC-216/222: turning retention OFF retroactively purges the captured raw corpus.
                // AI-3: also purge the AI extraction cache — it may hold results derived from the
                // raw messages just purged.
                Task.detached { DriftCaptureStore.purgeAll(); AIResultCache.purgeAll() }
            } label: {
                Text(String(
                    localized: "settings.rawRetention.confirmButton",
                    defaultValue: "Delete and turn off",
                    comment: "Destructive confirm button for the FIX-8 raw-message-retention-off dialog"
                ))
            }
            Button(role: .cancel) {
                pendingRawRetentionDisable = false
            } label: {
                Text("Cancel")
            }
        } message: {
            Text(String(
                localized: "settings.rawRetention.confirmMessage",
                defaultValue: "This deletes saved unreadable messages, pending and skipped imports, \(pendingLearnedRuleCount) learned category rules, merchant aliases and sender links. You can’t undo this.",
                comment: "Body of the FIX-8 confirmation naming exactly what gets deleted (raw messages + N learned rules)"
            ))
        }
    }

    /// SEC-198 — the shared "What leaves my phone" affordance (opens the on-device egress ledger).
    /// merge-dep: WhatLeavesMyPhoneView (iOS App/Ghawazi/UI/Security/WhatLeavesMyPhoneView.swift)
    private var whatLeavesMyPhoneLink: some View {
        NavigationLink {
            WhatLeavesMyPhoneView(ledger: env.egressLedger)
        } label: {
            Label(String(localized: "What leaves my phone"), systemImage: "hand.raised")
                .font(ThemeTokens.fontFootnote)
                .foregroundStyle(ThemeTokens.textSecondary)
        }
    }

    /// Drives the shared `AppLockService`: enabling refuses (stays off) without biometrics/passcode.
    private var faceIDLockBinding: Binding<Bool> {
        Binding(
            get: { appLock.isEnabled },
            set: { wantOn in if wantOn { _ = appLock.enable() } else { appLock.disable() } }
        )
    }

    /// FIX-8: intercepts turning "Keep unreadable bank messages" OFF. Turning it back ON never needs
    /// confirmation (nothing is deleted), so that direction writes straight through. Turning it OFF does
    /// NOT write `retainRawMessages` here — it only captures the current learned-rule count and opens the
    /// confirmation dialog; the actual `retainRawMessages = false` + purge only happen if the user
    /// confirms (see the dialog's destructive button). Cancelling leaves the toggle showing ON because
    /// the underlying `@AppStorage` value was never touched.
    private var retainRawMessagesToggleBinding: Binding<Bool> {
        Binding(
            get: { retainRawMessages },
            set: { wantOn in
                if wantOn {
                    retainRawMessages = true
                } else {
                    pendingLearnedRuleCount = LearnedRuleStore.loadLearner().rules.count
                    pendingRawRetentionDisable = true
                }
            }
        )
    }
}

// MARK: - Group 5: Data & Backup

/// D-01 — a read-only snapshot of the automatic-backup outcome recorded by
/// `AppEnvironment.performAutoBackupIfNeeded`. Pure/decodable from UserDefaults so the Settings row can
/// state plainly whether the user is actually protected.
struct AutoBackupStatus: Equatable {
    var lastBackupAt: Date? = nil
    /// The last failure. `nil` once a backup succeeds — the success path clears the key.
    var errorDescription: String? = nil

    static func load(defaults: UserDefaults = .standard) -> AutoBackupStatus {
        AutoBackupStatus(
            lastBackupAt: defaults.object(forKey: AppEnvironment.AutoBackupKeys.lastBackupAt) as? Date,
            errorDescription: defaults.string(forKey: AppEnvironment.AutoBackupKeys.lastErrorDescription)
        )
    }

    /// "Never" is the honest answer for a fresh install AND for an install whose every backup attempt has
    /// failed — in both cases there is nothing to restore from.
    var lastBackupDescription: String {
        guard let lastBackupAt else {
            return String(localized: "settings.backup.never", defaultValue: "Never")
        }
        return lastBackupAt.formatted(.relative(presentation: .named))
    }
}

/// Import/restore, "Clear history" (two-gate), and "Reset settings to defaults". Owns the same
/// restore-preview, clear-history-countdown, and preferences-reset machinery the old SettingsView held.
/// B7: the tour-replay row that used to live here moved to Help & Support's "Show setup tour" (the two
/// duplicated each other; this group no longer touches `OnboardingState`).
struct DataBackupGroupView: View {
    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var featureFlags: FeatureFlags
    @ObservedObject var appLock: AppLockService
    let accounts: [Account]
    var isDecoy: Bool = false

    // Local @AppStorage keys reset by "Reset to defaults" (see resetPreferencesToDefaults()).
    @AppStorage("ghawazi.stealthBalance") private var stealthBalances = false
    @AppStorage("ghawazi.security.hideInAppSwitcher") private var hideInAppSwitcher = true
    @AppStorage(DriftCaptureStore.retainRawMessagesKey) private var retainRawMessages = true
    @AppStorage(ReceiptRetentionPolicy.storageKey) private var receiptRetention: ReceiptRetentionPolicy = .ninetyDays
    @AppStorage(AutoCategorizePreference.defaultsKey) private var autoCategorizeFuture = false

    @State private var showingImportWizard = false
    @State private var showRestoreImporter = false
    @State private var backupStatus: AutoBackupStatus = .init()
    @State private var showClearHistoryConfirm = false
    @State private var clearHistoryCountdown: Int? = nil
    @State private var clearHistoryTask: Task<Void, Never>? = nil
    @State private var clearHistoryState: ClearHistoryState = .idle
    @State private var showResetConfirm = false


    private enum ClearHistoryState: Equatable { case idle, clearing, cleared, failed }

    /// D-04: a plan with no conflicts drives the plain confirm alert.
    var body: some View {
        Form {
            Section {
                Button(String(localized: "settings.import.fromOtherApp")) { showingImportWizard = true }
                Button("backup.choose") { showRestoreImporter = true }
                    .disabled(env.isRestoring || appLock.isLocked || isDecoy)
                NavigationLink {
                    LedgerIntegrityView(repository: env.repository)
                } label: {
                    Text(String(localized: "integrity.title", defaultValue: "Review data integrity"))
                }

                NavigationLink {
                    ExportOptionsView(service: env.makeLocalDataExportService())
                } label: {
                    Text("export.options.title")
                }
                backupDate("backup.verified.local", key: BackupCopies.localDateKey)
                if BackupCopies.availableLocations().contains(.cloud) {
                    backupDate("backup.verified.cloud", key: BackupCopies.cloudDateKey)
                }
                if let error = backupStatus.errorDescription {
                    Label {
                        VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                            Text(String(
                                localized: "settings.backup.failing",
                                defaultValue: "Automatic backup isn't working"
                            ))
                            Text(error)
                                .font(ThemeTokens.fontCaption)
                                .foregroundStyle(ThemeTokens.textSecondary)
                        }
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(ThemeTokens.semanticWarning)
                    }
                    .accessibilityElement(children: .combine)
                }
                whatLeavesMyPhoneLink
            } header: {
                Text(String(localized: "Import & setup"))
            } footer: {
                Text("backup.coverage.detail")
            }

            // S22 — destructive "Clear history": erase ALL transactions (dialog → 10s cancellable countdown).
            Section {
                if let remaining = clearHistoryCountdown, remaining > 0 {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(String(format: String(localized: "Clearing in %lld…"), remaining))
                            .foregroundStyle(ThemeTokens.textPrimary)
                            .monospacedDigit()
                        Button("Cancel", role: .cancel) { cancelClearHistory() }
                    }
                } else {
                    Button("Clear history", role: .destructive) { showClearHistoryConfirm = true }
                        .accessibilityHint(Text("local.clear.explanation"))
                        .disabled(clearHistoryState == .clearing)
                }
            } header: {
                Text("Data")
            } footer: {
                switch clearHistoryState {
                case .clearing: Text("Clearing…")
                case .cleared:  Text("All transactions were deleted.")
                case .failed:   Text("Couldn’t clear your history. Please try again — nothing was deleted.")
                case .idle:     Text("local.clear.explanation")
                }
            }

            // S21 — restore PREFERENCES to defaults (settings only; never deletes user data).
            if !isDecoy {   // SEC-042: destructive reset withheld under the decoy scope
                Section {
                    Button("Reset settings to defaults", role: .destructive) { showResetConfirm = true }
                } footer: {
                    Text("Restores appearance, toggles, and other preferences to their original settings. Your transactions, accounts, and all other data are kept.")
                }
            }
        }
        .navigationTitle(String(localized: "settings.hub.data.title", defaultValue: "Data & Backup"))
        // D-01 — re-read on appear rather than once at init, so a backup that ran (or failed) while this
        // screen was off-stack is reflected when the user comes back to it.
        .onAppear { backupStatus = .load() }
        // merge-dep: ImportFromOtherAppView (iOS App/Ghawazi/UI/Onboarding/ImportFromOtherAppView.swift)
        // NF-033: present the attachment-aware DISPATCHER rather than the structured wizard directly. It
        // is a strict superset — a CSV/OFX/QIF pick still routes to the same free wizard — but it also
        // accepts a receipt photo or a statement PDF and runs them through the on-device OCR legs
        // (Vision + PDFKit, offline). Those legs were fully built and tested with NO entry point anywhere
        // in the app: `intakeDispatcher` had zero callers, so receipt/statement scan shipped unreachable.
        .sheet(isPresented: $showingImportWizard) {
            ImportFromOtherAppView.intakeDispatcher(accounts: accounts)
        }
        .confirmationDialog(
            "Reset settings to defaults?", isPresented: $showResetConfirm, titleVisibility: .visible
        ) {
            Button("Reset settings", role: .destructive) { resetPreferencesToDefaults() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This restores appearance, toggles, and other preferences to their defaults. Your transactions, accounts, and all other data are kept. This can’t be undone.")
        }
        .confirmationDialog("Clear all history?", isPresented: $showClearHistoryConfirm, titleVisibility: .visible) {
            Button("Clear history", role: .destructive) { startClearHistoryCountdown() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("local.clear.explanation")
        }
        .sheet(isPresented: $showRestoreImporter) {
            if !isDecoy && !appLock.isLocked {
                RestoreChooserView(service: env.makeRestoreService()) { _, _ in
                    PersistenceController.clearNeedsRecoveryRestore()
                    showRestoreImporter = false
                }
            }
        }
        .onChange(of: env.rightsGeneration) { _, _ in
            if !env.isRestoring { showRestoreImporter = false }
        }
        .onDisappear { clearHistoryTask?.cancel(); clearHistoryTask = nil; clearHistoryCountdown = nil }
    }

    /// SEC-198 — What leaves my phone (also surfaced here, next to export/backup egress).
    /// merge-dep: WhatLeavesMyPhoneView (iOS App/Ghawazi/UI/Security/WhatLeavesMyPhoneView.swift)
    private var whatLeavesMyPhoneLink: some View {
        NavigationLink {
            WhatLeavesMyPhoneView(ledger: env.egressLedger)
        } label: {
            Label(String(localized: "What leaves my phone"), systemImage: "hand.raised")
                .font(ThemeTokens.fontFootnote)
                .foregroundStyle(ThemeTokens.textSecondary)
        }
    }

    private func backupDate(_ label: LocalizedStringKey, key: String) -> some View {
        LabeledContent {
            if let date = UserDefaults.standard.object(forKey: key) as? Date {
                Text(date.formatted(date: .abbreviated, time: .shortened))
            } else {
                Text("settings.backup.never")
            }
        } label: { Text(label) }
        .accessibilityElement(children: .combine)
    }

    // MARK: S22 clear-history countdown

    private func startClearHistoryCountdown() {
        clearHistoryTask?.cancel()
        clearHistoryState = .idle
        var remaining = ClearHistoryCountdown.totalSeconds
        clearHistoryCountdown = remaining
        clearHistoryTask = Task { @MainActor in
            while remaining > 0 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { return }
                remaining = ClearHistoryCountdown.tick(remaining)
                clearHistoryCountdown = remaining
            }
            await performClearHistory()
        }
    }

    private func cancelClearHistory() {
        clearHistoryTask?.cancel(); clearHistoryTask = nil; clearHistoryCountdown = nil; clearHistoryState = .idle
    }

    @MainActor
    private func performClearHistory() async {
        guard !Task.isCancelled else { return }
        clearHistoryCountdown = nil
        clearHistoryTask = nil
        clearHistoryState = .clearing
        guard !Task.isCancelled else { clearHistoryState = .idle; return }
        do {
            try await env.clearLocalHistory()
            clearHistoryState = .cleared
        } catch {
            clearHistoryState = .failed
        }
    }

    // MARK: S21 reset preferences to defaults

    /// Restores PREFERENCES only — never deletes transactions, accounts, goals, budgets, liabilities,
    /// salary, recurring, FX, learned rules, or templates. Verbatim from the old SettingsView so behavior
    /// is preserved on merge. merge-dep: FeatureFlags / AppearanceSettings / NotificationPreferences /
    /// AppLockService / nisab+dashboard+categoryAppearance stores (all app-target types).
    private func resetPreferencesToDefaults() {
        let defaults = UserDefaults.standard

        featureFlags.advancedMode = false
        featureFlags.aiOnDevice = true
        featureFlags.mapsEnrichment = false
        featureFlags.parsingMode = .balanced
        featureFlags.calendarPreference = .gregorian
        featureFlags.weekendDays = [6, 7]
        featureFlags.paydayOfMonth = 0
        featureFlags.fillLocationFromRegion = false
        featureFlags.defaultBusinessScopeOn = false
        featureFlags.vatRateBasisPoints = VATRate.omanStandard.basisPoints
        // Must track the `@AppStorage` defaults in FeatureFlags — "Reset to defaults" that writes a
        // NON-default value silently disables a shipping feature and leaves no trace of why.
        featureFlags.pdfStatementImportEnabled = true
        defaults.removeObject(forKey: "ghawazi.emailForwardingEnabled")

        env.appearance.accent = .omaniGreen
        env.appearance.heroMetric = .balance
        env.appearance.highContrast = false
        env.appearance.largeNumbers = false
        env.appearance.semanticPalette = .standard
        env.appearance.listDensity = .comfortable
        env.appearance.hapticsEnabled = true

        env.notificationPreferences.largeTransactionEnabled = false
        env.notificationPreferences.unusualSpendEnabled = false
        env.notificationPreferences.salaryReceivedEnabled = false
        env.notificationPreferences.plannedPaymentEnabled = false
        env.notificationPreferences.reviewQueueEnabled = false
        env.notificationPreferences.duplicateEnabled = false
        env.notificationPreferences.digestCadence = .off
        env.notificationPreferences.largeThresholdMajor = ""

        defaults.removeObject(forKey: "ghawazi.stealthBalance")
        defaults.removeObject(forKey: "ghawazi.security.hideInAppSwitcher")
        defaults.removeObject(forKey: "ghawazi.aiCloudConsent")
        defaults.removeObject(forKey: ConsentKind.cloudSync.defaultsKey)
        defaults.removeObject(forKey: DriftCaptureStore.retainRawMessagesKey)
        defaults.removeObject(forKey: ReceiptRetentionPolicy.storageKey)
        defaults.removeObject(forKey: AutoCategorizePreference.defaultsKey)

        appLock.disable()
        appLock.setInactivityMinutes(0)

        defaults.removeObject(forKey: "ghawazi.foreignFeeBasisPoints")

        env.nisabSettingsStore.reset()
        env.dashboardLayoutStore.reset()
        env.categoryAppearanceStore.reset()
    }
}

// MARK: - Group 6: Integrations (Apple)

/// The Apple-ecosystem rows: Calendar bill sync, Wallet balance pass, and bill splitting.
struct IntegrationsGroupView: View {
    @EnvironmentObject private var env: AppEnvironment


    var body: some View {
        Form {
            Section(String(localized: "Apple ecosystem")) {
                NavigationLink {
                    CalendarSyncSettingsRow(items: env.recurringStore.activeItems)
                } label: {
                    Text("Sync bills to Calendar")
                }
                // Apple Wallet balance pass removed from the UI: it was an unimplemented stub ("coming once
                // signing is configured"). A real pass needs a Pass Type ID certificate + a .pkpass signing
                // pipeline; restore this row once that exists. (WalletPassSettingsRow retained but unused.)
                // merge-dep: BillSplitView (iOS App/Ghawazi/UI/Apple/AppleEcosystemRows.swift)
                NavigationLink(String(localized: "Split a bill")) { BillSplitView(currency: .omr) }
            }
        }
        .navigationTitle(String(localized: "settings.hub.integrations.title", defaultValue: "Integrations (Apple)"))
    }
}

// MARK: - Group 7: Help & Support

struct HelpSupportGroupView: View {
    let isDecoy: Bool

    /// B7 — the single canonical tour is `OnboardingFlowView`; this is now its only Settings entry point
    /// (the duplicate "Replay setup" row in Data & Backup, which called the same method directly but was
    /// never actually presented from anywhere, was retired). Flipping this flag is the whole mechanism:
    /// `RootTabView` presents `OnboardingFlowView` reactively whenever `hasCompletedOnboarding` is false,
    /// so it re-appears over the running app with no local presentation state needed here.
    @EnvironmentObject private var onboarding: OnboardingState

    var body: some View {
        Form {
            Section {
                NavigationLink("local.notice.title") { LocalEditionNotice() }
                if !isDecoy {
                    Button("Show setup tour") { onboarding.restartOnboarding() }
                }
                // EASE-001/EASE-013: the fully-built Help center (topics, glossary, parser self-check,
                // feedback composer) had zero navigation entry points. Surface it here.
                NavigationLink {
                    HelpRootView(isDecoy: isDecoy)
                } label: {
                    MuscatHubRow(
                        icon: "questionmark.circle", tone: .honey,
                        title: String(localized: "settings.hub.helpCenter.title", defaultValue: "Help & feedback"),
                        subtitle: String(localized: "settings.hub.helpCenter.subtitle", defaultValue: "Help topics, glossary, send feedback")
                    )
                }
                // merge-dep: WhatsAppSupportRow (comp sibling: comp/UI/Support/WhatsAppSupportRow.swift).
                // Free support deep-link row; omits itself when no number is configured.
                WhatsAppSupportRow()
            } header: {
                Text(String(localized: "settings.hub.help.title", defaultValue: "Help & Support"))
            }

            Section {
                Link(String(localized: "Privacy Policy"), destination: CustomerLinks.privacyURL)
                Link(String(localized: "Terms of Use"), destination: CustomerLinks.termsURL)
                Link("local.previous.help", destination: CustomerLinks.previousAccountURL)
            } header: {
                Text(String(localized: "Legal"))
            }

            Section {
                LabeledContent("Version", value: appVersion)
            }
        }
        .navigationTitle(String(localized: "settings.hub.help.title", defaultValue: "Help & Support"))
    }

    private var appVersion: String {
        let info = Bundle.main.infoDictionary
        let v = info?["CFBundleShortVersionString"] as? String ?? "—"
        let b = info?["CFBundleVersion"] as? String ?? "—"
        return "\(v) (\(b))"
    }
}

#Preview {
    let env = AppEnvironment.preview()
    return SettingsHubView(appLock: AppLockService(), accounts: SampleData.accounts, categories: SampleData.categories)
        .environmentObject(env)
        .environmentObject(env.featureFlags)
        .environmentObject(OnboardingState())
}
