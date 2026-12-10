import XCTest
@testable import TranslateHUD

final class CodeSnippetExplanationTests: XCTestCase {
    // MARK: - CodeSnippetDetector

    func testDetectsStandaloneUnfencedMultiLineCode() {
        let swiftCode = """
        func fetchUser(id: String) async throws -> User {
            let url = URL(string: "https://api.example.com/users/\\(id)")!
            let (data, _) = try await URLSession.shared.data(from: url)
            return try JSONDecoder().decode(User.self, from: data)
        }
        """
        XCTAssertTrue(CodeSnippetDetector.isStandaloneCode(swiftCode))

        let pythonCode = """
        def deduplicate(items):
            seen = set()
            return [x for x in items if not (x in seen or seen.add(x))]
        """
        XCTAssertTrue(CodeSnippetDetector.isStandaloneCode(pythonCode))

        let jsCode = """
        const res = await fetch('/api/jobs');
        const data = await res.json();
        console.log(data.length);
        """
        XCTAssertTrue(CodeSnippetDetector.isStandaloneCode(jsCode))

        let sqlCode = """
        SELECT id, email
        FROM users
        WHERE active = 1;
        """
        XCTAssertTrue(CodeSnippetDetector.isStandaloneCode(sqlCode))
    }

    func testRejectsNonCodeSelectionsConservatively() {
        let nonCodeSamples = [
            "Stripe",
            "git status",
            "`archive-assistant`",
            "https://github.com/jisi71/TranslateHUD",
            "https://example.com/a\nhttps://example.com/b",
            "/usr/local/bin/tool\n/etc/hosts",
            "dev@example.com\nops@example.com",
            "Call fetchUser() to load the current profile.\nThen render the result in the panel.",
            "This is a long English sentence that was\nbroken in the middle by a narrow column so the\ntranslator used to see three broken lines.",
            "Dear Sir,\n\nI hope you are well.\n\nBest regards,\nYahao",
            "# Heading\n- First item\n- Second item",
            "| Name | Value |\n| --- | --- |\n| PageHeader | 1 |"
        ]
        for sample in nonCodeSamples {
            XCTAssertFalse(CodeSnippetDetector.isStandaloneCode(sample), "Should not classify as code: \(sample)")
        }
    }

    func testFenceLanguageRulesRespectPlainTextExclusions() {
        XCTAssertTrue(CodeSnippetDetector.shouldExplainFence(language: "Swift", body: "func hello() {\n    print(\"Hi\")\n}"))
        XCTAssertTrue(CodeSnippetDetector.shouldExplainFence(language: "", body: "const x = 1;\nconsole.log(x);"))
        XCTAssertFalse(CodeSnippetDetector.shouldExplainFence(language: "Plain Text", body: "plain fence\nline two"))
        XCTAssertFalse(CodeSnippetDetector.shouldExplainFence(language: "text", body: "func hello() {}"))
        XCTAssertFalse(CodeSnippetDetector.shouldExplainFence(language: "markdown", body: "# Title\nBody"))
        XCTAssertFalse(CodeSnippetDetector.shouldExplainFence(language: "", body: "This is just ordinary prose inside a fence."))
    }

    // MARK: - SelectionFormatPipeline & FormatPreservingTranslator

    func testStandaloneUnfencedCodeBypassesSmartPurifyAndPreservesIndentation() {
        let code = "func greet(name: String) {\n    let msg = \"Hi \" + name\n    print(msg)\n}"
        let prepared = SelectionFormatPipeline.prepare(code, options: .init(smartPurify: true, preserveMarkdown: true))
        XCTAssertTrue(prepared.isStandaloneCodeExplanation)
        XCTAssertTrue(prepared.segmentsToTranslate.isEmpty)
        XCTAssertEqual(prepared.codeBlocksToExplain.count, 1)
        XCTAssertEqual(prepared.codeBlocksToExplain[0].code, code)
        XCTAssertTrue(PasteboardContentClassifier.acceptsPasteboardFallbackAfterConfirmedEmptyAX(code))
    }

    func testStandaloneCodeStreamsViaExplainCodeWithoutLineAlignmentFallback() async throws {
        let code = "func greet(name: String) {\n    let msg = \"Hi \" + name\n    print(msg)\n}"
        let prepared = SelectionFormatPipeline.prepare(code)
        let spy = SpyCodeTranslator(
            proseOutput: { "译:\($0)" },
            codeExplanation: { _, _ in "该函数接收一个名字参数，拼接问候语并打印到控制台。" }
        )
        let translator = FormatPreservingTranslator(base: spy, prepared: prepared)
        XCTAssertFalse(translator.expectsLineAlignment)
        XCTAssertFalse(translator.allowsAutomaticLineFallback)

        var output = ""
        for try await event in translator.translateStreaming(prepared.streamingSourceText, to: .chinese, context: nil) {
            if case .delta(let value) = event { output = value }
        }
        XCTAssertEqual(output, "该函数接收一个名字参数，拼接问候语并打印到控制台。")
        let stats = await spy.counts()
        XCTAssertEqual(stats.explainCalls, 1)
        XCTAssertEqual(stats.translateCalls, 0)
    }

