import Foundation
import Vision

/// Check repeated short lines in the same column. Keep the transcription if
/// either the pixels or two fresh local readings disagree. No word substitution
/// based on frequency, spelling or language-model plausibility.
enum ScreenshotHanCellReview {
    typealias Line = OCRService.Line

    struct Entry {
        let index, row, column: Int
        let line: Line
        let box: CGRect
        let glyphs: [Unicode.Scalar]
        var pitch: CGFloat { box.width / CGFloat(glyphs.count) }
    }

    struct Pair {
        let first, second: Entry
        let offset: Int
    }

    static func pairs(_ table: ScreenshotTable, lines: [Line], width: Int, height: Int) -> [Pair] {
        guard lines.count <= 600, table.rows.count >= 3, table.rows.count <= 100,
              table.cellRects.count == table.rows.count else { return [] }
        let w = CGFloat(width), h = CGFloat(height)
        var entries = [Entry]()
        for (index, line) in lines.enumerated() {
            let box = line.normalizedBox
            guard box.width > 0, box.height > 0, box.minX >= 0, box.maxX <= 1,
                  box.minY >= 0, box.maxY <= 1, table.normalizedBox.contains(CGPoint(x: box.midX, y: box.midY)),
                  (12...64).contains(line.text.utf8.count) else { continue }
            let glyphs = Array(line.text.unicodeScalars)
            guard (4...16).contains(glyphs.count), glyphs.allSatisfy({
                (0x3400...0x9fff).contains($0.value) || (0x20000...0x2fa1f).contains($0.value)
            }) else { continue }
            let pixels = CGRect(x: box.minX * w, y: (1 - box.maxY) * h, width: box.width * w, height: box.height * h)
            let pitch = pixels.width / CGFloat(glyphs.count)
            guard (12...64).contains(pitch), (0.65...1.55).contains(pixels.height / pitch) else { continue }
            var match: Entry?
            for r in table.rows.indices.dropFirst() {
                for c in table.cellRects[r].indices {
                    guard let cell = table.cellRects[r][c], cell.contains(CGPoint(x: box.midX, y: box.midY)),
                          table.rows[r].indices.contains(c) else { continue }
                    let area = cell.intersection(box)
                    let text = table.rows[r][c]
                    guard area.width * area.height >= box.width * box.height * 0.90,
                          let part = text.range(of: line.text, options: .literal),
                          text[part.upperBound...].range(of: line.text, options: .literal) == nil else { continue }
                    guard match == nil else { return [] }
                    match = Entry(index: index, row: r, column: c, line: line, box: pixels, glyphs: glyphs)
                }
            }
            if let match { entries.append(match) }
            if entries.count > 128 { return [] }
        }
        var result = [Pair]()
        for (i, a) in entries.enumerated() {
            for b in entries.dropFirst(i + 1) {
                guard a.column == b.column, a.row != b.row, a.glyphs.count == b.glyphs.count,
                      a.line.text != b.line.text, max(a.line.confidence, b.line.confidence) >= 0.9,
                      abs(a.box.midX - b.box.midX) < a.pitch * 0.35,
                      abs(a.box.width - b.box.width) < a.pitch * 0.4 else { continue }
                let offsets = a.glyphs.indices.filter { a.glyphs[$0] != b.glyphs[$0] }
                guard offsets.count == 1 else { continue }
                result.append(Pair(first: a, second: b, offset: offsets[0]))
                if result.count >= 12 { return result }
            }
        }
        return result
    }

