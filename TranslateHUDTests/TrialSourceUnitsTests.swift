import XCTest
@testable import TranslateHUD

/// Keep these cases aligned with backend/test/sourceUnits.test.js.
final class TrialSourceUnitsTests: XCTestCase {
    func testChineseCharactersCountOneEachIncludingTheCap() {
        XCTAssertEqual(TrialSourceUnits.count("你好"), 2)
        XCTAssertEqual(TrialSourceUnits.count(String(repeating: "字", count: 1000)), 1000)
        XCTAssertEqual(TrialSourceUnits.count(String(repeating: "字", count: 1001)), 1001)
        XCTAssertEqual(TrialSourceUnits.count("字\n字"), 2)
        XCTAssertEqual(TrialSourceUnits.count("你好，世界！"), 4)
    }

    func testAboutTwoHundredEnglishWordsStayUnderTheLimit() {
        let twoHundred = Array(repeating: "translation", count: 200).joined(separator: " ")
        XCTAssertGreaterThan(twoHundred.count, 1000)
        XCTAssertEqual(TrialSourceUnits.count(twoHundred), 200)
        XCTAssertEqual(TranslationRoute.gate(sample(twoHundred)), .allowTrial)

        let oneThousand = Array(repeating: "word", count: 1000).joined(separator: " ")
        XCTAssertEqual(TrialSourceUnits.count(oneThousand), 1000)
        XCTAssertEqual(TranslationRoute.gate(sample(oneThousand)), .allowTrial)

        let oneThousandOne = Array(repeating: "word", count: 1001).joined(separator: " ")
        XCTAssertEqual(TrialSourceUnits.count(oneThousandOne), 1001)
        guard case .block(let title, let message) = TranslationRoute.gate(sample(oneThousandOne)) else {
            return XCTFail("expected the trial cap to block 1001 English words")
        }
        XCTAssertEqual(title, "超出单次翻译上限")
        XCTAssertEqual(message, TrialCopy.lengthLimit)
    }

    func testMixedChineseAndEnglishAddTogether() {
        XCTAssertEqual(TrialSourceUnits.count("你好 hello"), 3)
        let mixed = String(repeating: "字", count: 500) + " " + Array(repeating: "word", count: 500).joined(separator: " ")
        XCTAssertEqual(TrialSourceUnits.count(mixed), 1000)
        XCTAssertEqual(TranslationRoute.gate(sample(mixed)), .allowTrial)
        let over = String(repeating: "字", count: 500) + " " + Array(repeating: "word", count: 501).joined(separator: " ")
        XCTAssertEqual(TrialSourceUnits.count(over), 1001)
        guard case .block = TranslationRoute.gate(sample(over)) else {
            return XCTFail("expected mixed text over 1000 units to be blocked")
        }
        XCTAssertEqual(TrialSourceUnits.count("第1章"), 3)
    }

    func testEnglishWordsKeepInternalApostrophesAndHyphens() {
        XCTAssertEqual(TrialSourceUnits.count("don't"), 1)
        XCTAssertEqual(TrialSourceUnits.count("don’t"), 1)
        XCTAssertEqual(TrialSourceUnits.count("well-known"), 1)
        XCTAssertEqual(TrialSourceUnits.count("COVID-19"), 1)
        XCTAssertEqual(TrialSourceUnits.count("mother-in-law"), 1)
        XCTAssertEqual(TrialSourceUnits.count("café"), 1)
        XCTAssertEqual(TrialSourceUnits.count("cafe\u{0301}"), 1)
        XCTAssertEqual(TrialSourceUnits.count("2024"), 1)
        XCTAssertEqual(TrialSourceUnits.count("Hello, world!"), 2)
        XCTAssertEqual(TrialSourceUnits.count("3.14"), 2)
        XCTAssertEqual(TrialSourceUnits.count("1,000"), 2)
        XCTAssertEqual(TrialSourceUnits.count("foo_bar"), 2)
        XCTAssertEqual(TrialSourceUnits.count("-hello"), 1)
        XCTAssertEqual(TrialSourceUnits.count("---"), 0)
        XCTAssertEqual(TrialSourceUnits.count("'"), 0)
    }

    func testJapaneseKoreanAndOtherLettersCountPerCharacter() {
        XCTAssertEqual(TrialSourceUnits.count("こんにちは"), 5)
        XCTAssertEqual(TrialSourceUnits.count("コーヒー"), 4)
        XCTAssertEqual(TrialSourceUnits.count("한글"), 2)
        XCTAssertEqual(TrialSourceUnits.count("Привет"), 6)
        XCTAssertEqual(TrialSourceUnits.count("👍"), 1)
        XCTAssertEqual(TrialSourceUnits.count("👨‍👩‍👧‍👦"), 1)
        XCTAssertEqual(TrialSourceUnits.count("你好👍"), 3)
    }

