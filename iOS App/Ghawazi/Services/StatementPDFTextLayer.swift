import Foundation
import PDFKit

/// The digital Bank Nizwa and Bank Muscat statements use separate visual columns whose text
/// stream can interleave dates, narration and money. Read those areas independently, and only
/// use a layout when every expected header is printed in its corresponding area.
enum StatementPDFTextLayer {
    private struct Column {
        let title: String
        let x: ClosedRange<CGFloat>
    }

    private static let layouts: [[Column]] = [
        [
            Column(title: "Transaction Date", x: 0.050...0.198),
            Column(title: "Description", x: 0.200...0.550),
            Column(title: "Debit", x: 0.550...0.685),
            Column(title: "Credit", x: 0.687...0.816),
            Column(title: "Balance", x: 0.818...0.958)
        ],
        [
            Column(title: "Post Date", x: 0.068...0.156),
            Column(title: "Value Date", x: 0.158...0.246),
            Column(title: "Narration", x: 0.247...0.588),
            Column(title: "Debit", x: 0.589...0.670),
            Column(title: "Credit", x: 0.672...0.775),
            Column(title: "Balance", x: 0.792...0.910)
        ]
    ]

    static func lines(in page: PDFPage) -> [OCRLine] {
        let bounds = page.bounds(for: .mediaBox)
        guard bounds.width > 0, bounds.height > 0, page.rotation == 0 else { return [] }
        for layout in layouts {
            let textColumns = layout.map { lines(in: page, bounds: bounds, x: $0.x) }
            let headers = zip(layout, textColumns).compactMap { column, lines in
                lines.first { $0.text.caseInsensitiveCompare(column.title) == .orderedSame }
            }
            guard headers.count == layout.count, let header = headers.first,
                  headers.allSatisfy({ abs($0.boundingBox.midY - header.boundingBox.midY) < 0.01 }) else { continue }
            let headerY = header.boundingBox.midY
            let dates = textColumns[0].filter {
                $0.boundingBox.midY < headerY
                    && $0.text.range(of: #"^\d{2}/\d{2}/\d{4}$"#, options: .regularExpression) != nil
            }.sorted { $0.boundingBox.midY > $1.boundingBox.midY }
            guard !dates.isEmpty else { continue }

            var result = headers.map { line in
                aligned(line.text, x: line.boundingBox.midX, to: header.boundingBox)
            }
            // These summary fields are above the table. Retain the real printed opening and
            // closing figures for the balance validator, together with the account currency.
            let summary = lines(in: page, bounds: bounds, x: 0...1).filter { $0.boundingBox.midY > headerY }
            result.append(contentsOf: summary)
            if layout.count == 6, let currency = lines(in: page, bounds: bounds, x: 0.656...0.701)
                .first(where: { $0.text == "OMR" && $0.boundingBox.midY > headerY }) {
                result.append(currency)
            }
            result.append(contentsOf: dates)
            let narrative = layout.count - 4
            for index in textColumns.indices.dropFirst() {
                let entries = textColumns[index].filter { $0.boundingBox.midY < headerY }
                if index == narrative {
                    // Descriptions can continue on several lines above and below the row's date.
                    var grouped: [Int: [OCRLine]] = [:]
                    for entry in entries {
                        if let dateIndex = nearestDateIndex(to: entry, in: dates, maxDistance: 0.026) {
                            grouped[dateIndex, default: []].append(entry)
                        }
                    }
                    for (dateIndex, continuation) in grouped {
                        let description = continuation.sorted { $0.boundingBox.midY > $1.boundingBox.midY }
                            .map(\.text).joined(separator: " ")
                        result.append(aligned(description, x: headers[index].boundingBox.midX,
                                              to: dates[dateIndex].boundingBox))
                    }
                } else {
                    for entry in entries where index < narrative || entry.text.contains(".") {
                        guard let dateIndex = nearestDateIndex(to: entry, in: dates, maxDistance: 0.012) else {
                            // An orphan date or amount would make the table unsafe to import.
                            if entry.text.range(of: #"^\d{2}/\d{2}/\d{4}$|^\s*(?:B|OMR)?\s*[+-]?[\d,]+\.\d{3}$"#,
                                                options: .regularExpression) != nil { return [] }
                            continue
                        }
                        // A Nizwa description ending in OMN can touch the debit region. PDFKit
                        // includes the final N in that selection, directly before the printed B.
                        let value = layout.count == 5 && index == 2 && entry.text.hasPrefix("NB ")
                            ? String(entry.text.dropFirst()) : entry.text
                        result.append(aligned(value, x: headers[index].boundingBox.midX,
                                              to: dates[dateIndex].boundingBox))
                    }
                }
            }
            return result
        }
        return []
    }

    private static func nearestDateIndex(to line: OCRLine, in dates: [OCRLine], maxDistance: CGFloat) -> Int? {
        let y = line.boundingBox.midY
        guard let index = dates.indices.min(by: {
            abs(dates[$0].boundingBox.midY - y) < abs(dates[$1].boundingBox.midY - y)
        }), abs(dates[index].boundingBox.midY - y) <= maxDistance else { return nil }
        return index
    }

    private static func aligned(_ text: String, x: CGFloat, to row: CGRect) -> OCRLine {
        OCRLine(text: text, boundingBox: CGRect(x: x - 0.005, y: row.minY, width: 0.01, height: row.height), confidence: 1)
    }

    private static func lines(in page: PDFPage, bounds: CGRect, x: ClosedRange<CGFloat>) -> [OCRLine] {
        let region = CGRect(x: bounds.minX + bounds.width * x.lowerBound, y: bounds.minY,
                            width: bounds.width * (x.upperBound - x.lowerBound), height: bounds.height)
        return (page.selection(for: region)?.selectionsByLine() ?? []).compactMap { selection in
            guard let text = selection.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { return nil }
            let rect = selection.bounds(for: page)
            let box = CGRect(x: (rect.minX - bounds.minX) / bounds.width,
                             y: (rect.minY - bounds.minY) / bounds.height,
                             width: rect.width / bounds.width, height: rect.height / bounds.height)
            return OCRLine(text: text, boundingBox: box, confidence: 1)
        }
    }
}
