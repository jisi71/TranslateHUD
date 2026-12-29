import XCTest
@testable import TranslateHUD

/// 划词保格式验收：假换行、Markdown 占位、开关。规则与 scripts/verify-selection-format-logic.py 对齐。
final class SelectionFormatPreserveTests: XCTestCase {
    func testE1EnglishSoftBreakMerged() {
        let prepared = SelectionFormatPipeline.prepare("The line was\nbroken in the middle.")
        XCTAssertEqual(prepared.workingText, "The line was broken in the middle.")
    }

    func testE2HyphenJoin() {
        let prepared = SelectionFormatPipeline.prepare("algo-\nrithm")
        XCTAssertEqual(prepared.workingText, "algorithm")
    }

    func testE3SentenceBoundaryKept() {
        let prepared = SelectionFormatPipeline.prepare("First.\nSecond.")
        XCTAssertEqual(prepared.workingText, "First.\nSecond.")
    }

    func testE4ChineseSoftBreakMerged() {
        let prepared = SelectionFormatPipeline.prepare("版心\n打断")
        XCTAssertEqual(prepared.workingText, "版心 打断")
    }

    func testE5ChineseSentenceBoundaryKept() {
        let prepared = SelectionFormatPipeline.prepare("第一句。\n第二句！")
        XCTAssertEqual(prepared.workingText, "第一句。\n第二句！")
    }

    func testE6ParagraphBlankLineKept() {
        let prepared = SelectionFormatPipeline.prepare("Dear Sir,\n\nI hope you are well.")
        XCTAssertEqual(prepared.workingText, "Dear Sir,\n\nI hope you are well.")
    }

    func testE7UnorderedListMarkersKept() {
        let source = "- alpha\n- beta\n- gamma"
        let prepared = SelectionFormatPipeline.prepare(source)
        let restored = prepared.restore(translatedSegments: prepared.segmentsToTranslate)
        XCTAssertEqual(restored, source)
    }

    func testE8HeadingKeptParagraphSoftMerged() {
        let prepared = SelectionFormatPipeline.prepare("## Title\nThis paragraph was\nbroken here.")
        XCTAssertEqual(prepared.workingText, "## Title\nThis paragraph was broken here.")
    }

    func testE9FencedCodeBodyIsTranslatedAndFencePreserved() {
        let source = "See:\n```\ncode_here()\n```\nDone."
        let prepared = SelectionFormatPipeline.prepare(source)
        XCTAssertTrue(prepared.segmentsToTranslate.contains("code_here()"))
        let translations = prepared.segmentsToTranslate.map { $0 == "code_here()" ? "代码()" : $0 }
        let restored = prepared.restore(translatedSegments: translations)
        XCTAssertTrue(restored.contains("```\n代码()\n```"))
        XCTAssertTrue(restored.contains("See:"))
        XCTAssertTrue(restored.contains("Done."))
    }

    func testE10LinkSyntaxPreserved() {
        let source = "Read the [docs](https://example.com/path) now"
        let prepared = SelectionFormatPipeline.prepare(source)
        let restored = prepared.restore(translatedSegments: prepared.segmentsToTranslate)
        XCTAssertTrue(restored.contains("[docs](https://example.com/path)"))
    }

    func testE11MixedLanguageSoftBreaks() {
        let prepared = SelectionFormatPipeline.prepare("中文软\n换行 and English\nsoft break")
        XCTAssertEqual(prepared.workingText, "中文软 换行 and English soft break")
    }

    func testE12PurifyOffKeepsNewlines() {
        let prepared = SelectionFormatPipeline.prepare(
            "The line was\nbroken in the middle.",
            options: SelectionFormatOptions(smartPurify: false, preserveMarkdown: true)
        )
        XCTAssertEqual(prepared.workingText, "The line was\nbroken in the middle.")
    }

    func testPrepareRestoreRoundTripIdentity() {
        let source = "Hello.\n\nWorld was\nsplit."
        let prepared = SelectionFormatPipeline.prepare(source)
        let restored = prepared.restore(translatedSegments: prepared.segmentsToTranslate)
        XCTAssertEqual(restored, "Hello.\n\nWorld was split.")
    }

