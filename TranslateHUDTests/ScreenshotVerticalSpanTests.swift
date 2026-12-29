import CoreGraphics
import XCTest
@testable import TranslateHUD

final class ScreenshotVerticalSpanTests: XCTestCase {
    private enum Layout {
        case ruled, sideTitle, noHorizontals, brokenDivider, conflictingLabels, conflictingNumber, mixedRules, crossingInk
    }

    private struct Fixture {
        let image: CGImage
        let lines: [OCRService.Line]
        let table: ScreenshotTable

        func recover(_ input: ScreenshotTable? = nil) -> ScreenshotTable {
            ScreenshotTableRecognizer.recoverVerticalSpans(input ?? table, image: image, lines: lines)
        }
    }

    private let region = ScreenshotCellSpan(row: 1, column: 0, rowCount: 5, columnCount: 1)
    private let rooms = ScreenshotCellSpan(row: 2, column: 2, rowCount: 2, columnCount: 1)
    private let shift = ScreenshotCellSpan(row: 3, column: 3, rowCount: 2, columnCount: 1)

    private func fixture(_ layout: Layout = .ruled, pale: Bool = false) throws -> Fixture {
        let width = 800, height = 400
        let xs = [20, 174, 296, 460, 600, 780], ys = [20, 80, 140, 200, 260, 320, 380]
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let dark = CGColor(red: 0.28, green: 0.58, blue: 0.70, alpha: 1)
        if pale {
            // Alternating backgrounds, white exterior and thin positive-contrast rules.
            for r in 0..<6 {
                context.setFillColor(CGColor(gray: r.isMultiple(of: 2) ? 0.88 : 0.94, alpha: 1))
                context.fill(CGRect(x: xs[0], y: ys[r], width: xs[5] - xs[0], height: ys[r + 1] - ys[r]))
            }
        }
        if layout == .crossingInk && !pale {
            context.setFillColor(CGColor(gray: 0.14, alpha: 1))
            context.fill(CGRect(x: xs[0], y: ys[0], width: xs[5] - xs[0], height: ys[1] - ys[0]))
        }
        context.setFillColor(pale ? CGColor(gray: 1, alpha: 1) : dark)
        for x in xs {
            context.fill(CGRect(x: x - 1, y: ys[0], width: 2, height: ys[6] - ys[0]))
        }
        if layout != .noHorizontals {
            for (r, y) in ys.enumerated() {
                for c in 0..<5 {
                    // Only the region and the shared shift lack internal rules.
                    if c == 0 && (2...5).contains(r) || c == 3 && r == 4 { continue }
                    if layout == .sideTitle && c == 0 && r == 1 { continue }
                    let length = xs[c + 1] - xs[c]
                    let broken = layout == .brokenDivider && c == 2 && r == 3
                    context.fill(CGRect(x: xs[c], y: y - 1, width: broken ? length * 3 / 5 : length, height: 2))
                }
            }
        }
        if layout == .crossingInk {
            // A few glyph strokes crossing the middle of a two-row label.
            context.setFillColor(CGColor(gray: 0.1, alpha: 1))
            for x in stride(from: 509, to: 552, by: 5) {
                context.fill(CGRect(x: x, y: ys[4] - 9, width: 2, height: 18))
            }
        }
        if layout == .mixedRules {
            context.setFillColor(dark)
            context.fill(CGRect(x: xs[0], y: ys[3] - 1, width: xs[1] - xs[0], height: 2))
        }
        func box(_ left: Int, _ top: Int, _ right: Int, _ bottom: Int) -> CGRect {
            CGRect(x: CGFloat(left) / CGFloat(width), y: 1 - CGFloat(bottom) / CGFloat(height),
                   width: CGFloat(right - left) / CGFloat(width), height: CGFloat(bottom - top) / CGFloat(height))
        }
        var rows = [
            ["Region", "Item", "Room", "Shift", "Note"],
            ["", "A", "Room 7", "Dawn", "Open"],
            ["", "B", "Room 8", "Morning", "Pending"],
            ["North", "C", "Room 9", "Noon", ""],
            ["", "D", "Room 10", "", "Closed"],
            ["", "E", "Room 11", "Evening", "Reserved"]
        ]
        if layout == .sideTitle { rows[0][0] = "" }
        if layout == .conflictingLabels { rows[1][0] = "East" }
        var rects: [[CGRect?]] = rows.indices.map { r in
            rows[r].indices.map { c in box(xs[c], ys[r], xs[c + 1], ys[r + 1]) }
        }
        // The ordinary OCR has one box per printed line, even where the
        // document recognizer puts two distinct room numbers in one cell.
        var lines = [OCRService.Line]()
        for r in rows.indices {
            for c in rows[r].indices where !rows[r][c].isEmpty {
                let bottom = r == shift.row && c == shift.column ? ys[r + 2] : ys[r + 1]
                let mid = (ys[r] + bottom) / 2
                let inset = layout == .crossingInk && c == shift.column ? 46 : 18
                let bounds = box(xs[c] + inset, mid - 10, xs[c + 1] - inset, mid + 10)
                lines.append(.init(text: rows[r][c], normalizedBox: bounds, confidence: 1))
            }
        }
        rows[2][2] = layout == .conflictingNumber ? "Room 8\nRoom 90" : "Room 8\nRoom 9"
        rows[3][2] = ""
        let initial = layout == .crossingInk ? [rooms] : [rooms, shift]
        if layout == .crossingInk { rows[3][3] = ""; rows[4][3] = "Noon" }
        for span in initial {
            let r = span.row, c = span.column
            rects[r][c] = box(xs[c], ys[r], xs[c + 1], ys[r + 2])
            rects[r + 1][c] = nil
        }
        let table = ScreenshotTable(rows: rows, normalizedBox: box(xs[0], ys[0], xs[5], ys[6]),
                                    hasMergedCells: true, cellRects: rects, spans: initial)
        return Fixture(image: try XCTUnwrap(context.makeImage()), lines: Array(lines.reversed()), table: table)
    }

