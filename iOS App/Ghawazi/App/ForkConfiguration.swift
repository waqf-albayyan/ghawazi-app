import Foundation

enum ForkConfiguration {
    static var bundleIdentifier: String {
        Bundle.main.bundleIdentifier ?? "org.example.ghawazi"
    }

    /// Bind session storage to an app and its HTTPS origin. Paths and explicit default
    /// ports do not create a new namespace. The offline namespace never looks up a server session.
    static func authSessionService(bundleIdentifier: String, backendURL: URL?) -> String {
        let prefix = "\(bundleIdentifier).auth."
        guard let backendURL,
              backendURL.scheme?.lowercased() == "https",
              let host = backendURL.host?.lowercased(), !host.isEmpty else {
            return prefix + "offline"
        }
        return "\(prefix)https://\(host):\(backendURL.port ?? 443)"
    }

    static func value(_ key: String) -> String? {
        configuredValue(Bundle.main.object(forInfoDictionaryKey: key) as? String)
    }

    static func configuredValue(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty, !value.contains("$("),
              !value.localizedCaseInsensitiveContains("PLACEHOLDER") else { return nil }
        return value
    }

    static func httpsURL(_ key: String) -> URL? {
        guard let value = value(key), let components = URLComponents(string: value),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil else { return nil }
        return components.url
    }
}
