import Foundation
import CoreGraphics
import Vision

/// Recognize layouts with evidence that row-by-row table reading would be
/// destructive. Ambiguous regions go through the existing table/OCR pipeline.
enum ScreenshotReadingOrder {
    typealias Line = OCRService.Line

    struct Reading {
        var paragraphs: [String]
        var code = false
        var notice: String?
    }

    static func detect(_ lines: [Line], image: CGImage? = nil) -> Reading? {
        guard (3...400).contains(lines.count),
              lines.allSatisfy({ $0.normalizedBox.width > 0 && $0.normalizedBox.height > 0 }) else { return nil }
        if let listing = numberedListing(lines) { return listing }
        if let foreground = modal(lines) { return foreground }
        if let tilted = slopingParagraph(lines) { return tilted }
        let columns = separatedColumns(lines)
        if let cards = metricCards(columns, image: image) { return cards }
        guard columns.count == 2, columns.allSatisfy(isProseColumn),
              ScreenshotProseColumns.overlapping(columns[0], columns[1]),
              !ScreenshotProseColumns.alignedCells(columns[0], columns[1]) else { return nil }
        return Reading(paragraphs: columns.map { column in
            column.map(\.text).reduce("", ScreenshotPlainText.join)
        })
    }

    /// Gaps must run the full height of the region; no row can cross a gutter.
    private static func separatedColumns(_ lines: [Line]) -> [[Line]] {
        let widths = lines.map { $0.normalizedBox.width / CGFloat(max(1, $0.text.count)) }.sorted()
        let gap = max(0.018, widths[widths.count / 2] * 1.8)
        var columns: [[Line]] = []
        var right = -CGFloat.infinity
        for line in lines.sorted(by: { $0.normalizedBox.minX < $1.normalizedBox.minX }) {
            if line.normalizedBox.minX - right > gap { columns.append([]) }
            columns[columns.count - 1].append(line)
            right = max(right, line.normalizedBox.maxX)
        }
        return columns.map { $0.sorted { $0.normalizedBox.midY > $1.normalizedBox.midY } }
    }

    private static func isProseColumn(_ lines: [Line]) -> Bool {
        guard lines.count >= 3 else { return false }
        let long = lines.filter { $0.text.split(whereSeparator: \.isWhitespace).count >= 4 }
        let continuations = lines.dropFirst().filter { $0.text.first?.isLowercase == true }
        return long.count * 3 >= lines.count * 2 && continuations.count * 2 >= lines.count
    }

    /// Repeated label / prominently sized value / detail groups. Numeric
    /// columns in a normal table lack the required size contrast.
    private static func metricCards(_ columns: [[Line]], image: CGImage?) -> Reading? {
        guard (2...8).contains(columns.count) else { return nil }
        var cards: [String] = []
        for column in columns {
            guard (3...5).contains(column.count) else { return nil }
            let title = column[0], value = column[1]
            guard title.text.contains(where: \.isLetter),
                  value.text.contains(where: \.isNumber),
                  value.normalizedBox.height >= title.normalizedBox.height * 1.5,
                  value.normalizedBox.height >= column[2].normalizedBox.height * 1.4,
                  column[2].normalizedBox.midY < value.normalizedBox.minY else { return nil }
            let details = column.dropFirst(2).map { trendText($0, image: image) }.joined(separator: " ")
            cards.append(title.text + ": " + value.text + " — " + details)
        }
        return Reading(paragraphs: cards)
    }