    func testMixedProseAndFencedCodeTranslatesProseAndExplainsCodeBlock() async throws {
        let source = """
        Before the snippet:

        ```swift
        func greet(name: String) {
            print("Hello, \\(name)")
        }
        ```

        After the snippet.
        """
        let prepared = SelectionFormatPipeline.prepare(source)
        XCTAssertFalse(prepared.isStandaloneCodeExplanation)
        XCTAssertEqual(prepared.segmentsToTranslate, ["Before the snippet:", "After the snippet."])
        XCTAssertEqual(prepared.codeBlocksToExplain.count, 1)
        XCTAssertEqual(prepared.codeBlocksToExplain[0].language, "swift")

        let spy = SpyCodeTranslator(
            proseOutput: { segment in
                segment == "Before the snippet:" ? "代码片段之前：" : "代码片段之后。"
            },
            codeExplanation: { _, hint in
                XCTAssertEqual(hint, "swift")
                return "定义一个 greet 函数，接收姓名并打印问候语。"
            }
        )
        let translator = FormatPreservingTranslator(base: spy, prepared: prepared)
        let results = try await translator.translate([source], to: .chinese, context: nil)
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0], "代码片段之前：\n\n定义一个 greet 函数，接收姓名并打印问候语。\n\n代码片段之后。")
        XCTAssertFalse(results[0].contains("```"))
    }

    func testMixedProseQCStillRejectsEchoedProseWhenCodeBlockIsExplained() async {
        let source = """
        This ordinary English sentence must still be translated.

        ```python
        def add(a, b):
            return a + b
        ```
        """
        let prepared = SelectionFormatPipeline.prepare(source)
        let spy = SpyCodeTranslator(
            proseOutput: { $0 }, // Echoes ordinary English prose unchanged!
            codeExplanation: { _, _ in "定义 add 函数，返回两个参数相加的结果。" }
        )
        let translator = FormatPreservingTranslator(base: spy, prepared: prepared)
        do {
            _ = try await translator.translate([source], to: .chinese, context: nil)
            XCTFail("Expected prose QC to reject echoed English prose")
        } catch let error as TranslationError {
            if case .qualityFailures(let failures) = error {
                XCTAssertTrue(failures.contains(.echoedInput), "\(failures)")
            } else {
                XCTFail("Unexpected TranslationError: \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - TranslationValidator.validateCodeExplanation

    func testCodeExplanationValidatorAllowsReferencedIdentifiersAndRejectsBadOutputs() {
        let code = "let (data, _) = try await URLSession.shared.data(from: url)"
        XCTAssertTrue(
            TranslationValidator.validateCodeExplanation(
                input: code,
                output: "使用 URLSession.shared 异步请求指定 url 的网络数据并解包返回内容。",
                target: .chinese
            ).isEmpty
        )
        XCTAssertEqual(
            TranslationValidator.validateCodeExplanation(input: code, output: "   ", target: .chinese),
            [.emptyOutput]
        )
        XCTAssertTrue(
            TranslationValidator.validateCodeExplanation(input: code, output: code, target: .chinese)
                .contains(.echoedInput)
        )
        XCTAssertTrue(
            TranslationValidator.validateCodeExplanation(
                input: code,
                output: "```swift\n使用 URLSession 请求数据\n```",
                target: .chinese
            ).contains(.codeFenceWrapped)
        )
        XCTAssertTrue(
            TranslationValidator.validateCodeExplanation(
                input: code,
                output: "Fetches data from the given URL asynchronously using URLSession.",
                target: .chinese
            ).contains(.missingTargetLanguageContent)
        )
    }
}

private actor SpyCodeTranslator: Translator {
    let proseOutput: @Sendable (String) -> String
    let codeExplanation: @Sendable (String, String?) -> String
    private var translateCalls = 0
    private var explainCalls = 0

    init(
        proseOutput: @escaping @Sendable (String) -> String,
        codeExplanation: @escaping @Sendable (String, String?) -> String
    ) {
        self.proseOutput = proseOutput
        self.codeExplanation = codeExplanation
    }

    func counts() -> (translateCalls: Int, explainCalls: Int) {
        (translateCalls, explainCalls)
    }

    func translate(
        _ texts: [String],
        to target: TargetLanguage,
        context: SelectionFetcher.TextContext?
    ) async throws -> [String] {
        _ = (target, context)
        translateCalls += 1
        return texts.map(proseOutput)
    }

    func explainCode(
        _ code: String,
        languageHint: String?,
        to target: TargetLanguage,
        context: SelectionFetcher.TextContext?
    ) async throws -> String {
        _ = (target, context)
        explainCalls += 1
        return codeExplanation(code, languageHint)
    }
}
