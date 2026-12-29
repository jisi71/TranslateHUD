import CoreGraphics
import Foundation
import Vision

struct ScreenshotTableTitle: Equatable, Sendable {
    let text: String
    let normalizedBox: CGRect
}

/// The top-left position owns the text; the remaining positions are covered.
struct ScreenshotCellSpan: Equatable, Hashable, Sendable {
    let row: Int
    let column: Int
    let rowCount: Int
    let columnCount: Int

    func covers(row: Int, column: Int) -> Bool {
        row >= self.row && row < self.row + rowCount &&
        column >= self.column && column < self.column + columnCount
    }
}

/// A rectangular grid in screenshot coordinates. Empty strings are real empty cells.
struct ScreenshotTable: Equatable, Sendable {
    let rows: [[String]]
    let normalizedBox: CGRect
    /// The recognized text bounds or ruled cell bounds in image coordinates.
    /// A nil entry means its position could not be established (e.g. an empty unruled cell).
    let cellRects: [[CGRect?]]
    let hasMergedCells: Bool
    let leadingTitle: ScreenshotTableTitle?
    let spans: [ScreenshotCellSpan]

    init(rows: [[String]], normalizedBox: CGRect, hasMergedCells: Bool, cellRects: [[CGRect?]]? = nil,
         leadingTitle: ScreenshotTableTitle? = nil, spans: [ScreenshotCellSpan] = []) {
        self.rows = rows
        self.normalizedBox = normalizedBox
        self.hasMergedCells = hasMergedCells
        self.cellRects = cellRects ?? rows.map { Array(repeating: nil, count: $0.count) }
        self.leadingTitle = leadingTitle
        self.spans = spans
    }

    func isCovered(row: Int, column: Int) -> Bool {
        spans.contains { $0.covers(row: row, column: column) && ($0.row != row || $0.column != column) }
    }

    /// Validate topology before trusting it to suppress or move cell text.
    var hasValidSpans: Bool {
        guard hasMergedCells == !spans.isEmpty, let width = rows.first?.count,
              !rows.isEmpty, rows.allSatisfy({ $0.count == width }) else { return false }
        var occupied = Set<Int>()
        for span in spans {
            guard span.row >= 0, span.column >= 0, span.rowCount > 0, span.columnCount > 0,
                  span.rowCount > 1 || span.columnCount > 1,
                  span.row < rows.count, span.column < width,
                  span.rowCount <= rows.count - span.row, span.columnCount <= width - span.column else { return false }
            for row in span.row..<(span.row + span.rowCount) {
                for column in span.column..<(span.column + span.columnCount) {
                    guard occupied.insert(row * width + column).inserted else { return false }
                    if row != span.row || column != span.column {
                        guard rows[row][column].isEmpty else { return false }
                    }
                }
            }
        }
        return true
    }

    var nonEmptyCells: [String] {
        rows.flatMap { $0 }.filter { !$0.isEmpty }
    }

    /// Reinsert translated strings by position. A mismatched result must never shift cells.
    func replacingNonEmptyCells(_ translated: [String]) -> ScreenshotTable? {
        guard translated.count == nonEmptyCells.count else { return nil }
        var i = 0
        let result = rows.map { row in row.map { cell -> String in
            guard !cell.isEmpty else { return "" }
            defer { i += 1 }
            return translated[i]
        } }
        return ScreenshotTable(rows: result, normalizedBox: normalizedBox, hasMergedCells: hasMergedCells,
                               cellRects: cellRects, leadingTitle: leadingTitle, spans: spans)
    }

    /// A GFM separator is required by the existing table renderer. Encode pipes as an
    /// entity because the renderer splits raw `|`, and flatten cell-internal newlines.
    var markdown: String {
        guard let first = rows.first, first.count >= 2, rows.allSatisfy({ $0.count == first.count }) else { return "" }
        func cellMarkdown(_ value: String) -> String {
            let plain = value.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            return plain.reduce(into: "") { result, character in
                switch character {
                case "&": result += "&amp;"
                case "|": result += "&#124;"
                case "<": result += "&lt;"
                case ">": result += "&gt;"
                case "\\", "`", "*", "_", "{", "}", "[", "]", "(", ")", "#", "+", "-", ".", "!", "~":
                    result += "\\" + String(character)
                default: result.append(character)
                }
            }
        }
        func row(_ cells: [String]) -> String { "| " + cells.map(cellMarkdown).joined(separator: " | ") + " |" }
        let separator = "| " + Array(repeating: "---", count: first.count).joined(separator: " | ") + " |"
        return ([row(first), separator] + rows.dropFirst().map(row))
            .joined(separator: "\n")
    }
}

enum ScreenshotTableRecognizer {
    /// Vision sometimes extends body columns into a note at the foot of a ruled table.
    /// Require an independent OCR line crossing the first divider before scanning pixels.
    static func recoverRuledFooter(_ table: ScreenshotTable, image: CGImage, lines: [OCRService.Line]) -> ScreenshotTable {
        guard table.hasValidSpans, let count = table.rows.first?.count, count >= 2, table.rows.count >= 2,
              table.cellRects.count == table.rows.count, table.cellRects.allSatisfy({ $0.count == count }),
              let first = table.cellRects[0][0], let header = table.cellRects[0][count - 1],
              let last = table.rows.last, last.contains(""), lines.contains(where: { line in
                  let box = line.normalizedBox
                  return box.midY < header.minY && box.midY > table.normalizedBox.minY &&
                      box.minX >= table.normalizedBox.minX && box.minX < first.maxX && box.maxX > first.maxX
              }), let raster = ScreenshotTableRaster(image: image), let span = raster.footerSpan(in: table),
              !table.spans.contains(span) else { return table }

        var spans = [ScreenshotCellSpan]()
        for old in table.spans {
            if old.row + old.rowCount <= span.row || old.column >= span.columnCount {
                spans.append(old)
            } else if old.row < span.row || old.column + old.columnCount > span.columnCount {
                return table // Never split an existing cell across the proposed boundary.
            }
        }
        var rows = table.rows, rects = table.cellRects
        var bounds = CGRect.null, parts = [String](), owner: Int?
        for row in span.row..<rows.count {
            for column in 0..<span.columnCount {
                if let box = rects[row][column] { bounds = bounds.union(box) }
                if !rows[row][column].isEmpty {
                    guard owner == nil || owner == column else { return table }
                    owner = column
                    parts.append(rows[row][column])
                }
                rows[row][column] = ""
                rects[row][column] = nil
            }
        }
        guard !parts.isEmpty, !bounds.isNull else { return table }
        let note = lines.filter {
            let box = $0.normalizedBox
            return bounds.contains(CGPoint(x: box.midX, y: box.midY))
        }.sorted { $0.normalizedBox.midY > $1.normalizedBox.midY }
        guard note.allSatisfy({ $0.normalizedBox.minX >= bounds.minX && $0.normalizedBox.maxX <= bounds.maxX }),
              note.contains(where: { $0.normalizedBox.minX < first.maxX && $0.normalizedBox.maxX > first.maxX }),
              let text = verifiedNote(parts: parts, lines: note) else { return table }

        rows[span.row][0] = text
        rects[span.row][0] = bounds
        spans.append(span)
        spans.sort { ($0.row, $0.column) < ($1.row, $1.column) }
        let result = ScreenshotTable(rows: rows, normalizedBox: table.normalizedBox, hasMergedCells: true,
                                     cellRects: rects, leadingTitle: table.leadingTitle, spans: spans)
        return result.hasValidSpans ? result : table
    }

