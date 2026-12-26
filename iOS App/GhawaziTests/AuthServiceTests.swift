// v0.8.0-alpha — Local-only mode.
// Done-when: a fresh install is fully usable with no sign-in. The app never gates on auth (RootTabView
// has no sign-in wall), so these pin the auth surface: a fresh service + environment start local-only.
import XCTest
@testable import Ghawazi

@MainActor
final class AuthServiceTests: XCTestCase {

    // MARK: - Fresh install defaults to local-only

    func testFreshServiceIsLocalOnly() {
        let auth = AuthService()
        XCTAssertEqual(auth.state, .localOnly)
        XCTAssertTrue(auth.isLocalOnly)
        XCTAssertFalse(auth.isSignedIn)
        XCTAssertNil(auth.currentUserId, "no account → no user id")
    }

    func testContinueLocalOnlyStaysLocal() {
        let auth = AuthService()
        auth.continueLocalOnly()
        XCTAssertTrue(auth.isLocalOnly)
        XCTAssertFalse(auth.isSignedIn)
    }

    // MARK: - AuthState helpers

    func testAuthStateHelpers() {
        XCTAssertFalse(AuthState.localOnly.isSignedIn)
        XCTAssertNil(AuthState.localOnly.userId)

        let signedIn = AuthState.signedIn(userId: "user-123")
        XCTAssertTrue(signedIn.isSignedIn)
        XCTAssertEqual(signedIn.userId, "user-123")
    }

    // MARK: - Wiring: a fresh environment is usable with no account

    func testAppEnvironmentStartsLocalOnly() {
        let env = AppEnvironment.preview()
        XCTAssertTrue(env.authService.isLocalOnly, "a fresh install runs without sign-in")
        XCTAssertFalse(env.authService.isSignedIn)
    }
}

// MARK: - v0.8.2: shared mock backend + async-throw helper

/// In-memory `AuthBackend` for the state-machine tests (no network). Top-level so other test files
/// (SignInTests) can reuse it. `@unchecked Sendable`: single-threaded test use only.
final class MockAuthBackend: AuthBackend, @unchecked Sendable {
    var sessionToReturn = AuthSession(userId: "user-123", accessToken: "acc-tok",
                                      refreshToken: "ref-tok", expiresAt: Date(timeIntervalSince1970: 10_000))
    var error: AuthError?
    private(set) var otpRequests: [OTPIdentifier] = []
    private(set) var verifyCalls: [(OTPIdentifier, String)] = []
    private(set) var signOutCount = 0

    func signInWithApple(idToken: String, rawNonce: String) async throws -> AuthSession {
        if let error { throw error }; return sessionToReturn
    }
    func requestOTP(_ identifier: OTPIdentifier) async throws {
        if let error { throw error }; otpRequests.append(identifier)
    }
    func verifyOTP(_ identifier: OTPIdentifier, token: String) async throws -> AuthSession {
        if let error { throw error }; verifyCalls.append((identifier, token)); return sessionToReturn
    }
    func signOut(accessToken: String) async throws {
        if let error { throw error }; signOutCount += 1
    }
}

func XCTAssertThrowsAuthError(_ expected: AuthError, _ body: () async throws -> Void,
                             file: StaticString = #filePath, line: UInt = #line) async {
    do {
        try await body()
        XCTFail("expected AuthError.\(expected), but nothing was thrown", file: file, line: line)
    } catch let error as AuthError {
        XCTAssertEqual(error, expected, file: file, line: line)
    } catch {
        XCTFail("expected AuthError.\(expected), got \(error)", file: file, line: line)
    }
}

// MARK: - v0.8.2: sign-in / sign-out state machine (done-when)

@MainActor
final class AuthSignInTests: XCTestCase {

    func testAppleSignInBecomesSignedIn() async throws {
        let auth = AuthService(backend: MockAuthBackend())
        try await auth.signInWithApple(idToken: "id.tok.en", rawNonce: "raw")
        XCTAssertEqual(auth.state, .signedIn(userId: "user-123"))
        XCTAssertEqual(auth.accessToken, "acc-tok")
    }

    func testOTPRequestThenVerifySignsIn() async throws {
        let backend = MockAuthBackend()
        let auth = AuthService(backend: backend)
        try await auth.requestOTP(.email("user@example.com"))
        XCTAssertEqual(backend.otpRequests, [.email("user@example.com")])
        XCTAssertFalse(auth.isSignedIn, "requesting an OTP does not sign in by itself")

        try await auth.verifyOTP(.email("user@example.com"), token: "123456")
        XCTAssertTrue(auth.isSignedIn)
        XCTAssertEqual(auth.currentUserId, "user-123")
    }

    func testSignOutReturnsToLocalOnly() async throws {
        let backend = MockAuthBackend()
        let auth = AuthService(backend: backend)
        try await auth.verifyOTP(.phone("+96891234567"), token: "0000")
        XCTAssertTrue(auth.isSignedIn)

        await auth.signOut()
        XCTAssertEqual(auth.state, .localOnly)
        XCTAssertNil(auth.accessToken, "session cleared on sign-out")
        XCTAssertEqual(backend.signOutCount, 1, "server session revoked best-effort")
    }