    func testPrefixedFakeTranslationRestore() {
        let source = "## Title\nSoft\nbreak and [docs](https://example.com)."
        let prepared = SelectionFormatPipeline.prepare(source)
        let fake = prepared.segmentsToTranslate.map { "译:\($0)" }
        let restored = prepared.restore(translatedSegments: fake)
        // 行首 ## 由 bound 拼回；正文带译: 前缀
        XCTAssertTrue(restored.contains("## 译:Title"))
        XCTAssertTrue(restored.contains("[译:docs](https://example.com)"))
        XCTAssertTrue(restored.contains("译:"))
    }

    /// 标题与列表之间的空行，译后仍保留。
    func testBlankLineBetweenHeadingAndListPreservedAfterTranslate() {
        let source = "## Title\n\n- item1\n\n- item2"
        let prepared = SelectionFormatPipeline.prepare(source)
        let fake = prepared.segmentsToTranslate.map { "译:\($0)" }
        let restored = prepared.restore(translatedSegments: fake)
        XCTAssertEqual(restored, "## 译:Title\n\n- 译:item1\n\n- 译:item2")
    }

    /// 列表项之间的空行，译后仍保留。
    func testBlankLineBetweenListItemsPreservedAfterTranslate() {
        let source = "- alpha\n\n- beta\n\n- gamma"
        let prepared = SelectionFormatPipeline.prepare(source)
        let fake = prepared.segmentsToTranslate.map { "T:\($0)" }
        let restored = prepared.restore(translatedSegments: fake)
        XCTAssertEqual(restored, "- T:alpha\n\n- T:beta\n\n- T:gamma")
    }

    /// 围栏代码块后的空行不被围栏正则或软合并吃掉。
    func testBlankLineAfterFencePreserved() {
        let source = "Before\n\n```\ncode\n```\n\nAfter"
        let prepared = SelectionFormatPipeline.prepare(source)
        let restored = prepared.restore(translatedSegments: prepared.segmentsToTranslate)
        XCTAssertEqual(restored, source)
    }

    /// 只含空格的「空行」收成真正段落分隔，避免被软合并成空格。
    func testWhitespaceOnlyBlankBecomesParagraphBreak() {
        let prepared = SelectionFormatPipeline.prepare("Para one\n \nPara two")
        XCTAssertEqual(prepared.workingText, "Para one\n\nPara two")
    }

    /// 标题后空段再跟软换行段落：空行保留，段内软换行仍合并。
    func testHeadingBlankParagraphSoftMerge() {
        let prepared = SelectionFormatPipeline.prepare("## Title\n\nPara was\nsplit here.\n\n- item")
        XCTAssertEqual(prepared.workingText, "## Title\n\nPara was split here.\n\n- item")
    }

    /// Yahao 测试稿「一、标题层级」：标题行不得被假换行黏成一行；模型剥 # 后仍能还原行首。
    func testYahaoHeadingLevelsKeepNewlinesAndMarkers() {
        let source = "## 一、标题层级\n\n# 一级标题 H1\n## 二级标题 H2\n### 三级标题 H3\n#### 四级标题 H4\n##### 五级标题 H5\n###### 六级标题 H6\n\n正文普通段落：对照标题。"
        let prepared = SelectionFormatPipeline.prepare(source)
        XCTAssertTrue(prepared.workingText.contains("# 一级标题 H1\n## 二级标题 H2"))
        XCTAssertFalse(prepared.segmentsToTranslate.contains(where: { $0.hasPrefix("#") }))
        let restored = prepared.restore(translatedSegments: prepared.segmentsToTranslate)
        XCTAssertTrue(restored.contains("\n# 一级标题 H1\n"))
        XCTAssertTrue(restored.contains("\n## 二级标题 H2\n"))
        XCTAssertTrue(restored.contains("\n### 三级标题 H3\n"))
        XCTAssertFalse(restored.contains("H1##"))
        XCTAssertEqual(restored, source)
    }

    /// Yahao 测试稿「三、空行与段落」：段间空行译后仍在。
    func testYahaoBlankParagraphsKept() {
        let source = "第一段：假换行测试前先确认空行。\n\n第二段：上面这一行和本段之间应有一个空行；译完后空行应还在。\n\n第三段：下面列表前也应留空行。"
        let prepared = SelectionFormatPipeline.prepare(source)
        let fake = prepared.segmentsToTranslate.map { "译:\($0)" }
        let restored = prepared.restore(translatedSegments: fake)
        XCTAssertEqual(
            restored,
            "译:第一段：假换行测试前先确认空行。\n\n译:第二段：上面这一行和本段之间应有一个空行；译完后空行应还在。\n\n译:第三段：下面列表前也应留空行。"
        )
    }