    private static func verifiedNote(parts: [String], lines: [OCRService.Line]) -> String? {
        let original = parts.joined(separator: " ")
        let reading = lines.map(\.text).joined(separator: " ")
        let a = original.filter { !$0.isWhitespace }, b = reading.filter { !$0.isWhitespace }
        if a == b { return original }
        // Only restore a missing closing bracket seen in the independent reading.
        guard b.count == a.count + 1 else { return nil }
        let pairs: [Character: Character] = [")": "(", "）": "（", "]": "[", "】": "【"]
        let prefix = zip(a, b).prefix { $0 == $1 }.count
        var repaired = b
        let closing = repaired.remove(at: repaired.index(repaired.startIndex, offsetBy: prefix))
        guard repaired == a, let opening = pairs[closing] else { return nil }
        var depth = 0
        for char in b {
            if char == opening { depth += 1 }
            if char == closing { depth -= 1 }
            if depth < 0 { return nil }
        }
        guard depth == 0 else { return nil }
        return reading
    }

    /// Recover a ruled table only when the document recognizer found none.
    /// Infer columns from body gutters, since a heading can span several columns.
    static func recoveryRules(image: CGImage, lines: [OCRService.Line]) -> [CGRect] {
        guard (9...400).contains(lines.count), let raster = ScreenshotTableRaster(image: image) else { return [] }
        return raster.horizontalDividers()
    }

    static func ruledTable(lines: [OCRService.Line], rules: [CGRect]) -> ScreenshotTable? {
        typealias Line = OCRService.Line
        guard (9...400).contains(lines.count), let top = lines.map({ $0.normalizedBox.midY }).max(),
              let bottom = lines.map({ $0.normalizedBox.midY }).min() else { return nil }
        let dividers = rules.filter { $0.midY < top && $0.midY > bottom }.sorted { $0.midY > $1.midY }
        guard (2...60).contains(dividers.count), let first = dividers.first else { return nil }
        let header = lines.filter { $0.normalizedBox.midY > first.midY }.sorted { $0.normalizedBox.midX < $1.normalizedBox.midX }
        let body = lines.filter { $0.normalizedBox.midY <= first.midY }
        guard (2...12).contains(header.count), !body.isEmpty,
              header.allSatisfy({ abs($0.normalizedBox.midY - header[0].normalizedBox.midY) < header[0].normalizedBox.height * 0.6 }) else { return nil }

        var columns = [[Line]]()
        var right = -CGFloat.infinity
        for line in body.sorted(by: { $0.normalizedBox.minX < $1.normalizedBox.minX }) {
            if line.normalizedBox.minX - right > 0.014 { columns.append([]) }
            columns[columns.count - 1].append(line)
            right = max(right, line.normalizedBox.maxX)
        }
        guard (3...12).contains(columns.count), columns.count >= header.count,
              columns.allSatisfy({ $0.count >= 2 }) else { return nil }
        let bounds = columns.map { group in group.reduce(CGRect.null) { $0.union($1.normalizedBox) } }
        guard bounds.allSatisfy({ first.minX <= $0.midX && first.maxX >= $0.midX }) else { return nil }
        let gutters = zip(bounds, bounds.dropFirst()).map { ($0.maxX + $1.minX) / 2 }
        var rows = Array(repeating: Array(repeating: "", count: columns.count), count: dividers.count + 1)
        var spans = [ScreenshotCellSpan]()
        var next = 0
        for heading in header {
            let box = heading.normalizedBox
            let start = gutters.filter { $0 < box.minX }.count
            let end = gutters.filter { $0 < box.maxX }.count
            guard start == next, first.midY < box.minY else { return nil }
            rows[0][start] = heading.text
            if end > start {
                spans.append(.init(row: 0, column: start, rowCount: 1, columnCount: end - start + 1))
            }
            next = end + 1
        }
        guard next == columns.count else { return nil }

        // A partial horizontal rule divides only the columns it crosses. A line
        // crossing a divider or a missing cell makes this reconstruction ambiguous.
        for (column, group) in columns.enumerated() {
            let center = bounds[column].midX
            let starts = dividers.indices.filter { dividers[$0].minX <= center && center <= dividers[$0].maxX }
            guard starts.count >= 2 else { return nil }
            var used = 0
            for (start, end) in zip(starts, starts.dropFirst() + [dividers.count]) {
                let upper = dividers[start].midY
                let lower = end == dividers.count ? CGFloat.zero : dividers[end].midY
                let cell = group.filter { $0.normalizedBox.minY >= lower && $0.normalizedBox.maxY <= upper }
                    .sorted { $0.normalizedBox.midY > $1.normalizedBox.midY }
                guard !cell.isEmpty else { return nil }
                for (a, b) in zip(cell, cell.dropFirst()) {
                    guard a.normalizedBox.midY - b.normalizedBox.midY > min(a.normalizedBox.height, b.normalizedBox.height) * 0.5 else { return nil }
                }
                used += cell.count
                rows[start + 1][column] = cell.map(\.text).reduce("") { left, right in
                    if let last = left.last, "，、；：".contains(last) { return left + right }
                    return ScreenshotPlainText.join(left, right)
                }
                if end > start + 1 {
                    spans.append(.init(row: start + 1, column: column, rowCount: end - start, columnCount: 1))
                }
            }
            guard used == group.count else { return nil }
        }
        let box = lines.reduce(CGRect.null) { $0.union($1.normalizedBox) }
        let table = ScreenshotTable(rows: rows, normalizedBox: box, hasMergedCells: !spans.isEmpty, spans: spans)
        return table.hasValidSpans ? table : nil
    }

    /// A pixel-only preflight; OCR cell mapping and document recognition run later.
    static func mayContainGrid(from image: CGImage) -> Bool {
        guard let raster = ScreenshotTableRaster(image: image) else { return false }
        return raster.mayContainGrid()
    }

