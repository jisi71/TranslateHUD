import CoreGraphics
import XCTest
@testable import TranslateHUD

final class ScreenshotFooterTests: XCTestCase {
    private enum Layout: CaseIterable {
        case full, partial, missingBracket, intactDividers, brokenDivider, noRules, brokenBorder, separateColumns, conflictingText, shortLine
    }

    private struct Fixture {
        let table: ScreenshotTable
        let image: CGImage
        let lines: [OCRService.Line]

        func recover() -> ScreenshotTable {
            ScreenshotTableRecognizer.recoverRuledFooter(table, image: image, lines: lines)
        }
    }

    private func fixture(_ layout: Layout) throws -> Fixture {
        let width = 740, height = 384
        let xs = [20, 140, 320, 450, 590, 720], ys = [20, 100, 204, 284, 364]
        let partial = layout == .partial
        let start = partial ? 2 : 3, end = partial ? 3 : 5
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        if layout != .noRules {
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            for (i, x) in xs.enumerated() {
                let stop = i == 0 || i >= end || layout == .intactDividers ? ys[4] : ys[start]
                context.fill(CGRect(x: x - 1, y: ys[0], width: 2, height: stop - ys[0]))
            }
            for (i, y) in ys.enumerated() {
                let left = partial && i == 3 ? xs[end] : xs[0]
                context.fill(CGRect(x: left, y: y - 1, width: xs[5] - left, height: 2))
            }
            if layout == .brokenDivider {
                context.fill(CGRect(x: xs[1] - 1, y: ys[3], width: 2, height: 52))
            }
            if layout == .brokenBorder {
                context.setFillColor(CGColor(gray: 1, alpha: 1))
                context.fill(CGRect(x: 180, y: ys[4] - 3, width: 380, height: 6))
            }
        }
        // Raster rows start at the top. Vision boxes start at the bottom.
        func box(_ left: Int, _ top: Int, _ right: Int, _ bottom: Int) -> CGRect {
            CGRect(x: CGFloat(left) / CGFloat(width), y: 1 - CGFloat(bottom) / CGFloat(height),
                   width: CGFloat(right - left) / CGFloat(width), height: CGFloat(bottom - top) / CGFloat(height))
        }
        let note = layout == .shortLine ? "On time" : layout == .missingBracket ? "Delivery (45 days)" : "Delivery within 45 business days"
        var rows = [["Part", "Material", "Weight", "Count", "Cost"], ["A", "Oak", "4", "2", "60"]]
        rows += partial ? [["", "Delivery within", "", "Subtotal", "60"], ["", "45 business days", "", "Tax", "6"]]
                        : [["B", "Ash", "3", "1", "30"], ["", "", note, "", ""]]
        var rects: [[CGRect?]] = rows.indices.map { r in
            rows[r].indices.map { c in box(xs[c], ys[r], xs[c + 1], ys[r + 1]) }
        }
        var spans: [ScreenshotCellSpan] = []
        if partial {
            spans = [.init(row: 2, column: 0, rowCount: 2, columnCount: 1)]
            rects[2][0] = box(xs[0], ys[2], xs[1], ys[4])
            rects[3][0] = nil
        }
        var lines: [OCRService.Line] = []
        for r in rows.indices {
            for c in rows[r].indices where !rows[r][c].isEmpty {
                let footer = r >= start && c < end
                let left = footer ? xs[0] : xs[c]
                let right = footer ? (layout == .shortLine ? xs[1] : xs[end]) : xs[c + 1]
                let mid = (ys[r] + ys[r + 1]) / 2
                let bounds = box(left + 12, mid - 10, right - 20, mid + 10)
                lines.append(.init(text: rows[r][c], normalizedBox: bounds, confidence: 1))
            }
        }
        // Keep the OCR reading fixed and vary the independent cell transcription.
        if layout == .missingBracket { rows[3][2] = "Delivery (45 days" }
        if layout == .separateColumns { rows[3] = ["", "Delivery within", "45 business days", "", ""] }
        if layout == .conflictingText { rows[3][2] = "Delivery within 46 business days" }
        let table = ScreenshotTable(rows: rows, normalizedBox: box(xs[0], ys[0], xs[5], ys[4]),
                                    hasMergedCells: partial, cellRects: rects, spans: spans)
        return Fixture(table: table, image: try XCTUnwrap(context.makeImage()), lines: Array(lines.reversed()))
    }

    func testFullWidthFooterMovesTextToSingleOwner() throws {
        let source = try fixture(.full)
        let result = source.recover()
        XCTAssertTrue(result.hasValidSpans)
        XCTAssertEqual(result.spans, [.init(row: 3, column: 0, rowCount: 1, columnCount: 5)])
        XCTAssertEqual(result.rows.prefix(3), source.table.rows.prefix(3))
        XCTAssertEqual(result.rows[3], ["Delivery within 45 business days", "", "", "", ""])
        XCTAssertEqual(try XCTUnwrap(result.cellRects[3][0]).width, source.table.normalizedBox.width, accuracy: 0.005)
        XCTAssertTrue(result.cellRects[3].dropFirst().allSatisfy { $0 == nil })
    }

    func testMultilineFooterReplacesPartialSpanWithoutTouchingSubtotals() throws {
        let source = try fixture(.partial)
        let result = source.recover()
        let span = ScreenshotCellSpan(row: 2, column: 0, rowCount: 2, columnCount: 3)
        XCTAssertTrue(result.hasValidSpans)
        XCTAssertEqual(result.spans, [span])
        XCTAssertEqual(result.rows[2], ["Delivery within 45 business days", "", "", "Subtotal", "60"])
        XCTAssertEqual(result.rows[3], ["", "", "", "Tax", "6"])
        XCTAssertNil(result.cellRects[3][1])
        let plan = ScreenshotDocumentAssembler.makePlanFromLines(source.lines, tables: [result])
        XCTAssertTrue(plan.sourceIsRepresentable)
        XCTAssertEqual(plan.tableSpans, [[span]])
        XCTAssertEqual(plan.sourceTexts, result.nonEmptyCells)
        var editor = try ScreenshotProofreadModel(plan: plan)
        let id = try XCTUnwrap(editor.items.first?.id)
        try editor.editTable(id) { model in
            XCTAssertThrowsError(try model.setText("Duplicate", at: .init(row: 3, column: 1)))
            try model.setText("Confirmed", at: .init(row: 2, column: 0))
        }
        let edited = try editor.plan()
        XCTAssertEqual(edited.tableSpans, [[span]])
        let markdown = try edited.render(edited.sourceItems)
        XCTAssertTrue(markdown.contains("| Confirmed |  |  | Subtotal | 60 |"))
        XCTAssertTrue(markdown.contains("|  |  |  | Tax | 6 |"))
    }

    func testOnlyRecoverPunctuationCorroboratedByPlainOCR() throws {
        let source = try fixture(.missingBracket)
        XCTAssertEqual(source.recover().rows[3][0], "Delivery (45 days)")
    }

    func testAmbiguousGeometryOrConflictingTextPreservesAllCells() throws {
        for layout in Layout.allCases where ![.full, .partial, .missingBracket].contains(layout) {
            let source = try fixture(layout)
            XCTAssertEqual(source.recover(), source.table, "\(layout)")
        }
    }
}