    /// Compare just the disputed glyph at native resolution, allowing a small
    /// OCR box offset. Normalized correlation removes different row tints.
    static func similar(_ pair: Pair, image: CGImage) -> Bool {
        let size = Int(min(pair.first.pitch, pair.second.pitch).rounded())
        // Baselines vary more than horizontal character positions in multiline cells.
        let margin = min(8, size / 3), side = size + 2 * margin
        func patch(_ entry: Entry) -> [UInt8]? {
            let x = entry.box.minX + (CGFloat(pair.offset) + 0.5) * entry.pitch
            let rect = CGRect(x: Int(x.rounded()) - side / 2, y: Int(entry.box.midY.rounded()) - side / 2,
                              width: side, height: side)
            guard let crop = image.cropping(to: rect), crop.width == side, crop.height == side else { return nil }
            var bytes = [UInt8](repeating: 0, count: side * side)
            return bytes.withUnsafeMutableBytes { buffer in
                guard let context = CGContext(data: buffer.baseAddress, width: side, height: side,
                    bitsPerComponent: 8, bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
                context.draw(crop, in: CGRect(x: 0, y: 0, width: side, height: side))
                return Array(buffer)
            }
        }
        guard let a = patch(pair.first), let b = patch(pair.second) else { return false }
        let step = max(1, size / 12)
        let coordinates = Array(stride(from: 0, to: size, by: step))
        let n = Double(coordinates.count * coordinates.count)
        let offsets = [0] + (1...margin).flatMap { [$0, -$0] }
        for dy in offsets {
            for dx in offsets where abs(dx) <= 4 {
                var x = 0.0, y = 0.0, xx = 0.0, yy = 0.0, xy = 0.0
                for r in coordinates {
                    let i = (r + margin) * side + margin, j = i + dy * side + dx
                    for c in coordinates {
                        let u = Double(a[i + c]), v = Double(b[j + c])
                        x += u; y += v; xx += u * u; yy += v * v; xy += u * v
                    }
                }
                let va = xx - x * x / n, vb = yy - y * y / n
                if min(va, vb) > n * 100, xy - x * y / n >= 0.95 * sqrt(va * vb) { return true }
            }
        }
        return false
    }

    private static func read(_ entry: Entry, image: CGImage) -> String? {
        guard let crop = image.cropping(to: entry.box.insetBy(dx: -entry.pitch * 0.1, dy: 0).integral) else { return nil }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.automaticallyDetectsLanguage = false
        request.recognitionLanguages = ["zh-Hans"]
        ScreenshotOCRMetrics.current?.count("han")
        guard (try? VNImageRequestHandler(cgImage: crop).perform([request])) != nil,
              let rows = request.results, rows.count == 1, let best = rows[0].topCandidates(1).first,
              best.confidence >= 0.95 else { return nil }
        return best.string
    }

    static func correction(_ pair: Pair, first: String?, second: String?) -> (Entry, String)? {
        guard let first, first == second else { return nil }
        if first == pair.first.line.text { return (pair.second, first) }
        if first == pair.second.line.text { return (pair.first, first) }
        return nil
    }

    static func verify(_ tables: [ScreenshotTable], lines: [Line], image: CGImage) -> [ScreenshotTable] {
        guard tables.count <= 8, lines.count >= 2 else { return tables }
        var output = tables
        var remaining = 4
        let deadline = ProcessInfo.processInfo.systemUptime + 0.10
        for (i, table) in tables.enumerated() {
            let candidates = pairs(table, lines: lines, width: image.width, height: image.height)
            if candidates.isEmpty { continue }
            var cache = [Int: String]()
            var rows = table.rows
            func reading(_ entry: Entry) -> String? {
                if let cached = cache[entry.index] { return cached }
                guard remaining > 0, !Task.isCancelled else { return nil }
                remaining -= 1
                let value = read(entry, image: image)
                cache[entry.index] = value ?? ""
                return value
            }
            for pair in candidates {
                if remaining <= 0 || Task.isCancelled || ProcessInfo.processInfo.systemUptime >= deadline { break }
                guard rows[pair.first.row][pair.first.column] == table.rows[pair.first.row][pair.first.column],
                      rows[pair.second.row][pair.second.column] == table.rows[pair.second.row][pair.second.column],
                      similar(pair, image: image),
                      let first = reading(pair.first), !first.isEmpty,
                      let (source, value) = correction(pair, first: first, second: reading(pair.second)),
                      let range = rows[source.row][source.column].range(of: source.line.text, options: .literal) else { continue }
                rows[source.row][source.column].replaceSubrange(range, with: value)
                ScreenshotOCRMetrics.current?.count("hanCorrected")
            }
            if rows != table.rows {
                output[i] = ScreenshotTable(rows: rows, normalizedBox: table.normalizedBox,
                    hasMergedCells: table.hasMergedCells, cellRects: table.cellRects,
                    leadingTitle: table.leadingTitle, spans: table.spans)
            }
        }
        return output
    }
}
