import CoreGraphics
import Foundation

/// A thin rule must contrast with the background on both sides. A transition
/// between two solid cell fills alone is not evidence of a divider.
private struct ScreenshotGridRules {
    let raster: ScreenshotTableRaster
    let xs: [Int]
    let ys: [Int]
    let lightRules: Bool
    let invertedHeader: Bool

    private static func stroke(_ raster: ScreenshotTableRaster, vertical: Bool,
                               fixed: Int, along: Int, bright: Bool = false) -> Bool {
        let step = vertical ? 4 : raster.width * 4
        let center = vertical ? (along * raster.width + fixed) * 4 : (fixed * raster.width + along) * 4
        func light(_ i: Int) -> Int {
            Int(raster.bytes[i]) + Int(raster.bytes[i + 1]) + Int(raster.bytes[i + 2])
        }
        if bright {
            // A white line on pale fill loses most of its contrast after
            // antialiasing. Use the weaker bound only on Vision's known axes.
            let threshold = light(center) - 12
            return light(center - 4 * step) <= threshold && light(center + 4 * step) <= threshold
        }
        let threshold = light(center) + 27
        return light(center - 4 * step) >= threshold && light(center + 4 * step) >= threshold
    }

    private static func tracks(_ raster: ScreenshotTableRaster, vertical: Bool,
                               lightBand: Range<Int>? = nil) -> [Int] {
        let size = vertical ? raster.width : raster.height
        let length = vertical ? raster.height : raster.width
        let step = max(2, length / 96)
        var tracks = [Int](), previous = -10, best = 0
        let bounds = 4..<(size - 4)
        for fixed in lightBand?.clamped(to: bounds) ?? bounds {
            var longest = 0, run = 0
            for point in stride(from: step / 2, to: length, by: step) {
                if stroke(raster, vertical: vertical, fixed: fixed, along: point, bright: lightBand != nil) {
                    run += 1
                    longest = max(longest, run)
                } else { run = 0 }
            }
            guard longest * step >= max(30, length / 9) else { continue }
            // A double rule under a header still marks a single row boundary.
            if fixed - previous > 6 {
                tracks.append(fixed)
                best = longest
            } else if longest > best {
                tracks[tracks.count - 1] = fixed
                best = longest
            }
            previous = fixed
        }
        return tracks
    }

    // Require a single physical line near each interior boundary. Search
    // only narrow bands and stop at the first missing or ambiguous axis.
    private static func lightAxes(_ raster: ScreenshotTableRaster, vertical: Bool,
                                  boxes: [CGRect]) -> [Int]? {
        let size = CGFloat(vertical ? raster.width : raster.height)
        var result = [Int]()
        for box in boxes.dropFirst() {
            guard (0...1).contains(box.minX), (0...1).contains(box.maxY),
                  (0...1).contains(box.width), (0...1).contains(box.height) else { return nil }
            let center = Int(((vertical ? box.minX : 1 - box.maxY) * size).rounded())
            let radius = min(18, max(4, Int((vertical ? box.width : box.height) * size * 0.15)))
            let hits = tracks(raster, vertical: vertical, lightBand: (center - radius)..<(center + radius + 1))
            guard hits.count == 1 else { return nil }
            result.append(hits[0])
        }
        return result
    }

