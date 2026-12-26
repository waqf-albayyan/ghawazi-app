import Foundation

/// Session-bound rights supplied only by a successful authenticated claim-purchase response.
/// Cold background launches without a verified grant continue with the local pipeline.
enum CloudAIComposition {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var grant: VerifiedCloudAIGrant?
    // Reuse the pinned session even as the engine is rebuilt or a retry UI is attached.
    private static let session = EdgeFunctionSession.make(pinningDelegate: PinningConfig.live().makeDelegate())

    static func setVerifiedAccess(userID: String, lifetime _: Bool = false, premiumExpiresAt: Date?, cloudAI: Bool) {
        let updated = UUID(uuidString: userID).map {
            VerifiedCloudAIGrant(userID: $0, premiumExpiresAt: premiumExpiresAt, cloudAI: cloudAI)
        }
        lock.withLock { grant = updated }
    }

    static func clearVerifiedAccess() {
        lock.withLock { grant = nil }
    }

    /// Bind a cached engine to one account. Never substitute the next signed-in user's token
    /// on an in-flight extraction, even if the new user also has access.
    static func authorizedSession(
        defaults: UserDefaults = .standard,
        tokenStore: any TokenStore = KeychainTokenStore(),
        now: Date = Date()
    ) -> AuthSession? {
        let consent = defaults.bool(forKey: ConsentKind.ai.defaultsKey)
        guard consent, lock.withLock({ grant != nil }) else { return nil }
        let trustedNow = max(now, ClockHighWaterStore.load(defaults: defaults) ?? now)
        guard let auth = tokenStore.load(), !auth.accessToken.isEmpty, auth.expiresAt > trustedNow,
              let current = lock.withLock({ grant }),
              current.allows(sessionUserID: UUID(uuidString: auth.userId), consent: consent, now: trustedNow)
        else { return nil }
        return auth
    }

    static func makeClient(
        userID: String?,
        config: SupabaseConfig? = SupabaseConfig.live(),
        defaults: UserDefaults = .standard,
        tokenStore: any TokenStore = KeychainTokenStore(),
        onRetryWait: (@Sendable () -> Void)? = nil
    ) -> AIClient? {
        guard let config, let userID,
              authorizedSession(defaults: defaults, tokenStore: tokenStore)?.userId == userID else { return nil }
        return CloudAIClient(
            config: config,
            accessToken: {
                guard let auth = authorizedSession(defaults: defaults, tokenStore: tokenStore),
                      auth.userId == userID else { return nil }
                return auth.accessToken
            },
            session: session,
            cloudConsent: { defaults.bool(forKey: ConsentKind.ai.defaultsKey) },
            pinFailureTelemetry: PinFailureTelemetry(defaults: defaults),
            egressLedger: DataEgressLedger(defaults: defaults),
            resultCache: AIResultCache(),
            cacheScope: userID,
            onRetryWait: onRetryWait
        )
    }
}
