import Foundation

/// Sharing's custom Decodable initializers supply defaults for older records, ignore unknown
/// fields and clamp some monetary values. Accept additive defaults but never drop a newer
/// field or silently rewrite a clamped value on the next edit.
enum SharingCompatibility {
    static func check(_ data: Data, decoded: some Encodable) throws {
        let original = try JSONSerialization.jsonObject(with: data)
        let current = try JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded))
        try check(original, against: current)
    }

    private static func check(_ original: Any, against current: Any) throws {
        switch (original, current) {
        case let (fields as [String: Any], decoded as [String: Any]):
            for (key, value) in fields where !(value is NSNull) {
                guard let counterpart = decoded[key] else { throw DefaultsJSON.Failure.incompatible }
                try check(value, against: counterpart)
            }
        case let (rows as [Any], decoded as [Any]):
            guard rows.count == decoded.count else { throw DefaultsJSON.Failure.damaged }
            for (row, counterpart) in zip(rows, decoded) {
                try check(row, against: counterpart)
            }
        default:
            guard let value = original as? NSObject, value.isEqual(current) else {
                throw DefaultsJSON.Failure.damaged
            }
        }
    }
}