    /// A regular layout alone can also be aligned prose. Require visible rules
    /// or repeated cell backgrounds before automatically using an unverified grid.
    static func supportsAutomaticCandidate(_ table: ScreenshotTable, image: CGImage) -> Bool {
        let evidenceTable: ScreenshotTable
        if table.hasMergedCells {
            guard table.hasValidSpans, table.cellRects.count == table.rows.count,
                  table.cellRects.enumerated().allSatisfy({ $0.element.count == table.rows[$0.offset].count }) else { return false }
            var rects = table.cellRects
            for span in table.spans {
                guard let original = rects[span.row][span.column] else { return false }
                for row in span.row..<(span.row + span.rowCount) {
                    for column in span.column..<(span.column + span.columnCount) {
                        let w = original.width / CGFloat(span.columnCount)
                        let h = original.height / CGFloat(span.rowCount)
                        rects[row][column] = CGRect(x: original.minX + CGFloat(column - span.column) * w,
                                                    y: original.maxY - CGFloat(row - span.row + 1) * h,
                                                    width: w, height: h)
                    }
                }
            }
            evidenceTable = ScreenshotTable(rows: table.rows, normalizedBox: table.normalizedBox,
                                            hasMergedCells: false, cellRects: rects)
        } else { evidenceTable = table }
        let bounds = table.normalizedBox
        guard bounds.minX.isFinite, bounds.minY.isFinite, bounds.maxX.isFinite, bounds.maxY.isFinite,
              bounds.width > 0, bounds.height > 0, bounds.minX >= 0, bounds.minY >= 0,
              bounds.maxX <= 1, bounds.maxY <= 1,
              table.rows.count >= 3, let columns = table.rows.first?.count, columns >= 2,
              table.rows.allSatisfy({ $0.count == columns }),
              evidenceTable.cellRects.count == table.rows.count,
              evidenceTable.cellRects.allSatisfy({ row in
                  row.count == columns && row.allSatisfy { cell in
                      guard let rect = cell else { return false }
                      return rect.minX.isFinite && rect.minY.isFinite && rect.maxX.isFinite && rect.maxY.isFinite &&
                          rect.width > 0 && rect.height > 0 && rect.minX >= 0 && rect.minY >= 0 &&
                          rect.maxX <= 1 && rect.maxY <= 1
                  }
              }),
              let raster = ScreenshotTableRaster(image: image) else { return false }
        let visibleGrid = raster.hasCellSeparators(evidenceTable) || raster.hasCellBands(evidenceTable)
        return visibleGrid && (!table.hasMergedCells || raster.supportsSpans(table))
    }

    enum RejectionReason: Equatable, Sendable {
        case unsupportedDimensions
        case mergedCells
        case invalidCellRanges
        case overlappingCells
        case ambiguousGrid
        case textMismatch
    }

    struct Assessment: Sendable {
        let tables: [ScreenshotTable]
        let rejected: [RejectionReason]
        /// Borderless layouts may be aligned prose and should be presented as uncertain.
        let reviewRequired: [ScreenshotTable]
        let blockedRegions: [CGRect]

        init(tables: [ScreenshotTable], rejected: [RejectionReason], reviewRequired: [ScreenshotTable] = [], blockedRegions: [CGRect] = []) {
            self.tables = tables
            self.rejected = rejected
            self.reviewRequired = reviewRequired
            self.blockedRegions = blockedRegions
        }
    }

    /// A geometry-only inference that may require correction against the image.
    struct BorderlessCandidate: Sendable {
        let table: ScreenshotTable
        var rows: [[String]] { table.rows }
        var normalizedBox: CGRect { table.normalizedBox }
    }