    func testRestoresGroupAndSeparatesRoomsWithoutFillingBlankNotes() throws {
        let source = try fixture()
        let result = source.recover()
        XCTAssertTrue(result.hasValidSpans)
        XCTAssertEqual(Set(result.spans), [region, shift])
        XCTAssertEqual(result.rows.map { $0[0] }, ["Region", "North", "", "", "", ""])
        XCTAssertEqual(result.rows.map { $0[2] }, ["Room", "Room 7", "Room 8", "Room 9", "Room 10", "Room 11"])
        for column in [1, 3, 4] {
            XCTAssertEqual(result.rows.map { $0[column] }, source.table.rows.map { $0[column] })
        }
        XCTAssertFalse(result.isCovered(row: 3, column: 4))
        XCTAssertEqual(try XCTUnwrap(result.cellRects[1][0]).height, 0.75, accuracy: 0.01)
        for row in 2...5 { XCTAssertNil(result.cellRects[row][0]) }
        let first = try XCTUnwrap(result.cellRects[2][2])
        let second = try XCTUnwrap(result.cellRects[3][2])
        XCTAssertEqual(first.minY, second.maxY, accuracy: 0.01)
        XCTAssertGreaterThan(first.midY, second.midY)
        XCTAssertEqual(source.recover(result), result)
    }

    func testLightRulesRestoreGroupsAndKeepGenuineEmptyCells() throws {
        let source = try fixture(pale: true)
        let result = source.recover()
        XCTAssertEqual(Set(result.spans), [region, shift])
        XCTAssertEqual(result.rows.map { $0[0] }, ["Region", "North", "", "", "", ""])
        XCTAssertEqual(result.rows[3][2], "Room 9")
        XCTAssertFalse(result.isCovered(row: 3, column: 4))
        XCTAssertEqual(result.rows[3][4], "")
        XCTAssertEqual(source.recover(result), result)
    }