    init?(image: CGImage, table: ScreenshotTable? = nil) {
        guard let raster = ScreenshotTableRaster(image: image) else { return nil }
        var horizontal = Self.tracks(raster, vertical: false)
        var vertical: [Int]
        var bright = false, inverted = false
        if let table {
            // Vision can inset outer edges. A light grid may have open outer
            // borders against a white page. Never invent an internal separator.
            let w = CGFloat(raster.width), h = CGFloat(raster.height)
            let first = table.cellRects[0].compactMap { $0 }
            let rowBoxes = table.cellRects.compactMap { $0.compactMap { $0 }.first }
            guard (3...100).contains(table.rows.count), first.count == table.rows[0].count,
                  rowBoxes.count == table.rows.count else { return nil }
            let left = max(0, Int(table.normalizedBox.minX * w))
            let right = min(raster.width - 1, Int(table.normalizedBox.maxX * w))
            if horizontal.count == table.rows.count + 1 {
                vertical = Self.tracks(raster, vertical: true).filter { $0 > left + 6 && $0 < right - 6 }
            } else if horizontal.count == table.rows.count - 1,
                      let axis = horizontal.first,
                      abs(CGFloat(axis) - (1 - rowBoxes[2].maxY) * h) < rowBoxes[2].height * h * 0.2 {
                // A header darker than the ruling makes the top two strokes
                // one-sided. Require a closed body and the same vertical lines
                // in reverse contrast in the header before trusting Vision's cut.
                let axes = Self.tracks(raster, vertical: true)
                guard !table.spans.contains(where: { $0.row == 0 }),
                      axes.count == first.count + 1, abs(axes[0] - left) <= 16,
                      abs(axes[axes.count - 1] - right) <= 16 else { return nil }
                vertical = Array(axes.dropFirst().dropLast())
                let top = max(0, Int((1 - table.normalizedBox.maxY) * h))
                let cut = Int((1 - rowBoxes[1].maxY) * h)
                guard cut - top >= 16, cut < axis else { return nil }
                let band = (top + 5)..<(cut - 5)
                guard vertical.allSatisfy({ x in
                    band.allSatisfy { Self.stroke(raster, vertical: true, fixed: x, along: $0, bright: true) }
                }) else { return nil }
                horizontal = [top, cut] + horizontal
                inverted = true
            } else {
                guard horizontal.count < table.rows.count + 1,
                      let ys = Self.lightAxes(raster, vertical: false, boxes: rowBoxes),
                      let xs = Self.lightAxes(raster, vertical: true, boxes: first) else { return nil }
                bright = true
                horizontal = [max(0, Int((1 - table.normalizedBox.maxY) * h))] + ys +
                    [min(raster.height - 1, Int((1 - table.normalizedBox.minY) * h))]
                vertical = xs
            }
            for (r, rect) in rowBoxes.enumerated() {
                guard abs((1 - rect.maxY) * h - CGFloat(horizontal[r])) < rect.height * h * 0.4 else { return nil }
            }
            guard abs((1 - table.normalizedBox.minY) * h - CGFloat(horizontal.last!)) < h * 0.06,
                  vertical.count == first.count - 1 else { return nil }
            for (x, box) in zip(vertical, first.dropFirst()) {
                guard abs(CGFloat(x) - box.minX * w) < max(4, box.width * w * 0.12) else { return nil }
            }
            vertical = [left] + vertical + [right]
        } else {
            guard (4...101).contains(horizontal.count) else { return nil }
            vertical = Self.tracks(raster, vertical: true)
        }
        lightRules = bright
        invertedHeader = inverted
        guard (3...41).contains(vertical.count), (horizontal.count - 1) * (vertical.count - 1) <= 1000,
              [vertical, horizontal].allSatisfy({ edges in
                  zip(edges, edges.dropFirst()).allSatisfy { $1 - $0 >= 16 }
              }) else { return nil }
        self.raster = raster
        xs = vertical
        ys = horizontal
    }

    // A partial stroke must not be treated as an absent separator.
    func divider(vertical: Bool, edge: Int, segment: Int, lines: [OCRService.Line] = []) -> Bool? {
        let fixed = (vertical ? xs : ys)[edge]
        let edges = vertical ? ys : xs
        let inset = min(6, (edges[segment + 1] - edges[segment]) / 5)
        let interval = (edges[segment] + inset)..<(edges[segment + 1] - inset)
        var run = 0, longest = 0, marks = 0
        var firstMark = interval.upperBound, lastMark = interval.lowerBound
        var ink = 0, longestInk = 0
        for p in interval {
            let hit = Self.stroke(raster, vertical: vertical, fixed: fixed, along: p, bright: lightRules)
            if lightRules || invertedHeader,
               hit || Self.stroke(raster, vertical: vertical, fixed: fixed, along: p, bright: !lightRules) {
                marks += 1
                firstMark = min(firstMark, p)
                lastMark = p
                ink += 1
                longestInk = max(longestInk, ink)
            } else { ink = 0 }
            run = hit ? run + 1 : 0
            longest = max(longest, run)
        }
        if longest * 10 >= interval.count * 9 { return true }
        // Broken or opposite-polarity rules are not evidence for a merge.
        if marks * 10 >= interval.count {
            // A centered label can straddle a would-be horizontal cut.
            // Discount only short, isolated marks fully inside its OCR box.
            let w = CGFloat(raster.width), y = 1 - CGFloat(fixed) / CGFloat(raster.height)
            guard !vertical, longestInk * 10 < interval.count, marks * 4 < interval.count,
                  lines.contains(where: {
                      let box = $0.normalizedBox
                      return box.width * w < CGFloat(interval.count) * 0.5 &&
                          abs(box.midY - y) < box.height * 0.25 &&
                          box.minX * w <= CGFloat(firstMark) && box.maxX * w >= CGFloat(lastMark)
                  }) else { return nil }
        }
        if longest * 4 < interval.count { return false }
        return nil
    }