    /// Yahao 测试稿「四、无序列表」：列表标记与项间空行、嵌套缩进保留。
    func testYahaoUnorderedListsKeepMarkersAndBlanks() {
        let source = "- 苹果\n- 香蕉\n- 樱桃\n\n带空行的列表：\n\n- 第一项\n\n- 第二项（与上一项之间有空行）\n\n- 第三项\n\n嵌套：\n\n- 外层 A\n  - 内层 A1\n  - 内层 A2\n- 外层 B\n  - 内层 B1"
        let prepared = SelectionFormatPipeline.prepare(source)
        let restored = prepared.restore(translatedSegments: prepared.segmentsToTranslate)
        XCTAssertEqual(restored, source)
        XCTAssertTrue(restored.contains("\n  - 内层 A1\n"))
        XCTAssertFalse(restored.contains("苹果- 香蕉"))
        XCTAssertFalse(restored.contains("苹果 - 香蕉"))
    }

    /// 模型译文不含 #/- 时，restore 仍要拼回行首骨架。
    func testStructureMarkersReattachedWhenModelStripsThem() {
        let source = "# Heading\n- item one\n- item two"
        let prepared = SelectionFormatPipeline.prepare(source)
        XCTAssertEqual(prepared.segmentsToTranslate, ["Heading", "item one", "item two"])
        let restored = prepared.restore(translatedSegments: ["标题", "第一项", "第二项"])
        XCTAssertEqual(restored, "# 标题\n- 第一项\n- 第二项")
    }
    /// 九、表格：竖线/分隔行保留，单元格进译段并可拼回译文。
    func testGFMTableCellsTranslateWhileKeepingPipes() {
        let source = """
        前说明

        | 功能 | 状态 | 备注 |
        | --- | --- | --- |
        | 假换行 | 待测 | PDF |
        | 空行 | 待测 | 段间 |

        后说明
        """
        let prepared = SelectionFormatPipeline.prepare(source)
        // 单元格正文要进译管线；整行带 `|` 的原文不应再被整表占位吃掉。
        for cell in ["功能", "状态", "备注", "假换行", "待测", "PDF", "空行", "段间"] {
            XCTAssertTrue(
                prepared.segmentsToTranslate.contains(cell),
                "missing cell \(cell) in \(prepared.segmentsToTranslate)"
            )
        }
        XCTAssertFalse(
            prepared.segmentsToTranslate.contains(where: { $0.contains("| 功能 |") }),
            "pipe row should be split into cells, got \(prepared.segmentsToTranslate)"
        )

        let fake = prepared.segmentsToTranslate.map { "译:\($0)" }
        let restored = prepared.restore(translatedSegments: fake)
        XCTAssertTrue(restored.contains("| 译:功能 | 译:状态 | 译:备注 |"), restored)
        XCTAssertTrue(restored.contains("| --- | --- | --- |"), restored)
        XCTAssertTrue(restored.contains("| 译:假换行 | 译:待测 | 译:PDF |"), restored)
        XCTAssertTrue(restored.contains("| 译:空行 | 译:待测 | 译:段间 |"), restored)
        XCTAssertTrue(restored.contains("译:前说明") || restored.contains("前说明"), restored)
        XCTAssertTrue(restored.contains("译:后说明") || restored.contains("后说明"), restored)

        // 结构仍能被弹窗表格检测吃到。
        let pieces = MarkdownDisplay.prosePieces(from: restored)
        XCTAssertTrue(pieces.contains(where: {
            if case .table(let rows) = $0 {
                return rows.count == 3
                    && rows[0] == ["译:功能", "译:状态", "译:备注"]
                    && rows[1] == ["译:假换行", "译:待测", "译:PDF"]
                    && rows[2] == ["译:空行", "译:待测", "译:段间"]
            }
            return false
        }), "\(pieces)")
    }