    func testScriptBoundariesForEnglishChineseJapaneseAndKorean() {
        XCTAssertEqual(TrialSourceUnits.count("hello"), 1)
        XCTAssertEqual(TrialSourceUnits.count("Hello World"), 2)
        XCTAssertEqual(TrialSourceUnits.count("ＡＢＣ"), 1)
        XCTAssertEqual(TrialSourceUnits.count("café latte"), 2)
        XCTAssertEqual(TrialSourceUnits.count("日本語"), 3)
        XCTAssertEqual(TrialSourceUnits.count("日本語です"), 5)
        XCTAssertEqual(TrialSourceUnits.count("カタカナ"), 4)
        XCTAssertEqual(TrialSourceUnits.count("ひらがな"), 4)
        XCTAssertEqual(TrialSourceUnits.count("ﾊﾝｶｸ"), 4)
        XCTAssertEqual(TrialSourceUnits.count("안녕하세요"), 5)
        XCTAssertEqual(TrialSourceUnits.count("ㄱㄴㄷ"), 3)
        XCTAssertEqual(TrialSourceUnits.count("한글ABC"), 3)
        XCTAssertEqual(TrialSourceUnits.count("Hello世界"), 3)
        XCTAssertEqual(TrialSourceUnits.count("中英mix测试"), 5)
        XCTAssertEqual(TrialSourceUnits.count("你好, hello!"), 3)
        XCTAssertEqual(TrialSourceUnits.count("see https://example.com"), 1)
        XCTAssertEqual(TrialSourceUnits.count("Visit www.example.com please"), 2)
        XCTAssertEqual(TrialSourceUnits.count("々"), 1)
        XCTAssertEqual(TrialSourceUnits.count("〇"), 1)
        XCTAssertEqual(TrialSourceUnits.count("〆"), 1)
        XCTAssertEqual(TrialSourceUnits.count("ー"), 1)
        XCTAssertEqual(TrialSourceUnits.count("𠀀"), 1)
        XCTAssertEqual(TrialSourceUnits.count("Ⅰ"), 0)
        XCTAssertEqual(TrialSourceUnits.count("𝐀"), 1)
    }

    func testMarkdownLinksAndBareURLsDoNotCountTheURL() {
        let long = String(repeating: "a", count: 4000)
        XCTAssertEqual(TrialSourceUnits.count("[visible text](https://example.com/\(long))"), 2)
        XCTAssertEqual(TrialSourceUnits.count("[说明](https://example.com/\(long) \"title\")"), 2)
        XCTAssertEqual(TrialSourceUnits.count("![示意图](https://cdn.example.com/\(long))"), 3)
        XCTAssertEqual(TrialSourceUnits.count("See https://example.com/\(long) now."), 2)
        XCTAssertEqual(TrialSourceUnits.count("Go <https://example.com/abc> now"), 2)
        XCTAssertEqual(TrialSourceUnits.count("Visit www.example.com/a/b/c please"), 2)
        XCTAssertEqual(TrialSourceUnits.count("详见https://example.com/\(long)"), 2)
        XCTAssertEqual(TrialSourceUnits.count(String(repeating: "字", count: 1000) + "[文档](https://example.com/\(long))"), 1002)
        XCTAssertEqual(TrialSourceUnits.count(String(repeating: "字", count: 998) + " [文档](https://example.com/\(long))"), 1000)
        XCTAssertEqual(TrialSourceUnits.count("See ⟦MD:link:0⟧ today"), 2)
        XCTAssertEqual(TrialSourceUnits.count(String(repeating: "⟦MD:link:12⟧", count: 400)), 0)
        let original = "See [docs](https://example.com/\(long)) today"
        XCTAssertLessThanOrEqual(TrialSourceUnits.count("See ⟦MD:link:0⟧ today"), TrialSourceUnits.count(original))
        XCTAssertEqual(TranslationRoute.gate(sample(original)), .allowTrial)
    }

    func testAURLOrPunctuationAloneIsEmpty() {
        XCTAssertEqual(TrialSourceUnits.count("https://example.com/" + String(repeating: "a", count: 2000)), 0)
        guard case .block(_, let message) = TranslationRoute.gate(sample("https://example.com/only")) else {
            return XCTFail("expected a URL-only selection to be empty")
        }
        XCTAssertEqual(message, TrialCopy.empty)
        guard case .block(_, let punctuation) = TranslationRoute.gate(sample("!!!")) else {
            return XCTFail("expected punctuation to be empty")
        }
        XCTAssertEqual(punctuation, TrialCopy.empty)
    }

    private func sample(_ source: String) -> TranslationRouteInput {
        TranslationRouteInput(
            hasOwnAPIKey: false,
            baseURL: "https://api.openai.com/v1",
            isLoggedIn: true,
            proxyBaseURL: "https://proxy.example/v1",
            balanceFen: 200,
            sourceText: source,
            inviteRedeemed: true
        )
    }
}
