// On-device OCR (Apple Vision + PDFKit) — the offline text-recognition layer behind receipt/statement scan.
//
// PRODUCT RULES honoured here:
//   - 100% on-device, offline: Apple's Vision framework recognizes text with NO network, NO server, NO
//     cloud AI. This is what lets receipt/statement scanning be a offline feature instead
//     of the old server/visual-LLM stub.
//   - Deterministic-first: this layer only turns pixels into ordered text lines (+ bounding boxes +
//     per-line confidence). All money/date *interpretation* stays in the deterministic parsers
//     (`ReceiptTextParser`, `TemplateRegex`, `GuidedFirstParse`) — never guessed here.
//   - Bilingual: recognition languages are English + Arabic (Modern Standard Arabic), with Apple's
//     language correction on, so Omani receipts in either script are read.
//
// Pure + testable + async; owns no UI. Callers (the receipt/statement intake legs) feed the recognized
// lines into the deterministic parsers.
import Foundation
import Vision
import CoreGraphics
import PDFKit
import UIKit
import ImageIO

/// One recognized line of text with its geometry and Vision's confidence.
///
/// `boundingBox` is in Vision's normalized coordinate space (origin bottom-left, 0…1 on each axis), so a
/// caller can reason about *where* a line sits (e.g. a "prominent top line" merchant heuristic) without
/// re-running OCR. `confidence` is Vision's own 0…1 candidate confidence — surfaced so a caller can prefer
/// higher-confidence lines and, more importantly, keep OCR output routed to review (it is fuzzy).
public struct OCRLine: Equatable, Sendable {
    public let text: String
    /// Vision normalized rect (origin bottom-left). `maxY` near 1.0 ⇒ near the top of the page.
    public let boundingBox: CGRect
    /// Vision's top-candidate confidence, 0…1.
    public let confidence: Float

    public init(text: String, boundingBox: CGRect, confidence: Float) {
        self.text = text
        self.boundingBox = boundingBox
        self.confidence = confidence
    }
}

/// Errors the on-device OCR layer can surface. All are recoverable at the UI (show a message); none imply
/// any network failure because there is no network.
public enum OnDeviceOCRError: Error, Equatable {
    /// The image could not be turned into a `CGImage` for Vision.
    case invalidImage
    /// A PDF could not be opened / rasterized.
    case pdfUnreadable
    case pdfPasswordRequired
    case limitExceeded
    case unreadablePage(Int)
    /// Vision returned an error while recognizing text.
    case recognitionFailed(String)
}

/// Deterministic, offline text recognition over an image or a PDF, backed by Apple's Vision framework.
///
/// Stateless (an `enum` namespace): every call is self-contained and safe to run off the main actor.
public enum OnDeviceOCR {

    /// The scripts we recognize. English + Arabic (MSA) cover Omani receipts/statements in either
    /// script; `usesLanguageCorrection` lets Vision clean up smudged captures.
    public static let recognitionLanguages = ["en-US", "ar-SA"]

    // MARK: - Image OCR

    /// Recognize text in a `UIImage`, returning ordered lines (top-to-bottom, then left-to-right).
    ///
    /// Uses `.accurate` recognition with language correction on. Ordering is reading order so the
    /// downstream heuristics ("prominent top line", "row of date + amount") see lines the way a human
    /// would read them. Throws `OnDeviceOCRError` on an unusable image or a Vision failure.
    public static func recognizeLines(in image: UIImage) async throws -> [OCRLine] {
        guard let cgImage = image.cgImage ?? cgImage(from: image) else {
            throw OnDeviceOCRError.invalidImage
        }
        return try await recognizeLines(in: cgImage)
    }

    /// Use synchronous Vision results exactly once, including when cancellation races an error.
    public static func recognizeLines(in cgImage: CGImage) async throws -> [OCRLine] {
        try await recognize(cgImage, deadline: .now + .seconds(90))
    }