    /// Cross-check Vision's structure against an independent OCR layout.
    /// Visible borders must be complete; borderless layouts need repeated row and column anchors.
    @available(macOS 26.0, *)
    static func assess(from document: DocumentObservation.Container, image: CGImage, lines: [OCRService.Line]) -> Assessment {
        let raster = ScreenshotTableRaster(image: image)
        let fallback = raster.map { assessFallback(from: $0, lines: lines) } ?? Assessment(tables: [], rejected: [])
        let ruled = fallback.tables
        var accepted: [ScreenshotTable] = []
        var review: [ScreenshotTable] = []
        var rejected: [RejectionReason] = document.tables.isEmpty ? fallback.rejected : []
        var blockedRegions: [CGRect] = []
        for table in document.tables {
            let rawBox = table.boundingRegion.boundingBox.cgRect.standardized
            func reject(_ reason: RejectionReason) {
                rejected.append(reason)
                if rawBox.minX.isFinite, rawBox.minY.isFinite, rawBox.maxX.isFinite, rawBox.maxY.isFinite,
                   rawBox.width > 0, rawBox.height > 0 { blockedRegions.append(rawBox) }
            }
            let originalHeight = table.rows.count
            let width = table.columns.count
            guard originalHeight > 0, width >= 2, originalHeight <= 100, width <= 40,
                  originalHeight * width <= 1_000, table.rows.allSatisfy({ $0.count <= width }) else {
                reject(.unsupportedDimensions); continue
            }
            let cells = Array(Set(table.rows.flatMap { $0 }))
            let spanning = cells.filter { $0.rowRange.count > 1 || $0.columnRange.count > 1 }
            // Vision sometimes includes a standalone title as a merged first
            // row. Separate only that narrow case; body spans stay unsupported.
            let splitTitle = spanning.count == 1 && spanning[0].rowRange == (0...0) &&
                spanning[0].columnRange.count > 1 &&
                !spanning[0].content.text.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                cells.filter { $0.rowRange.contains(0) && !$0.content.text.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count == 1
            let rowOffset = splitTitle ? 1 : 0
            let height = table.rows.count - rowOffset
            guard height > 0, width >= 2, height <= 100, width <= 40, height * width <= 1_000 else {
                reject(.unsupportedDimensions); continue
            }
            var grid = Array(repeating: Array(repeating: "", count: width), count: height)
            var occupied = Array(repeating: Array(repeating: false, count: width), count: height)
            var visionRects = Array(repeating: Array<CGRect?>(repeating: nil, count: width), count: height)
            var cellSpans: [ScreenshotCellSpan] = []
            var issue: RejectionReason?
            // Vision may repeat a merged cell in several rows/columns.
            for cell in cells {
                let rs = cell.rowRange
                let cs = cell.columnRange
                if splitTitle && rs == (0...0) { continue }
                guard rs.lowerBound >= rowOffset, cs.lowerBound >= 0,
                      rs.upperBound < table.rows.count, cs.upperBound < width else {
                    issue = .invalidCellRanges; break
                }
                let row = rs.lowerBound - rowOffset
                for r in row..<(row + rs.count) {
                    for c in cs {
                        if occupied[r][c] { issue = .overlappingCells }
                        occupied[r][c] = true
                    }
                }
                if issue != nil { break }
                if rs.count > 1 || cs.count > 1 {
                    cellSpans.append(.init(row: row, column: cs.lowerBound, rowCount: rs.count, columnCount: cs.count))
                }
                grid[row][cs.lowerBound] = cell.content.text.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                let rect = cell.content.boundingRegion.boundingBox.cgRect.standardized
                if rect.width > 0, rect.height > 0,
                   rect.minX.isFinite, rect.minY.isFinite, rect.maxX.isFinite, rect.maxY.isFinite {
                    visionRects[row][cs.lowerBound] = rect
                }
            }
            if let issue { reject(issue); continue }
            let originalBox = rawBox
            let bodyBox = visionRects.flatMap { $0 }.compactMap { $0 }.reduce(CGRect.null) { $0.union($1) }
            let box = splitTitle && !bodyBox.isNull ? bodyBox : originalBox
            guard box.minX.isFinite, box.minY.isFinite, box.maxX.isFinite, box.maxY.isFinite,
                  box.width > 0, box.height > 0, box.minX >= 0, box.minY >= 0,
                  box.maxX <= 1, box.maxY <= 1 else {
                reject(.invalidCellRanges); continue
            }
            let leadingTitle: ScreenshotTableTitle? = splitTitle ? .init(
                text: spanning[0].content.text.transcript.trimmingCharacters(in: .whitespacesAndNewlines),
                normalizedBox: spanning[0].content.boundingRegion.boundingBox.cgRect
            ) : nil
            if !cellSpans.isEmpty {
                // A complete Vision topology is still only a candidate. The
                // caller additionally requires visible table evidence and OCR
                // reconciliation before using it automatically.
                let orderedSpans = cellSpans.sorted { ($0.row, $0.column) < ($1.row, $1.column) }
                let candidate = ScreenshotTable(rows: grid, normalizedBox: box, hasMergedCells: true,
                                                cellRects: visionRects, leadingTitle: leadingTitle, spans: orderedSpans)
                guard occupied.allSatisfy({ $0.allSatisfy { $0 } }), candidate.hasValidSpans else {
                    reject(.ambiguousGrid); continue
                }
                review.append(candidate)
                continue
            }
            let hasRuleEvidence = raster?.hasRuleEvidence(in: box) ?? true
            if splitTitle && !hasRuleEvidence {
                reject(.mergedCells); continue
            }
            let ruledMatch = ruled.first(where: { candidate in
                guard candidate.rows.count == height, candidate.rows.first?.count == width else { return false }
                let intersection = candidate.normalizedBox.intersection(box)
                guard !intersection.isNull else { return false }
                let area = candidate.normalizedBox.width * candidate.normalizedBox.height
                return area > 0 && intersection.width * intersection.height / area > 0.75
            })
            // A reconstructed title remains an uncertain candidate.
            let match = splitTitle ? nil : (ruledMatch ?? (hasRuleEvidence ? nil : borderlessMatch(rows: grid, box: box, image: image, lines: lines)))
            guard let match else {
                // A colored header or sparse layout can defeat the independent
                // grid check. Offer a structurally plausible Vision result only
                // as an editable candidate, separate from independently verified tables.
                let nonemptyRows = grid.filter { $0.contains { !$0.isEmpty } }.count
                let nonemptyColumns = (0..<width).filter { column in grid.contains { !$0[column].isEmpty } }.count
                let hasOCR = lines.contains { box.contains(CGPoint(x: $0.normalizedBox.midX, y: $0.normalizedBox.midY)) }
                let hasPartialGrid = raster?.hasPartialGridEvidence(in: box) ?? true
                if fallback.rejected.isEmpty, !hasPartialGrid, height >= 2, width >= 2,
                   box.width > 0, box.height > 0, box.minX.isFinite, box.minY.isFinite,
                   nonemptyRows >= 2, nonemptyColumns >= 2, hasOCR {
                    review.append(ScreenshotTable(rows: grid, normalizedBox: box, hasMergedCells: false,
                                                  cellRects: visionRects, leadingTitle: leadingTitle))
                } else {
                    reject(.ambiguousGrid)
                }
                continue
            }
            let result = ScreenshotTable(rows: grid, normalizedBox: match.normalizedBox, hasMergedCells: false, cellRects: match.cellRects)
            let pairs = Array(zip(grid.flatMap({ $0 }), match.rows.flatMap({ $0 })))
            if pairs.allSatisfy({ $0.0 == $0.1 }) {
                if ruledMatch == nil { review.append(result) } else { accepted.append(result) }
            } else if ruledMatch != nil && pairs.allSatisfy({ withoutWhitespace($0.0) == withoutWhitespace($0.1) }) {
                // The grid is independently verified, but neither OCR text is
                // authoritative. Let the user check and edit each cell.
                review.append(result)
            } else {
                reject(.textMismatch)
            }
        }
        return consolidate(accepted: accepted, review: review, rejected: rejected, blockedRegions: blockedRegions)
    }

    /// Duplicate document observations can describe the same screen region.
    /// Conflicting overlapping candidates are kept as text instead of being
    /// shown or translated twice.
    static func consolidate(accepted: [ScreenshotTable], review: [ScreenshotTable], rejected: [RejectionReason],
                            blockedRegions: [CGRect] = []) -> Assessment {
        var entries: [(table: ScreenshotTable, verified: Bool)] = []
        var blocked = blockedRegions
        var reasons = rejected
        func overlapping(_ a: CGRect, _ b: CGRect) -> Bool {
            let intersection = a.intersection(b)
            let smaller = min(a.width * a.height, b.width * b.height)
            return !intersection.isNull && smaller > 0 && intersection.width * intersection.height / smaller >= 0.8
        }
        for entry in accepted.map({ ($0, true) }) + review.map({ ($0, false) }) {
            let table = entry.0
            if blocked.contains(where: { overlapping($0, table.normalizedBox) }) { continue }
            let matches = entries.indices.filter { overlapping(entries[$0].table.normalizedBox, table.normalizedBox) }
            if matches.isEmpty {
                entries.append((table, entry.1))
            } else if matches.count == 1, let index = matches.first,
                      entries[index].table.rows == table.rows,
                      entries[index].table.spans == table.spans,
                      entries[index].table.leadingTitle?.text == table.leadingTitle?.text {
                if entry.1 && !entries[index].verified { entries[index] = (table, true) }
            } else {
                let conflict = matches.reduce(table.normalizedBox) { $0.union(entries[$1].table.normalizedBox) }
                blocked.append(conflict)
                for index in matches.reversed() { entries.remove(at: index) }
                if !reasons.contains(.ambiguousGrid) { reasons.append(.ambiguousGrid) }
            }
        }
        return Assessment(tables: entries.filter { $0.verified }.map { $0.table }, rejected: reasons,
                          reviewRequired: entries.filter { !$0.verified }.map { $0.table }, blockedRegions: blocked)
    }

    private static func withoutWhitespace(_ value: String) -> String {
        String(value.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) })
    }

    /// A document response can exist without reporting a table even when the
    /// independent raster check found a full grid. Offer that grid only once,
    /// and only if no document reported any table or conflicting result.
    static func combinedDocumentAssessments(_ assessments: [Assessment], tableCounts: [Int], fallback: Assessment) -> Assessment {
        let accepted = assessments.flatMap(\.tables)
        var review = assessments.flatMap(\.reviewRequired)
        var rejected = assessments.flatMap(\.rejected)
        let blockedRegions = assessments.flatMap(\.blockedRegions)
        if !tableCounts.isEmpty, assessments.count == tableCounts.count, tableCounts.allSatisfy({ $0 == 0 }) {
            for reason in fallback.rejected where !rejected.contains(reason) { rejected.append(reason) }
            if accepted.isEmpty, review.isEmpty, rejected.isEmpty {
                review.append(contentsOf: fallback.tables)
            }
        }
        return consolidate(accepted: accepted, review: review, rejected: rejected, blockedRegions: blockedRegions)
    }

    /// Borderless tables are inherently ambiguous. Only accept a dense, regular
    /// table when the independent line OCR agrees with every Vision cell.
    private static func borderlessMatch(rows: [[String]], box: CGRect, image: CGImage, lines: [OCRService.Line]) -> ScreenshotTable? {
        guard rows.count >= 3, let width = rows.first?.count, width >= 2,
              rows.allSatisfy({ $0.count == width && $0.filter({ !$0.isEmpty }).count >= 2 }) else { return nil }
        guard let candidate = inferBorderless(in: box, image: image, lines: lines),
              candidate.rows.count == rows.count, candidate.rows.first?.count == width else { return nil }
        func normalize(_ text: String) -> String {
            text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        }
        guard zip(rows.flatMap({ $0 }), candidate.rows.flatMap({ $0 })).allSatisfy({ normalize($0.0) == normalize($0.1) }) else { return nil }
        return candidate
    }

    /// OCR geometry alone cannot determine whether a layout is a table.
    static func borderlessCandidate(from image: CGImage, lines: [OCRService.Line]) -> BorderlessCandidate? {
        let bounds = CGRect(x: 0, y: 0, width: 1, height: 1)
        guard let raster = ScreenshotTableRaster(image: image), !raster.hasRuleEvidence(in: bounds),
              let table = inferBorderless(in: bounds, image: image, lines: lines) else { return nil }
        return BorderlessCandidate(table: table)
    }

    private static func inferBorderless(in box: CGRect, image: CGImage, lines: [OCRService.Line]) -> ScreenshotTable? {
        let relevant = lines.filter {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            box.contains(CGPoint(x: $0.normalizedBox.midX, y: $0.normalizedBox.midY))
        }
        guard relevant.count >= 6, relevant.count <= 1_000 else { return nil }
        let heights = relevant.map { $0.normalizedBox.height * CGFloat(image.height) }.sorted()
        guard let medianHeight = heights.dropFirst(heights.count / 2).first, medianHeight > 2 else { return nil }
        let rowTolerance = medianHeight * 0.65 / CGFloat(image.height)
        let colTolerance = max(4, medianHeight * 0.75) / CGFloat(image.width)
        let sorted = relevant.sorted { $0.normalizedBox.midY > $1.normalizedBox.midY }
        var groups: [[OCRService.Line]] = []
        for item in sorted {
            if let last = groups.last, let first = last.first, abs(first.normalizedBox.midY - item.normalizedBox.midY) <= rowTolerance {
                groups[groups.count - 1].append(item)
            } else { groups.append([item]) }
        }
        guard groups.count >= 3, groups.count <= 100, groups.allSatisfy({ $0.count >= 2 }) else { return nil }
        let centers = groups.compactMap { $0.first?.normalizedBox.midY }
        let gaps = zip(centers, centers.dropFirst()).map { abs($0 - $1) }.sorted()
        if let smallest = gaps.first, let largest = gaps.last, (smallest <= rowTolerance || largest > smallest * 1.75) { return nil }

        let positions = relevant.map { $0.normalizedBox.minX }.sorted()
        var anchors: [[CGFloat]] = []
        for x in positions {
            if let last = anchors.last, let first = last.first, abs(x - first) <= colTolerance {
                anchors[anchors.count - 1].append(x)
            } else { anchors.append([x]) }
        }
        guard anchors.count >= 2, anchors.count <= 40, anchors.allSatisfy({ $0.count >= 2 }),
              anchors.count * groups.count <= 1_000 else { return nil }
        let xs = anchors.map { $0.reduce(0, +) / CGFloat($0.count) }
        guard zip(xs, xs.dropFirst()).allSatisfy({ $1 - $0 > colTolerance * 2 }) else { return nil }
        let width = anchors.count
        var reconstructed = Array(repeating: Array(repeating: "", count: width), count: groups.count)
        var rects = Array(repeating: Array<CGRect?>(repeating: nil, count: width), count: groups.count)
        for (r, group) in groups.enumerated() { for line in group {
            let candidates = xs.indices.filter { abs(xs[$0] - line.normalizedBox.minX) <= colTolerance }
            guard candidates.count == 1, let c = candidates.first, reconstructed[r][c].isEmpty else { return nil }
            if c + 1 < width && line.normalizedBox.maxX >= xs[c + 1] - colTolerance { return nil }
            reconstructed[r][c] = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            rects[r][c] = line.normalizedBox
        } }
        let bounds = relevant.reduce(CGRect.null) { $0.union($1.normalizedBox) }
        guard !bounds.isNull else { return nil }
        return ScreenshotTable(rows: reconstructed, normalizedBox: bounds, hasMergedCells: false, cellRects: rects)
    }

    /// Conservative pre-macOS-26 fallback: full dark grid lines and OCR boxes must
    /// unambiguously fit cells. It rejects partial/merged/unruled grids and crossing text.
    static func inferredTables(from image: CGImage, lines: [OCRService.Line]) -> [ScreenshotTable] {
        assessFallback(from: image, lines: lines).tables
    }

    static func assessFallback(from image: CGImage, lines: [OCRService.Line]) -> Assessment {
        guard let raster = ScreenshotTableRaster(image: image) else { return Assessment(tables: [], rejected: []) }
        return assessFallback(from: raster, lines: lines)
    }

    private static func assessFallback(from raster: ScreenshotTableRaster, lines: [OCRService.Line]) -> Assessment {
        let grids = raster.grids()
        // Two visual grids can also be one grid with a full-width cell whose
        // vertical border is missing. Never invent a separation or drop a row.
        guard grids.count <= 1 else { return Assessment(tables: [], rejected: [.ambiguousGrid]) }
        let tables: [ScreenshotTable] = grids.compactMap { grid in
        let xs = grid.xs, ys = grid.ys
        let columnCount = xs.count - 1, rowCount = ys.count - 1
        guard rowCount <= 100, columnCount <= 40, rowCount * columnCount <= 1_000 else { return nil }
        var cells = Array(repeating: Array(repeating: [(CGFloat, CGFloat, String)](), count: columnCount), count: rowCount)
        for line in lines {
            let box = line.normalizedBox.standardized
            let cx = box.midX * CGFloat(raster.width)
            // A bitmap context draws the image into bottom-up coordinates; the
            // byte rows are top-down, as are Vision's document table row indices.
            let cy = (1 - box.midY) * CGFloat(raster.height)
            guard cx > CGFloat(xs[0]), cx < CGFloat(xs.last!), cy > CGFloat(ys[0]), cy < CGFloat(ys.last!) else { continue }
            guard let c = (0..<columnCount).first(where: { cx > CGFloat(xs[$0]) && cx < CGFloat(xs[$0 + 1]) }),
                  let r = (0..<rowCount).first(where: { cy > CGFloat(ys[$0]) && cy < CGFloat(ys[$0 + 1]) }) else { return nil }
            let left = box.minX * CGFloat(raster.width), right = box.maxX * CGFloat(raster.width)
            let top = (1 - box.maxY) * CGFloat(raster.height), bottom = (1 - box.minY) * CGFloat(raster.height)
            let tolerance = max(2.0, min(box.width * CGFloat(raster.width), box.height * CGFloat(raster.height)) * 0.08)
            guard left >= CGFloat(xs[c]) - tolerance, right <= CGFloat(xs[c + 1]) + tolerance,
                  top >= CGFloat(ys[r]) - tolerance, bottom <= CGFloat(ys[r + 1]) + tolerance else { return nil }
            cells[r][c].append((box.midY, box.minX, line.text))
        }
        let rows = cells.map { row in row.map { cell in
            cell.sorted { a, b in abs(a.0 - b.0) > 0.005 ? a.0 > b.0 : a.1 < b.1 }
                .map { $0.2.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: " ")
        } }
        guard rows.flatMap({ $0 }).filter({ !$0.isEmpty }).count >= 2 else { return nil }
        let rect = CGRect(x: CGFloat(xs[0]) / CGFloat(raster.width),
                          y: 1 - CGFloat(ys.last!) / CGFloat(raster.height),
                          width: CGFloat(xs.last! - xs[0]) / CGFloat(raster.width),
                          height: CGFloat(ys.last! - ys[0]) / CGFloat(raster.height))
        var rects = Array(repeating: Array<CGRect?>(repeating: nil, count: columnCount), count: rowCount)
        let pixelWidth = CGFloat(raster.width), pixelHeight = CGFloat(raster.height)
        for r in 0..<rowCount { for c in 0..<columnCount {
            let x = CGFloat(xs[c]) / pixelWidth
            let y = 1 - CGFloat(ys[r + 1]) / pixelHeight
            let width = CGFloat(xs[c + 1] - xs[c]) / pixelWidth
            let height = CGFloat(ys[r + 1] - ys[r]) / pixelHeight
            rects[r][c] = CGRect(x: x, y: y, width: width, height: height)
        } }
        return ScreenshotTable(rows: rows, normalizedBox: rect, hasMergedCells: false, cellRects: rects)
        }
        return Assessment(tables: tables, rejected: [])
    }
}

