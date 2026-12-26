import XCTest

enum TestResources {
    private final class BundleAnchor: NSObject {}

    private static let bundle = Bundle(for: BundleAnchor.self)

    static func url(forResource name: String, in subdirectory: String) throws -> URL {
        try XCTUnwrap(
            bundle.url(forResource: name, withExtension: nil, subdirectory: subdirectory),
            "Missing test resource \(subdirectory)/\(name) in \(bundle.bundleURL.path)"
        )
    }

    static func decodeFixture<T: Decodable>(
        _ type: T.Type,
        folder: String,
        fileName: String = "samples.json"
    ) throws -> T {
        let fixture = try url(forResource: fileName, in: "Fixtures/\(folder)")
        return try JSONDecoder().decode(type, from: Data(contentsOf: fixture))
    }
}
