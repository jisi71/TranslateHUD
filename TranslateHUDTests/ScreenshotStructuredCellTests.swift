import XCTest
@testable import TranslateHUD

final class ScreenshotStructuredCellTests: XCTestCase {
    func testMalformedObjectRequiresIndependentValidReading() {
        let malformed = #"("route": ["west", "east"]}"#
        let correct = #"{"route":["west","east"]}"#
        XCTAssertEqual(ScreenshotStructuredCell.verified(malformed, reading: correct), #"{"route": ["west", "east"]}"#)
        XCTAssertEqual(ScreenshotStructuredCell.verified(malformed, reading: #"{"route":["West","east"]}"#), malformed)
        XCTAssertEqual(ScreenshotStructuredCell.verified(malformed, reading: #"{"route":["west","east")}"#), malformed)
        XCTAssertFalse(ScreenshotStructuredCell.needsCheck(correct))
        XCTAssertFalse(ScreenshotStructuredCell.needsCheck("Delivery (45 days)"))
    }

    func testDoesNotChangeNumbersOrGuessMissingCharacters() {
        let valid = #"{"val":150}"#
        for input in [#"("val":158}"#, #""val":150}"#, #"9"val":150}"#] {
            XCTAssertEqual(ScreenshotStructuredCell.verified(input, reading: valid), input)
        }
    }
}
