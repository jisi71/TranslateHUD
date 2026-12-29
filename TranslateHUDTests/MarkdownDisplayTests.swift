import AppKit
import XCTest
@testable import TranslateHUD

final class MarkdownDisplayTests: XCTestCase {
    func testBoldInsideHeadingsHasVisibleWeightInChineseAndEnglish() throws {
        func font(_ markdown: String, containing word: String) throws -> NSFont {
            let attributed = NSAttributedString(MarkdownDisplay.styled(markdown, role: .translation, colors: .dark))
            let range = (attributed.string as NSString).range(of: word)
            let index = try XCTUnwrap(range.location == NSNotFound ? nil : range.location)
            return try XCTUnwrap(attributed.attribute(.font, at: index, effectiveRange: nil) as? NSFont)
        }
        for (markdown, plain, bold) in [
            ("# 普通**强调**标题", "普通", "强调"),
            ("# Normal **bold** title", "Normal", "bold")
        ] {
            let ordinary = try font(markdown, containing: plain)
            let emphasized = try font(markdown, containing: bold)
            let manager = NSFontManager.shared
            XCTAssertEqual(ordinary.pointSize, emphasized.pointSize)
            XCTAssertEqual(manager.weight(of: ordinary), manager.weight(of: .systemFont(ofSize: ordinary.pointSize, weight: .semibold)))
            XCTAssertEqual(manager.weight(of: emphasized), manager.weight(of: .systemFont(ofSize: emphasized.pointSize, weight: .bold)))
            XCTAssertGreaterThan(manager.weight(of: emphasized), manager.weight(of: ordinary))
        }
        let plainTitle = try font("# Normal title", containing: "Normal")
        XCTAssertEqual(NSFontManager.shared.weight(of: plainTitle), NSFontManager.shared.weight(of: .systemFont(ofSize: plainTitle.pointSize, weight: .semibold)))
        let body = try font("Normal **bold** text", containing: "Normal")
        let bodyBold = try font("Normal **bold** text", containing: "bold")
        XCTAssertGreaterThan(NSFontManager.shared.weight(of: bodyBold), NSFontManager.shared.weight(of: body))
    }

    func testBlockBreaksFollowSourcePositionsForEscapesAndRepeatedText() {
        let examples = [
            ("# Heading\n\nA first line\\.\n\nAnother line\\.", "Heading\n\nA first line.\n\nAnother line."),
            ("# Same\nSame\n\n# Same\nSame", "Same\nSame\n\nSame\nSame"),
            ("# A\\#B\n\nA \\*literal\\* and &#124; &amp; end\\.\n## **Bold**", "A#B\n\nA *literal* and | & end.\nBold"),
            ("# 标题👨‍👩‍👧‍👦\r\n\r\n组合 e\u{301}\\.\r\n\r\n下一段\\!", "标题👨‍👩‍👧‍👦\n\n组合 e\u{301}.\n\n下一段!"),
            ("# 标题👨‍👩‍👧‍👦\r\n组合 e\u{301}\\.\r\n# 下一段", "标题👨‍👩‍👧‍👦\n组合 e\u{301}.\n下一段")
        ]
        for (markdown, expected) in examples {
            let parsed = MarkdownDisplay.parse(markdown)
            XCTAssertEqual(String(parsed.characters), expected, markdown)
            let displayed = NSAttributedString(MarkdownDisplay.styled(markdown, role: .translation, colors: .dark))
            XCTAssertEqual(displayed.string, expected, markdown)
        }
    }

    func testSourcePositionsDoNotReachTextKit() {
        let input = "# **标题**\n\n第一段\\.\n\n第二段\\!"
        let parsed = MarkdownDisplay.parse(input)
        XCTAssertEqual(String(parsed.characters), "标题\n\n第一段.\n\n第二段!")
        XCTAssertTrue(parsed.runs.allSatisfy { $0.markdownSourcePosition == nil })
        XCTAssertTrue(parsed.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        XCTAssertTrue(parsed.runs.contains { run in
            (run.presentationIntent?.components ?? []).contains { component in
                if case .header(let level) = component.kind { return level == 1 }
                return false
            }
        })
        let styled = MarkdownDisplay.styled(input, role: .source, colors: .dark)
        let text = NSAttributedString(styled)
        var foundSourcePosition = false
        text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attributes, _, _ in
            if attributes[NSAttributedString.Key("NSMarkdownSourcePosition")] != nil { foundSourcePosition = true }
        }
        XCTAssertFalse(foundSourcePosition)
        let full = MarkdownDisplay.height(input, role: .source, colors: .dark, width: 432, maxLines: nil)
        let capped = MarkdownDisplay.height(input, role: .source, colors: .dark, width: 432, maxLines: 6)
        XCTAssertTrue(full.isFinite && full > 0 && capped.isFinite && capped > 0)
    }

    func testPlainTextStripsHeadingMarkers() {
        let plain = MarkdownDisplay.plainText(from: "# Hello\n\nWorld")
        XCTAssertFalse(plain.contains("#"))
        XCTAssertTrue(plain.contains("Hello"))
        XCTAssertTrue(plain.contains("World"))
    }