    /// 单元格里的行内代码按原文保留，代码中的竖线不能拆成新列。
    func testGFMTableCellInlineCodeStaysLiteralWithoutSplittingPipes() {
        let source = """
        | 名称 | 样例 |
        | --- | --- |
        | 命令 | `echo | wc` |
        """
        let prepared = SelectionFormatPipeline.prepare(source)
        XCTAssertTrue(prepared.segmentsToTranslate.contains("名称"), "\(prepared.segmentsToTranslate)")
        XCTAssertTrue(prepared.segmentsToTranslate.contains("样例"), "\(prepared.segmentsToTranslate)")
        XCTAssertTrue(prepared.segmentsToTranslate.contains("命令"), "\(prepared.segmentsToTranslate)")
        XCTAssertFalse(prepared.segmentsToTranslate.contains("echo | wc"))
        XCTAssertFalse(prepared.segmentsToTranslate.contains(where: { $0.contains("⟦MD:icode:") }))
        let translations = prepared.segmentsToTranslate
        let restored = prepared.restore(translatedSegments: translations)
        XCTAssertTrue(restored.contains("| --- | --- |"), restored)
        XCTAssertTrue(restored.contains("`echo | wc`"), restored)
        XCTAssertTrue(MarkdownDisplay.prosePieces(from: restored).contains(.table(rows: [
            ["名称", "样例"], ["命令", "`echo | wc`"]
        ])), restored)
    }

    func testInlineCodeAloneUsesCodeBodyAsStreamingInput() async throws {
        let prepared = SelectionFormatPipeline.prepare("`hello world`")
        XCTAssertEqual(prepared.segmentsToTranslate, ["hello world"])
        let translator = FormatPreservingTranslator(base: FormatTestTranslator(), prepared: prepared)
        var result = ""
        for try await event in translator.translateStreaming(prepared.streamingSourceText, to: .chinese, context: nil) {
            if case .delta(let value) = event { result = value }
        }
        XCTAssertEqual(result, "`译:hello world`")
    }

    func testInlineCodeInProseStaysLiteralWithSentenceContext() async throws {
        let source = "Run `hello world` now."
        let prepared = SelectionFormatPipeline.prepare(source)
        XCTAssertEqual(prepared.segmentsToTranslate, ["Run ⟦MD:icode:0⟧ now."])
        let translator = FormatPreservingTranslator(base: FormatTestTranslator(), prepared: prepared)
        let translated = try await translator.translate([source], to: .chinese, context: nil)
        XCTAssertEqual(translated, ["译:Run `hello world` now."])
    }

    func testHTMLClipboardCodeConvertsAndStaysLiteral() async throws {
        let html = "<p>Run <code>hello world</code> now.</p>"
        let markdown = try XCTUnwrap(HTMLToMarkdownConverter.convert(html))
        XCTAssertEqual(markdown, "Run `hello world` now.")
        let prepared = SelectionFormatPipeline.prepare(markdown)
        let translator = FormatPreservingTranslator(base: FormatTestTranslator(), prepared: prepared)
        let translated = try await translator.translate([markdown], to: .chinese, context: nil)
        XCTAssertEqual(translated, ["译:Run `hello world` now."])
    }

    func testFenceLanguageEmptyLinesAndIndentationArePreserved() {
        let source = "Before\n\n```Plain Text\n  hello world\n\n    second line\n```\n\nAfter"
        let prepared = SelectionFormatPipeline.prepare(source)
        XCTAssertTrue(prepared.segmentsToTranslate.contains("hello world"))
        XCTAssertTrue(prepared.segmentsToTranslate.contains("second line"))
        XCTAssertFalse(prepared.segmentsToTranslate.contains("Plain Text"))
        let translated = prepared.segmentsToTranslate.map { "译:\($0)" }
        XCTAssertEqual(prepared.restore(translatedSegments: translated),
                       "译:Before\n\n```Plain Text\n  译:hello world\n\n    译:second line\n```\n\n译:After")
    }

    func testUnclosedFenceBodyIsTranslatedWithoutInventingClosingFence() {
        let source = "```text\n  hello world\n\nnext line"
        let prepared = SelectionFormatPipeline.prepare(source)
        XCTAssertEqual(prepared.segmentsToTranslate, ["hello world", "next line"])
        XCTAssertEqual(prepared.restore(translatedSegments: ["你好", "下一行"]),
                       "```text\n  你好\n\n下一行")
    }

    func testMultipleBacktickDelimitersArePreserved() {
        let prepared = SelectionFormatPipeline.prepare("``hello ` world``")
        XCTAssertEqual(prepared.segmentsToTranslate, ["hello ` world"])
        XCTAssertEqual(prepared.restore(translatedSegments: ["你好 ` 世界"]), "``你好 ` 世界``")
    }

