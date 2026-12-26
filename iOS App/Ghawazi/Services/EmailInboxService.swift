// Remote email intake was retired. Keep the legacy entry point inert even on
// devices with an old enabled preference. No token lookup, polling, body read,
// transaction claim or acknowledgement. Existing jobs remain server-managed.
public struct EmailImportOutcome: Sendable, Equatable {
    public let jobId: String
    public let importedTransactionCount: Int
    public let isUnrecognized: Bool
}

public struct EmailInboxService: Sendable {
    public init() {}

    @discardableResult
    public func pollAndImport() async throws -> [EmailImportOutcome] { [] }
}
