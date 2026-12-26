import Foundation
import os

/// Existing keys keep their unwrapped JSON format for older clients and the archive verifier.
enum DefaultsJSON {
    enum Failure: Error, Equatable, Sendable {
        case damaged
        case incompatible
        case stale
        case encoding
        case writeDenied
        case rollbackFailed
    }

    enum Read<Value> {
        case missing
        case value(Value, Data)
        case failed(Failure)
    }

    static func read<T: Decodable>(
        _ type: T.Type, forKey key: String, in defaults: UserDefaults = .standard,
        decoder: JSONDecoder = JSONDecoder()
    ) -> Read<T> {
        guard let stored = defaults.object(forKey: key) else { return .missing }
        guard let bytes = stored as? Data else { return .failed(.incompatible) }
        do {
            return .value(try decoder.decode(type, from: bytes), bytes)
        } catch {
            // A valid JSON value in another schema needs a compatible reader.
            let validJSON = (try? JSONSerialization.jsonObject(with: bytes, options: .fragmentsAllowed)) != nil
            return .failed(validJSON ? .incompatible : .damaged)
        }
    }

    /// Compatibility for optional, read-only callers. Writers must distinguish failure from absence.
    static func load<T: Decodable>(
        _ type: T.Type, forKey key: String, in defaults: UserDefaults = .standard,
        decoder: JSONDecoder = JSONDecoder()
    ) -> T? {
        guard case let .value(value, _) = read(type, forKey: key, in: defaults, decoder: decoder) else {
            return nil
        }
        return value
    }

    /// Compatibility for older writers that do not yet hold an observed revision.
    /// Refuse replacement unless the previous bytes still decode as the saved type.
    @discardableResult
    static func persist<T: Encodable>(
        _ value: T, forKey key: String, in defaults: UserDefaults = .standard,
        encoder: JSONEncoder = JSONEncoder()
    ) -> Bool {
        do {
            let bytes = try encoder.encode(value)
            let previous = defaults.object(forKey: key)
            if let previous {
                guard let data = previous as? Data, let type = T.self as? any Decodable.Type else {
                    throw Failure.incompatible
                }
                _ = try JSONDecoder().decode(type, from: data)
            }
            try write(bytes, replacing: previous as? Data, forKey: key, in: defaults)
            return true
        } catch {
            // Encoding errors can contain the actual value. Never log their descriptions.
            AppLog.general.error("DefaultsJSON could not save key \(key, privacy: .public)")
            return false
        }
    }

    static func matches(_ expected: Data?, forKey key: String, in defaults: UserDefaults) -> Bool {
        guard let stored = defaults.object(forKey: key) else { return expected == nil }
        guard let bytes = stored as? Data else { return false }
        return bytes == expected
    }

    /// Check the observed preferences value before and after writing. UserDefaults has no
    /// disk-commit acknowledgement. A successful read-back verifies the process-visible value.
    static func write(_ bytes: Data?, replacing previous: Data?, forKey key: String, in defaults: UserDefaults) throws {
        guard matches(previous, forKey: key, in: defaults) else { throw Failure.stale }
        if let bytes {
            defaults.set(bytes, forKey: key)
            guard defaults.data(forKey: key) == bytes else { throw Failure.writeDenied }
        } else {
            defaults.removeObject(forKey: key)
            guard defaults.object(forKey: key) == nil else { throw Failure.writeDenied }
        }
    }
}

extension Notification.Name {
    static let defaultsPersistenceFailed = Notification.Name("net.ghawazi.defaultsPersistenceFailed")
}

extension DefaultsJSON {
    /// Queue delivery on main to avoid synchronous re-entry into writers. No values or underlying errors
    /// (which can contain financial data) cross the notification boundary.
    struct Issue: Sendable {
        let key: String
        let failure: Failure
    }

    @discardableResult
    static func report(_ error: Error, key: String) -> Failure {
        let failure = error as? Failure ?? (error is EncodingError ? .encoding : .damaged)
        let issue = Issue(key: key, failure: failure)
        DispatchQueue.main.async {
            Foundation.NotificationCenter.default.post(name: .defaultsPersistenceFailed, object: issue)
        }
        return failure
    }

    /// Accept missing additive fields. Reject silent data loss from ignored fields or clamping.
    static func decodeChecked<T: Codable>(_ type: T.Type, from bytes: Data) throws -> T {
        let value: T
        do {
            value = try JSONDecoder().decode(type, from: bytes)
        } catch {
            let valid = (try? JSONSerialization.jsonObject(with: bytes, options: .fragmentsAllowed)) != nil
            throw valid ? Failure.incompatible : Failure.damaged
        }
        try SharingCompatibility.check(bytes, decoded: value)
        return value
    }

    static func decodePayload<T: Codable & Sendable>(_ type: T.Type, from payload: Data) throws -> DurabilityPayload<T> {
        guard let envelope = try JSONSerialization.jsonObject(with: payload) as? [String: Any],
              Set(envelope.keys) == ["recordCount", "value"] else { throw Failure.incompatible }
        return try decodeChecked(DurabilityPayload<T>.self, from: payload)
    }

    static func unique<T: Identifiable>(_ values: [T]) throws {
        guard Set(values.map(\.id)).count == values.count else { throw Failure.damaged }
    }

    /// A value and the exact revision from which it was decoded. A missing key can be created,
    /// an unreadable key cannot. Never advance the revision or value on a rejected write.
    struct Slot<Value: Codable> {
        let key: String
        let defaults: UserDefaults
        private let validate: (Value) throws -> Void
        private(set) var bytes: Data?
        private(set) var value: Value?
        private(set) var failure: Failure?

        init(_ key: String, in defaults: UserDefaults, validate: @escaping (Value) throws -> Void = { _ in }) {
            self.key = key
            self.defaults = defaults
            self.validate = validate
            reload()
        }

        @discardableResult
        mutating func reload() -> Bool {
            do {
                let stored = defaults.object(forKey: key)
                guard stored == nil || stored is Data else { throw Failure.incompatible }
                let data = stored as? Data
                let decoded = try data.map { try decodeChecked(Value.self, from: $0) }
                if let decoded { try validate(decoded) }
                value = decoded
                bytes = data
                failure = nil
                return true
            } catch {
                failure = report(error, key: key)
                return false
            }
        }

        func requireCurrent() throws {
            if let failure { throw failure }
            guard matches(bytes, forKey: key, in: defaults) else { throw Failure.stale }
        }

        mutating func replace(_ next: Value?, reportFailure: Bool = true) throws {
            do {
                try requireCurrent()
                if let next { try validate(next) }
                let data = try next.map { try JSONEncoder().encode($0) }
                if let data { _ = try decodeChecked(Value.self, from: data) }
                try write(data, replacing: bytes, forKey: key, in: defaults)
                bytes = data
                value = next
            } catch {
                if reportFailure { throw report(error, key: key) }
                throw error
            }
        }

        mutating func save(_ next: Value?) -> Bool {
            do {
                try replace(next)
                return true
            } catch {
                return false
            }
        }
    }
}
