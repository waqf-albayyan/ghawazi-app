// Shows a transaction's raw source message and allows deleting raw data while keeping the transaction.
import SwiftUI
#if canImport(UIKit)
import UIKit
import UniformTypeIdentifiers
#endif

/// Audit view for the original text a transaction was parsed from, with a one-tap, confirmed purge.
///
/// Privacy posture (PROJECT_DESCRIPTION): users control whether raw messages are retained and can
/// delete the source while keeping the structured transaction. Deletion goes through the repository's
/// `deleteRawMessage`, which nils the stored text but leaves the row — so amount, category, and
/// everything else survive. After a successful delete the view shows a calm confirmation and tells
/// the presenter via `onDeleted` so it can hide its "view original" entry point.
///
/// SH-029 / SH-030: the raw message is the single most sensitive string in the app (account tail,
/// amount, balance) and is reachable even when App Lock is off. The text is therefore CONCEALED behind a
/// fresh biometric/passcode reveal: the view starts hidden and shows the raw text only after a
/// successful `authenticate(reason:)`. The same gate honors the per-category privacy lock (Task 106):
/// `TransactionDetailView` passes `requiresAuth = true` when the transaction's category is locked. On a
/// device with no biometrics/passcode the gate degrades open (never strands the user), mirroring
/// `AppLockService.enable()`'s `canEvaluate` guard.
struct RawMessageView: View {
    private let transactionId: UUID
    private let repository: any TransactionRepository
    private let onDeleted: (() -> Void)?
    private let authenticator: BiometricAuthenticator
    private let requiresAuth: Bool

    @State private var rawMessage: String?   // nil once purged
    /// SH-029 — true once the user has passed the fresh biometric reveal (or the gate degraded open).
    @State private var isRevealed: Bool
    @State private var isAuthenticating = false
    @State private var isDeleting = false
    @State private var showingDeleteConfirmation = false
    @State private var didCopy = false
    @State private var errorMessage: String?

    /// How long the copied raw message survives on the (local-only) pasteboard before iOS clears it.
    private static let copyExpiry: TimeInterval = 60
    @Environment(\.dismiss) private var dismiss