    func box(_ rows: Range<Int>, _ columns: Range<Int>) -> CGRect {
        let w = CGFloat(raster.width), h = CGFloat(raster.height)
        let left = xs[columns.lowerBound], bottom = ys[rows.upperBound]
        return CGRect(x: CGFloat(left) / w, y: 1 - CGFloat(bottom) / h,
                      width: CGFloat(xs[columns.upperBound] - left) / w,
                      height: CGFloat(bottom - ys[rows.lowerBound]) / h)
    }

    func readings(_ lines: [OCRService.Line], in rect: CGRect) -> [OCRService.Line]? {
        let local = lines.filter { rect.contains(CGPoint(x: $0.normalizedBox.midX, y: $0.normalizedBox.midY)) }
            .sorted { $0.normalizedBox.midY > $1.normalizedBox.midY }
        guard local.allSatisfy({ line in
            let box = line.normalizedBox, overlap = box.intersection(rect)
            return !overlap.isNull && overlap.width * overlap.height >= box.width * box.height * 0.85
        }), zip(local, local.dropFirst()).allSatisfy({ a, b in
            a.normalizedBox.midY - b.normalizedBox.midY > min(a.normalizedBox.height, b.normalizedBox.height) * 0.5
        }) else { return nil }
        return local
    }
}

extension ScreenshotTableRecognizer {
    /// Only change a partition when the document text, independent line boxes
    /// and a column's physical row boundaries all support the new ownership.
    static func recoverVerticalSpans(_ table: ScreenshotTable, image: CGImage,
                                     lines: [OCRService.Line]) -> ScreenshotTable {
        let n = table.rows.count
        guard n >= 3, let m = table.rows.first?.count, m >= 2, table.hasValidSpans,
              table.spans.allSatisfy({ $0.columnCount == 1 }),
              table.cellRects.count == n, table.cellRects.allSatisfy({ $0.count == m }),
              table.rows.contains(where: { $0.contains("") }), !lines.isEmpty,
              let grid = ScreenshotGridRules(image: image, table: table) else { return table }

        // Split on Vision's original row coordinates after verifying the rules.
        // Mixing measured pixels with Vision edges would overlap neighboring cells.
        let rowTops = table.cellRects.compactMap { $0.compactMap { $0 }.first?.maxY } + [table.normalizedBox.minY]
        guard rowTops.count == n + 1, zip(rowTops, rowTops.dropFirst()).allSatisfy({ $0 > $1 }) else { return table }
        var rows = table.rows, rects = table.cellRects, spans = table.spans
        for c in 0..<m {
            guard let header = table.cellRects[0][c], rows.contains(where: { $0[c].isEmpty }),
                  let breaks = grid.rowBreaks(in: c, lines: lines) else { continue }
            let original = (0..<n).filter { !table.isCovered(row: $0, column: c) } + [n]
            guard original != breaks else { continue }
            let common = original.filter { breaks.contains($0) }
            // The renderer treats row zero as a header. An uninterrupted
            // stub spanning the header and body can be a side title. Leave
            // its role intact rather than moving a body value into a heading.
            for (start, end) in zip(common, common.dropFirst()) where start > 0 && end > start + 1 {
                let region = start..<end
                let cuts = breaks.filter { region.contains($0) } + [end]
                let oldCuts = original.filter { region.contains($0) } + [end]
                guard cuts != oldCuts else { continue }
                let ranges = zip(cuts, cuts.dropFirst()).map { $0..<$1 }
                // Merge a single existing value, or split one previously
                // merged value. Never combine independent entries.
                let owners = region.filter { !table.rows[$0][c].isEmpty }
                guard owners.count == 1, let owner = owners.first,
                      ranges.count == 1 || oldCuts.count == 2,
                      let texts = grid.verifiedReadings(lines, ranges: ranges, column: c,
                                                        original: table.rows[owner][c]) else { continue }
                spans.removeAll { $0.column == c && region.contains($0.row) }
                for r in region {
                    rows[r][c] = ""
                    rects[r][c] = nil
                }
                for (range, text) in zip(ranges, texts) {
                    let r = range.lowerBound
                    rows[r][c] = text
                    let bottom = rowTops[range.upperBound]
                    rects[r][c] = CGRect(x: header.minX, y: bottom, width: header.width, height: rowTops[r] - bottom)
                    if range.count > 1 {
                        spans.append(.init(row: r, column: c, rowCount: range.count, columnCount: 1))
                    }
                }
            }
        }
        guard rows != table.rows || Set(spans) != Set(table.spans) else { return table }
        spans.sort { ($0.row, $0.column) < ($1.row, $1.column) }
        let result = ScreenshotTable(rows: rows, normalizedBox: table.normalizedBox,
                                     hasMergedCells: !spans.isEmpty, cellRects: rects,
                                     leadingTitle: table.leadingTitle, spans: spans)
        return result.hasValidSpans ? result : table
    }
}

