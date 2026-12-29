import CoreGraphics
import XCTest
@testable import TranslateHUD

final class ScreenshotClosedGridTests: XCTestCase {
    private enum Layout: CaseIterable {
        case closed, openSide, partialRule, outsideText, crossingText, duplicateReading
    }

    private let rows = [
        ["", "Station", "Daily checks", "", "Status"],
        ["Alpha", "North", "12", "14", "Open"],
        ["", "West", "9", "11", "Morning\nonly"],
        ["Beta", "South", "16", "18", "Closed"]
    ]

    private func recover(_ layout: Layout) throws -> ScreenshotTable? {
        let width = 800, height = 400
        let xs = [20, 150, 286, 450, 604, 780], ys = [20, 90, 180, 270, 380]
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(gray: 0.86, alpha: 1))
        for (i, x) in xs.enumerated() {
            let top = i == 3 ? ys[1] : ys[0]
            let bottom = layout == .openSide && i == 5 ? ys[3] : ys[4]
            context.fill(CGRect(x: x - 1, y: top, width: 2, height: bottom - top))
        }
        for (i, y) in ys.enumerated() {
            let left = i == 2 ? xs[1] : xs[0]
            let right = layout == .partialRule && i == 3 ? (xs[4] + xs[5]) / 2 : xs[5]
            context.fill(CGRect(x: left, y: y - 1, width: right - left, height: 2))
        }
        var lines = [OCRService.Line]()
        func add(_ text: String, _ x: Int, _ y: Int, _ w: Int) {
            let box = CGRect(x: CGFloat(x) / CGFloat(width), y: 1 - CGFloat(y + 7) / CGFloat(height),
                             width: CGFloat(w) / CGFloat(width), height: 14 / CGFloat(height))
            lines.append(.init(text: text, normalizedBox: box, confidence: 1))
        }
        for (r, row) in rows.enumerated() {
            for (c, text) in row.enumerated() where !text.isEmpty {
                let right = r == 0 && c == 2 ? xs[4] : xs[c + 1]
                let bottom = r == 1 && c == 0 ? ys[3] : ys[r + 1]
                let mid = (ys[r] + bottom) / 2
                if layout == .crossingText && r == 3 && c == 1 {
                    add(text, xs[c] - 36, mid, 60)
                    continue
                }
                let parts = text.split(separator: "\n")
                for (i, part) in parts.enumerated() {
                    add(String(part), xs[c] + 16, mid + 24 * i - 12 * (parts.count - 1), right - xs[c] - 32)
                }
            }
        }
        if layout == .outsideText { add("Title", 100, 10, 80) }
        if layout == .duplicateReading { lines.append(try XCTUnwrap(lines.first)) }
        let image = try XCTUnwrap(context.makeImage())
        return ScreenshotTableRecognizer.closedGridTable(image: image, lines: Array(lines.reversed()))
    }

    func testClosedGridPreservesEmptyHeaderAndBothMergeDirections() throws {
        let result = try XCTUnwrap(recover(.closed))
        XCTAssertTrue(result.hasValidSpans)
        XCTAssertEqual(result.rows, rows)
        XCTAssertEqual(Set(result.spans), [
            .init(row: 0, column: 2, rowCount: 1, columnCount: 2),
            .init(row: 1, column: 0, rowCount: 2, columnCount: 1)
        ])
        XCTAssertNotNil(result.cellRects[0][0])
        XCTAssertNil(result.cellRects[0][3])
        XCTAssertNil(result.cellRects[2][0])
        XCTAssertEqual(try XCTUnwrap(result.cellRects[1][0]).height, 0.45, accuracy: 0.01)
    }

    func testRejectsIncompleteRulesAndUnaccountedText() throws {
        for layout in Layout.allCases where layout != .closed {
            XCTAssertNil(try recover(layout), "\(layout)")
        }
    }
}
