import Foundation
import Vision

/// A cell crop can resolve delimiters that the whole-page OCR mistook
/// for letters. Only recheck malformed, self-contained object or array literals.
enum ScreenshotStructuredCell {
    private static func isJSON(_ text: String) -> Bool {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) != nil
    }

    static func needsCheck(_ text: String) -> Bool {
        guard text.count <= 1024, let last = text.last, last == "}" || last == "]",
              text.contains("\""), text.contains(":"), !isJSON(text) else { return false }
        return true
    }

    static func verified(_ original: String, reading: String) -> String {
        guard needsCheck(original), isJSON(reading) else { return original }
        let source = original.filter { !$0.isWhitespace }
        let check = reading.filter { !$0.isWhitespace }
        guard source.count == check.count else { return original }
        // Keep every value, identifier, number and space from the original.
        // Only accept bracket/quote glyphs actually read at the same position.
        var candidate = "", index = check.startIndex
        var inString = false
        guard !check.contains("\\") else { return original }
        for char in original {
            if char.isWhitespace { candidate.append(char); continue }
            let alternative = check[index]
            check.formIndex(after: &index)
            if char != alternative {
                guard !char.isNumber, "{}[]\"".contains(alternative),
                      !inString || alternative == "\"" else { return original }
            }
            if alternative == "\"" { inString.toggle() }
            candidate.append(alternative)
        }
        return isJSON(candidate) ? candidate : original
    }

    static func verify(_ table: ScreenshotTable, image: CGImage) async -> ScreenshotTable {
        let cells = table.rows.indices.flatMap { r in
            table.rows[r].indices.compactMap { c in
                needsCheck(table.rows[r][c]) ? OCRService.TableCell(row: r, column: c) : nil
            }
        }
        guard !cells.isEmpty, cells.count <= 4, !Task.isCancelled else { return table }
        let metrics = ScreenshotOCRMetrics.current
        return await Task.detached(priority: .userInitiated) {
            var rows = table.rows
            for cell in cells {
                let r = cell.row, c = cell.column
                guard let rect = table.cellRects[r][c] else { continue }
                let bounds = CGRect(x: rect.minX * CGFloat(image.width), y: (1 - rect.maxY) * CGFloat(image.height),
                                    width: rect.width * CGFloat(image.width), height: rect.height * CGFloat(image.height))
                guard let crop = image.cropping(to: bounds.integral) else { continue }
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = false
                request.recognitionLanguages = ["en-US"]
                metrics?.count("structured")
                do { try VNImageRequestHandler(cgImage: crop).perform([request]) }
                catch { continue }
                let reading = (request.results ?? []).sorted { $0.boundingBox.midY > $1.boundingBox.midY }
                    .compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
                rows[r][c] = verified(rows[r][c], reading: reading)
            }
            return ScreenshotTable(rows: rows, normalizedBox: table.normalizedBox, hasMergedCells: table.hasMergedCells,
                                   cellRects: table.cellRects, leadingTitle: table.leadingTitle, spans: table.spans)
        }.value
    }
}
