// DEBUG simulator-only acceptance mode keeps copied financial fixtures on this isolated device.
import Foundation

public enum LocalAcceptancePolicy {
    public static var isEnabled: Bool {
        #if DEBUG && targetEnvironment(simulator)
        return ProcessInfo.processInfo.arguments.contains("-ghawazi-local-acceptance")
        #else
        return false
        #endif
    }

    public static func enforceBeforeComposition() {
        guard isEnabled else { return }
        URLProtocol.registerClass(LocalAcceptanceDenyNetwork.self)
        UserDefaults.standard.set(false, forKey: Telemetry.enabledKey)
        UserDefaults.standard.set(false, forKey: "ghawazi.aiOnDevice")
        UserDefaults.standard.set(false, forKey: "ghawazi.shareTrainingData")
    }
}

/// Defense in depth: even an overlooked HTTP caller cannot transfer fixture contents.
final class LocalAcceptanceDenyNetwork: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        LocalAcceptancePolicy.isEnabled && ["http", "https"].contains(request.url?.scheme?.lowercased() ?? "")
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}
