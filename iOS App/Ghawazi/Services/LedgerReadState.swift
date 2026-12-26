import SwiftUI

/// The generation and privacy settings belong to the request, not to its eventual response.
struct LedgerReadScope {
    var identity: (any BalanceCheckpointIdentitySource)?
    let generation: Int
    let hidden: Bool
    let allowsRead: @MainActor () -> Bool

    init(generation: Int, hidden: Bool = false, allowsRead: @escaping @MainActor () -> Bool = { true }) {
        self.generation = generation
        self.hidden = hidden
        self.allowsRead = allowsRead
    }

    @MainActor init(environment env: AppEnvironment) {
        let generation = env.rightsGeneration
        let hidden = UserDefaults.standard.bool(forKey: HomeViewModel.balanceHiddenDefaultsKey)
        self.init(generation: generation, hidden: hidden) { [weak env] in
            guard let env else { return false }
            return !env.appLock.isLocked && !env.demoMode.isActive && !env.recoveryBlocked && generation == env.rightsGeneration
                && hidden == UserDefaults.standard.bool(forKey: HomeViewModel.balanceHiddenDefaultsKey)
        }
        identity = env.repository as? any BalanceCheckpointIdentitySource
    }
}

/// Only a completed, current read may drive calculations, actions or exports. A failed
/// refresh can report the time of the last success without exposing stale financial data.
@MainActor
final class LedgerReadState<Value>: ObservableObject {
    enum Phase: Equatable {
        case loading, empty, ready
        case stale, failed
    }

    @Published private(set) var phase = Phase.loading
    private var previous: (value: Value, date: Date)?
    private var scope: LedgerReadScope?
    private var revision = 0
    private var storeID: UUID?

    var lastSuccess: Date? { scope?.allowsRead() == true ? previous?.date : nil }
    var current: Value? {
        guard phase == .ready || phase == .empty, scope?.allowsRead() == true else { return nil }
        return previous?.value
    }

    func invalidate() {
        revision &+= 1
        previous = nil
        storeID = nil
        scope = nil
        phase = .loading
    }

    @discardableResult
    func reload(scope next: LedgerReadScope, isEmpty: (Value) -> Bool,
                read: @MainActor () async throws -> Value) async -> Value? {
        guard !Task.isCancelled else { return nil }
        guard next.allowsRead() else { invalidate(); return nil }
        revision &+= 1
        let request = revision
        if scope?.generation != next.generation || scope?.hidden != next.hidden { previous = nil }
        scope = next
        phase = .loading
        do {
            let before = await next.identity?.checkpointIdentity()
            guard request == revision else { return nil }
            if before?.storeUUID != storeID { previous = nil }
            guard next.allowsRead(), !Task.isCancelled else { invalidate(); return nil }
            if let before, before.epoch < 0 { throw DefaultsJSON.Failure.stale }
            let value = try await read()
            let after = await next.identity?.checkpointIdentity()
            guard request == revision else { return nil }
            guard before?.storeUUID == after?.storeUUID, before?.epoch == after?.epoch else {
                if before?.storeUUID != after?.storeUUID { previous = nil }
                throw DefaultsJSON.Failure.stale
            }
            storeID = after?.storeUUID
            guard next.allowsRead(), !Task.isCancelled else { invalidate(); return nil }
            previous = (value, Date())
            phase = isEmpty(value) ? .empty : .ready
            return value
        } catch {
            guard request == revision else { return nil }
            guard next.allowsRead(), !Task.isCancelled else { invalidate(); return nil }
            phase = previous == nil ? .failed : .stale
            return nil
        }
    }
}

struct LedgerReadFailure: View {
    var lastSuccess: Date? = nil
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading) {
            Label(String(localized: "home.loadFailed.title"), systemImage: "exclamationmark.triangle")
            if let lastSuccess {
                LabeledContent(String(localized: "ledger.read.lastSuccess", defaultValue: "Last successful refresh")) {
                    Text(lastSuccess.formatted(date: .abbreviated, time: .shortened))
                }
                .font(ThemeTokens.fontFootnote)
            }
            Button(String(localized: "Try again"), action: retry)
                .frame(minHeight: 44)
        }
    }
}

/// Distinguish absent files from file protection, malformed bytes and incompatible schemas.
/// Reading a secondary screen must never migrate, quarantine or replace a damaged ledger.
enum LedgerReadFiles {
    static func decode<T: Decodable>(_ type: T.Type, at url: URL) throws -> T? {
        do { return try JSONDecoder().decode(type, from: Data(contentsOf: url)) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    static func balanceSnapshots(fileURL: URL = BalanceLedgerStore.defaultFileURL,
                                 defaults: UserDefaults = .standard) throws -> [BalanceSnapshot] {
        if let ledger = try decode(BalanceLedger.self, at: fileURL) { return ledger.snapshots() }
        switch DefaultsJSON.read(BalanceLedger.self, forKey: BalanceLedgerStore.legacyStorageKey, in: defaults) {
        case .missing: return []
        case .value(let ledger, _): return ledger.snapshots()
        case .failed(let error): throw error
        }
    }
}
