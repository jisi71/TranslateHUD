import XCTest
@testable import TranslateHUD

final class ScreenshotReadingOrderTests: XCTestCase {
    private func line(_ text: String, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> OCRService.Line {
        .init(text: text, normalizedBox: CGRect(x: x, y: y, width: width, height: height), confidence: 1)
    }

    func testContinuousProseFollowsColumnsButAlignedDataDoesNot() {
        let left = ["Water flows down the slope", "until the retaining wall", "redirects it into the lake."]
        let right = ["Other areas of this park", "remain open to visitors", "during the winter season."]
        var lines: [OCRService.Line] = []
        var data: [OCRService.Line] = []
        for i in 0..<3 {
            let y = 0.8 - CGFloat(i) * 0.2
            lines += [line(left[i], 0.01, y, 0.39, 0.1), line(right[i], 0.54, y, 0.41, 0.1)]
            data += [line("Area", 0.01, y, 0.12, 0.1), line("500", 0.54, y, 0.2, 0.1)]
        }
        XCTAssertEqual(ScreenshotReadingOrder.detect(lines)?.paragraphs,
                       [left.joined(separator: " "), right.joined(separator: " ")])
        XCTAssertNil(ScreenshotReadingOrder.detect(data))
    }

    func testValuesStayWithTheirOwnLabelsAndCommonSizedCellsAreNotCards() {
        func input(_ height: CGFloat) -> [OCRService.Line] {
            [line("Visits", 0.02, 0.8, 0.15, 0.08), line("Leads", 0.55, 0.8, 0.16, 0.08),
             line("715", 0.02, 0.43, 0.13, height), line("59", 0.55, 0.43, 0.12, height),
             line("+9% monthly", 0.02, 0.17, 0.2, 0.08), line("-3% weekly", 0.55, 0.17, 0.2, 0.08)]
        }
        XCTAssertEqual(ScreenshotReadingOrder.detect(input(0.2))?.paragraphs, ["Visits: 715 — +9% monthly", "Leads: 59 — -3% weekly"])
        XCTAssertNil(ScreenshotReadingOrder.detect(input(0.08)))
    }

    func testOverlappingSkewedLinesRetainTheShortLastClause() {
        let lines = [
            line("Please attach", 0.05, 0.55, 0.8, 0.4), line("all records", 0.05, 0.43, 0.8, 0.4),
            line("approved by", 0.05, 0.31, 0.8, 0.4), line("Friday.", 0.05, 0.38, 0.24, 0.14)
        ]
        XCTAssertEqual(ScreenshotReadingOrder.detect(lines)?.paragraphs, ["Please attach all records approved by Friday."])
    }

    func testGutterRequiresRealCodeAndMonotonicLineNumbers() {
        func listing(_ values: [String], _ numbers: [Int]) -> [OCRService.Line] {
            var lines = [OCRService.Line]()
            for i in values.indices {
                let y = 0.8 - CGFloat(i) * 0.2
                lines.append(line(String(numbers[i]), 0.01, y, 0.04, 0.08))
                lines.append(line(values[i], i == 1 ? 0.22 : 0.14, y, 0.5, 0.08))
            }
            return lines
        }
        let code = ["func square(_ n: Int) -> Int {", "return n * n", "}"]
        let plan = ScreenshotReadingOrder.detect(listing(code, [14, 15, 16]))
        XCTAssertEqual(plan?.code, true)
        XCTAssertEqual(plan?.paragraphs[1], "    return n * n")
        XCTAssertNil(ScreenshotReadingOrder.detect(listing(code, [14, 12, 16])))
        XCTAssertNil(ScreenshotReadingOrder.detect(listing(["Pears", "Bananas", "Oranges"], [1, 2, 3])))
    }
}

extension ScreenshotReadingOrderTests {
    func testOnlyCorroboratedCallsCanChange() {
        let original = ScreenshotReadingOrder.Reading(paragraphs: ["def transform(cb):", "    return ob()"], code: true)
        let verified = ScreenshotReadingOrder.corroborated(original, candidates: ["def transform(cb):", "return cb()"])
        XCTAssertEqual(verified.paragraphs.last, "    return cb()")
        for candidates in [["def transform(cb):", "return ab()"], ["return cb()"], ["def transform(cb):", "return cb"]] {
            XCTAssertEqual(ScreenshotReadingOrder.corroborated(original, candidates: candidates).paragraphs, original.paragraphs)
        }
        let ambiguous = ScreenshotReadingOrder.Reading(paragraphs: ["def transform(cb, ob):", "    return ob()"], code: true)
        XCTAssertEqual(ScreenshotReadingOrder.corroborated(ambiguous, candidates: ["def transform(cb, ob):", "return cb()"]).paragraphs, ambiguous.paragraphs)
    }
}