    func testPlainTextStripsListMarkers() {
        let plain = MarkdownDisplay.plainText(from: "- one\n- two")
        XCTAssertFalse(plain.hasPrefix("-"))
        XCTAssertTrue(plain.contains("one"))
        XCTAssertTrue(plain.contains("two"))
    }

    func testParseFallbackNeverEmptyForPlainGarbage() {
        // Unbalanced fences / odd input should still yield visible text, not crash.
        let raw = "```\nnot closed"
        let styled = MarkdownDisplay.styled(raw, role: .translation, colors: .dark)
        XCTAssertFalse(String(styled.characters).isEmpty)
    }

    func testPlainParagraphKeepsReadableBody() {
        let text = "普通段落没有 Markdown。"
        let styled = MarkdownDisplay.styled(text, role: .translation, colors: .dark)
        XCTAssertEqual(String(styled.characters), text)
    }

    func testPlainMultilineKeepsLineBreaksAndInlineEmphasis() {
        let text = "One **bold**\nTwo lines"
        let styled = MarkdownDisplay.styled(text, role: .source, colors: .dark)
        XCTAssertEqual(String(styled.characters), "One bold\nTwo lines")
        XCTAssertTrue(styled.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        XCTAssertEqual(MarkdownDisplay.plainText(from: text), "One bold\nTwo lines")
    }

    func testMixedProseAndOrderedListKeepAllAuthoredLineBoundaries() {
        let raw = "Summary\n**Next** steps\nStatus\n1. Check ports\nRead the log\n2. Run checks\nClose the window"
        let shown = "Summary\nNext steps\nStatus\n1. Check ports\nRead the log\n2. Run checks\nClose the window"
        for role in [MarkdownDisplay.Role.source, .translation] {
            let styled = MarkdownDisplay.styled(raw, role: role, colors: .dark)
            XCTAssertEqual(MarkdownDisplay.textKitString(styled).string, shown)
            XCTAssertTrue(styled.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        }
        XCTAssertEqual(DirectMarkdownDocument.replacing(raw, displayed: shown, selection: NSRange(location: 0, length: 7),
                                                       with: "Title"), raw.replacingOccurrences(of: "Summary", with: "Title"))
    }

    func testHeadingAndExplicitBreaksDoNotDuplicateOrCollapseLineBoundaries() {
        let raw = "# Summary\n\nFirst line\nSecond line  \nThird line\n\nLast line"
        let expected = "Summary\n\nFirst line\nSecond line\nThird line\n\nLast line"
        XCTAssertEqual(MarkdownDisplay.plainText(from: raw), expected)
        XCTAssertEqual(String(MarkdownDisplay.panelContent(raw).characters), expected)
    }

    func testPurifyChoiceSurvivesRendering() {
        let source = "The line was\nbroken in the middle."
        let kept = SelectionFormatPipeline.prepare(source, options: SelectionFormatOptions(smartPurify: false, preserveMarkdown: true))
        let keptText = kept.restore(translatedSegments: kept.segmentsToTranslate)
        XCTAssertEqual(MarkdownDisplay.plainText(from: keptText), source)
        let merged = SelectionFormatPipeline.prepare(source, options: SelectionFormatOptions(smartPurify: true, preserveMarkdown: true))
        let mergedText = merged.restore(translatedSegments: merged.segmentsToTranslate)
        XCTAssertEqual(MarkdownDisplay.plainText(from: mergedText), "The line was broken in the middle.")
    }

    func testHeadingMeasuresTallerThanPlainLine() {
        let colors = PanelColors.dark
        let width: CGFloat = 420
        let plain = MarkdownDisplay.height(
            "Hello title",
            role: .translation,
            colors: colors,
            width: width,
            maxLines: nil
        )
        let heading = MarkdownDisplay.height(
            "# Hello title",
            role: .translation,
            colors: colors,
            width: width,
            maxLines: nil
        )
        XCTAssertGreaterThan(heading, plain)
    }

    func testEmptyMarkdownHeightIsPositive() {
        let height = MarkdownDisplay.height(
            "",
            role: .source,
            colors: .light,
            width: 400,
            maxLines: nil
        )
        XCTAssertGreaterThan(height, 0)
    }

    func testCopySourceRemainsRawMarkdownContract() {
        // Documentation lock: callers must copy the raw string, not plainText.
        let raw = "## Title\n\n- item"
        XCTAssertNotEqual(raw, MarkdownDisplay.plainText(from: raw))
        XCTAssertTrue(raw.contains("##"))
        XCTAssertTrue(raw.contains("- "))
    }

    /// Foundation drops inter-block newlines from characters under `.full` syntax;
    /// reinject must put them back so stacked headings are not sticky `ABC`.
    func testStackedHeadingsReinjectNewlinesBetweenBlocks() {
        let markdown = "# A\n\n## B\n### C"
        let characters = String(MarkdownDisplay.parse(markdown).characters)
        XCTAssertFalse(characters.contains("#"), "markers should be stripped by parse")
        XCTAssertTrue(characters.contains("A"))
        XCTAssertTrue(characters.contains("B"))
        XCTAssertTrue(characters.contains("C"))
        XCTAssertNotEqual(characters, "ABC", "blocks must not collapse into a single sticky line")
        XCTAssertTrue(characters.contains("\n"), "adjacent heading blocks need at least one newline")

        // Title order preserved with a break between each pair.
        let compact = characters.replacingOccurrences(of: "\n", with: "")
        XCTAssertEqual(compact, "ABC")
        // A then B then C, each pair separated by at least one newline.
        XCTAssertTrue(characters.range(of: #"A\s*\n+\s*B"#, options: .regularExpression) != nil)
        XCTAssertTrue(characters.range(of: #"B\s*\n+\s*C"#, options: .regularExpression) != nil)
        let nonEmptyLines = characters.split(separator: "\n", omittingEmptySubsequences: true)
        XCTAssertGreaterThanOrEqual(nonEmptyLines.count, 3)
    }

    func testInlineEmphasisInsideHeadingDoesNotInsertExtraBreak() {
        let markdown = "# Hello **World**"
        let characters = String(MarkdownDisplay.parse(markdown).characters)
        XCTAssertEqual(characters.replacingOccurrences(of: "\n", with: ""), "Hello World")
        // A single heading should not become multiple visual lines solely due to bold splits.
        let nonEmptyLines = characters.split(separator: "\n", omittingEmptySubsequences: true)
        XCTAssertEqual(nonEmptyLines.count, 1)
    }

    func testPlainTextAlsoSeesReinjectedBreaksForSpeech() {
        let plain = MarkdownDisplay.plainText(from: "# A\n\n## B")
        XCTAssertTrue(plain.contains("\n"))
        XCTAssertFalse(plain.contains("#"))
    }

    func testStyledUnorderedListShowsBulletsAndBreaks() {
        let styled = MarkdownDisplay.styled("- one\n- two", role: .translation, colors: .dark)
        let characters = String(styled.characters)
        XCTAssertTrue(characters.contains("•"), characters)
        XCTAssertTrue(characters.contains("one"), characters)
        XCTAssertTrue(characters.contains("two"), characters)
        XCTAssertTrue(characters.contains("\n"), "list items must stay on separate lines: \(characters)")
        XCTAssertTrue(
            characters.range(of: #"one\s*\n+[\s•]*two"#, options: .regularExpression) != nil,
            characters
        )
    }

    /// Feishu wiki「四、无序列表」regression: three CJK bullets must not collapse to one sticky line.
    func testStyledChineseUnorderedListBreaksEachItem() {
        let styled = MarkdownDisplay.styled("- 苹果\n- 香蕉\n- 樱桃", role: .translation, colors: .dark)
        let characters = String(styled.characters)
        XCTAssertTrue(characters.contains("•"), characters)
        XCTAssertNotEqual(
            characters.replacingOccurrences(of: "\n", with: ""),
            characters,
            "must contain newlines: \(characters)"
        )
        // Must not look like "• 苹果 · 香蕉 · 樱桃" on one visual line.
        XCTAssertFalse(characters.contains("苹果香蕉樱桃"), characters)
        XCTAssertFalse(characters.contains("·"), "must not use interpunct glue: \(characters)")
        XCTAssertTrue(
            characters.range(of: #"苹果\s*\n+[\s•]*香蕉"#, options: .regularExpression) != nil,
            characters
        )
        XCTAssertTrue(
            characters.range(of: #"香蕉\s*\n+[\s•]*樱桃"#, options: .regularExpression) != nil,
            characters
        )
        let nonEmpty = characters.split(separator: "\n", omittingEmptySubsequences: true)
        XCTAssertGreaterThanOrEqual(nonEmpty.count, 3, characters)
    }

    func testStyledOrderedListShowsNumbers() {
        let styled = MarkdownDisplay.styled("1. alpha\n2. beta", role: .translation, colors: .dark)
        let characters = String(styled.characters)
        XCTAssertTrue(characters.contains("1."), characters)
        XCTAssertTrue(characters.contains("2."), characters)
        XCTAssertTrue(characters.contains("\n"), characters)
        XCTAssertTrue(characters.contains("alpha") && characters.contains("beta"), characters)
    }

    func testStyledNestedListHasDeeperIndentThanParent() {
        let styled = MarkdownDisplay.styled("- outer\n  - inner", role: .translation, colors: .dark)
        var indents: [CGFloat] = []
        for run in styled.runs {
            if let style = run.appKit.paragraphStyle {
                indents.append(style.firstLineHeadIndent)
            }
        }
        XCTAssertFalse(indents.isEmpty, "list runs should carry paragraphStyle indent")
        let minIndent = indents.min() ?? 0
        let maxIndent = indents.max() ?? 0
        XCTAssertGreaterThan(maxIndent, minIndent, "nested item must indent deeper than parent: \(indents)")
        let characters = String(styled.characters)
        XCTAssertTrue(characters.contains("•"), characters)
        XCTAssertTrue(characters.contains("\n"), characters)
        XCTAssertTrue(characters.contains("outer") && characters.contains("inner"), characters)
        XCTAssertFalse(characters.contains("outerinner"), "nested must break lines: \(characters)")
        XCTAssertTrue(
            characters.range(of: #"outer\s*\n+[\s•]*inner"#, options: .regularExpression) != nil,
            characters
        )
        let lines = characters.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        let outerLine = lines.first(where: { $0.contains("outer") }) ?? ""
        let innerLine = lines.first(where: { $0.contains("inner") }) ?? ""
        XCTAssertGreaterThan(
            innerLine.prefix(while: { $0 == " " }).count,
            outerLine.prefix(while: { $0 == " " }).count,
            characters
        )
    }

    func testStyledChineseNestedListBreaksAndIndents() {
        let markdown = "- 外层 A\n  - 内层 A1\n  - 内层 A2\n- 外层 B\n  - 内层 B1"
        let styled = MarkdownDisplay.styled(markdown, role: .translation, colors: .dark)
        let characters = String(styled.characters)
        XCTAssertTrue(characters.contains("•"), characters)
        XCTAssertFalse(characters.contains("外层 A内层"), "must not flatten nest: \(characters)")
        XCTAssertTrue(
            characters.range(of: #"外层 A\s*\n+[\s•]*内层 A1"#, options: .regularExpression) != nil,
            characters
        )
        XCTAssertTrue(
            characters.range(of: #"内层 A2\s*\n+[\s•]*外层 B"#, options: .regularExpression) != nil,
            characters
        )
        let nonEmpty = characters.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        XCTAssertGreaterThanOrEqual(nonEmpty.count, 5, characters)

        func leadingSpaces(_ line: String) -> Int {
            line.prefix(while: { $0 == " " }).count
        }
        func line(containing needle: String) -> String {
            nonEmpty.first(where: { $0.contains(needle) }) ?? ""
        }
        let outerA = line(containing: "外层 A")
        let innerA1 = line(containing: "内层 A1")
        let innerA2 = line(containing: "内层 A2")
        let outerB = line(containing: "外层 B")
        let innerB1 = line(containing: "内层 B1")
        XCTAssertFalse(outerA.isEmpty || innerA1.isEmpty || innerA2.isEmpty || outerB.isEmpty || innerB1.isEmpty, characters)
        // Visible character indent (SwiftUI Text ignores AppKit headIndent).
        XCTAssertGreaterThan(leadingSpaces(innerA1), leadingSpaces(outerA), "\(characters)")
        XCTAssertGreaterThan(leadingSpaces(innerA2), leadingSpaces(outerA), "\(characters)")
        XCTAssertGreaterThan(leadingSpaces(innerB1), leadingSpaces(outerB), "\(characters)")
        XCTAssertEqual(leadingSpaces(outerA), leadingSpaces(outerB), "\(characters)")
        XCTAssertTrue(outerA.contains("•") && innerA1.contains("•"), characters)
    }

    func testStyledNestedOrderedListHasVisibleIndent() {
        // Foundation needs ≥3 spaces under `1. ` for a nested ordered list (2 spaces stays flat).
        let styled = MarkdownDisplay.styled("1. 外\n   1. 内", role: .translation, colors: .dark)
        let characters = String(styled.characters)
        let lines = characters.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        XCTAssertGreaterThanOrEqual(lines.count, 2, characters)
        let outer = lines.first(where: { $0.contains("外") }) ?? ""
        let inner = lines.first(where: { $0.contains("内") }) ?? ""
        let outerSpaces = outer.prefix(while: { $0 == " " }).count
        let innerSpaces = inner.prefix(while: { $0 == " " }).count
        XCTAssertGreaterThan(innerSpaces, outerSpaces, characters)
        XCTAssertTrue(characters.contains("1."), characters)
    }

    func testPlainTextStillStripsListMarkersForSpeech() {
        // decorateListMarkers runs only in styled(); speech path must stay marker-free.
        let plain = MarkdownDisplay.plainText(from: "- one\n- two")
        XCTAssertFalse(plain.contains("•"), plain)
        XCTAssertFalse(plain.hasPrefix("-"), plain)
        XCTAssertTrue(plain.contains("one") && plain.contains("two"), plain)
    }

    func testLooseListStyledKeepsSeparation() {
        let styled = MarkdownDisplay.styled("- 甲\n\n- 乙", role: .translation, colors: .dark)
        let characters = String(styled.characters)
        XCTAssertTrue(characters.contains("•"), characters)
        XCTAssertTrue(characters.contains("甲") && characters.contains("乙"), characters)
        XCTAssertTrue(characters.contains("\n"), characters)
        // Items must not collapse into one sticky line with no break.
        XCTAssertNotEqual(
            characters.replacingOccurrences(of: "\n", with: ""),
            characters,
            characters
        )
        XCTAssertFalse(characters.contains("甲乙"), "loose items must not glue: \(characters)")
        // Loose list: blank line between items (at least two newlines).
        XCTAssertTrue(
            characters.range(of: #"甲\s*\n\s*\n[\s•]*乙"#, options: .regularExpression) != nil,
            characters
        )
        let nonEmpty = characters.split(separator: "\n", omittingEmptySubsequences: true)
        XCTAssertGreaterThanOrEqual(nonEmpty.count, 2, characters)
    }

    func testInlineStylesStayOnOneVisualLine() {
        let markdown = "普通字，**粗体**，*斜体*，***粗斜体***，~~删除线~~，`path/to/file.swift`。"
        let characters = String(MarkdownDisplay.styled(markdown, role: .translation, colors: .dark).characters)
        // Must not insert hard breaks at every emphasis boundary.
        let nonEmptyLines = characters.split(separator: "\n", omittingEmptySubsequences: true)
        XCTAssertEqual(nonEmptyLines.count, 1, characters)
        XCTAssertTrue(characters.contains("普通字"), characters)
        XCTAssertTrue(characters.contains("粗体"), characters)
        XCTAssertTrue(characters.contains("path/to/file.swift"), characters)
        XCTAssertFalse(characters.contains("•"), "plain paragraph must not get list bullets: \(characters)")
    }

    func testListMarkerAfterHeadingUsesBodyFontSize() {
        let ordered = MarkdownDisplay.styled(
            "## V. Ordered list\n\n1. alpha\n2. beta\n3. gamma",
            role: .translation,
            colors: .dark
        )
        let base = MarkdownDisplay.Role.translation.basePointSize
        var markerSizes: [CGFloat] = []
        var headingSizes: [CGFloat] = []
        for run in ordered.runs {
            let text = String(ordered[run.range].characters)
            let size = run.appKit.font?.pointSize
            if text.contains("1.") || text.contains("2.") || text.contains("3.") {
                if let size { markerSizes.append(size) }
                // Marker run must not carry a header intent.
                let header = run.presentationIntent?.components.contains {
                    if case .header = $0.kind { return true }
                    return false
                } ?? false
                XCTAssertFalse(header, "marker must not stay in heading run: \(text)")
            }
            if text.contains("Ordered list") || text.contains("V."), let size {
                headingSizes.append(size)
            }
        }
        XCTAssertFalse(markerSizes.isEmpty, String(ordered.characters))
        for size in markerSizes {
            XCTAssertEqual(size, base, accuracy: 0.1, String(ordered.characters))
        }
        if let heading = headingSizes.first {
            XCTAssertGreaterThan(heading, base, "heading should be larger than body")
            for size in markerSizes {
                XCTAssertGreaterThan(abs(size - heading), 0.5, "marker \(size) must differ from heading \(heading)")
            }
        }
        // All ordered markers share one size.
        XCTAssertEqual(Set(markerSizes.map { Int($0 * 10) }).count, 1, "\(markerSizes)")

        let bullets = MarkdownDisplay.styled(
            "## Unordered\n\n- one\n- two",
            role: .translation,
            colors: .dark
        )
        var bulletSizes: [CGFloat] = []
        for run in bullets.runs {
            let text = String(bullets[run.range].characters)
            if text.contains("•"), let size = run.appKit.font?.pointSize {
                bulletSizes.append(size)
                let header = run.presentationIntent?.components.contains {
                    if case .header = $0.kind { return true }
                    return false
                } ?? false
                XCTAssertFalse(header, text)
            }
        }
        XCTAssertFalse(bulletSizes.isEmpty, String(bullets.characters))
        for size in bulletSizes {
            XCTAssertEqual(size, base, accuracy: 0.1, String(bullets.characters))
        }
    }

    func testWikiSectionThreeParagraphsKeepBlankLines() {
        let markdown = """
        ## 三、空行与段落（重点测空行是否被吞）

        第一段：假换行测试前先确认空行。

        第二段：上面这一行和本段之间应有一个空行；译完后空行应还在。

        第三段：下面列表前也应留空行。
        """
        let characters = String(MarkdownDisplay.styled(markdown, role: .translation, colors: .dark).characters)
        XCTAssertTrue(characters.contains("第一段"), characters)
        XCTAssertTrue(characters.contains("第二段"), characters)
        XCTAssertTrue(characters.contains("第三段"), characters)
        // First→second and second→third must keep a visible blank line (two newlines).
        XCTAssertTrue(
            characters.range(of: #"第一段[^\n]*\n\s*\n[^\n]*第二段"#, options: .regularExpression) != nil,
            characters
        )
        XCTAssertTrue(
            characters.range(of: #"第二段[^\n]*\n\s*\n[^\n]*第三段"#, options: .regularExpression) != nil,
            characters
        )
        // Heading then first paragraph also spaced.
        XCTAssertTrue(
            characters.range(of: #"空行与段落[^\n]*\n\s*\n[^\n]*第一段"#, options: .regularExpression) != nil,
            characters
        )
    }

    func testTightListStaysSingleSpaced() {
        let characters = String(MarkdownDisplay.styled("- 苹果\n- 香蕉\n- 樱桃", role: .translation, colors: .dark).characters)
        XCTAssertTrue(
            characters.range(of: #"苹果\s*\n[\s•]*香蕉"#, options: .regularExpression) != nil,
            characters
        )
        // Must NOT insert a blank line between tight items.
        XCTAssertTrue(
            characters.range(of: #"苹果\s*\n\s*\n[\s•]*香蕉"#, options: .regularExpression) == nil,
            characters
        )
        XCTAssertFalse(characters.contains("苹果香蕉樱桃"), characters)
    }

    func testInlineCodeKeepsBackgroundAttribute() {
        let styled = MarkdownDisplay.styled("before `code` after", role: .translation, colors: .dark)
        var sawCodeBackground = false
        for run in styled.runs {
            let text = String(styled[run.range].characters)
            if text.contains("code"), run.appKit.backgroundColor != nil {
                sawCodeBackground = true
            }
        }
        XCTAssertTrue(sawCodeBackground, "inline code should keep a visible background")
    }



    // MARK: - Block quotes (continuous left border via BlocksView segments)

    func testSegmentsSplitQuoteByDepth() {
        let segs = MarkdownDisplay.segments(from: "> Outer\n>\n> > Nested")
        XCTAssertGreaterThanOrEqual(segs.count, 2, "\(segs)")
        let depths = segs.compactMap { seg -> Int? in
            if case .quote(let d) = seg.kind { return d }
            return nil
        }
        XCTAssertEqual(depths.first, 1, "\(segs)")
        XCTAssertEqual(depths.last, 2, "\(segs)")
        XCTAssertTrue(segs.contains(where: { $0.markdown.contains("Outer") }), "\(segs)")
        XCTAssertTrue(segs.contains(where: { $0.markdown.contains("Nested") }), "\(segs)")
    }

    func testSegmentsQuoteAfterHeading() {
        let segs = MarkdownDisplay.segments(from: "## Quotes\n\n> A quote\n>\n> Still quote")
        XCTAssertEqual(segs.first?.kind, .prose, "\(segs)")
        XCTAssertTrue(segs.contains(where: { $0.isQuote }), "\(segs)")
        let quote = segs.first(where: { $0.isQuote })
        XCTAssertEqual(quote?.quoteDepth, 1, "\(segs)")
        XCTAssertTrue(quote?.markdown.contains("A quote") == true, "\(segs)")
    }

    func testStripQuoteMarkersRemovesDepthPrefixes() {
        let stripped = MarkdownDisplay.stripQuoteMarkers("> Outer\n> > Nested")
        XCTAssertFalse(stripped.contains(">"), stripped)
        XCTAssertTrue(stripped.contains("Outer"), stripped)
        XCTAssertTrue(stripped.contains("Nested"), stripped)
    }

    func testStyledNoLongerInjectsCharacterRails() {
        let styled = MarkdownDisplay.styled("> Outer\n> > Nested", role: .translation, colors: .dark)
        let characters = String(styled.characters)
        XCTAssertFalse(characters.contains("│"), "chrome moved to BlocksView border: \(characters)")
        XCTAssertTrue(characters.contains("Outer") && characters.contains("Nested"), characters)
    }

    func testPlainTextOmitsQuoteMarkersForSpeech() {
        let plain = MarkdownDisplay.plainText(from: "> Outer\n> > Nested")
        XCTAssertFalse(plain.contains("│"), plain)
        XCTAssertFalse(plain.contains(">"), plain)
        XCTAssertTrue(plain.contains("Outer") && plain.contains("Nested"), plain)
    }

    func testQuoteChromeWidthGrowsWithDepth() {
        let d1 = MarkdownDisplay.Segment(kind: .quote(depth: 1), markdown: "> a")
        let d2 = MarkdownDisplay.Segment(kind: .quote(depth: 2), markdown: "> > b")
        XCTAssertGreaterThan(
            MarkdownDisplay.quoteChromeWidth(for: d2),
            MarkdownDisplay.quoteChromeWidth(for: d1)
        )
        XCTAssertEqual(MarkdownDisplay.quoteChromeWidth(for: .init(kind: .prose, markdown: "x")), 0)
    }

    func testAdjacentQuoteSegmentsHaveZeroSpacing() {
        let segs = MarkdownDisplay.segments(from: "> Outer\n> > Nested")
        let quotes = segs.filter(\.isQuote)
        XCTAssertGreaterThanOrEqual(quotes.count, 2, "\(segs)")
        XCTAssertEqual(
            MarkdownDisplay.spacing(before: quotes[1], after: quotes[0]),
            0,
            "outer/inner rails must abut with no VStack gap"
        )
        // Quote ↔ prose gaps are blank-line spacers from prose edges, not segmentSpacing.
        let afterHeading = MarkdownDisplay.segments(from: "## T\n\n> Q")
        guard afterHeading.count >= 2 else {
            XCTFail("\(afterHeading)")
            return
        }
        XCTAssertEqual(
            MarkdownDisplay.spacing(before: afterHeading[1], after: afterHeading[0]),
            0
        )
        let edges = MarkdownDisplay.proseEdgeBlankCounts(afterHeading[0].markdown)
        XCTAssertGreaterThanOrEqual(edges.trailing, 1, "heading prose should keep blank before quote: \(afterHeading[0].markdown)")
    }

    func testQuoteBarsShareLeadingEdgeAcrossDepths() {
        // Depth must not shift the whole bar group — only body gets nest indent.
        XCTAssertEqual(MarkdownDisplay.quoteBarLeadingInset(depth: 1), 0)
        XCTAssertEqual(MarkdownDisplay.quoteBarLeadingInset(depth: 2), 0)
        XCTAssertEqual(MarkdownDisplay.quoteBarLeadingInset(depth: 3), 0)
        XCTAssertEqual(MarkdownDisplay.quoteBodyLeadingInset(depth: 1), 0)
        XCTAssertGreaterThan(
            MarkdownDisplay.quoteBodyLeadingInset(depth: 2),
            MarkdownDisplay.quoteBodyLeadingInset(depth: 1)
        )
    }

    func testQuoteEmptyMarkerLineSplitsBodyParagraphs() {
        let paras = MarkdownDisplay.quoteBodyParagraphs("> A.\n>\n> B.")
        XCTAssertEqual(paras, ["A.", "B."], "\(paras)")
        // Tight consecutive quote lines stay one paragraph (no invented blank).
        XCTAssertEqual(
            MarkdownDisplay.quoteBodyParagraphs("> A.\n> B."),
            ["A.\nB."]
        )
        XCTAssertTrue(MarkdownDisplay.isEmptyQuoteLine(">"))
        XCTAssertTrue(MarkdownDisplay.isEmptyQuoteLine("> "))
        XCTAssertTrue(MarkdownDisplay.isEmptyQuoteLine("> >"))
        XCTAssertFalse(MarkdownDisplay.isEmptyQuoteLine("> body"))
    }

    func testQuoteInternalBlankLineIncreasesMeasuredHeight() {
        let colors = PanelColors.dark
        let width: CGFloat = 280
        let withBlank = MarkdownDisplay.height(
            "> First paragraph.\n>\n> Second paragraph.",
            role: .translation,
            colors: colors,
            width: width,
            maxLines: nil
        )
        let tight = MarkdownDisplay.height(
            "> First paragraph.\n> Second paragraph.",
            role: .translation,
            colors: colors,
            width: width,
            maxLines: nil
        )
        XCTAssertGreaterThan(
            withBlank,
            tight,
            "empty `>` between quote paragraphs must add explicit gap; withBlank=\(withBlank) tight=\(tight)"
        )
        let gap = MarkdownDisplay.quoteParagraphSpacing(for: .translation)
        XCTAssertGreaterThanOrEqual(withBlank - tight, gap - 1.5)
    }

    func testNestedQuoteRailsStillSplitByDepthWithBlankOuter() {
        let segs = MarkdownDisplay.segments(from: "> Outer A\n>\n> Outer B\n> > Nested")
        let depths = segs.compactMap { seg -> Int? in
            if case .quote(let d) = seg.kind { return d }
            return nil
        }
        XCTAssertEqual(depths.first, 1, "\(segs)")
        XCTAssertTrue(depths.contains(2), "\(segs)")
        XCTAssertEqual(MarkdownDisplay.quoteBarLeadingInset(depth: 2), 0)
        let outer = try! XCTUnwrap(segs.first { $0.quoteDepth == 1 })
        XCTAssertEqual(
            MarkdownDisplay.quoteBodyParagraphs(outer.markdown),
            ["Outer A", "Outer B"],
            outer.markdown
        )
    }

    func testProseBetweenQuotesKeepsBlankLineSpacers() {
        let md = "> A\n\n嵌套引用：\n\n> B"
        let segs = MarkdownDisplay.segments(from: md)
        XCTAssertEqual(segs.count, 3, "\(segs)")
        XCTAssertTrue(segs[0].isQuote)
        XCTAssertFalse(segs[1].isQuote)
        XCTAssertTrue(segs[2].isQuote)

        let edges = MarkdownDisplay.proseEdgeBlankCounts(segs[1].markdown)
        XCTAssertEqual(edges.leading, 1, "\(segs[1].markdown)")
        XCTAssertEqual(edges.trailing, 1, "\(segs[1].markdown)")
        XCTAssertEqual(edges.body.trimmingCharacters(in: .whitespacesAndNewlines), "嵌套引用：")

        let gap = MarkdownDisplay.blankLineSpacerHeight(count: 1, role: .translation)
        XCTAssertEqual(gap, MarkdownDisplay.blankLineSpacing(for: .translation))
        XCTAssertEqual(gap, MarkdownDisplay.quoteParagraphSpacing(for: .translation))
        XCTAssertGreaterThan(gap, MarkdownDisplay.segmentSpacing, "blank-line gap must beat 8pt cluster spacing")

        // Measured height must include both edge spacers (vs compact label with no blanks).
        let colors = PanelColors.dark
        let width: CGFloat = 280
        let withGaps = MarkdownDisplay.height(md, role: .translation, colors: colors, width: width, maxLines: nil)
        let compact = MarkdownDisplay.height(
            "> A\n嵌套引用：\n> B",
            role: .translation,
            colors: colors,
            width: width,
            maxLines: nil
        )
        XCTAssertGreaterThanOrEqual(
            withGaps - compact,
            gap * 2 - 1,
            "withGaps=\(withGaps) compact=\(compact) gap=\(gap)"
        )
    }

    func testStyledQuoteBodyUsesPrimaryNotMutedOnly() {
        let colors = PanelColors.dark
        let styled = MarkdownDisplay.styled("> Quoted body", role: .translation, colors: colors)
        var sawBodyPrimary = false
        for run in styled.runs {
            let text = String(styled[run.range].characters)
            if text.contains("Quoted"), run.appKit.foregroundColor == colors.nsPrimaryText {
                sawBodyPrimary = true
            }
        }
        XCTAssertTrue(sawBodyPrimary, String(styled.characters))
    }

    func testSingleNewlineBetweenHeadingsDoesNotInventBlank() {
        let characters = String(
            MarkdownDisplay.styled("# H1\n## H2\n### H3", role: .translation, colors: .dark).characters
        )
        XCTAssertTrue(characters.contains("H1") && characters.contains("H2") && characters.contains("H3"), characters)
        // Must stay single-spaced — no invented blank between stacked headings.
        XCTAssertTrue(
            characters.range(of: #"H1\s*\n\s*\n\s*H2"#, options: .regularExpression) == nil,
            characters
        )
        XCTAssertTrue(
            characters.range(of: #"H1\s*\n\s*H2"#, options: .regularExpression) != nil,
            characters
        )
    }

    func testProsePiecesDetectsGFMTable() {
        let md = """
        前言

        | 功能 | 状态 | 备注 |
        | --- | --- | --- |
        | 假换行 | 待测 | PDF |
        | 空行 | 待测 | 段间 |

        后记
        """
        let pieces = MarkdownDisplay.prosePieces(from: md)
        XCTAssertTrue(pieces.contains(where: {
            if case .table(let rows) = $0 {
                return rows.count == 3 && rows[0] == ["功能", "状态", "备注"]
            }
            return false
        }), "\(pieces)")
        XCTAssertTrue(pieces.contains(where: {
            if case .markdown(let s) = $0 { return s.contains("前言") }
            return false
        }), "\(pieces)")
        XCTAssertTrue(pieces.contains(where: {
            if case .markdown(let s) = $0 { return s.contains("后记") }
            return false
        }), "\(pieces)")
    }

    func testProseEdgeBlankCountsCapsAtOne() {
        let edges = MarkdownDisplay.proseEdgeBlankCounts("\n\n\nlabel\n\n\n")
        XCTAssertEqual(edges.leading, 1)
        XCTAssertEqual(edges.trailing, 1)
        XCTAssertEqual(edges.body.trimmingCharacters(in: .whitespacesAndNewlines), "label")
    }

    /// Single-segment GFM tables must use grid intrinsic height, not TextKit on raw pipes.
    /// Under-counting here is what cropped the translated table in the popover.
    func testGFMTableHeightUsesGridNotPipeTextLines() {
        let md = """
        | PARAM | VALUE |
        | --- | --- |
        | base_url (OpenAI) | https://api.deepseek.com |
        | base_url (Anthropic) | https://api.deepseek.com/ |
        """
        let colors = PanelColors.dark
        let width = PopoverContent.translationTextWidth
        XCTAssertTrue(MarkdownDisplay.containsGFMTable(md))
        let grid = MarkdownDisplay.height(md, role: .translation, colors: colors, width: width, maxLines: nil)
        let asPipeText = TextBlockMetrics.height(
            attributed: MarkdownDisplay.styled(md, role: .translation, colors: colors),
            lineSpacing: MarkdownDisplay.Role.translation.lineSpacing,
            width: width,
            maxLines: nil
        )
        XCTAssertGreaterThan(
            grid,
            asPipeText + 24,
            "grid=\(grid) pipeText=\(asPipeText) — tableHeight must beat raw pipe lines"
        )

        // Explicit grid estimate for the same rows should match height()'s table path.
        let pieces = MarkdownDisplay.prosePieces(from: md)
        guard let tablePiece = pieces.first(where: {
            if case .table = $0 { return true }
            return false
        }), case .table(let rows) = tablePiece else {
            return XCTFail("expected a table piece in \(pieces)")
        }
        let direct = MarkdownDisplay.tableHeight(
            rows: rows, role: .translation, colors: colors, width: width
        )
        XCTAssertEqual(grid, direct, accuracy: 1.0)
    }

    func testGFMTableHeightGrowsWithExtraRows() {
        let two = """
        | A | B |
        | --- | --- |
        | 1 | 2 |
        """
        let three = """
        | A | B |
        | --- | --- |
        | 1 | 2 |
        | 3 | 4 |
        """
        let colors = PanelColors.dark
        let width = PopoverContent.translationTextWidth
        let h2 = MarkdownDisplay.height(two, role: .translation, colors: colors, width: width, maxLines: nil)
        let h3 = MarkdownDisplay.height(three, role: .translation, colors: colors, width: width, maxLines: nil)
        XCTAssertGreaterThan(h3, h2 + 16)
    }

    func testWideTableUsesReadableColumnsWithoutChangingSmallTables() {
        let width = PopoverContent.translationTextWidth
        XCTAssertFalse(MarkdownDisplay.tableNeedsHorizontalScroll(columns: 3, viewportWidth: width))
        XCTAssertFalse(MarkdownDisplay.tableNeedsHorizontalScroll(columns: 4, viewportWidth: PopoverContent.sourceTextWidth))
        XCTAssertEqual(MarkdownDisplay.tableColumnWidth(columns: 3, viewportWidth: width), width / 3, accuracy: 0.01)
        XCTAssertTrue(MarkdownDisplay.tableNeedsHorizontalScroll(columns: 7, viewportWidth: width))
        XCTAssertGreaterThanOrEqual(MarkdownDisplay.tableColumnWidth(columns: 7, viewportWidth: width), 105)

        let rows = [["Project name", "Project progress", "Enrollment method", "Planned enrollment", "Actual enrollment", "Completion status", "Improvement method"],
                    ["Animation production", "60%", "Online livestream", "326 people", "398 people", "Not completed", "Continue next year"]]
        let narrow = MarkdownDisplay.tableHeight(rows: rows, role: .translation, colors: .dark, width: width)
        let fullyVisible = MarkdownDisplay.tableHeight(rows: rows, role: .translation, colors: .dark, width: 7 * 105)
        let scrollSpace = 16 + ceil(NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy))
        XCTAssertEqual(narrow, fullyVisible + scrollSpace, accuracy: 1, "The scroll hint and bar need space")
    }


}