    func testBlankTableCellIsNotSentToTranslator() {
        let source = "| Name | Value |\n| --- | --- |\n| `hello` |  |"
        let prepared = SelectionFormatPipeline.prepare(source)
        XCTAssertFalse(prepared.segmentsToTranslate.contains(""))
        let translations = prepared.segmentsToTranslate.map { $0 == "hello" ? "你好" : $0 }
        XCTAssertTrue(prepared.restore(translatedSegments: translations).contains("| `hello` |  |"))
    }

    func testRenderedTableParsesEscapedAndInlineCodePipes() {
        let source = "| Name | Value |\n| --- | --- |\n| a \\| b | ``say `yes` | no`` |"
        let parsed = MarkdownDisplay.prosePieces(from: source)
        XCTAssertTrue(parsed.contains(.table(rows: [
            ["Name", "Value"], ["a | b", "``say `yes` | no``"]
        ])), "\(parsed)")
    }

    func testRenderedTableUnescapesCodeCellPipe() {
        let source = "| Name | Value |\n| --- | --- |\n| command | `echo \\| wc` |"
        let parsed = MarkdownDisplay.prosePieces(from: source)
        XCTAssertTrue(parsed.contains(.table(rows: [
            ["Name", "Value"], ["command", "`echo | wc`"]
        ])), "\(parsed)")
    }

    func testRestoredLinkLabelsAreCheckedAfterBaseTranslation() async throws {
        // Labels are translated separately. A provider that leaves them
        // untouched must still fail the restored-prose check.
        for (source, segmentCount) in [("[官方仓库](https://example.com/docs)", 1),
                                       ("说明：[官方仓库](https://example.com/docs)", 2),
                                       ("## 标题\n\n说明：[官方仓库](https://example.com/docs)", 3)] {
            let prepared = SelectionFormatPipeline.prepare(source)
            XCTAssertEqual(prepared.segmentsToTranslate.count, segmentCount)
            let translator = FormatPreservingTranslator(base: LabelCaptionTranslator(), prepared: prepared)
            let branch = String(segmentCount)
            let translations = try await LabelCaptionTranslator().translate(prepared.segmentsToTranslate, to: .english, context: nil)
            let restored = prepared.restore(translatedSegments: translations)
            XCTAssertTrue(TranslationValidator.hasUntranslatedProseUnit(input: prepared.displayOriginal, output: restored, target: .english))
            let full = TranslationValidator.validate(input: prepared.displayOriginal, output: restored, target: .english)
            XCTAssertTrue(full.contains(.underTranslated), "ordinary restored labels must still fail QC / \(branch)")
            await assertRestoreDecision(translator, source: source, target: .english, expected: full,
                soft: segmentCount > 0 && TranslationSoftWarning.isOnlyUnderTranslated(full), output: restored)

        }
        let source = "[官方仓库](https://example.com/docs)"
        let translator = FormatPreservingTranslator(base: LabelCaptionTranslator(), prepared: SelectionFormatPipeline.prepare(source))
        let chinese = try await translator.translate([source], to: .chinese, context: nil)
        XCTContext.runActivity(named: "restore / label / batch / Chinese retains target label") { _ in
            XCTAssertEqual(chinese, [source], "already-target label and URL are legal retained content")
        }
        var streamed = ""
        for try await event in translator.translateStreaming(source, to: .chinese, context: nil) {
            if case .delta(let partial) = event { streamed = partial }
        }
        XCTContext.runActivity(named: "restore / label / stream / Chinese retains target label") { _ in
            XCTAssertEqual(streamed, source, "already-target label and URL are legal retained content")
        }
    }