struct ScreenshotTableRaster {
    let width: Int
    let height: Int
    let bytes: [UInt8]

    init?(image: CGImage) {
        let scale = min(1.0, 1600.0 / CGFloat(max(image.width, image.height)))
        width = max(1, Int(CGFloat(image.width) * scale))
        height = max(1, Int(CGFloat(image.height) * scale))
        guard width >= 80, height >= 80 else { return nil }
        var data = [UInt8](repeating: 255, count: width * height * 4)
        guard let context = CGContext(data: &data, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return nil }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        bytes = data
    }

    private func dark(_ x: Int, _ y: Int) -> Bool {
        let i = (y * width + x) * 4
        return Int(bytes[i]) + Int(bytes[i + 1]) + Int(bytes[i + 2]) < 690
    }

    /// An apparent span must not cross a visible cell divider.
    func supportsSpans(_ table: ScreenshotTable) -> Bool {
        struct Cell {
            let row: Int, column: Int, rowCount: Int, columnCount: Int
            let rect: CGRect
        }
        var cells: [Cell] = []
        for row in table.cellRects.indices { for column in table.cellRects[row].indices {
            guard let rect = table.cellRects[row][column] else { continue }
            let span = table.spans.first { $0.row == row && $0.column == column }
            cells.append(Cell(row: row, column: column, rowCount: span?.rowCount ?? 1,
                              columnCount: span?.columnCount ?? 1, rect: rect))
        } }
        func median(_ values: [CGFloat]) -> CGFloat? {
            let sorted = values.sorted()
            guard !sorted.isEmpty else { return nil }
            return sorted[sorted.count / 2]
        }
        func brightness(_ x: Int, _ y: Int) -> Int {
            let index = (y * width + x) * 4
            return Int(bytes[index]) + Int(bytes[index + 1]) + Int(bytes[index + 2])
        }
        func hasLine(at coordinate: CGFloat, from start: CGFloat, to end: CGFloat, vertical: Bool) -> Bool {
            let fixedSize = vertical ? width : height
            let length = vertical ? height : width
            let fixed = Int(coordinate * CGFloat(fixedSize))
            let lower = max(0, Int(start * CGFloat(length)))
            let upper = min(length - 1, Int(end * CGFloat(length)))
            guard upper - lower >= 12 else { return false }
            let offset = 3
            let radius = max(2, min(6, fixedSize / 400))
            let step = max(1, (upper - lower) / 256)
            for line in (fixed - radius)...(fixed + radius) where line >= offset && line < fixedSize - offset {
                var hits = 0, count = 0
                var position = lower
                while position <= upper {
                    let current = vertical ? brightness(line, position) : brightness(position, line)
                    let before = vertical ? brightness(line - offset, position) : brightness(position, line - offset)
                    let after = vertical ? brightness(line + offset, position) : brightness(position, line + offset)
                    let a = current - before, b = current - after
                    if abs(a) >= 16 && abs(b) >= 16 && (a > 0) == (b > 0) { hits += 1 }
                    count += 1
                    position += step
                }
                if count > 0 && hits * 100 >= count * 65 { return true }
            }
            return false
        }
        for span in table.spans {
            guard let rect = table.cellRects[span.row][span.column] else { return false }
            if span.columnCount > 1 {
                for boundary in (span.column + 1)..<(span.column + span.columnCount) {
                    let neighbors = cells.filter { $0.column == boundary || $0.column + $0.columnCount == boundary }
                    let edges = neighbors.map { $0.column == boundary ? $0.rect.minX : $0.rect.maxX }
                    guard let x = median(edges), x > rect.minX, x < rect.maxX else { return false }
                    let top = 1 - rect.maxY + rect.height * 0.1
                    let bottom = 1 - rect.minY - rect.height * 0.1
                    if hasLine(at: x, from: top, to: bottom, vertical: true) { return false }
                    guard neighbors.contains(where: { cell in
                        let from = 1 - cell.rect.maxY + cell.rect.height * 0.1
                        let to = 1 - cell.rect.minY - cell.rect.height * 0.1
                        return hasLine(at: x, from: from, to: to, vertical: true)
                    }) else { return false }
                }
            }
            if span.rowCount > 1 {
                for boundary in (span.row + 1)..<(span.row + span.rowCount) {
                    let neighbors = cells.filter { $0.row == boundary || $0.row + $0.rowCount == boundary }
                    let edges = neighbors.map { $0.row == boundary ? $0.rect.maxY : $0.rect.minY }
                    guard let y = median(edges), y > rect.minY, y < rect.maxY else { return false }
                    let left = rect.minX + rect.width * 0.1
                    let right = rect.maxX - rect.width * 0.1
                    if hasLine(at: 1 - y, from: left, to: right, vertical: false) { return false }
                    guard neighbors.contains(where: { cell in
                        let from = cell.rect.minX + cell.rect.width * 0.1
                        let to = cell.rect.maxX - cell.rect.width * 0.1
                        return hasLine(at: 1 - y, from: from, to: to, vertical: false)
                    }) else { return false }
                }
            }
        }
        return true
    }

