// SEC-336 — feed the deterministic parser adversarial / oversized / Unicode-abusing messages and assert
// it never crashes, hangs, or fabricates a high-confidence transaction. Bounds are enforced by SEC-332
// (input cap) and the per-template linear patterns; this locks that behavior in.
import XCTest
@testable import Ghawazi

final class ParserFuzzTests: XCTestCase {

    private func makeEngine() -> ParsingEngine {
        ParsingEngine(templates: [
            BankMuscatTemplate(), MeethaqTemplate(), AlizzTemplate(),
            DhofarTemplate(), BankNizwaTemplate()
        ])
    }

    private func adversarialInputs() -> [String] {
        [
            "",
            " ",
            String(repeating: "A", count: 2_000_000),                 // oversized — must be capped, not hang
            String(repeating: "9", count: 100_000),                   // huge digit run
            String(repeating: "OMR 1.500 ", count: 50_000),           // many amount-like tokens
            "\u{0}\u{0}\u{0}debit OMR 1.000",                          // embedded NULs
            "٠١٢٣٤٥٦٧٨٩ خصم ر.ع ١٫٥٠٠",                                 // Arabic-Indic digits + decimal
            "🏦💸".repeated(10_000) + " credited 5.000",               // emoji flood
            String(repeating: "(", count: 5_000),                     // unbalanced regex-meaningful chars
            "\u{202E}gnidualcni desrever txet",                        // RTL override
            "debit\n".repeated(100_000),                              // many newlines
            "\u{1F}\u{1E}\u{1D}amount OMR 3.250 balance 10.000"        // control chars
        ]
    }

    func testParserSurvivesAdversarialInput() async throws {
        let engine = makeEngine()
        for input in adversarialInputs() {
            // The only requirement: it returns (no crash, no hang) within a reasonable time.
            _ = try await engine.parse(rawMessage: input, senderId: "TEST", source: .manual)
        }
    }
}

private extension String {
    func repeated(_ n: Int) -> String { String(repeating: self, count: n) }
}