    func testRestoreFullQCIncludesHardFailuresAcrossLabelsAndProse() async throws {
        // MANUAL candidate operations and deliberately incomplete upstream flags.
        // Only the full validator below determines which real final failures exist.
        let fixtures: [(String, [String], TranslationValidator.Failure)] = [
            ("[alpha bravo](https://example.com/docs)", ["alpha bravo"], .missingTargetLanguageContent),
            ("alpha bravo charlie delta", ["alpha bravo charlie 德尔塔 I cannot translate"], .refusalDetected),
            ("alpha bravo charlie delta\n\nfoxtrot golf hotel india",
             ["alpha bravo charlie 德尔塔 I cannot translate", "foxtrot golf hotel 印度"], .refusalDetected)
        ]
        for fixture in fixtures {
            let (source, candidates, requiredHard) = fixture
            let prepared = SelectionFormatPipeline.prepare(source)
            XCTAssertEqual(prepared.segmentsToTranslate.count, candidates.count)
            let output = prepared.restore(translatedSegments: candidates)
            let full = TranslationValidator.validate(input: prepared.displayOriginal, output: output, target: .chinese)
            XCTAssertTrue(full.contains(requiredHard), "fixture must actually hit its intended hard predicate")
            XCTAssertTrue(full.contains(.underTranslated), "hard + under must stay hard")
            let plain = FormatPreservingTranslator(base: RestoreBoundaryTranslator(candidates: candidates), prepared: prepared)
            await assertRestoreDecision(plain, source: source, target: .chinese, expected: full, soft: false, output: output)
            if !candidates.isEmpty {
                let flags = candidates.map { _ in [TranslationValidator.Failure.underTranslated] }
                let inherited = try XCTUnwrap(TranslationSoftWarning.make(sources: prepared.segmentsToTranslate,
                    candidates: candidates, target: .chinese, failures: flags, model: "MANUAL-STUB",
                    origin: "deliberately-incomplete-upstream-flags"))
                let wrapped = FormatPreservingTranslator(base: RestoreBoundaryTranslator(candidates: candidates, warning: inherited), prepared: prepared)
                await assertRestoreDecision(wrapped, source: source, target: .chinese,
                    expected: flags.flatMap { $0 } + full, soft: false, output: output)
            }
        }
    }

    func testRestoreUnionsBaseAndFinalFlagsWithoutLosingHardFailures() async throws {
        let source = "alpha bravo charlie delta"
        let prepared = SelectionFormatPipeline.prepare(source)
        let candidate = "alpha bravo charlie 德尔塔"
        let full = TranslationValidator.validate(input: source, output: candidate, target: .chinese)
        XCTAssertEqual(full, [.underTranslated], "actual validator, independent MANUAL only-under control")
        let plain = FormatPreservingTranslator(base: RestoreBoundaryTranslator(candidates: [candidate]), prepared: prepared)
        await assertRestoreDecision(plain, source: source, target: .chinese, expected: full, soft: true, output: candidate)
        let base = try XCTUnwrap(TranslationSoftWarning.make(sources: prepared.segmentsToTranslate,
            candidates: [candidate], target: .chinese, failures: [[.underTranslated]], model: "MANUAL-STUB", origin: "base-flags"))
        // Deliberately inject a hard upstream carrier: restore must preserve its flag,
        // even though the actual final validator reports only underTranslated.
        let hard = base.replacingOutputs([candidate], additional: [.echoedInput])
        let wrapped = FormatPreservingTranslator(base: RestoreBoundaryTranslator(candidates: [candidate], warning: hard), prepared: prepared)
        await assertRestoreDecision(wrapped, source: source, target: .chinese,
            expected: [.underTranslated, .echoedInput] + full, soft: false, output: candidate)

        let clean = "阿尔法布拉沃查理德尔塔"
        XCTAssertEqual(TranslationValidator.validate(input: source, output: clean, target: .chinese), [])
        let retained = try XCTUnwrap(TranslationSoftWarning.make(sources: prepared.segmentsToTranslate,
            candidates: [clean], target: .chinese, failures: [[.underTranslated]], model: "MANUAL-STUB", origin: "retain-base-decision"))
        let cleanWrapped = FormatPreservingTranslator(base: RestoreBoundaryTranslator(candidates: [clean], warning: retained), prepared: prepared)
        await assertRestoreDecision(cleanWrapped, source: source, target: .chinese,
            expected: [.underTranslated], soft: true, output: clean)
    }