    private func runs(_ values: [Int]) -> [Int] {
        guard !values.isEmpty else { return [] }
        var result: [Int] = [], start = values[0], previous = start
        for v in values.dropFirst() {
            if v > previous + 2 { result.append((start + previous) / 2); start = v }
            previous = v
        }
        result.append((start + previous) / 2)
        return result
    }

    /// Long, thin strokes with contrast on both sides, in Vision coordinates.
    func horizontalDividers() -> [CGRect] {
        let offset = max(3, height / 100)
        func luminance(_ x: Int, _ y: Int) -> Int {
            let i = (y * width + x) * 4
            return (Int(bytes[i]) + Int(bytes[i + 1]) + Int(bytes[i + 2])) / 3
        }
        var rules = [CGRect]()
        for y in offset..<(height - offset) {
            var start = 0
            for x in 0...width {
                if x < width {
                    let current = luminance(x, y)
                    let above = luminance(x, y - offset) - current
                    let below = luminance(x, y + offset) - current
                    if min(above, below) > 16 || max(above, below) < -16 { continue }
                }
                if x - start >= width / 2 {
                    let rule = CGRect(x: CGFloat(start) / CGFloat(width), y: 1 - CGFloat(y + 1) / CGFloat(height),
                                      width: CGFloat(x - start) / CGFloat(width), height: 1 / CGFloat(height))
                    if let last = rules.last, last.minY - rule.maxY < 2 / CGFloat(height) {
                        rules[rules.count - 1] = last.union(rule)
                    } else { rules.append(rule) }
                }
                start = x + 1
            }
        }
        return rules
    }