    private static func recognize(_ image: CGImage, deadline: ContinuousClock.Instant) async throws -> [OCRLine] {
        try check(deadline)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = recognitionLanguages
        return try await withTaskCancellationHandler {
            let timer = Task {
                try await Task.sleep(until: deadline, clock: .continuous)
                request.cancel()
            }
            defer { timer.cancel() }
            do {
                try Task.checkCancellation()
                try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            } catch {
                try check(deadline)
                throw OnDeviceOCRError.recognitionFailed(error.localizedDescription)
            }
            try check(deadline)
            return orderedForReading((request.results ?? []).compactMap { observation in
                guard let candidate = observation.topCandidates(1).first else { return nil }
                let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }
                return OCRLine(text: text, boundingBox: observation.boundingBox, confidence: candidate.confidence)
            })
        } onCancel: {
            request.cancel()
        }
    }

    /// The provider may replace the URL or report an inaccurate length. Bound the actual stream
    /// inside coordination and keep one in-memory snapshot for both PDFKit and the file reference.
    static func readAttachment(_ url: URL) async throws -> Data {
        try Task.checkCancellation()
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let coordinator = NSFileCoordinator()
        return try await withTaskCancellationHandler {
            let deadline = ContinuousClock.now + .seconds(30)
            let timer = Task {
                try await Task.sleep(until: deadline, clock: .continuous)
                coordinator.cancel()
            }
            defer { timer.cancel() }
            var coordinationError: NSError?
            var result: Result<Data, Error>?
            coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError) { source in
                result = Result {
                    try Task.checkCancellation()
                    guard ImportSizeGuard.isWithinLimit(source) else { throw OnDeviceOCRError.limitExceeded }
                    do {
                        return try ImportSizeGuard.readBackup(source, limit: ImportSizeGuard.maxFileBytes)
                    } catch BackupError.importTooLarge {
                        throw OnDeviceOCRError.limitExceeded
                    }
                }
            }
            try check(deadline)
            if let coordinationError { throw coordinationError }
            guard let result else { throw CocoaError(.fileReadUnknown) }
            return try result.get()
        } onCancel: {
            coordinator.cancel()
        }
    }

    /// Apply EXIF rotation and downsample before decompressing the full-size receipt.
    static func receiptImage(from data: Data) async throws -> UIImage {
        try Task.checkCancellation()
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2400,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw OnDeviceOCRError.invalidImage
        }
        return UIImage(cgImage: image)
    }

    static func receipt(from data: Data) async throws -> (UIImage, ReceiptParseOutcome) {
        let image = try await receiptImage(from: data)
        let lines = try await recognizeLines(in: image)
        try Task.checkCancellation()
        guard let outcome = ReceiptTextParser.parse(lines: lines, source: .receiptScan) else {
            throw OnDeviceOCRError.invalidImage
        }
        return (image, outcome)
    }

    // MARK: - Statement work budgets

    struct Progress: Sendable {
        let page: Int
        let total: Int
        let usingVision: Bool
    }

    static let maxPages = 64
    private static let maxPixels = 4_000_000
    private static let maxDocumentPixels = 64_000_000
    private static let maxLines = 30_000
    private static let maxTextBytes = 2 * 1024 * 1024

    private static func check(_ deadline: ContinuousClock.Instant) throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw OnDeviceOCRError.limitExceeded }
    }

    static func renderSize(_ size: CGSize, scale: CGFloat) throws -> CGSize {
        let width = ceil(size.width * scale), height = ceil(size.height * scale)
        guard scale > 0, width > 0, height > 0, width <= 4096, height <= 4096,
              width * height <= CGFloat(maxPixels) else { throw OnDeviceOCRError.limitExceeded }
        return CGSize(width: width, height: height)
    }

    private static func openPDF(_ data: Data, password: String?) throws -> PDFDocument {
        guard data.count <= ImportSizeGuard.maxFileBytes else { throw OnDeviceOCRError.limitExceeded }
        guard let document = PDFDocument(data: data) else { throw OnDeviceOCRError.pdfUnreadable }
        if document.isLocked {
            guard let password, document.unlock(withPassword: password), !document.isLocked else {
                throw OnDeviceOCRError.pdfPasswordRequired
            }
        }
        guard document.pageCount > 0 else { throw OnDeviceOCRError.pdfUnreadable }
        guard document.pageCount <= maxPages else { throw OnDeviceOCRError.limitExceeded }
        return document
    }

    /// Validate the complete text layer first. A failed table retries as one complete OCR pass.
    /// Never merge partial passes or expose candidates before verifying the cross-page balance.
    static func statement(data: Data, password: String? = nil,
                          progress: @Sendable (Progress) async -> Void = { _ in }) async throws -> [StatementCandidate] {
        let deadline = ContinuousClock.now + .seconds(90)
        try check(deadline)
        let document = try openPDF(data, password: password)
        for usingVision in [false, true] {
            do {
                let pages = try await extract(document, scale: 2, usingVision: usingVision,
                                              deadline: deadline, progress: progress)
                let rows = try StatementTextParser.parseOMRBankTable(pages: pages, deadline: deadline)
                try check(deadline)
                return rows
            } catch StatementTableError.unverified where !usingVision {
                continue
            }
        }
        throw StatementTableError.unverified
    }

    public static func recognizeLines(inPDF url: URL, scale: CGFloat = 2,
                                      password: String? = nil) async throws -> [[OCRLine]] {
        let data = try await readAttachment(url)
        let document = try openPDF(data, password: password)
        return try await extract(document, scale: scale, usingVision: true,
                                 deadline: .now + .seconds(90), progress: { _ in })
    }

    public static func recognizeAllLines(inPDF url: URL, scale: CGFloat = 2) async throws -> [OCRLine] {
        try await recognizeLines(inPDF: url, scale: scale).flatMap { $0 }
    }

    private static func extract(_ document: PDFDocument, scale: CGFloat, usingVision: Bool,
                                deadline: ContinuousClock.Instant,
                                progress: @Sendable (Progress) async -> Void) async throws -> [[OCRLine]] {
        var pages: [[OCRLine]] = []
        var pixels = 0, count = 0, bytes = 0
        for index in 0..<document.pageCount {
            try check(deadline)
            await progress(Progress(page: index + 1, total: document.pageCount, usingVision: usingVision))
            try check(deadline)
            guard let page = document.page(at: index) else { throw OnDeviceOCRError.unreadablePage(index + 1) }
            let bounds = page.bounds(for: .mediaBox)
            guard bounds.origin.x.isFinite, bounds.origin.y.isFinite else {
                throw OnDeviceOCRError.unreadablePage(index + 1)
            }
            let size = try renderSize(bounds.size, scale: scale)
            let lines: [OCRLine]
            if usingVision {
                pixels += Int(size.width * size.height)
                guard pixels <= maxDocumentPixels else { throw OnDeviceOCRError.limitExceeded }
                guard let image = autoreleasepool(invoking: { rasterize(page: page, size: size) }) else {
                    throw OnDeviceOCRError.unreadablePage(index + 1)
                }
                do {
                    lines = try await recognize(image, deadline: deadline)
                } catch OnDeviceOCRError.recognitionFailed {
                    throw OnDeviceOCRError.unreadablePage(index + 1)
                }
                guard !lines.isEmpty else { throw OnDeviceOCRError.unreadablePage(index + 1) }
            } else {
                guard page.numberOfCharacters <= 64_000 else { throw OnDeviceOCRError.limitExceeded }
                lines = autoreleasepool { StatementPDFTextLayer.lines(in: page) }
                guard !lines.isEmpty else { throw StatementTableError.unverified }
            }
            try check(deadline)
            count += lines.count
            bytes += lines.reduce(0) { $0 + $1.text.utf8.count }
            guard count <= maxLines, bytes <= maxTextBytes, lines.count <= 3000,
                  lines.allSatisfy({ $0.text.utf8.count <= 4096 }) else { throw OnDeviceOCRError.limitExceeded }
            pages.append(lines)
        }
        return pages
    }

    /// PDFPage.thumbnail uses display scale. Force one device pixel per requested output pixel.
    private static func rasterize(page: PDFPage, size: CGSize) -> CGImage? {
        let bounds = page.bounds(for: .mediaBox)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            let cg = context.cgContext
            cg.translateBy(x: 0, y: size.height)
            cg.scaleBy(x: size.width / bounds.width, y: -size.height / bounds.height)
            page.draw(with: .mediaBox, to: cg)
        }.cgImage
    }

    static func cgImage(from image: UIImage) -> CGImage? {
        if let cg = image.cgImage { return cg }
        guard let size = try? renderSize(image.size, scale: 1) else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }.cgImage
    }

    // MARK: - Ordering

    /// Order recognized lines into human reading order: top-to-bottom (Vision Y is bottom-up, so larger
    /// `maxY` first), then left-to-right within a row. Lines whose vertical centers are within a small
    /// band are treated as the same row so a left-label / right-amount pair keeps its natural order.
    static func orderedForReading(_ lines: [OCRLine]) -> [OCRLine] {
        let band: CGFloat = 0.012   // ~1.2% of page height groups a visual row together
        return lines.sorted { a, b in
            let ay = a.boundingBox.midY, by = b.boundingBox.midY
            if abs(ay - by) > band { return ay > by }        // higher on the page first
            return a.boundingBox.minX < b.boundingBox.minX   // then left-to-right
        }
    }
}