    func testRestoreRejectsFinalFenceAndMismatchedInheritedSource() async throws {
        let source = "alpha bravo charlie delta"
        let prepared = SelectionFormatPipeline.prepare(source)
        let output = "```text\nalpha bravo charlie 德尔塔\n```"
        let full = TranslationValidator.validate(input: source, output: output, target: .chinese)
        XCTAssertTrue(full.contains(.codeFenceWrapped))
        let translator = FormatPreservingTranslator(base: RestoreBoundaryTranslator(candidates: [output]), prepared: prepared)
        await assertRestoreDecision(translator, source: source, target: .chinese, expected: full, soft: false, output: output)
        for incomplete in [[], [""]] as [[String]] {
            let broken = FormatPreservingTranslator(base: RestoreBoundaryTranslator(candidates: incomplete), prepared: prepared)
            for streaming in [false, true] {
                do {
                    if streaming { for try await _ in broken.translateStreaming(source, to: .chinese, context: nil) {} }
                    else { _ = try await broken.translate([source], to: .chinese, context: nil) }
                    XCTFail("missing or empty provider items must be a hard mapping failure")
                } catch TranslationError.parse(_) { }
                catch { XCTFail("expected incomplete item parse failure, got \(error)") }
            }
        }
        let candidate = "alpha bravo charlie 德尔塔"
        let mismatched = try XCTUnwrap(TranslationSoftWarning.make(sources: ["different source"], candidates: [candidate],
            target: .chinese, failures: [[.underTranslated]], model: "MANUAL-STUB", origin: "wrong-source"))
        let wrong = FormatPreservingTranslator(base: RestoreBoundaryTranslator(candidates: [candidate], warning: mismatched), prepared: prepared)
        for streaming in [false, true] {
            do {
                if streaming { for try await _ in wrong.translateStreaming(source, to: .chinese, context: nil) {} }
                else { _ = try await wrong.translate([source], to: .chinese, context: nil) }
                XCTFail("mismatched snapshot must not be accepted")
            } catch TranslationError.parse(_) { /* Actual mapping guard, never a soft result. */ }
            catch { XCTFail("expected mapping parse failure, got \(error)") }
        }
    }

    func testRestorePreservesLegalCodeURLPathAndZeroSegmentTargetContent() async throws {
        let fixtures: [(String, TargetLanguage)] = [
            ("说明：`alpha bravo()` https://example.com/docs /tmp/report.txt", .chinese),
            ("[中文说明](https://example.com/docs)", .chinese),
            ("https://example.com/docs", .chinese),
            ("/tmp/report.txt", .chinese),
            ("```Plain Text\nlet value = 1\n```", .english),
            ("`get_value()`", .english)
        ]
        for (source, target) in fixtures {
            let prepared = SelectionFormatPipeline.prepare(source)
            let candidates = prepared.segmentsToTranslate
            let output = prepared.restore(translatedSegments: candidates)
            XCTAssertEqual(output, source)
            XCTAssertEqual(TranslationValidator.validate(input: prepared.displayOriginal, output: output, target: target), [])
            let translator = FormatPreservingTranslator(base: RestoreBoundaryTranslator(candidates: candidates), prepared: prepared)
            let result = try await translator.translate([source], to: target, context: nil)
            XCTAssertEqual(result, [source])
            var last = ""
            for try await event in translator.translateStreaming(source, to: target, context: nil) {
                if case .delta(let text) = event { last = text }
            }
            XCTAssertEqual(last, source)
            if source.hasPrefix("[") { XCTAssertEqual(candidates, ["中文说明"]) }
        }
    }

    private func assertRestoreDecision(_ translator: FormatPreservingTranslator, source: String, target: TargetLanguage,
                                       expected: [TranslationValidator.Failure], soft: Bool, output: String,
                                       file: StaticString = #filePath, line: UInt = #line) async {
        for streaming in [false, true] {
            do {
                if streaming { for try await _ in translator.translateStreaming(source, to: target, context: nil) {} }
                else { _ = try await translator.translate([source], to: target, context: nil) }
                XCTFail("expected QC rejection / streaming=\(streaming)", file: file, line: line)
            } catch let warning as TranslationSoftWarning {
                XCTAssertTrue(soft, "hard or no-provider result must not become soft", file: file, line: line)
                XCTAssertTrue(warning.hasCompleteSnapshot, file: file, line: line)
                XCTAssertTrue(warning.hasOnlySoftFailures, file: file, line: line)
                XCTAssertEqual(warning.itemFailures.flatMap { $0 } + warning.additionalFailures, expected, file: file, line: line)
                XCTAssertEqual(warning.outputs, [output], file: file, line: line)
                XCTAssertEqual(warning.displaySources, [translator.prepared.displayOriginal], file: file, line: line)
                XCTAssertEqual(warning.sourceItems, translator.prepared.segmentsToTranslate, file: file, line: line)
            } catch TranslationError.qualityFailures(let actual) {
                XCTAssertFalse(soft, file: file, line: line)
                XCTAssertEqual(actual, expected, file: file, line: line)
            } catch { XCTFail("unexpected error: \(error)", file: file, line: line) }
        }
    }


}

