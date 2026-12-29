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
        XCTAssertEqual(
            results[0],
            """
            代码片段之前：

            ```swift
            func greet(name: String) {
                print("Hello, \\(name)")
            }
            ```

            定义一个 greet 函数，接收姓名并打印问候语。

            代码片段之后。
            """
        )
        XCTAssertTrue(results[0].contains("```swift"))
        XCTAssertTrue(results[0].contains("func greet(name: String)"))
        let fenceEnd = results[0].range(of: "```\n\n定义一个 greet")
        XCTAssertNotNil(fenceEnd, "作用说明应写在原代码块下面")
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

    /// 用户举例的多行 `validate` 走作用说明；单独品牌名和普通句子仍走翻译。
    /// 翻译器用替身，不请求模型。
    func testValidateSnippetIsExplainedWhileBrandAndSentenceStayTranslated() async throws {
        let code = """
        static func validate(input: String, output: String, target: TargetLanguage, observe: ...) -> [Failure] {
            let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? [.emptyOutput] : []
        }
        """
        let explanation = "检查输入和输出是否符合目标语言的质量规则，并返回发现的问题列表。"
        let brand = "Stripe"
        let brandResult = "Stripe - 一家做在线支付的公司"
        let sentence = "Please restart the service before the next release."
        let sentenceResult = "请在下次发布前重启这项服务。"

        XCTAssertTrue(CodeSnippetDetector.isStandaloneCode(code))
        XCTAssertFalse(CodeSnippetDetector.isStandaloneCode(brand), "a standalone brand name is not code")
        XCTAssertFalse(CodeSnippetDetector.isStandaloneCode(sentence))
        XCTAssertFalse(
            CodeSnippetDetector.isStandaloneCode(
                "static func validate(input: String, output: String, target: TargetLanguage) -> [Failure] { }"
            ),
            "a single code-like line stays on translation so a lone name cannot be pulled into code explanation"
        )

        let spy = SpyCodeTranslator(
            proseOutput: { text in
                if text == brand { return brandResult }
                if text == sentence { return sentenceResult }
                return "unexpected prose: \(text)"
            },
            codeExplanation: { received, hint in
                XCTAssertEqual(received, code)
                XCTAssertNil(hint)
                return explanation
            }
        )

        let codePrepared = SelectionFormatPipeline.prepare(code)
        XCTAssertTrue(codePrepared.isStandaloneCodeExplanation)
        XCTAssertTrue(codePrepared.segmentsToTranslate.isEmpty)
        var codeOutput = ""
        for try await event in FormatPreservingTranslator(base: spy, prepared: codePrepared)
            .translateStreaming(code, to: .chinese, context: nil) {
            if case .delta(let value) = event { codeOutput = value }
        }
        XCTAssertEqual(codeOutput, explanation)
        XCTAssertTrue(
            TranslationValidator.validateCodeExplanation(input: code, output: explanation, target: .chinese).isEmpty
        )
        XCTAssertTrue(
            TranslationValidator.validateCodeExplanation(input: code, output: code, target: .chinese)
                .contains(.echoedInput)
        )

        let brandPrepared = SelectionFormatPipeline.prepare(brand)
        XCTAssertFalse(brandPrepared.isStandaloneCodeExplanation)
        XCTAssertTrue(brandPrepared.codeBlocksToExplain.isEmpty)
        XCTAssertEqual(brandPrepared.segmentsToTranslate, [brand])
        var brandOutput = ""
        for try await event in FormatPreservingTranslator(base: spy, prepared: brandPrepared)
            .translateStreaming(brand, to: .chinese, context: nil) {
            if case .delta(let value) = event { brandOutput = value }
        }
        XCTAssertEqual(brandOutput, brandResult)
        XCTAssertTrue(TranslationValidator.validate(input: brand, output: brandResult, target: .chinese).isEmpty)
        XCTAssertFalse(TranslationValidator.validate(input: brand, output: brand, target: .chinese).isEmpty)

        let sentencePrepared = SelectionFormatPipeline.prepare(sentence)
        XCTAssertFalse(sentencePrepared.isStandaloneCodeExplanation)
        XCTAssertTrue(sentencePrepared.codeBlocksToExplain.isEmpty)
        XCTAssertEqual(sentencePrepared.segmentsToTranslate, [sentence])
        var sentenceOutput = ""
        for try await event in FormatPreservingTranslator(base: spy, prepared: sentencePrepared)
            .translateStreaming(sentence, to: .chinese, context: nil) {
            if case .delta(let value) = event { sentenceOutput = value }
        }
        XCTAssertEqual(sentenceOutput, sentenceResult)
        XCTAssertTrue(
            TranslationValidator.validate(input: sentence, output: sentenceResult, target: .chinese).isEmpty
        )

        let translatePrompt = OpenAICompatibleTranslator.streamSystemPrompt(target: .chinese, strict: false)
        XCTAssertTrue(translatePrompt.contains("原名 - 一句简明介绍"))
        XCTAssertTrue(translatePrompt.contains("`London` → `伦敦`"))
        XCTAssertTrue(translatePrompt.contains("`Musk` → `马斯克`"))
        XCTAssertTrue(translatePrompt.contains("Ordinary words, phrases, sentences"))
        XCTAssertTrue(translatePrompt.contains("medical terms, drug names, or abbreviations"))
        XCTAssertFalse(translatePrompt.contains("Do NOT translate the code word-for-word"))

        let explainPrompt = OpenAICompatibleTranslator.codeExplainSystemPrompt(
            target: .chinese,
            strict: false,
            languageHint: "Swift"
        )
        XCTAssertTrue(explainPrompt.hasPrefix("Explain what the following code does"))
        XCTAssertTrue(explainPrompt.contains("Do NOT translate the code word-for-word or line-by-line"))
        XCTAssertTrue(explainPrompt.contains("Do NOT echo the original code back verbatim"))
        XCTAssertTrue(explainPrompt.contains("Code language hint: Swift."))
        XCTAssertFalse(explainPrompt.contains("Standalone name"))
        XCTAssertFalse(explainPrompt.contains("Stripe -"))

        let japaneseExplain = OpenAICompatibleTranslator.codeExplainSystemPrompt(
            target: .japanese,
            strict: true,
            languageHint: nil
        )
        XCTAssertFalse(japaneseExplain.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) })

        let context = SelectionFetcher.TextContext(before: "See the helper below.", after: "Call it after login.")
        let frame = try XCTUnwrap(TranslationContextPrompt.frame(marked: code, translating: code, context: context))
        let byokExplain = explainPrompt + frame.codeExplanationAddendum
        XCTAssertTrue(byokExplain.contains("Explain ONLY the code between"))
        XCTAssertTrue(byokExplain.contains("surrounding context and domain disambiguation"))
        XCTAssertFalse(byokExplain.contains("Translate ONLY the exact characters"))
        XCTAssertFalse(frame.codeExplanationAddendum.contains("exact number of input lines"))
        XCTAssertTrue(frame.translationAddendum.contains("Translate ONLY the exact characters"))
        let byokTranslate = translatePrompt + frame.translationAddendum
        XCTAssertTrue(byokTranslate.contains("Translate ONLY the exact characters"))
        XCTAssertFalse(byokTranslate.contains("Explain ONLY the code between"))

        let stats = await spy.counts()
        XCTAssertEqual(stats.explainCalls, 1)
        XCTAssertEqual(stats.translateCalls, 2)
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

extension CodeSnippetExplanationTests {
    func testSyntaxRoutingBeforeJoiningProse() {
        for (input, hint) in [
            ("sudo rsync -av --delete ./src/ /mnt/snapshot/", "shell"),
            ("printf '%s' foo | wc -c", "shell"),
            (#"^[A-F0-9]{8}:[a-z]+$"#, "regex"),
            ("FROM busybox\nWORKDIR /tmp\nCOPY . .", "dockerfile"),
            ("--- a/old\n+++ b/new\n@@ -1 +1 @@\n-x\n+y", "diff")
        ] {
            let plan = SelectionFormatPipeline.prepare(input)
            XCTAssertTrue(plan.isStandaloneCodeExplanation)
            XCTAssertEqual(plan.codeBlocksToExplain.first?.language, hint)
            XCTAssertEqual(plan.codeBlocksToExplain.first?.code, input)
        }
        for text in ["Find the report in /tmp.", "Read --help for details.", "git status",
                     "Contact us at help@example.com", "From the team\nRun your own business", "/users/2020/"] {
            XCTAssertFalse(CodeSnippetDetector.isStandaloneCode(text), text)
        }
    }
}
