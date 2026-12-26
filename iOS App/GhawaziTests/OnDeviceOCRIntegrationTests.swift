// End-to-end proof that the receipt/statement scan works on REAL pixels, not just synthetic OCR lines.
//
// ReceiptTextParserTests / StatementTextParserTests feed hand-built `OCRLine`s, so they verify the
// deterministic money rules but never exercise Vision itself. If `recognizeLines` regressed — wrong
// coordinate space, empty results, a broken language list — those suites would stay green while receipt
// scan produced nothing on device. This renders a receipt to an image, runs the real pipeline, and
// asserts a correct transaction comes out the far end.
//
// Uses Vision on the simulator, which is real but slower than a unit test; kept to a few focused cases.
import XCTest
import UIKit
@testable import Ghawazi

final class OnDeviceOCRIntegrationTests: XCTestCase {

    /// Render text lines into a high-contrast image Vision can read, approximating a receipt photo.
    private func receiptImage(_ lines: [String], size: CGSize = CGSize(width: 700, height: 900)) -> UIImage {
        UIGraphicsImageRenderer(size: size).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            // A monospaced face at a generous size keeps this about the PIPELINE, not Vision's tolerance
            // for bad print — a flaky OCR assertion would be worse than no test.
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedSystemFont(ofSize: 34, weight: .medium),
                .foregroundColor: UIColor.black
            ]
            var y: CGFloat = 40
            for line in lines {
                (line as NSString).draw(at: CGPoint(x: 40, y: y), withAttributes: attrs)
                y += 60
            }
        }
    }

    func testRealOCRPipelineProducesATransactionFromAReceiptImage() async throws {
        let image = receiptImage([
            "LULU HYPERMARKET",
            "Muscat Oman",
            "Rice 5kg    8.900",
            "Milk 2L     1.600",
            "TOTAL      10.500"
        ])

        let lines = try await OnDeviceOCR.recognizeLines(in: image)
        XCTAssertFalse(lines.isEmpty, "Vision recognized nothing — the OCR layer is broken, not the parser")

        let outcome = try XCTUnwrap(
            ReceiptTextParser.parse(lines: lines, source: .receiptScan),
            "recognized \(lines.count) lines but produced no transaction: \(lines.map(\.text))"
        )

        // The money assertion is the point: 10.500 OMR must be 10500 baisa, through real OCR.
        XCTAssertEqual(outcome.result.amount.value?.amountMinor, 10_500,
                       "read: \(lines.map(\.text))")
        XCTAssertEqual(outcome.result.direction.value, .debit)
        XCTAssertEqual(outcome.result.amount.confidence.level, .low, "scanned rows must stay reviewable")
    }

    func testVisionBoundingBoxesDriveTheMerchantHeuristic() async throws {
        // The merchant rule depends on Vision's normalized, BOTTOM-LEFT-origin coordinate space. If that
        // convention ever flipped, this is the test that catches it — the synthetic-line suites bake the
        // convention into their own fixtures and would happily agree with themselves.
        let image = receiptImage([
            "AL FAIR SUPERMARKET",
            "Item        2.000",
            "TOTAL       2.000"
        ])
        let lines = try await OnDeviceOCR.recognizeLines(in: image)
        let outcome = try XCTUnwrap(ReceiptTextParser.parse(lines: lines, source: .receiptScan))
        XCTAssertEqual(outcome.merchantGuess, "AL FAIR SUPERMARKET",
                       "top-of-receipt detection failed; read: \(lines.map(\.text))")
    }

    func testStatementRowsSurviveRealOCR() async throws {
        let image = receiptImage([
            "Date       Description      Amount",
            "03/06/2025 CARREFOUR         12.500",
            "04/06/2025 SALARY CREDIT   1200.000"
        ], size: CGSize(width: 1000, height: 400))

        let lines = try await OnDeviceOCR.recognizeLines(in: image)
        let rows = StatementTextParser.parse(lines: lines)

        XCTAssertGreaterThanOrEqual(rows.count, 2, "read: \(lines.map(\.text))")
        XCTAssertTrue(rows.contains { $0.amount.amountMinor == 12_500 }, "read: \(rows.map(\.rawLine))")
        // The direction bug this suite's sibling caught: a credit row must not be booked as a debit.
        XCTAssertTrue(rows.contains { $0.direction == .credit }, "read: \(rows.map(\.rawLine))")
    }

    func testUnreadableImageFailsCleanlyRatherThanProducingJunk() async throws {
        let blank = UIGraphicsImageRenderer(size: CGSize(width: 200, height: 200)).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
        }
        let lines = try await OnDeviceOCR.recognizeLines(in: blank)
        // No text ⇒ no transaction. The caller shows "couldn't read that", never an empty row.
        XCTAssertNil(ReceiptTextParser.parse(lines: lines, source: .receiptScan))
    }
}