    /// Accept a trend symbol only when the actual ink forms a filled,
    /// symmetric triangle. Never infer direction from the number or its sign.
    private static func trendText(_ line: Line, image: CGImage?) -> String {
        let raw = line.text
        guard let image, let lead = raw.range(of: #"^\s*[(（]?\s*[^\s+−-](?=\s+[+−-]?\d+(?:[.,]\d+)?\s*%)"#, options: .regularExpression) else { return raw }
        let box = line.normalizedBox
        let width = CGFloat(image.width), height = CGFloat(image.height)
        let rect = CGRect(x: box.minX * width, y: (1 - box.maxY) * height,
                          width: min(box.width * width, 3 * box.height * height), height: box.height * height).integral
        guard (8...180).contains(rect.height), let crop = image.cropping(to: rect) else { return raw }
        let w = crop.width, h = crop.height
        guard w > 3, h > 3 else { return raw }
        var pixels = [UInt8](repeating: 0, count: w * h)
        let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                          bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return false }
            context.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return raw }
        let bg = Int(pixels.sorted()[pixels.count / 2])
        func ink(_ x: Int, _ y: Int) -> Bool { abs(Int(pixels[y * w + x]) - bg) > 55 }
        var spans: [Range<Int>] = []
        var start: Int?
        for x in 0...w {
            if x < w && (0..<h).contains(where: { ink(x, $0) }) {
                if start == nil { start = x }
            } else if let lower = start {
                spans.append(lower..<x)
                start = nil
            }
        }
        let slot = raw[lead].contains(where: { "(（".contains($0) }) ? 1 : 0
        guard spans.indices.contains(slot) else { return raw }
        let span = spans[slot]
        guard span.count >= 7, span.count <= h * 2 else { return raw }
        let rows = (0..<h).map { y in span.filter { ink($0, y) } }.filter { !$0.isEmpty }
        guard rows.count >= 7, rows.count * 2 >= span.count, rows.count <= span.count * 2 else { return raw }
        let up = rows[0].count < rows[rows.count - 1].count
        var error = 0.0
        for (y, xs) in rows.enumerated() {
            guard let first = xs.first, let last = xs.last, last - first + 1 == xs.count,
                  abs(first + last - span.lowerBound - span.upperBound + 1) <= 3 else { return raw }
            let fraction = (Double(y) + 0.5) / Double(rows.count)
            error += abs(Double(xs.count) / Double(span.count) - (up ? fraction : 1 - fraction))
        }
        guard error / Double(rows.count) < 0.13 else { return raw }
        let index = raw.index(before: lead.upperBound)
        return String(raw[..<index]) + (up ? "▲" : "▼") + raw[lead.upperBound...]
    }

    /// For tilted lines the centre of a short final line may be above the
    /// preceding line. Trust OCR order only when the common leading edge
    /// also confirms it and several wide, overlapping boxes indicate skew.
    private static func slopingParagraph(_ lines: [Line]) -> Reading? {
        let wide = lines.filter { $0.normalizedBox.width > 0.5 && $0.normalizedBox.height > 0.12 }
        guard wide.count >= 3, wide.count * 2 >= lines.count,
              let left = lines.first?.normalizedBox.minX,
              lines.allSatisfy({ abs($0.normalizedBox.minX - left) < 0.05 }) else { return nil }
        let pairs = zip(lines, lines.dropFirst())
        let overlapping = pairs.filter { a, b in
            let box = a.normalizedBox.intersection(b.normalizedBox)
            return !box.isNull && box.height > 0.5 * min(a.normalizedBox.height, b.normalizedBox.height)
        }
        guard overlapping.count >= 2,
              pairs.allSatisfy({ $0.normalizedBox.maxY > $1.normalizedBox.maxY }) ||
              pairs.allSatisfy({ $0.normalizedBox.minY > $1.normalizedBox.minY }) else { return nil }
        var paragraphs: [String] = []
        for (index, line) in lines.enumerated() {
            let separate = index == 0 || (index == 1 && lines[0].normalizedBox.width < line.normalizedBox.width * 0.7)
                || (index > 0 && lines[index - 1].text.last.map { ".!?。！？".contains($0) } == true)
            if separate { paragraphs.append(line.text) }
            else { paragraphs[paragraphs.count - 1] = ScreenshotPlainText.join(paragraphs[paragraphs.count - 1], line.text) }
        }
        return Reading(paragraphs: paragraphs)
    }

    /// Repeated narrow fragments at *both* cropped edges often come from
    /// background rows behind a modal. Require a separate wide central body.
    private static func modal(_ lines: [Line]) -> Reading? {
        let left = lines.filter { $0.normalizedBox.minX < 0.015 && $0.normalizedBox.maxX < 0.14 }
        let right = lines.filter { $0.normalizedBox.maxX > 0.985 && $0.normalizedBox.minX > 0.86 }
        guard left.count >= 4, right.count >= 4,
              left.count + right.count >= lines.count / 2,
              [left, right].allSatisfy({ group in
                  Dictionary(grouping: group, by: { $0.text.lowercased().filter(\.isLetter) })
                      .contains { !$0.key.isEmpty && $0.value.count >= 3 }
              }) else { return nil }
        let top = min(left.map { $0.normalizedBox.maxY }.max() ?? 0, right.map { $0.normalizedBox.maxY }.max() ?? 0)
        let bottom = max(left.map { $0.normalizedBox.minY }.min() ?? 1, right.map { $0.normalizedBox.minY }.min() ?? 1)
        let middle = lines.filter {
            let box = $0.normalizedBox
            return box.minX > 0.05 && box.maxX < 0.95 && box.midY > bottom && box.midY < top
        }
        guard middle.count >= 3, middle.contains(where: { $0.normalizedBox.width > 0.55 }),
              middle.contains(where: { $0.normalizedBox.minX > 0.3 }) else { return nil }
        return Reading(paragraphs: ScreenshotPlainText.paragraphs(from: middle),
                       notice: "已优先提取中央弹窗，边缘背景文字未送译。请对照截图核对。")
    }

    /// Language correction can turn identifiers into words. Accept a change
    /// only when the uncorrected pass agrees with another line of this listing.
    static func verifyIdentifiers(_ reading: Reading, image: CGImage) async -> Reading {
        guard reading.code, !Task.isCancelled else { return reading }
        let candidates = await Task.detached(priority: .userInitiated) { () -> [String] in
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            request.recognitionLanguages = ["en-US"]
            do { try VNImageRequestHandler(cgImage: image).perform([request]) }
            catch { return [] }
            return (request.results ?? []).sorted { $0.boundingBox.midY > $1.boundingBox.midY }
                .compactMap { $0.topCandidates(1).first?.string }
                .filter { Int($0.trimmingCharacters(in: .whitespaces)) == nil }
        }.value
        return corroborated(reading, candidates: candidates)
    }

    static func corroborated(_ reading: Reading, candidates: [String]) -> Reading {
        let lines = reading.paragraphs
        guard reading.code, lines.count == candidates.count else { return reading }
        func tokens(_ line: String) -> [Substring] {
            line.split { !$0.isLetter && !$0.isNumber && $0 != "_" }
        }
        var result = reading
        // Only an independently visible parameter can corroborate a call.
        // If both spellings occur as parameters, leave the original alone.
        func parameter(_ word: Substring, outside index: Int) -> Bool {
            let pattern = #"[(,]\s*"# + NSRegularExpression.escapedPattern(for: String(word)) + #"\s*[,)=:]"#
            return lines.indices.contains { $0 != index && lines[$0].range(of: pattern, options: .regularExpression) != nil }
        }
        for i in lines.indices {
            let original = tokens(lines[i]), alternate = tokens(candidates[i])
            guard original.count == alternate.count else { continue }
            let differences = original.indices.filter { original[$0] != alternate[$0] }
            guard differences.count == 1, let index = differences.first else { continue }
            let a = original[index], b = alternate[index]
            guard a.count >= 2, a.count == b.count, a.allSatisfy(\.isLetter), b.allSatisfy(\.isLetter),
                  zip(a, b).filter({ $0 != $1 }).count == 1,
                  lines[i][a.endIndex...].drop(while: { $0.isWhitespace }).first == "(",
                  candidates[i][b.endIndex...].drop(while: { $0.isWhitespace }).first == "(",
                  parameter(b, outside: i), !parameter(a, outside: i) else { continue }
            result.paragraphs[i].replaceSubrange(a.startIndex..<a.endIndex, with: b)
        }
        return result
    }

    private static func numberedListing(_ lines: [Line]) -> Reading? {
        let ordered = lines.sorted { $0.normalizedBox.midY > $1.normalizedBox.midY }
        let gutter = ordered.filter { $0.normalizedBox.maxX < 0.12 && Int($0.text) != nil }
        guard gutter.count >= 3, let first = gutter.first,
              gutter.allSatisfy({ abs($0.normalizedBox.maxX - first.normalizedBox.maxX) < 0.012 }),
              zip(gutter, gutter.dropFirst()).allSatisfy({ a, b in
                  guard let x = Int(a.text), let y = Int(b.text), x >= 0, y > x else { return false }
                  return y - x <= 4
              }) else { return nil }
        let body = ordered.filter { $0.normalizedBox.minX > first.normalizedBox.maxX }
        guard body.count + gutter.count == lines.count,
              gutter.allSatisfy({ n in body.contains { abs(n.normalizedBox.midY - $0.normalizedBox.midY) < $0.normalizedBox.height * 0.6 } }),
              CodeSnippetDetector.isStandaloneCode(body.map(\.text).joined(separator: "\n")) else { return nil }
        let origins = body.map { $0.normalizedBox.minX }.sorted()
        var levels: [CGFloat] = []
        for x in origins where levels.last.map({ x - $0 > 0.025 }) ?? true {
            levels.append(x)
        }
        let aligned = body.map { line -> String in
            let indent = levels.prefix { $0 + 0.025 < line.normalizedBox.minX }.count
            return String(repeating: "    ", count: indent) + line.text
        }
        return Reading(paragraphs: aligned, code: true,
                       notice: "已分离行号。代码按截图识别结果解释，请核对变量和符号。")
    }
}