private struct FormatTestTranslator: Translator {
    func translate(
        _ texts: [String], to target: TargetLanguage, context: SelectionFetcher.TextContext?
    ) async throws -> [String] {
        texts.map { "译:\($0)" }
    }
}

private struct LabelCaptionTranslator: Translator {
    func translate(_ texts: [String], to target: TargetLanguage, context: SelectionFetcher.TextContext?) async throws -> [String] {
        texts.map { $0.replacingOccurrences(of: "说明：", with: "Description: ").replacingOccurrences(of: "标题", with: "Title") }
    }
}

/// Explicit offline transport stub; injected flags are test inputs, not provider observations.
private struct RestoreBoundaryTranslator: Translator {
    let candidates: [String]
    var warning: TranslationSoftWarning? = nil

    func translate(_ texts: [String], to target: TargetLanguage, context: SelectionFetcher.TextContext?) async throws -> [String] {
        guard !texts.isEmpty else { throw TranslationError.service("zero-segment fixture must not call a provider") }
        if let warning { throw warning }
        return candidates
    }
}

extension SelectionFormatPreserveTests {
    func testNestedDestinationsAndStandaloneLabel() {
        let url = "https://example.org/docs_(v2_(beta))?x=2&y=3#install"
        let plan = SelectionFormatPipeline.prepare("[Installation guide](\(url))")
        XCTAssertEqual(plan.segmentsToTranslate, ["Installation guide"])
        let output = plan.restore(translatedSegments: ["安装指南"])
        XCTAssertEqual(output, "[安装指南](\(url))")
        XCTAssertEqual(MarkdownDisplay.parse(output).runs.compactMap { $0.link?.absoluteString }, [url])
    }

    func testNoSilentLossOrDuplicationOfOpaqueSpans() async throws {
        let source = "Compare `a.b` and `b.c`."
        let prepared = SelectionFormatPipeline.prepare(source)
        for translated in ["比较两个值。", "比较 ⟦MD:icode:0⟧ 和 ⟦MD:icode:0⟧。"] {
            let translator = FormatPreservingTranslator(base: RestoreBoundaryTranslator(candidates: [translated]), prepared: prepared)
            do {
                _ = try await translator.translate([source], to: .chinese, context: nil)
                XCTFail("Missing or duplicated span")
            } catch TranslationError.parse { }
        }
    }

    func testSeparatorAndFootnoteBoundaries() {
        let source = "See notes[^fn].\n\n---\n\n[^fn]: Terms apply."
        let plan = SelectionFormatPipeline.prepare(source)
        XCTAssertEqual(plan.restore(translatedSegments: plan.segmentsToTranslate), source)
        XCTAssertFalse(plan.segmentsToTranslate.contains { $0.contains("[^fn]") || $0.contains("---") })
    }
}

extension SelectionFormatPreserveTests {
    func testBareAddressAndChinesePunctuationAreSeparate() {
        let url = "https://example.net/a_(b)?param=x&n=2"
        let plan = SelectionFormatPipeline.prepare("See \(url) for details.")
        let translated = plan.restore(translatedSegments: ["请访问⟦MD:link:0⟧，然后继续。"])
        let display = MarkdownDisplay.parse(translated)
        XCTAssertEqual(display.runs.compactMap { $0.link?.absoluteString }, [url])
        XCTAssertEqual(String(display.characters), "请访问\(url)，然后继续。")
    }

    func testStandaloneMailQueryDoesNotNeedProvider() async throws {
        let uri = "mailto:ops@example.org?subject=Server%20notice&cc=qa@example.org"
        let plan = SelectionFormatPipeline.prepare(uri)
        XCTAssertTrue(plan.segmentsToTranslate.isEmpty)
        let translator = FormatPreservingTranslator(base: RestoreBoundaryTranslator(candidates: []), prepared: plan)
        let output = try await translator.translate([uri], to: .chinese, context: nil)
        let parsed = MarkdownDisplay.parse(try XCTUnwrap(output.first))
        XCTAssertEqual(String(parsed.characters), uri)
        XCTAssertEqual(parsed.runs.compactMap { $0.link?.absoluteString }, [uri])
    }
}