    func testSignOutClearsLocalStateEvenIfServerFails() async throws {
        let backend = MockAuthBackend()
        let auth = AuthService(backend: backend)
        try await auth.verifyOTP(.email("user@example.com"), token: "123456")
        backend.error = .server(status: 500, message: "boom")   // server-side sign-out fails
        await auth.signOut()
        XCTAssertEqual(auth.state, .localOnly, "sign-out must never leave the user stuck")
    }

    func testNoBackendMakesSignInUnavailable() async {
        let auth = AuthService()   // local-only build / before config is wired
        await XCTAssertThrowsAuthError(.backendNotConfigured) { try await auth.requestOTP(.email("a@b.co")) }
        XCTAssertTrue(auth.isLocalOnly)
    }

    func testInvalidIdentifierRejectedBeforeNetwork() async {
        let backend = MockAuthBackend()
        let auth = AuthService(backend: backend)
        await XCTAssertThrowsAuthError(.invalidIdentifier) { try await auth.requestOTP(.email("not-an-email")) }
        XCTAssertTrue(backend.otpRequests.isEmpty, "no request sent for an invalid identifier")
    }
}

// MARK: - v0.8.2: OTP identifier shape check

final class OTPIdentifierTests: XCTestCase {
    func testEmailWellFormed() {
        XCTAssertTrue(OTPIdentifier.email("a@b.co").isWellFormed)
        XCTAssertFalse(OTPIdentifier.email("a@b").isWellFormed, "domain needs a dot")
        XCTAssertFalse(OTPIdentifier.email("ab.co").isWellFormed, "needs an @")
        XCTAssertFalse(OTPIdentifier.email("").isWellFormed)
    }
    func testPhoneWellFormed() {
        XCTAssertTrue(OTPIdentifier.phone("+96891234567").isWellFormed)
        XCTAssertFalse(OTPIdentifier.phone("96891234567").isWellFormed, "needs +")
        XCTAssertFalse(OTPIdentifier.phone("+12ab").isWellFormed, "digits only / too short")
    }
}

// MARK: - v0.8.2: GoTrue request builders + response decode

final class GoTrueRequestTests: XCTestCase {

    private let config = SupabaseConfig(url: URL(string: "https://api.example.com")!, anonKey: "ANON")

    private func body(_ req: URLRequest) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: req.httpBody ?? Data())) as? [String: Any] ?? [:]
    }

    func testAppleRequest() throws {
        let req = try GoTrueRequest.appleIdToken(config, idToken: "ID", rawNonce: "NONCE")
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.url?.absoluteString, "https://api.example.com/auth/v1/token?grant_type=id_token")
        XCTAssertEqual(req.value(forHTTPHeaderField: "apikey"), "ANON")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let b = body(req)
        XCTAssertEqual(b["provider"] as? String, "apple")
        XCTAssertEqual(b["id_token"] as? String, "ID")
        XCTAssertEqual(b["nonce"] as? String, "NONCE")
    }

    func testEmailOTPRequest() throws {
        let req = try GoTrueRequest.otp(config, identifier: .email("a@b.co"))
        XCTAssertEqual(req.url?.absoluteString, "https://api.example.com/auth/v1/otp")
        let b = body(req)
        XCTAssertEqual(b["email"] as? String, "a@b.co")
        XCTAssertEqual(b["create_user"] as? Bool, true)
        XCTAssertNil(b["phone"])
    }

    func testPhoneVerifyRequest() throws {
        let req = try GoTrueRequest.verify(config, identifier: .phone("+96891234567"), token: "123456")
        XCTAssertEqual(req.url?.absoluteString, "https://api.example.com/auth/v1/verify")
        let b = body(req)
        XCTAssertEqual(b["type"] as? String, "sms")
        XCTAssertEqual(b["phone"] as? String, "+96891234567")
        XCTAssertEqual(b["token"] as? String, "123456")
    }

    func testLogoutCarriesBearer() throws {
        let req = try GoTrueRequest.logout(config, accessToken: "ACCESS")
        XCTAssertEqual(req.url?.absoluteString, "https://api.example.com/auth/v1/logout")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer ACCESS")
        XCTAssertEqual(req.value(forHTTPHeaderField: "apikey"), "ANON")
    }

    func testTokenResponseDecode() {
        let json = Data(#"{"access_token":"AT","refresh_token":"RT","expires_in":3600,"user":{"id":"uuid-1"}}"#.utf8)
        let session = GoTrueTokenResponse.decode(json, now: Date(timeIntervalSince1970: 1000))
        XCTAssertEqual(session?.userId, "uuid-1")
        XCTAssertEqual(session?.accessToken, "AT")
        XCTAssertEqual(session?.refreshToken, "RT")
        XCTAssertEqual(session?.expiresAt, Date(timeIntervalSince1970: 4600))
    }

    func testTokenResponseDecodeFailsOnGarbage() {
        XCTAssertNil(GoTrueTokenResponse.decode(Data("{}".utf8)))
    }

    func testErrorMessageExtraction() {
        XCTAssertEqual(GoTrueTokenResponse.errorMessage(Data(#"{"msg":"bad creds"}"#.utf8)), "bad creds")
        XCTAssertNil(GoTrueTokenResponse.errorMessage(Data("not json".utf8)))
    }
}
