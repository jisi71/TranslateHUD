import XCTest
import CoreGraphics
@testable import TranslateHUD

final class ScreenshotProseColumnTests: XCTestCase {
    typealias Line = OCRService.Line
    private func line(_ text: String, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat = 0.39) -> Line {
        Line(text: text, normalizedBox: CGRect(x: x, y: y, width: width, height: 0.05), confidence: 1)
    }

    private func image(rule: Bool = false, illustration: Bool = false) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: 750, height: 520, bitsPerComponent: 8,
            bytesPerRow: 750, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 750, height: 520))
        if illustration {
            context.setFillColor(gray: 0.2, alpha: 1)
            context.fill(CGRect(x: 38, y: 330, width: 210, height: 126))
        }
        if rule {
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 265, width: 750, height: 4))
        }
        return try XCTUnwrap(context.makeImage())
    }

    private func prose() -> [Line] {
        let a = ["The trail along the river", "continues below the bridge", "before reaching the village."]
        let b = ["A second footpath begins", "at the northern boundary", "and follows a narrow ridge."]
        return a.indices.flatMap { i in
            [line(a[i], 0.05, 0.7 - CGFloat(i) * 0.064), line(b[i], 0.53, 0.7 - CGFloat(i) * 0.064)]
        }
    }

    func testRespectGutterAndKeepFullWidthTitle() async throws {
        let img = try image()
        let rows = [line("Planning a walk in the valley", 0.05, 0.9, 0.85)] + prose()
        let columns = try XCTUnwrap(ScreenshotProseColumns.detect(rows, image: img))
        let result = await columns.paragraphs(image: img)
        XCTAssertEqual(result, ["Planning a walk in the valley",
                                 "The trail along the river continues below the bridge before reaching the village.",
                                 "A second footpath begins at the northern boundary and follows a narrow ridge."])
        XCTAssertNil(ScreenshotProseColumns.detect(rows, image: try image(rule: true)))
    }

    func testStaggeredCardsAndAlignedCellsAreNotTwoColumns() throws {
        let img = try image()
        let separated = prose().map { row in
            line(row.text, row.normalizedBox.minX, row.normalizedBox.minY - (row.normalizedBox.minX < 0.5 ? 0.45 : 0))
        }
        XCTAssertNil(ScreenshotProseColumns.detect(separated, image: img))
        XCTAssertNil(ScreenshotReadingOrder.detect(separated))
        let cells = prose().map { row in
            line("请确认每一笔订单对应的收货地址。",row.normalizedBox.minX,row.normalizedBox.minY)
        }
        XCTAssertNil(ScreenshotProseColumns.detect(cells, image: img))
    }

    func testTwoLongCaptionLinesNeedInkAboveWhenOtherLaneEndsHigher() throws {
        let rows = [
            line("The points on the lower curve", 0.04, 0.20),
            line("are samples from the first", 0.04, 0.13),
            line("week.", 0.04, 0.06, 0.08)
        ] + prose().filter { $0.normalizedBox.minX > 0.50 }
        XCTAssertNil(ScreenshotProseColumns.detect(rows, image: try image()))
        let columns = try XCTUnwrap(ScreenshotProseColumns.detect(rows, image: try image(illustration: true)))
        XCTAssertEqual(columns.left.count, 3)
        XCTAssertEqual(columns.right.count, 3)
    }

    func testPrefixRepairRequiresMatchingLineAndNeverChangesTheTail() {
        let text = "ignal levels in a narrow band"
        let original = line(text, 0.06, 0.75)
        func read(_ text: String, y: CGFloat = 0.75) -> Line {
            ScreenshotProseColumns.restoringPrefix(original, from: line(text, 0.04, y, 0.42))
        }
        let corrected = read("S" + text)
        XCTAssertEqual(corrected.text, "Signal levels in a narrow band")
        XCTAssertEqual(corrected.normalizedBox.maxX, original.normalizedBox.maxX, accuracy: 0.0001)
        XCTAssertEqual(read("S" + text, y: 0.5).text, text)
        XCTAssertEqual(read("S" + text + " extra text").text, text)
        XCTAssertEqual(read("S" + String(text.prefix(14))).text, text)
        XCTAssertEqual(read("Signal levels in a narrow zone").text, text)
        XCTAssertEqual(read("5" + text).text, text)
    }

    func testWrapPreservesTechnicalBoundariesAndNumberedLists() {
        XCTAssertEqual(ScreenshotPlainText.joinWrapped("The host is https://co-", "operate.example"), "The host is https://co-operate.example")
        XCTAssertEqual(ScreenshotPlainText.joinWrapped("Use --long-", "option"), "Use --long-option")
        XCTAssertEqual(ScreenshotPlainText.joinWrapped("a data\u{00ad}", "base"), "a database")
        let rows = [line("1、预览当前所有设备生成的草稿。",0.05,0.75),
                    line("2、打开编辑器并检查格式。",0.05,0.68),
                    line("3、将结果导出。",0.05,0.61)]
        XCTAssertEqual(ScreenshotPlainText.plan(from: rows).sourceTexts, rows.map(\.text))
    }
}