    private func longRules() -> (xs: [Int], ys: [Int]) {
        // Long runs avoid classifying ordinary aligned paragraphs as a table.
        // Any run of length >= minimum must cover two consecutive probes half
        // that far apart. Skip the full scan only when that is impossible.
        func possibleRun(length: Int, minimum: Int, ink: (Int) -> Bool) -> Bool {
            var previous = false
            for index in stride(from: 0, to: length, by: minimum / 2) {
                let current = ink(index)
                if current && previous { return true }
                previous = current
            }
            return false
        }
        func hasHorizontalRun(_ y: Int, minimum: Int) -> Bool {
            guard possibleRun(length: width, minimum: minimum, ink: { dark($0, y) }) else { return false }
            var run = 0
            for x in 0..<width {
                run = dark(x, y) ? run + 1 : 0
                if run >= minimum { return true }
            }
            return false
        }
        func hasVerticalRun(_ x: Int, minimum: Int) -> Bool {
            guard possibleRun(length: height, minimum: minimum, ink: { dark(x, $0) }) else { return false }
            var run = 0
            for y in 0..<height {
                run = dark(x, y) ? run + 1 : 0
                if run >= minimum { return true }
            }
            return false
        }
        let h = (0..<height).filter { hasHorizontalRun($0, minimum: max(80, width / 5)) }
        let v = (0..<width).filter { hasVerticalRun($0, minimum: max(60, height / 8)) }
        return (runs(v), runs(h))
    }

    /// Align long strokes with Vision's grid. A missing separator is meaningful only
    /// if it is present above the note and the surrounding box is closed.
    func footerSpan(in table: ScreenshotTable) -> ScreenshotCellSpan? {
        let n = table.rows.count, m = table.rows[0].count
        let (xs, ys) = longRules()
        guard xs.count == m + 1, ys.count == n + 1 else { return nil }
        func aligned(_ pixel: Int, _ position: CGFloat, _ size: Int) -> Bool {
            abs(CGFloat(pixel) - position * CGFloat(size)) <= max(3, CGFloat(size) * 0.02)
        }
        for c in 0..<m {
            guard let box = table.cellRects[0][c], aligned(xs[c], box.minX, width),
                  aligned(xs[c + 1], box.maxX, width) else { return nil }
        }
        for r in 0..<n {
            guard let box = table.cellRects[r][m - 1], aligned(ys[r], 1 - box.maxY, height),
                  aligned(ys[r + 1], 1 - box.minY, height) else { return nil }
        }

        // Short runs can be printed text. Reject broken or faintly interrupted
        // dividers instead of interpreting them as permission to merge cells.
        func rule(_ fixed: Int, _ start: Int, _ end: Int, vertical: Bool) -> Bool? {
            let length = end - start - 3
            guard length >= 10 else { return nil }
            var run = 0, gap = 0, longest = 0, widestGap = 0
            for p in (start + 2)..<(end - 1) {
                if vertical ? dark(fixed, p) : dark(p, fixed) {
                    gap = 0
                    run += 1
                    longest = max(longest, run)
                } else {
                    run = 0
                    gap += 1
                    widestGap = max(widestGap, gap)
                }
            }
            if longest * 10 >= length * 9 { return true }
            if longest * 2 < length && widestGap > longest { return false }
            return nil
        }
        func horizontal(_ r: Int, _ c: Int) -> Bool? { rule(ys[r], xs[c], xs[c + 1], vertical: false) }
        func vertical(_ r: Int, _ c: Int) -> Bool? { rule(xs[c], ys[r], ys[r + 1], vertical: true) }

        guard (0..<m).allSatisfy({ horizontal(n, $0) == true }),
              let end = (1...m).first(where: { vertical(n - 1, $0) != false }),
              end >= 2 else { return nil }
        for row in (1..<n).reversed() {
            guard vertical(row, 0) == true, vertical(row, end) == true,
                  (1..<end).allSatisfy({ vertical(row, $0) == false }) else { return nil }
            if (0..<m).allSatisfy({ horizontal(row, $0) == true }) {
                guard (0...end).allSatisfy({ vertical(row - 1, $0) == true }) else { return nil }
                return ScreenshotCellSpan(row: row, column: 0, rowCount: n - row, columnCount: end)
            }
            guard end < m, (0..<end).allSatisfy({ horizontal(row, $0) == false }),
                  (end..<m).allSatisfy({ horizontal(row, $0) == true }) else { return nil }
        }
        return nil
    }

    func mayContainGrid() -> Bool {
        let rules = longRules()
        return rules.xs.count >= 3 && rules.ys.count >= 3 && rules.xs.count <= 41 && rules.ys.count <= 201
    }

    func grids() -> [(xs: [Int], ys: [Int])] {
        let (xs, ys) = longRules()
        guard xs.count >= 3, ys.count >= 3, xs.count <= 41, ys.count <= 201 else { return [] }
        guard let x0 = xs.first, let x1 = xs.last, let y0 = ys.first, let y1 = ys.last,
              x1 > x0, y1 > y0 else { return [] }
        func verticalCoverage(_ x: Int, _ a: Int, _ b: Int) -> CGFloat {
            CGFloat((a...b).reduce(0) { $0 + (dark(x, $1) ? 1 : 0) }) / CGFloat(b - a + 1)
        }
        // A gap in both outer borders separates two tables. Internal gaps remain
        // in the same candidate and will be rejected below as possible merges.
        var parts: [ArraySlice<Int>] = []
        var start = 0
        for r in 0..<(ys.count - 1) {
            if verticalCoverage(x0, ys[r], ys[r + 1]) < 0.97 && verticalCoverage(x1, ys[r], ys[r + 1]) < 0.97 {
                if r - start >= 2 { parts.append(ys[start...r]) }
                start = r + 1
            }
        }
        if ys.count - 1 - start >= 2 { parts.append(ys[start...]) }
        return parts.compactMap { part in
        let boundaries = Array(part)
        guard boundaries.count <= 101 else { return nil }
        for y in boundaries { for c in 0..<(xs.count - 1) {
            let a = xs[c], b = xs[c + 1]
            let count = (a...b).reduce(0) { $0 + (dark($1, y) ? 1 : 0) }
            if CGFloat(count) / CGFloat(b - a + 1) < 0.97 { return nil }
        } }
        for x in xs { for r in 0..<(boundaries.count - 1) {
            let a = boundaries[r], b = boundaries[r + 1]
            if verticalCoverage(x, a, b) < 0.97 { return nil }
        } }
        return (xs, boundaries)
        }
    }