    init(
        transactionId: UUID,
        rawMessage: String,
        repository: any TransactionRepository,
        requiresAuth: Bool = true,
        authenticator: BiometricAuthenticator = LABiometricAuthenticator(),
        onDeleted: (() -> Void)? = nil
    ) {
        self.transactionId = transactionId
        self.repository = repository
        self.authenticator = authenticator
        self.requiresAuth = requiresAuth
        self.onDeleted = onDeleted
        _rawMessage = State(initialValue: rawMessage)
        // Gate the reveal only when asked AND the device can actually evaluate biometrics/passcode;
        // otherwise reveal immediately so a passcode-less device is never locked out of its own data.
        let gated = requiresAuth && authenticator.canEvaluate()
        _isRevealed = State(initialValue: !gated)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                content
                    .padding(ThemeTokens.spaceLG)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .muscatPage()
            .background(ThemeTokens.backgroundPrimary)
            .navigationTitle("Original Message")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .confirmationDialog(
                "Delete the raw message?",
                isPresented: $showingDeleteConfirmation,
                titleVisibility: .visible
            ) {
                Button("Delete Raw Message", role: .destructive, action: deleteRaw)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This can't be undone. The transaction itself is kept.")
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceLG) {
            if let rawMessage {
                if isRevealed {
                    revealedContent(rawMessage)
                } else {
                    lockedContent
                }
            } else {
                VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
                    Label("Raw message deleted", systemImage: "checkmark.circle")
                        .font(ThemeTokens.fontBodyMedium)
                        .foregroundStyle(ThemeTokens.semanticCredit)
                    Text("The source text was removed. The transaction is kept.")
                        .font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.textSecondary)
                }
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(ThemeTokens.fontFootnote)
                    .foregroundStyle(ThemeTokens.warningText)
                    // A11Y: color alone marks this as an error for VoiceOver. Never includes the raw
                    // message itself -- `errorMessage` is always one of the two fixed strings above.
                    .accessibilityLabel(String(localized: "a11y.form.errorPrefix", defaultValue: "Error: \(errorMessage)"))
            }
        }
    }

    /// SH-029 — the concealment screen shown before a successful biometric reveal. The raw text is NOT
    /// rendered here, so it never reaches the view hierarchy (or a screenshot) until the user authenticates.
    @ViewBuilder
    private var lockedContent: some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceMD) {
            Label("Locked", systemImage: "lock.fill")
                .font(ThemeTokens.fontBodyMedium)
                .foregroundStyle(ThemeTokens.textPrimary)
            Text("This message contains sensitive bank details. Unlock to view the original text.")
                .font(ThemeTokens.fontFootnote)
                .foregroundStyle(ThemeTokens.textSecondary)
            Button(action: revealRaw) {
                Label("Unlock to View", systemImage: "faceid")
            }
            .disabled(isAuthenticating)
        }
    }

    @ViewBuilder
    private func revealedContent(_ rawMessage: String) -> some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceMD) {
            Text("The original source text this transaction was parsed from.")
                .font(ThemeTokens.fontFootnote)
                .foregroundStyle(ThemeTokens.textSecondary)

            // SEC-23: the raw message is the single most sensitive string in the app (account
            // tail, amount, balance). System text selection copies it to the *general*
            // pasteboard, which is shared with other foreground apps and synced via Universal
            // Clipboard to the user's other devices. We deliberately do NOT enable
            // `.textSelection(.enabled)` here; instead the explicit Copy button below writes to
            // a local-only, auto-expiring pasteboard so the content never leaves the device and
            // is cleared shortly after.
            // A11 (UX#14) — DECISION: keep monospaced. The raw source is faithful to the bank's
            // SMS/email, where monospacing keeps amount/balance/account columns aligned for
            // verification. This is deliberately chosen over Arabic-natural shaping; do not swap.
            Text(rawMessage)
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(ThemeTokens.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(ThemeTokens.spaceMD)
                .background(ThemeTokens.surface, in: RoundedRectangle(cornerRadius: ThemeTokens.cornerMD))

            #if canImport(UIKit)
            Button {
                copyRawMessageLocally(rawMessage)
            } label: {
                Label(didCopy ? "Copied" : "Copy", systemImage: didCopy ? "checkmark" : "doc.on.doc")
            }
            .disabled(isDeleting)
            #endif

            Button(role: .destructive) {
                showingDeleteConfirmation = true
            } label: {
                Label("Delete Raw Message", systemImage: "trash")
            }
            .disabled(isDeleting)

            Text("Deleting removes only the stored source text. The transaction — its amount, date, and category — is kept.")
                .font(ThemeTokens.fontCaption)
                .foregroundStyle(ThemeTokens.textTertiary)
        }
    }

    /// SH-029 — prompt for a fresh biometric/passcode unlock and reveal the raw text only on success.
    private func revealRaw() {
        isAuthenticating = true
        errorMessage = nil
        Task {
            let ok = await authenticator.authenticate(
                reason: String(localized: "Unlock to view the original bank message"))
            isAuthenticating = false
            if ok {
                isRevealed = true
            } else {
                errorMessage = String(localized: "Couldn't unlock. The message stays hidden.")
            }
        }
    }

    #if canImport(UIKit)
    /// Copy the raw message to a **local-only, auto-expiring** pasteboard (SEC-23).
    ///
    /// `.localOnly: true` excludes the item from Universal Clipboard so it is never synced to the
    /// user's other devices, and `.expirationDate` makes iOS drop it after ~60s so the most sensitive
    /// string in the app doesn't linger on a pasteboard shared with other foreground apps.
    private func copyRawMessageLocally(_ message: String) {
        UIPasteboard.general.setItems(
            [[UTType.utf8PlainText.identifier: message]],
            options: [
                .localOnly: true,
                .expirationDate: Date().addingTimeInterval(Self.copyExpiry)
            ]
        )
        // SEC-173: mark that the app itself placed a sensitive value on the pasteboard, and remember the
        // exact change count. The app-lock gate clears the pasteboard on background if this is still the
        // most recent write, so the raw message can't linger for another app to read after the user leaves.
        SensitivePasteboardTracker.markPlaced(changeCount: UIPasteboard.general.changeCount)
        didCopy = true
    }
    #endif

    private func deleteRaw() {
        isDeleting = true
        errorMessage = nil
        Task {
            do {
                try await repository.deleteRawMessage(id: transactionId)
                // AI-3: evict this message's cached AI-extraction result, keyed the same way
                // `CloudAIClient.extractTransaction` computes it, so a re-parse after this raw text is
                // gone can never be answered from a cache entry derived from the deleted message.
                if let rawMessage {
                    AIResultCache.evictKey(AIResultCache.key(sanitizedRawMessage: CloudAIClient.sanitizeRawForEgress(rawMessage)))
                }
                rawMessage = nil
                onDeleted?()
            } catch {
                errorMessage = String(localized: "Couldn't delete the raw message. Please try again.")
            }
            isDeleting = false
        }
    }
}

// MARK: - Sensitive pasteboard tracking (SEC-173)

#if canImport(UIKit)
/// SEC-173 — remembers when the app itself placed a sensitive value (the raw message) on the general
/// pasteboard, so the app-lock gate can clear it on background. Only clears when the app's write is still
/// the most recent one (`changeCount` match): if the user has copied something else in the meantime we
/// leave their clipboard untouched. Purely additive to the existing local-only + 60s expiry posture.
@MainActor
enum SensitivePasteboardTracker {
    /// The `UIPasteboard.changeCount` at the moment the app last placed a sensitive value, or `nil` if the
    /// app hasn't placed one this session (or it has already been cleared / superseded).
    private static var placedChangeCount: Int?

    static func markPlaced(changeCount: Int) { placedChangeCount = changeCount }

    /// Clear the pasteboard iff the app placed a sensitive value AND it is still the most recent write.
    /// Called from the app-lock gate on `.background`. No-op otherwise, so an unrelated user copy survives.
    static func clearIfAppPlaced() {
        guard let placed = placedChangeCount else { return }
        if UIPasteboard.general.changeCount == placed {
            UIPasteboard.general.items = []
        }
        placedChangeCount = nil
    }
}
#endif

// MARK: - Previews

#Preview("Has raw") {
    RawMessageView(
        transactionId: SampleData.transactions[0].id,
        rawMessage: "Bank Muscat: Your account XXXXXX1234 was debited OMR 25.500 at LULU HYPERMARKET BARKA on 03/06/2026 14:21. Avail bal OMR 412.300",
        repository: AppEnvironment.preview().repository
    )
}
