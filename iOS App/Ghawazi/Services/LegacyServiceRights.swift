import Foundation

/// Never infer a hosted right from a UI tier, trial, or successful local receipt restore.
struct LegacyServiceRights: Codable, Equatable, Sendable {
    let userId: UUID
    let premiumExpiresAt: String?
    let cloudAI: Bool
    let remoteDownload: Bool
    let remoteWrite: Bool

    // Compatibility only. Codable ignores the old wire key even when an older server sends true.
    var lifetime: Bool { false }

    init(userId: UUID, lifetime _: Bool = false, premiumExpiresAt: String?, cloudAI: Bool,
         remoteDownload: Bool, remoteWrite: Bool) {
        self.userId = userId
        self.premiumExpiresAt = premiumExpiresAt
        self.cloudAI = cloudAI
        self.remoteDownload = remoteDownload
        self.remoteWrite = remoteWrite
    }

    static func validated(_ data: Data, for expected: UUID) throws -> Self {
        let response = try JSONDecoder().decode(Self.self, from: data)
        guard response.userId == expected else { throw LegacyServiceError.identityChanged }
        return response
    }

    private func activeTerm(at now: Date) -> Bool {
        guard let expiry = premiumExpiresAt.flatMap(SyncDate.date) else { return false }
        return expiry > now
    }

    func canUpload(at now: Date) -> Bool { remoteWrite && remoteDownload && activeTerm(at: now) }
    func canUseAI(at now: Date) -> Bool { cloudAI && activeTerm(at: now) }
}

enum LegacyServiceError: Error {
    case identityChanged, reviewRequired, unavailable
}

struct LegacyServiceClient {
    let config: SupabaseConfig
    let session: URLSession

    private struct Claim: Encodable {
        let expectedUserId: UUID
        let signedTransactionInfo: String
    }

    func request(for id: UUID, token: String, signedPurchase: String? = nil) async throws -> LegacyServiceRights {
        let endpoint = config.url.appendingPathComponent("functions/v1/claim-purchase")
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue(config.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if let signedPurchase {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(Claim(expectedUserId: id, signedTransactionInfo: signedPurchase))
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw LegacyServiceError.unavailable }
        if http.statusCode == 409 { throw LegacyServiceError.reviewRequired }
        guard http.statusCode == 200, data.count <= 16_384 else { throw LegacyServiceError.unavailable }
        return try LegacyServiceRights.validated(data, for: id)
    }
}

extension AppEnvironment {
    /// The local edition has no purchase claim or background receipt refresh.
    func fetchServiceRights(claimPurchases: Bool = false) async throws -> LegacyServiceRights {
        guard let config = SupabaseConfig.live(), let session = pinnedEdgeSession,
              let id = authService.currentUserId.flatMap(UUID.init(uuidString:)),
              let token = authService.accessToken else { throw LegacyServiceError.unavailable }
        let client = LegacyServiceClient(config: config, session: session)
        let generation = rightsGeneration
        func checkIdentity() throws {
            guard generation == rightsGeneration, !Task.isCancelled,
                  authService.currentUserId.flatMap(UUID.init(uuidString:)) == id else {
                throw LegacyServiceError.identityChanged
            }
        }
        guard !claimPurchases else { throw LegacyServiceError.unavailable }
        let rights = try await client.request(for: id, token: token)
        try checkIdentity()
        return rights
    }
}