    func testCenteredLabelInkIsNotADividerEvenWhenHeaderReversesContrast() throws {
        for pale in [false, true] {
            let source = try fixture(.crossingInk, pale: pale)
            let result = source.recover()
            XCTAssertEqual(Set(result.spans), [region, shift])
            XCTAssertEqual(result.rows[3][3], "Noon")
            XCTAssertEqual(result.rows[4][3], "")
            XCTAssertFalse(result.isCovered(row: 3, column: 4))
        }
    }

    func testLightRulesRejectFillTransitionsPartialStrokesAndOppositeDividers() throws {
        let onlyFills = try fixture(.noHorizontals, pale: true)
        XCTAssertEqual(onlyFills.recover(), onlyFills.table)
        let broken = try fixture(.brokenDivider, pale: true)
        XCTAssertTrue(broken.recover().spans.contains(rooms))
        for layout in [Layout.mixedRules, .conflictingLabels] {
            let source = try fixture(layout, pale: true)
            XCTAssertEqual(source.recover().rows.map { $0[0] }, source.table.rows.map { $0[0] })
        }
    }

    func testAmbiguousOrContradictoryEvidencePreservesAffectedCells() throws {
        let plain = try fixture(.noHorizontals)
        XCTAssertEqual(plain.recover(), plain.table)
        for layout in [Layout.brokenDivider, .conflictingNumber] {
            let source = try fixture(layout)
            let result = source.recover()
            XCTAssertTrue(result.spans.contains(rooms), "\(layout)")
            XCTAssertEqual(result.rows.map { $0[2] }, source.table.rows.map { $0[2] }, "\(layout)")
        }
        let source = try fixture(.conflictingLabels)
        let result = source.recover()
        XCTAssertTrue(result.hasValidSpans)
        XCTAssertEqual(result.rows.map { $0[0] }, source.table.rows.map { $0[0] })
    }

    func testBodyRepairDoesNotTurnASideTitleIntoAColumnHeader() throws {
        let source = try fixture(.sideTitle)
        let result = source.recover()
        XCTAssertEqual(result.rows.map { $0[0] }, source.table.rows.map { $0[0] })
        XCTAssertEqual(result.cellRects.map { $0[0] }, source.table.cellRects.map { $0[0] })
        XCTAssertFalse(result.spans.contains { $0.column == 0 })
        XCTAssertFalse(result.spans.contains(rooms))
    }

    func testEditingAndRenderingRespectRecoveredOwnership() throws {
        let source = try fixture()
        let table = source.recover()
        let plan = ScreenshotDocumentAssembler.makePlanFromReconciledLines(
            source.lines, tables: [table], consumed: Set(source.lines.indices))
        XCTAssertTrue(plan.sourceIsRepresentable)
        XCTAssertEqual(plan.sourceTexts, table.nonEmptyCells)
        var editor = try ScreenshotProofreadModel(plan: plan)
        let id = try XCTUnwrap(editor.items.first?.id)
        try editor.editTable(id) { model in
            XCTAssertThrowsError(try model.setText("Hidden", at: .init(row: 3, column: 0)))
            try model.setText("Annex", at: .init(row: 3, column: 2))
            try model.setText("Moved", at: .init(row: 3, column: 4))
        }
        let edited = try editor.plan()
        XCTAssertEqual(edited.tableSpans, plan.tableSpans)
        let rendered = try edited.render(edited.sourceItems)
        XCTAssertTrue(rendered.contains("| North | A | Room 7 | Dawn | Open |"))
        XCTAssertTrue(rendered.contains("|  | B | Room 8 | Morning | Pending |"))
        XCTAssertTrue(rendered.contains("|  | C | Annex | Noon | Moved |"))
    }
}