    func hasRuleEvidence(in region: CGRect) -> Bool {
        let x0 = max(0, min(width - 1, Int(region.minX * CGFloat(width))))
        let x1 = max(0, min(width, Int(ceil(region.maxX * CGFloat(width)))))
        let y0 = max(0, min(height - 1, Int((1 - region.maxY) * CGFloat(height))))
        let y1 = max(0, min(height, Int(ceil((1 - region.minY) * CGFloat(height)))))
        guard x1 > x0, y1 > y0 else { return true }
        let threshold = max(30, (x1 - x0) / 5)
        var horizontal = 0
        for y in y0..<y1 {
            var length = 0
            for x in x0..<x1 {
                length = dark(x, y) ? length + 1 : 0
                if length >= threshold { horizontal += 1; break }
            }
            if horizontal >= 2 { return true }
        }
        return false
    }

    func hasCellBands(_ table: ScreenshotTable) -> Bool {
        let rowCount = min(table.cellRects.count, 8)
        guard rowCount >= 3, let columns = table.cellRects.first?.count else { return false }
        let columnCount = min(columns, 8)
        guard columnCount >= 2 else { return false }

        func background(_ rect: CGRect) -> [Int] {
            var channels = [[Int](), [Int](), [Int]()]
            for y in 1...5 { for x in 1...5 {
                let px = max(0, min(width - 1, Int((rect.minX + rect.width * CGFloat(x) / 6) * CGFloat(width))))
                let py = max(0, min(height - 1, Int((1 - rect.maxY + rect.height * CGFloat(y) / 6) * CGFloat(height))))
                let index = (py * width + px) * 4
                for channel in 0..<3 { channels[channel].append(Int(bytes[index + channel])) }
            } }
            return channels.map { $0.sorted()[$0.count / 2] }
        }

        let colors = (0..<rowCount).map { row in
            (0..<columnCount).map { column in background(table.cellRects[row][column]!) }
        }
        func bandDifference(_ first: Int, _ second: Int) -> Bool {
            var lighter = 0, darker = 0
            for column in 0..<columnCount {
                let a = colors[first][column], b = colors[second][column]
                guard zip(a, b).map({ abs($0 - $1) }).max() ?? 0 >= 12 else { continue }
                let difference = zip(a, b).reduce(0) { $0 + $1.0 - $1.1 }
                if difference >= 12 { lighter += 1 }
                if difference <= -12 { darker += 1 }
            }
            return max(lighter, darker) >= min(2, columnCount)
        }
        if bandDifference(0, 1) { return true }
        return (1..<(rowCount - 1)).filter { bandDifference($0, $0 + 1) }.count >= 2
    }

    func hasCellSeparators(_ table: ScreenshotTable) -> Bool {
        let rect = table.normalizedBox.standardized
        let x0 = max(0, Int((rect.minX + rect.width * 0.05) * CGFloat(width)))
        let x1 = min(width, Int((rect.maxX - rect.width * 0.05) * CGFloat(width)))
        guard x1 - x0 >= 40, table.cellRects.count >= 3 else { return false }
        func brightness(_ x: Int, _ y: Int) -> Int {
            let i = (y * width + x) * 4
            return Int(bytes[i]) + Int(bytes[i + 1]) + Int(bytes[i + 2])
        }
        var found = 0
        for row in 0..<(table.cellRects.count - 1) {
            guard let cell = table.cellRects[row].first ?? nil else { continue }
            let expected = Int((1 - cell.minY) * CGFloat(height))
            let radius = max(3, min(14, Int(cell.height * CGFloat(height) * 0.3)))
            let offset = max(2, min(4, radius / 2))
            let lower = max(offset, expected - radius), upper = min(height - offset - 1, expected + radius)
            guard lower <= upper else { continue }
            let separator = (lower...upper).contains { y in
                var different = 0
                for x in x0..<x1 {
                    let current = brightness(x, y)
                    let before = current - brightness(x, y - offset)
                    let after = current - brightness(x, y + offset)
                    if abs(before) >= 25 && abs(after) >= 25 && ((before > 0) == (after > 0)) { different += 1 }
                }
                return different * 100 >= (x1 - x0) * 45
            }
            if separator { found += 1 }
            if found >= 2 { return true }
        }
        return false
    }

    /// Thin, long horizontal and vertical strokes can indicate a ruled grid
    /// whose missing segment represents a merged cell. Broad colored bands do
    /// not count as thin rules. Such grids remain rejected when incomplete.
    func hasPartialGridEvidence(in region: CGRect) -> Bool {
        let x0 = max(0, min(width - 1, Int(region.minX * CGFloat(width))))
        let x1 = max(0, min(width, Int(ceil(region.maxX * CGFloat(width)))))
        let y0 = max(0, min(height - 1, Int((1 - region.maxY) * CGFloat(height))))
        let y1 = max(0, min(height, Int(ceil((1 - region.minY) * CGFloat(height)))))
        guard x1 - x0 >= 30, y1 - y0 >= 30 else { return true }
        let yStep = max(1, (y1 - y0) / 256), xStep = max(1, (x1 - x0) / 256)
        let vertical = (x0..<x1).filter { x in
            var count = 0, samples = 0, y = y0
            while y < y1 {
                if dark(x, y) { count += 1 }
                samples += 1
                y += yStep
            }
            return samples > 0 && CGFloat(count) / CGFloat(samples) >= 0.6
        }
        let horizontal = (y0..<y1).filter { y in
            var count = 0, samples = 0, x = x0
            while x < x1 {
                if dark(x, y) { count += 1 }
                samples += 1
                x += xStep
            }
            return samples > 0 && CGFloat(count) / CGFloat(samples) >= 0.6
        }
        func thinGroups(_ values: [Int], maximumWidth: Int) -> [Int] {
            guard let first = values.first else { return [] }
            var start = first, previous = first, centers: [Int] = []
            for value in values.dropFirst() {
                if value > previous + 2 {
                    if previous - start + 1 <= maximumWidth { centers.append((start + previous) / 2) }
                    start = value
                }
                previous = value
            }
            if previous - start + 1 <= maximumWidth { centers.append((start + previous) / 2) }
            return centers
        }
        let verticalRules = thinGroups(vertical, maximumWidth: max(3, (x1 - x0) / 100))
        let horizontalRules = thinGroups(horizontal, maximumWidth: max(3, (y1 - y0) / 100))
        guard let left = verticalRules.first, let right = verticalRules.last,
              let top = horizontalRules.first, let bottom = horizontalRules.last else { return false }
        return verticalRules.count >= 2 && horizontalRules.count >= 2 &&
            right - left >= (x1 - x0) / 2 && bottom - top >= (y1 - y0) / 2
    }
}