private extension ScreenshotGridRules {
    func rowBreaks(in column: Int, lines: [OCRService.Line] = []) -> [Int]? {
        var result = [Int]()
        for r in ys.indices {
            if (lightRules && (r == 0 || r == ys.count - 1)) || (invertedHeader && r <= 1) {
                result.append(r)
                continue
            }
            guard let present = divider(vertical: false, edge: r, segment: column, lines: lines) else { return nil }
            if present { result.append(r) }
        }
        guard result.first == 0, result.last == ys.count - 1 else { return nil }
        for c in [column, column + 1] where c > 0 && c < xs.count - 1 {
            guard ((invertedHeader ? 1 : 0)..<(ys.count - 1)).allSatisfy({ divider(vertical: true, edge: c, segment: $0) == true })
            else { return nil }
        }
        return result
    }

    func verifiedReadings(_ lines: [OCRService.Line], ranges: [Range<Int>],
                          column: Int, original: String) -> [String]? {
        var values = [String]()
        for range in ranges {
            let rect = box(range, column..<(column + 1))
            guard let text = readings(lines, in: rect), let first = text.first, let last = text.last else { return nil }
            if range.count > 1 {
                let center = (first.normalizedBox.midY + last.normalizedBox.midY) / 2
                guard abs(center - rect.midY) <= rect.height * 0.16 else { return nil }
            }
            values.append(text.map(\.text).joined(separator: "\n"))
        }
        guard values.joined().filter({ !$0.isWhitespace }) == original.filter({ !$0.isWhitespace }) else { return nil }
        return ranges.count == 1 ? [original] : values
    }
}

extension ScreenshotTableRecognizer {
    /// Last resort for closed grids when the document recognizer returned no
    /// table and header-based recovery could not assign the lines. Every cell
    /// must be a verified rectangle. A stray or duplicate line aborts recovery.
    static func closedGridTable(image: CGImage, lines: [OCRService.Line]) -> ScreenshotTable? {
        guard (6...400).contains(lines.count), let grid = ScreenshotGridRules(image: image) else { return nil }
        let n = grid.ys.count - 1, m = grid.xs.count - 1
        var rows = Array(repeating: Array(repeating: "", count: m), count: n)
        var rects = Array(repeating: Array<CGRect?>(repeating: nil, count: m), count: n)
        var spans = [ScreenshotCellSpan]()
        var occupied = Set<Int>(), used = 0, empty = 0
        for row in 0..<n {
            for column in 0..<m where !occupied.contains(row * m + column) {
                guard let bottom = ((row + 1)...n).first(where: {
                    grid.divider(vertical: false, edge: $0, segment: column) != false
                }), let right = ((column + 1)...m).first(where: {
                    grid.divider(vertical: true, edge: $0, segment: row) != false
                }) else { return nil }
                for r in row..<bottom {
                    for c in column..<right {
                        guard occupied.insert(r * m + c).inserted,
                              grid.divider(vertical: false, edge: r, segment: c) == (r == row),
                              grid.divider(vertical: true, edge: c, segment: r) == (c == column),
                              grid.divider(vertical: false, edge: bottom, segment: c) == true,
                              grid.divider(vertical: true, edge: right, segment: r) == true else { return nil }
                    }
                }
                let box = grid.box(row..<bottom, column..<right)
                guard let local = grid.readings(lines, in: box) else { return nil }
                used += local.count
                if local.isEmpty { empty += 1 }
                rects[row][column] = box
                rows[row][column] = local.map(\.text).joined(separator: "\n")
                if bottom - row > 1 || right - column > 1 {
                    spans.append(.init(row: row, column: column, rowCount: bottom - row, columnCount: right - column))
                }
            }
        }
        guard used == lines.count, empty * 4 <= n * m,
              rows.allSatisfy({ $0.filter { !$0.isEmpty }.count >= 2 }) else { return nil }
        let result = ScreenshotTable(rows: rows, normalizedBox: grid.box(0..<n, 0..<m),
                                     hasMergedCells: !spans.isEmpty, cellRects: rects, spans: spans)
        return result.hasValidSpans ? result : nil
    }
}
