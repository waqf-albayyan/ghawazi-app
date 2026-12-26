// Local-only simulator controls import a copied fixture through production backup services; never bundled/shipped data.
import SwiftUI

#if DEBUG
struct LocalAcceptanceView: View {
    @EnvironmentObject private var env: AppEnvironment
    @State private var summary = ""
    @State private var busy = false
    @State private var passphrase = ""

    @MainActor private static var automationHandled = false

    var body: some View {
        if LocalAcceptancePolicy.isEnabled,
           ProcessInfo.processInfo.arguments.contains("-ghawazi-acceptance-screen") {
            #if GHAWAZI_JOURNEY_FIXTURES && targetEnvironment(simulator)
            JourneyFixtureHost()
            #else
            RootTabView()
            #endif
        } else {
        NavigationStack {
            List {
                Text(String(localized: "acceptance.policy", defaultValue: "Local acceptance: network, sync, analytics, AI, notifications, widgets and cloud backup disabled"))
                Text(summary).accessibilityIdentifier("acceptance.summary")
                SecureField(String(localized: "acceptance.passphrase", defaultValue: "Export password"), text: $passphrase)
                    .accessibilityIdentifier("acceptance.passphrase")
                Button(String(localized: "acceptance.import", defaultValue: "Import copied backup")) { run { try await importBackup() } }
                    .accessibilityIdentifier("acceptance.import")
                Button(String(localized: "acceptance.correct", defaultValue: "Apply confirmed local corrections")) { run { try await correct() } }
                    .accessibilityIdentifier("acceptance.correct")
                NavigationLink(String(localized: "acceptance.inspect", defaultValue: "Inspect Ghawazi")) { RootTabView() }
                NavigationLink(String(localized: "acceptance.review", defaultValue: "Review settlement evidence")) { LedgerIntegrityView(repository: env.repository) }
            }
            .disabled(busy)
            .navigationTitle(String(localized: "acceptance.title", defaultValue: "Local acceptance"))
            .task { await performLaunchStep() }
        }
        }
    }

    @MainActor private func performLaunchStep() async {
        guard LocalAcceptancePolicy.isEnabled, !Self.automationHandled else { return }
        Self.automationHandled = true
        let arguments = ProcessInfo.processInfo.arguments
        let tokenIndex = arguments.firstIndex(of: "-ghawazi-acceptance-token")
        let rawToken = tokenIndex.flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil } ?? "baseline"
        let token = rawToken.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        busy = true
        defer { busy = false; passphrase = "" }
        do {
            if arguments.contains("-ghawazi-acceptance-import") {
                passphrase = ProcessInfo.processInfo.environment["GHAWAZI_ACCEPTANCE_PASSWORD"] ?? ""
                try await importBackup()
            } else if arguments.contains("-ghawazi-acceptance-correct") {
                try await correct()
            } else { try await saveEvidence() }
            try Data("complete".utf8).write(to: documents.appendingPathComponent("acceptance-step-\(token).done"), options: [.atomic, .completeFileProtection])
        } catch {
            try? Data(String(reflecting: type(of: error)).utf8).write(to: documents.appendingPathComponent("acceptance-step-\(token).error"), options: [.atomic, .completeFileProtection])
        }
    }

    private var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        guard LocalAcceptancePolicy.isEnabled else { return }
        Task {
            busy = true
            defer { busy = false }
            do { try await work() } catch {
                summary = String(localized: "acceptance.failed", defaultValue: "Local operation failed; inspect protected local diagnostics.")
                // Error text may contain user data; retain only the error type in the device-local result.
                try? Data(String(reflecting: type(of: error)).utf8).write(to: documents.appendingPathComponent("acceptance-error.txt"), options: .atomic)
            }
        }
    }

    private func importBackup() async throws {
        defer { passphrase = "" }
        precondition(LocalAcceptancePolicy.isEnabled && SupabaseConfig.live() == nil && env.syncService == nil && env.telemetryUploader == nil)
        let destination = FileBackupDestination(url: documents.appendingPathComponent("acceptance-unused-backup"))
        _ = try await env.makeBackupService(destination: destination).importAnyFile(at: documents.appendingPathComponent("acceptance-backup.ghawazibackup"), passphrase: passphrase)
        try await saveEvidence()
    }

    private struct ConfirmedCorrections: Decodable {
        let internalTransferIDs: [UUID]
        let familyFundingIDs: [UUID]
        let clearCategoryIDs: [UUID]
        let categories: [String: UUID]
    }

    private func correct() async throws {
        let corrections = try JSONDecoder().decode(ConfirmedCorrections.self, from: Data(contentsOf: documents.appendingPathComponent("acceptance-confirmed-corrections.json")))
        let service = LedgerIntegrityService(repository: env.repository)
        for proposal in try await service.settlementProposals() { try await service.apply(proposal) }
        for id in corrections.internalTransferIDs { try await service.confirmInternalTransfer(id: id) }
        for id in corrections.clearCategoryIDs { try await service.confirmCategory(id: id, categoryId: nil) }
        for id in corrections.familyFundingIDs { try await service.confirmFamilyFunding(id: id) }
        for (id, category) in corrections.categories {
            guard let id = UUID(uuidString: id) else { continue }
            try await service.confirmCategory(id: id, categoryId: category)
        }
        try await saveEvidence()
    }

    private func saveEvidence() async throws {
        let transactions = try await env.repository.fetchAll()
        let accounts = try await env.accountRepository.fetchAll(includeArchived: true)
        struct Evidence: Encodable { let accounts: [Account]; let transactions: [Transaction] }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let url = documents.appendingPathComponent("acceptance-ledger-private.json")
        try encoder.encode(Evidence(accounts: accounts, transactions: transactions)).write(to: url, options: [.atomic, .completeFileProtection])
        summary = "\(transactions.count) transactions; \(accounts.count) accounts. Local evidence saved."
    }
}

#endif