extension OnDeviceOCRIntegrationTests {
    func testRejectsUnboundedPageGeometryBeforeRendering() throws {
        XCTAssertThrowsError(try OnDeviceOCR.renderSize(CGSize(width: 100_000, height: 100_000), scale: 2))
        XCTAssertThrowsError(try OnDeviceOCR.renderSize(CGSize(width: CGFloat.infinity, height: 10), scale: 1))
        XCTAssertThrowsError(try OnDeviceOCR.renderSize(.zero, scale: 1))
        XCTAssertEqual(try OnDeviceOCR.renderSize(CGSize(width: 612, height: 792), scale: 2),
                       CGSize(width: 1224, height: 1584))
    }

    private func statementFixture(pages: Int, blank: Int? = nil) -> Data {
        UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 792)).pdfData { context in
            for index in 0..<pages {
                context.beginPage()
                if index != blank {
                    ("SYNTHETIC STATEMENT" as NSString).draw(at: CGPoint(x: 30, y: 50),
                                                            withAttributes: [.font: UIFont.systemFont(ofSize: 24)])
                }
            }
        }
    }

    func testPageCapAndUnreadableMiddlePageAbortEntireDocument() async throws {
        do {
            _ = try await OnDeviceOCR.statement(data: statementFixture(pages: OnDeviceOCR.maxPages + 1))
            XCTFail("Exceeded page budget")
        } catch OnDeviceOCRError.limitExceeded {}
        do {
            _ = try await OnDeviceOCR.statement(data: statementFixture(pages: 3, blank: 1))
            XCTFail("Returned an incomplete statement")
        } catch OnDeviceOCRError.unreadablePage(2) {}
    }

    func testCancellationAtPageBoundaryStopsBeforeRetry() async throws {
        let data = statementFixture(pages: 2)
        let task = Task {
            try await OnDeviceOCR.statement(data: data) { progress in
                if progress.page == 1 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do {
            _ = try await task.value
            XCTFail("Ignored cancellation")
        } catch is CancellationError {}
    }
}

extension OnDeviceOCRIntegrationTests {
    /// Nizwa-style five-column text layer. The two balances prove the second debit without
    /// relying on OCR or a synthetic opening balance. The same fixture exercises password retry.
    private func digitalStatement(protected: Bool) -> Data {
        let format = UIGraphicsPDFRendererFormat()
        if protected {
            format.documentInfo = [kCGPDFContextOwnerPassword as String: "fixture-owner",
                                   kCGPDFContextUserPassword as String: "fixture-reader"]
        }
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 1000)
        return UIGraphicsPDFRenderer(bounds: bounds, format: format).pdfData { context in
            context.beginPage()
            let xs: [CGFloat] = [45, 180, 455, 560, 670]
            func draw(_ texts: [String], _ y: CGFloat) {
                for (text, x) in zip(texts, xs) {
                    (text as NSString).draw(at: CGPoint(x: x, y: y),
                                            withAttributes: [.font: UIFont.systemFont(ofSize: 11)])
                }
            }
            draw(["OMR"], 40)
            draw(["Transaction Date", "Description", "Debit", "Credit", "Balance"], 120)
            draw(["01/12/2026", "SAMPLE", "", "10.000", "20.000"], 170)
            draw(["02/12/2026", "SAMPLE", "1.250", "", "18.750"], 220)
        }
    }

    func testDigitalStatementAndProtectedRetryKeepVerifiedOMRRows() async throws {
        let plain = try await OnDeviceOCR.statement(data: digitalStatement(protected: false))
        XCTAssertEqual(plain.map { $0.amount.amountMinor }, [10_000, 1_250])
        XCTAssertEqual(plain.map(\.canImport), [false, true])
        let data = digitalStatement(protected: true)
        for password in [nil, "incorrect"] as [String?] {
            do {
                _ = try await OnDeviceOCR.statement(data: data, password: password)
                XCTFail("Expected password challenge")
            } catch OnDeviceOCRError.pdfPasswordRequired {}
        }
        let unlocked = try await OnDeviceOCR.statement(data: data, password: "fixture-reader")
        XCTAssertEqual(unlocked, plain)
    }
}
