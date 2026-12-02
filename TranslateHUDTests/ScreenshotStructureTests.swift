import AppKit
import Vision
import XCTest
@testable import TranslateHUD

final class ScreenshotStructureTests: XCTestCase {
    func testBoldDetectorStopsAtSampleAndPixelBudgets() throws {
        func recognized(_ text: String, size: CGFloat, imageSize: NSSize) throws -> (CGImage, VNRecognizedText) {
            let image = NSImage(size: imageSize)
            image.lockFocus()
            NSColor.white.setFill(); NSRect(origin: .zero, size: imageSize).fill()
            (text as NSString).draw(at: NSPoint(x: 20, y: 20), withAttributes: [
                .font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.black
            ])
            image.unlockFocus()
            let cg = try XCTUnwrap(OCRService.cgImage(from: image))
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["en-US"]
            request.usesLanguageCorrection = false
            try VNImageRequestHandler(cgImage: cg).perform([request])
            let candidate = try XCTUnwrap((request.results ?? []).compactMap { $0.topCandidates(1).first }.max { $0.string.count < $1.string.count })
            return (cg, candidate)
        }

        let (smallImage, words) = try recognized("aa bb cc dd ee ff gg hh ii jj kk ll", size: 18, imageSize: NSSize(width: 800, height: 80))
        var wordCount = 0
        words.string.enumerateSubstrings(in: words.string.startIndex..<words.string.endIndex, options: .byWords) { value, _, _, _ in
            if let value, value.count >= 2 { wordCount += 1 }
        }
        XCTAssertGreaterThanOrEqual(wordCount, 6, words.string)
        let copies = 3000 / max(wordCount, 1) + 1
        XCTAssertLessThanOrEqual(copies, 600)
        let sampled = try XCTUnwrap(ScreenshotBoldDetector(image: smallImage)).analyze(Array(repeating: words, count: copies))
        XCTAssertTrue(sampled.limited)
        XCTAssertEqual(sampled.samplesVisited, 3001)
        XCTAssertLessThanOrEqual(sampled.sampledPixels, 8_000_000)
        XCTAssertTrue(sampled.runs.flatMap { $0 }.allSatisfy { !$0.isStrong })

        let (largeImage, largeWord) = try recognized("MEASUREMENT", size: 160, imageSize: NSSize(width: 1600, height: 280))
        let pixelLimited = try XCTUnwrap(ScreenshotBoldDetector(image: largeImage)).analyze(Array(repeating: largeWord, count: 200))
        XCTAssertTrue(pixelLimited.limited)
        XCTAssertLessThan(pixelLimited.samplesVisited, 3001)
        XCTAssertLessThanOrEqual(pixelLimited.sampledPixels, 8_000_000)
        XCTAssertTrue(pixelLimited.runs.flatMap { $0 }.allSatisfy { !$0.isStrong })
    }

    func testVisionDetectsSyntheticTitleParagraphAndInlineBold() async throws {
        guard #available(macOS 26.0, *) else { throw XCTSkip("Document recognition requires macOS 26") }
        let image = NSImage(size: NSSize(width: 1100, height: 650))
        image.lockFocus()
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: 1100, height: 650).fill()
        func draw(_ text: String, y: CGFloat, size: CGFloat, weight: NSFont.Weight) {
            (text as NSString).draw(at: CGPoint(x: 40, y: y), withAttributes: [
                .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: NSColor.black
            ])
        }
        draw("Document Main Title", y: 550, size: 40, weight: .bold)
        draw("Secondary Heading", y: 490, size: 28, weight: .semibold)
        let body = "A normal sentence has a bold phrase and resumes again."
        let attributed = NSMutableAttributedString(string: body, attributes: [
            .font: NSFont.systemFont(ofSize: 22), .foregroundColor: NSColor.black
        ])
        attributed.addAttribute(.font, value: NSFont.systemFont(ofSize: 22, weight: .bold),
                                range: (body as NSString).range(of: "bold phrase"))
        attributed.draw(at: CGPoint(x: 40, y: 400))
        draw("A second normal paragraph continues below the text.", y: 300, size: 22, weight: .regular)
        image.unlockFocus()

        let lines = try await OCRService.recognize(image: image)
        let documents = try await OCRService.recognizeDocuments(image: image)
        let blocks = documents.flatMap { OCRService.textBlocks(from: $0.document, lines: lines) }
        XCTAssertTrue(blocks.contains { $0.style == .heading(1) && $0.text == "Document Main Title" })
        XCTAssertTrue(blocks.contains { $0.style == .heading(2) && $0.text == "Secondary Heading" })
        let paragraph = try XCTUnwrap(blocks.first { $0.text == body })
        XCTAssertEqual(paragraph.runs.filter(\.isStrong).map(\.text), ["bold", "phrase"])
    }

    func testPlanRetainsTitleParagraphInlineStrongAndCellsAfterTranslation() throws {
        let plan = ScreenshotTranslationPlan(blocks: [
            .text(runs: [.init(text: "Title", isStrong: false)], heading: 1),
            .text(runs: [.init(text: "A ", isStrong: false), .init(text: "bold", isStrong: true), .init(text: " point", isStrong: false)], heading: nil),
            .table(rows: [["Name", "Value"], ["alpha", ""], ["", "b|c"]])
        ])
        XCTAssertEqual(plan.sourceTexts, ["Title", "A bold point", "Name", "Value", "alpha", "b|c"])
        let rendered = try plan.render([
            .init(text: "标题", boldRanges: []), .init(text: "一 加粗 要点", boldRanges: [.init(start: 4, end: 10)]),
            .init(text: "名称", boldRanges: []), .init(text: "数值", boldRanges: []),
            .init(text: "甲", boldRanges: []), .init(text: "乙|丙", boldRanges: [])
        ])
        XCTAssertEqual(rendered, "# 标题\n\n一 **加粗** 要点\n\n| 名称 | 数值 |\n| --- | --- |\n| 甲 |  |\n|  | 乙&#124;丙 |")
        let table = MarkdownDisplay.parseGFMTableCells("|  | 乙&#124;丙 |")
        XCTAssertEqual(table.count, 2)
        XCTAssertThrowsError(try plan.render([.init(text: "too few", boldRanges: [])]))
    }

    func testBoldWordsSeparatedOnlyBySpacesFormOneVisibleSpan() throws {
        let plan = ScreenshotTranslationPlan(blocks: [
            .text(runs: [.init(text: "Product", isStrong: true), .init(text: " ", isStrong: false),
                         .init(text: "Status", isStrong: true), .init(text: " ", isStrong: false),
                         .init(text: "Report", isStrong: true)], heading: 1),
            .text(runs: [.init(text: "Please ", isStrong: false), .init(text: "highlighted", isStrong: true),
                         .init(text: " ", isStrong: false), .init(text: "details", isStrong: true),
                         .init(text: ".", isStrong: false)], heading: nil),
            .text(runs: [.init(text: "A", isStrong: true), .init(text: ", ", isStrong: false),
                         .init(text: "B", isStrong: true)], heading: nil),
            .text(runs: [.init(text: "C", isStrong: true), .init(text: "\n", isStrong: false),
                         .init(text: "D", isStrong: true)], heading: nil)
        ])
        XCTAssertEqual(plan.sourceItems.map(\.boldRanges), [
            [.init(start: 0, end: 21)], [.init(start: 7, end: 26)],
            [.init(start: 0, end: 1), .init(start: 3, end: 4)],
            [.init(start: 0, end: 1), .init(start: 2, end: 3)]
        ])
        let visible = ScreenshotTranslationPlan(blocks: Array(plan.blocks.prefix(2)))
        XCTAssertTrue(visible.originalMarkdown.contains("# **Product Status Report**"))
        XCTAssertTrue(visible.originalMarkdown.contains("Please **highlighted details**\\."))
    }

    func testCorrectedTableKeepsCellPositionsAndBoldRanges() throws {
        let plan = ScreenshotTranslationPlan(blocks: [.table(rows: [["Product", "Amount"], ["New York", "3"]], cellRuns: [
            [[.init(text: "Product", isStrong: false)], [.init(text: "Amount", isStrong: false)]],
            [[.init(text: "New ", isStrong: false), .init(text: "York", isStrong: true)], [.init(text: "3", isStrong: false)]]
        ])])
        XCTAssertEqual(plan.sourceForQuota, "Product\nAmount\nNew York\n3")
        XCTAssertEqual(plan.sourceItems[2].boldRanges, [.init(start: 4, end: 8)])
        let translated: [ScreenshotStyledText] = [
            .init(text: "产品", boldRanges: []), .init(text: "数量", boldRanges: []),
            .init(text: "新的纽约\n城区", boldRanges: [.init(start: 6, end: 12)]),
            .init(text: "3", boldRanges: [])
        ]
        let output = try plan.render(translated)
        guard case .table(let rows) = try XCTUnwrap(MarkdownDisplay.prosePieces(from: output).first) else {
            return XCTFail("Expected a table")
        }
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[1].count, 2)
        let city = MarkdownDisplay.parse(rows[1][0])
        XCTAssertEqual(String(city.characters), "新的纽约 城区")
        XCTAssertEqual(city.runs.filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }
            .map { String(city[$0.range].characters) }.joined(), "纽约")
        XCTAssertEqual(String(MarkdownDisplay.parse(rows[1][1]).characters), "3")
    }

    func testIncorrectCellStyleMappingFailsBeforeTranslation() {
        let plan = ScreenshotTranslationPlan(blocks: [.table(rows: [["New York", "A"]], cellRuns: [
            [[.init(text: "New Y0rk", isStrong: true)], [.init(text: "A", isStrong: false)]]
        ])])
        XCTAssertFalse(plan.sourceIsRepresentable)
        XCTAssertTrue(plan.originalMarkdown.contains("New York"))
        XCTAssertThrowsError(try plan.render(plan.sourceItems))
    }

    func testAssemblerCarriesReliableCellRunsAndFlagsMismatchForReview() throws {
        let cellRects: [[CGRect?]] = [[
            CGRect(x: 0.1, y: 0.6, width: 0.35, height: 0.2),
            CGRect(x: 0.45, y: 0.6, width: 0.35, height: 0.2)
        ]]
        let lines = [
            OCRService.Line(text: "New York", normalizedBox: CGRect(x: 0.15, y: 0.65, width: 0.2, height: 0.05), confidence: 1,
                            runs: [.init(text: "New ", isStrong: false), .init(text: "York", isStrong: true)]),
            OCRService.Line(text: "A B", normalizedBox: CGRect(x: 0.5, y: 0.65, width: 0.2, height: 0.05), confidence: 1,
                            runs: [.init(text: "A ", isStrong: false), .init(text: "B", isStrong: true)])
        ]
        func table(_ name: String) -> ScreenshotTable {
            ScreenshotTable(rows: [[name, "A B"]], normalizedBox: CGRect(x: 0.05, y: 0.55, width: 0.9, height: 0.3),
                            hasMergedCells: false, cellRects: cellRects)
        }
        let correct = ScreenshotDocumentAssembler.makePlan(textBlocks: [], lines: lines, tables: [table("New York")])
        XCTAssertFalse(correct.tableStylesNeedReview)
        XCTAssertEqual(correct.sourceItems[0].boldRanges, [.init(start: 4, end: 8)])
        XCTAssertEqual(correct.sourceItems[1].boldRanges, [.init(start: 2, end: 3)])
        let mismatch = ScreenshotDocumentAssembler.makePlan(textBlocks: [], lines: lines, tables: [table("New Y0rk")])
        XCTAssertTrue(mismatch.tableStylesNeedReview)
        XCTAssertEqual(mismatch.sourceTexts, ["New Y0rk", "A B"])
        XCTAssertTrue(mismatch.sourceItems.allSatisfy { $0.boldRanges.isEmpty })
    }

    func testMarkedWholeSentenceCanReorderBoldSpanAndRejectsLostMarkers() throws {
        let item = ScreenshotStyledText(text: "I don't recommend this.", boldRanges: [.init(start: 2, end: 7)])
        let plan = ScreenshotTranslationPlan(blocks: [.text(runs: [.init(text: "I ", isStrong: false), .init(text: "don't", isStrong: true), .init(text: " recommend this.", isStrong: false)], heading: nil)])
        XCTAssertEqual(plan.sourceItems, [item])
        let markers = try ScreenshotStyleMarkers([item])
        let input = try XCTUnwrap(markers.inputs.first)
        let regex = try NSRegularExpression(pattern: "⟦TH[^⟧]+⟧")
        let matches = regex.matches(in: input, range: NSRange(input.startIndex..., in: input))
        let pair = try matches.map { match in
            let range = try XCTUnwrap(Range(match.range, in: input))
            return String(input[range])
        }
        XCTAssertEqual(pair.count, 2)
        let output = try markers.restore(["我" + pair[0] + "不" + pair[1] + "建议这样做。"])
        XCTAssertEqual(try plan.render(output), "我**不**建议这样做。")
        XCTAssertThrowsError(try markers.restore(["我不建议这样做。 "+pair[0]]))
        XCTAssertThrowsError(try markers.restore([pair[0]+"不"+pair[1]+pair[0]+"不"+pair[1]]))
    }

    func testBoldRangesRejectNewlinesAndSplitUnicodeGraphemes() {
        for newline in ["\n", "\r", "\r\n", "\u{0085}", "\u{2028}", "\u{2029}"] {
            let text = "A" + newline + "B"
            let value = ScreenshotStyledText(text: text, boldRanges: [.init(start: 0, end: text.utf8.count)])
            XCTAssertThrowsError(try value.ranges(), "newline \(newline.unicodeScalars.map(\.value))")
        }
        let combined = ScreenshotStyledText(text: "e\u{301}", boldRanges: [.init(start: 0, end: 1)])
        XCTAssertThrowsError(try combined.ranges())
        let chinese = ScreenshotStyledText(text: "中文", boldRanges: [.init(start: 0, end: 2)])
        XCTAssertThrowsError(try chinese.ranges())
    }

    func testPlainOCRTextCannotCreateMarkdownStylesOrLinks() {
        let plan = ScreenshotTranslationPlan(blocks: [
            .text(runs: [.init(text: "*Required* [label](https://example.com)", isStrong: false)], heading: nil)
        ])
        XCTAssertEqual(plan.sourceForQuota, "*Required* [label](https://example.com)")
        XCTAssertTrue(plan.sourceIsRepresentable)
        let rendered = MarkdownDisplay.parse(plan.originalMarkdown)
        XCTAssertEqual(String(rendered.characters), plan.sourceForQuota)
        XCTAssertTrue(rendered.runs.allSatisfy { $0.link == nil && $0.inlinePresentationIntent == nil })
    }

    func testAdjacentBoldRangesAndSpacesRoundTripInFoundationMarkdown() throws {
        let plan = ScreenshotTranslationPlan(blocks: [
            .text(runs: [.init(text: "红", isStrong: true), .init(text: "蓝", isStrong: true)], heading: nil)
        ])
        let markdown = plan.originalMarkdown
        XCTAssertEqual(markdown, "**红蓝**")
        let attributed = try AttributedString(markdown: markdown)
        XCTAssertEqual(String(attributed.characters), "红蓝")
        XCTAssertTrue(attributed.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })

        let padded = ScreenshotTranslationPlan(blocks: [
            .text(runs: [.init(text: " red ", isStrong: true)], heading: nil)
        ])
        XCTAssertEqual(padded.originalMarkdown, "&#32;**red**&#32;")
        let paddedRich = try AttributedString(markdown: padded.originalMarkdown)
        XCTAssertEqual(String(paddedRich.characters), " red ")
        XCTAssertTrue(paddedRich.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
    }

    func testRenderedBlocksUseTheSameParserAsTheFloatingWindow() throws {
        let indented = ScreenshotTranslationPlan(blocks: [.text(runs: [
            .init(text: "    ", isStrong: false), .init(text: "red", isStrong: true)
        ], heading: nil)])
        let md = try indented.render(indented.sourceItems)
        let piece = try XCTUnwrap(MarkdownDisplay.prosePieces(from: md).first)
        guard case .markdown(let text) = piece else { return XCTFail("Expected prose") }
        let actual = MarkdownDisplay.parse(text)
        XCTAssertEqual(String(actual.characters), "    red")
        XCTAssertTrue(actual.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })

        let heading = ScreenshotTranslationPlan(blocks: [.text(runs: [.init(text: "Heading", isStrong: false)], heading: 1)])
        XCTAssertThrowsError(try heading.render([.init(text: "One\nTwo", boldRanges: [])]))
    }

    func testTrialRenderFailureWarnsOnlyAfterCallSucceeded() async throws {
        let plan = ScreenshotTranslationPlan(blocks: [.text(runs: [
            .init(text: "bold", isStrong: true), .init(text: " text", isStrong: false)
        ], heading: nil)])
        let response = ScreenshotStyledText(text: "a!b", boldRanges: [.init(start: 1, end: 2)])
        let counter = ScreenshotTranslatorCounter()
        for (translator, expectsSettlement) in [
            (ScreenshotPlanTranslator(base: ScreenshotFakeTrial(response: response, counter: counter), plan: plan), true),
            (ScreenshotPlanTranslator(base: ScreenshotFakeTrial(response: response, counter: counter, didSettle: false), plan: plan), false),
            (ScreenshotPlanTranslator(base: ScreenshotFakeOwnKey(response: response, counter: counter), plan: plan), false)
        ] {
            do {
                _ = try await translator.translate([plan.originalMarkdown], to: .chinese, context: nil)
                XCTFail("The invalid rendered span must fail")
            } catch {
                XCTAssertEqual(error.localizedDescription.contains("已结算"), expectsSettlement)
            }
        }
        let callsAfterResponses = await counter.calls
        XCTAssertEqual(callsAfterResponses, 3)

        let invalidSource = ScreenshotTranslationPlan(blocks: [.text(runs: [
            .init(text: "a", isStrong: false), .init(text: "!", isStrong: true), .init(text: "b", isStrong: false)
        ], heading: nil)])
        let preflight = ScreenshotPlanTranslator(base: ScreenshotFakeTrial(response: response, counter: counter), plan: invalidSource)
        do {
            _ = try await preflight.translate([invalidSource.originalMarkdown], to: .chinese, context: nil)
            XCTFail("Invalid input must fail before the call")
        } catch { XCTAssertFalse(error.localizedDescription.contains("已结算")) }
        let callsAfterPreflight = await counter.calls
        XCTAssertEqual(callsAfterPreflight, 3)
    }

    func testScreenshotURLsKeepExactVisibleAndCopiedText() throws {
        let samples = [
            "https://a-b.example.com/ — 1. Navigate to https://a-b.example.com/ .",
            "Open (https://a-b.example.com/path_(x)?q=a%20b&n=2#part).",
            "HTTPS://a-b.example.com/search?q=&amp; and http://a-b.example.com:8080/a_b.",
            "参考 https://a-b.example.com/path?value=1&name=two，接着看下一句。",
            #"Use C:\Users beside https://a-b.example.com/ and keep **literal**."#
        ]
        for sample in samples {
            let plan = ScreenshotTranslationPlan(blocks: [
                .text(runs: [.init(text: sample, isStrong: false)], heading: nil)
            ])
            XCTAssertTrue(plan.supportsStreaming)
            XCTAssertTrue(plan.sourceIsRepresentable, sample)
            let markdown = try plan.render(plan.sourceItems)
            XCTAssertEqual(MarkdownDisplay.plainText(from: markdown), sample)
            XCTAssertEqual(ScreenshotTranslationPlan.plainClipboardText(markdown), sample)
        }
    }

    func testScreenshotURLInsideTableAndBoldKeepsStructure() throws {
        let url = "https://a-b.example.com/path_(x)?q=one&n=2"
        let plan = ScreenshotTranslationPlan(blocks: [
            .table(rows: [["Link", "Count"], [url, "2"]], cellRuns: [
                [[.init(text: "Link", isStrong: false)], [.init(text: "Count", isStrong: false)]],
                [[.init(text: url, isStrong: true)], [.init(text: "2", isStrong: false)]]
            ])
        ])
        XCTAssertFalse(plan.supportsStreaming)
        let rendered = try plan.render(plan.sourceItems)
        guard case .table(let rows) = MarkdownDisplay.prosePieces(from: rendered).first else {
            return XCTFail("Expected a table")
        }
        XCTAssertEqual(rows.map { $0.map { MarkdownDisplay.plainText(from: $0) } }, [["Link", "Count"], [url, "2"]])
        let styled = MarkdownDisplay.parse(rows[1][0])
        XCTAssertTrue(styled.runs.allSatisfy { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
    }

    func testMarkdownBoldBoundaryThatCannotRenderIsRejectedWithoutLosingText() {
        for (before, marked, after) in [("a", "!", "b"), ("a", "(red)", "b"), ("a", " ", "b")] {
            let plan = ScreenshotTranslationPlan(blocks: [.text(runs: [
                .init(text: before, isStrong: false), .init(text: marked, isStrong: true), .init(text: after, isStrong: false)
            ], heading: nil)])
            XCTAssertFalse(plan.sourceIsRepresentable)
            XCTAssertFalse(plan.originalMarkdown.isEmpty)
            XCTAssertThrowsError(try plan.render(plan.sourceItems))
        }
    }

    func testLegacyOCRGroupsLinesOnlyWhenGeometricallyAdjacent() {
        let lines = [
            OCRService.Line(text: "Second line.", normalizedBox: CGRect(x: 0.1, y: 0.74, width: 0.6, height: 0.04), confidence: 1),
            OCRService.Line(text: "First line", normalizedBox: CGRect(x: 0.1, y: 0.79, width: 0.6, height: 0.04), confidence: 1),
            OCRService.Line(text: "Next paragraph.", normalizedBox: CGRect(x: 0.1, y: 0.62, width: 0.6, height: 0.04), confidence: 1)
        ]
        let blocks = ScreenshotTextLayout.fromLines(lines)
        XCTAssertEqual(blocks.map(\.text), ["First line Second line.", "Next paragraph."])
    }

    func testSubheadingUsesRelativeLineHeightRatherThanParagraphHeight() {
        let blocks = [
            ScreenshotTextBlock(text: "Heading", box: CGRect(x: 0, y: 0.8, width: 0.5, height: 0.05)),
            ScreenshotTextBlock(text: "Two lines", box: CGRect(x: 0, y: 0.5, width: 0.5, height: 0.08), lineHeight: 0.025),
            ScreenshotTextBlock(text: "Normal", box: CGRect(x: 0, y: 0.4, width: 0.5, height: 0.025)),
            ScreenshotTextBlock(text: "Normal", box: CGRect(x: 0, y: 0.3, width: 0.5, height: 0.025))
        ]
        let result = ScreenshotTextLayout.markHeadings(blocks)
        XCTAssertEqual(result[0].style, .heading(2))
        XCTAssertEqual(result[1].style, .paragraph)
    }

    func testTrialProxyRejectsTooManySegmentsBeforeNetworkCall() async throws {
        let rows = Array(repeating: ["a", "b"], count: 301)
        let plan = ScreenshotTranslationPlan(blocks: [.table(rows: rows)])
        XCTAssertEqual(plan.sourceTexts.count, 602)
        let translator = ScreenshotPlanTranslator(base: TrialProxyTranslator(proxyBaseURL: "https://example.com/v1"), plan: plan)
        do {
            _ = try await translator.translate([plan.originalMarkdown], to: .chinese, context: nil)
            XCTFail("The request must stop before authentication or network access")
        } catch TranslationError.service(let message) {
            XCTAssertTrue(message.contains("分段过多"))
        }
    }

    func testTwoTablesKeepTheParagraphBetweenThem() throws {
        let first = ScreenshotTable(rows: [["Name", "Count"], ["Alpha", "1"]],
                                    normalizedBox: CGRect(x: 0.1, y: 0.7, width: 0.8, height: 0.2), hasMergedCells: false)
        let second = ScreenshotTable(rows: [["Name", "Count"], ["Beta", "2"]],
                                     normalizedBox: CGRect(x: 0.1, y: 0.2, width: 0.8, height: 0.2), hasMergedCells: false)
        let text = ScreenshotTextBlock(text: "Between the tables", box: CGRect(x: 0.1, y: 0.5, width: 0.7, height: 0.05))
        let plan = ScreenshotDocumentAssembler.makePlan(textBlocks: [text], lines: [], tables: [second, first])
        let result = plan.originalMarkdown
        let alpha = try XCTUnwrap(result.range(of: "Alpha"))
        let between = try XCTUnwrap(result.range(of: "Between the tables"))
        let beta = try XCTUnwrap(result.range(of: "Beta"))
        XCTAssertLessThan(alpha.lowerBound, between.lowerBound)
        XCTAssertLessThan(between.lowerBound, beta.lowerBound)
    }

    func testRejectedTableFallsBackToAllLegacyOCRLines() {
        let title = ScreenshotTextBlock(text: "Title", box: CGRect(x: 0, y: 0.9, width: 0.4, height: 0.04))
        let lines = [
            OCRService.Line(text: "Title", normalizedBox: title.box, confidence: 1),
            OCRService.Line(text: "Cell one", normalizedBox: CGRect(x: 0.1, y: 0.6, width: 0.2, height: 0.04), confidence: 1),
            OCRService.Line(text: "Cell two", normalizedBox: CGRect(x: 0.5, y: 0.6, width: 0.2, height: 0.04), confidence: 1)
        ]
        let plan = ScreenshotDocumentAssembler.makePlan(textBlocks: [title], lines: lines, tables: [], hasRejectedTable: true)
        XCTAssertTrue(plan.originalMarkdown.contains("Cell one"))
        XCTAssertTrue(plan.originalMarkdown.contains("Cell two"))
    }

    func testDocumentParagraphsCannotSilentlyDropAnOCRLine() {
        let title = ScreenshotTextBlock(text: "Title", box: CGRect(x: 0, y: 0.9, width: 0.4, height: 0.04))
        let lines = [
            OCRService.Line(text: "Title", normalizedBox: title.box, confidence: 1),
            OCRService.Line(text: "Important note", normalizedBox: CGRect(x: 0.1, y: 0.6, width: 0.4, height: 0.04), confidence: 1)
        ]
        let plan = ScreenshotDocumentAssembler.makePlan(textBlocks: [title], lines: lines, tables: [])
        XCTAssertTrue(plan.originalMarkdown.contains("Important note"))
    }

    func testLineCrossingTableBoundaryIsNeverSilentlyDiscarded() {
        let table = ScreenshotTable(rows: [["A", "B"], ["C", "D"]],
                                    normalizedBox: CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.7), hasMergedCells: false)
        let line = OCRService.Line(text: "Cell and outside note", normalizedBox: CGRect(x: 0.08, y: 0.5, width: 0.4, height: 0.04), confidence: 1)
        XCTAssertTrue(ScreenshotDocumentAssembler.hasCrossingLine([line], tables: [table]))
        let block = ScreenshotTextBlock(text: line.text, box: line.normalizedBox)
        let plan = ScreenshotDocumentAssembler.makePlan(textBlocks: [block], lines: [line], tables: [table])
        XCTAssertTrue(plan.originalMarkdown.contains("Cell and outside note"))
        XCTAssertFalse(plan.originalMarkdown.contains("| A | B |"))
    }

    func testCrossingLineOnlyRejectsTheAffectedTable() {
        let first = ScreenshotTable(rows: [["First", "Count"], ["Alpha", "1"]],
                                    normalizedBox: CGRect(x: 0.1, y: 0.6, width: 0.4, height: 0.3), hasMergedCells: false)
        let second = ScreenshotTable(rows: [["Second", "Count"], ["Beta", "2"]],
                                     normalizedBox: CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.3), hasMergedCells: false)
        let line = OCRService.Line(text: "Crossing first table", normalizedBox: CGRect(x: 0.08, y: 0.7, width: 0.2, height: 0.04), confidence: 1)
        let plan = ScreenshotDocumentAssembler.makePlan(textBlocks: [], lines: [line], tables: [first, second])
        XCTAssertTrue(plan.originalMarkdown.contains("Crossing first table"))
        XCTAssertFalse(plan.originalMarkdown.contains("| Alpha | 1 |"))
        XCTAssertTrue(plan.originalMarkdown.contains("| Beta | 2 |"))
    }

    func testReviewedTablePreservesUnmatchedAndCrossingOCRLines() {
        let rects: [[CGRect?]] = [
            [CGRect(x: 0.1, y: 0.7, width: 0.4, height: 0.1), CGRect(x: 0.5, y: 0.7, width: 0.4, height: 0.1)],
            [CGRect(x: 0.1, y: 0.6, width: 0.4, height: 0.1), CGRect(x: 0.5, y: 0.6, width: 0.4, height: 0.1)],
            [CGRect(x: 0.1, y: 0.5, width: 0.4, height: 0.1), CGRect(x: 0.5, y: 0.5, width: 0.4, height: 0.1)]
        ]
        let table = ScreenshotTable(rows: [["Product", "Amount"], ["One", "5"], ["Two", "5"]],
                                    normalizedBox: CGRect(x: 0.1, y: 0.5, width: 0.8, height: 0.3), hasMergedCells: false, cellRects: rects)
        let lines = [
            OCRService.Line(text: "Product", normalizedBox: CGRect(x: 0.15, y: 0.73, width: 0.2, height: 0.03), confidence: 1),
            OCRService.Line(text: "Amount", normalizedBox: CGRect(x: 0.55, y: 0.73, width: 0.2, height: 0.03), confidence: 1),
            OCRService.Line(text: "One", normalizedBox: CGRect(x: 0.15, y: 0.63, width: 0.2, height: 0.03), confidence: 1),
            OCRService.Line(text: "5", normalizedBox: CGRect(x: 0.55, y: 0.63, width: 0.05, height: 0.03), confidence: 1),
            OCRService.Line(text: "Two", normalizedBox: CGRect(x: 0.15, y: 0.53, width: 0.2, height: 0.03), confidence: 1),
            OCRService.Line(text: "6", normalizedBox: CGRect(x: 0.55, y: 0.53, width: 0.05, height: 0.03), confidence: 1),
            OCRService.Line(text: "Across boundary", normalizedBox: CGRect(x: 0.08, y: 0.48, width: 0.2, height: 0.05), confidence: 1)
        ]
        let plan = ScreenshotDocumentAssembler.makePlan(textBlocks: [], lines: lines, tables: [table], tentativeTables: [table])
        XCTAssertTrue(plan.originalMarkdown.contains("| One | 5 |"))
        XCTAssertTrue(plan.originalMarkdown.contains("| Two | 5 |"))
        XCTAssertTrue(plan.originalMarkdown.contains("6"))
        XCTAssertTrue(plan.originalMarkdown.contains("Across boundary"))
        XCTAssertEqual(plan.sourceTexts.filter { $0 == "Product" }.count, 1)
        XCTAssertEqual(plan.sourceTexts.filter { $0 == "5" }.count, 2)
    }

    func testSeparatedTableTitleIsPreservedWithoutDuplicatingOCR() {
        let title = ScreenshotTableTitle(text: "Comparison", normalizedBox: CGRect(x: 0.2, y: 0.8, width: 0.4, height: 0.05))
        let table = ScreenshotTable(rows: [["Name", "Count"], ["One", "1"]],
                                    normalizedBox: CGRect(x: 0.1, y: 0.4, width: 0.8, height: 0.3), hasMergedCells: false,
                                    leadingTitle: title)
        let withoutOCR = ScreenshotDocumentAssembler.makePlan(textBlocks: [], lines: [], tables: [table], tentativeTables: [table])
        XCTAssertTrue(withoutOCR.originalMarkdown.contains("Comparison"))
        XCTAssertTrue(withoutOCR.originalMarkdown.contains("| One | 1 |"))
        let line = OCRService.Line(text: "Comparison", normalizedBox: title.normalizedBox, confidence: 1)
        let withOCR = ScreenshotDocumentAssembler.makePlan(textBlocks: [], lines: [line], tables: [table], tentativeTables: [table])
        XCTAssertEqual(withOCR.sourceTexts.filter { $0 == "Comparison" }.count, 1)
    }

    func testReviewedTablePreservesDocumentOnlyTitleAndWhitespaceDifferences() {
        let title = ScreenshotTextBlock(text: "Document-only title", box: CGRect(x: 0.1, y: 0.9, width: 0.5, height: 0.04), style: .heading(1))
        let rects: [[CGRect?]] = [
            [CGRect(x: 0.1, y: 0.7, width: 0.4, height: 0.1), CGRect(x: 0.5, y: 0.7, width: 0.4, height: 0.1)],
            [CGRect(x: 0.1, y: 0.6, width: 0.4, height: 0.1), CGRect(x: 0.5, y: 0.6, width: 0.4, height: 0.1)]
        ]
        let table = ScreenshotTable(rows: [["Role", "Amount"], ["therapist", "1000"]],
                                    normalizedBox: CGRect(x: 0.1, y: 0.6, width: 0.8, height: 0.2), hasMergedCells: false, cellRects: rects)
        let lines = [
            OCRService.Line(text: "the rapist", normalizedBox: CGRect(x: 0.15, y: 0.63, width: 0.2, height: 0.03), confidence: 1),
            OCRService.Line(text: "1 000", normalizedBox: CGRect(x: 0.55, y: 0.63, width: 0.2, height: 0.03), confidence: 1)
        ]
        let plan = ScreenshotDocumentAssembler.makePlan(textBlocks: [title], lines: lines, tables: [table], tentativeTables: [table])
        XCTAssertTrue(plan.originalMarkdown.contains("# Document\\-only title"))
        XCTAssertTrue(plan.originalMarkdown.contains("the rapist"))
        XCTAssertTrue(plan.originalMarkdown.contains("1 000"))
        XCTAssertTrue(plan.originalMarkdown.contains("| therapist | 1000 |"))
    }

    func testReviewedTableConsumesMatchingMultilineCellGroupsFromBothOCRSources() {
        let rects: [[CGRect?]] = [
            [CGRect(x: 0.1, y: 0.7, width: 0.4, height: 0.15), CGRect(x: 0.5, y: 0.7, width: 0.4, height: 0.15)],
            [CGRect(x: 0.1, y: 0.55, width: 0.4, height: 0.15), CGRect(x: 0.5, y: 0.55, width: 0.4, height: 0.15)],
            [CGRect(x: 0.1, y: 0.4, width: 0.4, height: 0.15), CGRect(x: 0.5, y: 0.4, width: 0.4, height: 0.15)]
        ]
        let table = ScreenshotTable(rows: [["日期", "时间"],
                                           ["7月8日-8月28日", "周一-周五 (8:00-11:30)"],
                                           ["7月8日-8月28日", "周一-周五 (8:00-11:30)"]],
                                    normalizedBox: CGRect(x: 0.1, y: 0.4, width: 0.8, height: 0.45),
                                    hasMergedCells: false, cellRects: rects)
        var lines: [OCRService.Line] = []
        var blocks: [ScreenshotTextBlock] = []
        for y in [0.55, 0.4] {
            for (text, x, offset) in [("7月8日-", 0.15, 0.09), ("8月28日", 0.15, 0.04),
                                      ("周一-周五", 0.55, 0.09), ("（8:00-11:30）", 0.55, 0.04)] {
                let box = CGRect(x: x, y: y + offset, width: 0.2, height: 0.02)
                lines.append(.init(text: text, normalizedBox: box, confidence: 1))
                blocks.append(.init(text: text, box: box))
            }
        }
        blocks.append(.init(text: "表外说明", box: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.03)))
        let plan = ScreenshotDocumentAssembler.makePlan(textBlocks: blocks, lines: lines, tables: [table], tentativeTables: [table])
        XCTAssertEqual(plan.sourceTexts.filter { $0 == "7月8日-8月28日" }.count, 2)
        XCTAssertEqual(plan.sourceTexts.filter { $0 == "周一-周五 (8:00-11:30)" }.count, 2)
        XCTAssertEqual(plan.sourceTexts.count, 7)
        XCTAssertTrue(plan.sourceTexts.contains("表外说明"))
    }

    func testReviewedTableKeepsAmbiguousCellFragmentsAndCrossingText() {
        let rects: [[CGRect?]] = [[CGRect(x: 0.1, y: 0.5, width: 0.4, height: 0.3),
                                   CGRect(x: 0.5, y: 0.5, width: 0.4, height: 0.3)]]
        let table = ScreenshotTable(rows: [["7月8日-8月28日", "−5"]],
                                    normalizedBox: CGRect(x: 0.1, y: 0.5, width: 0.8, height: 0.3),
                                    hasMergedCells: false, cellRects: rects)
        let lines = [
            OCRService.Line(text: "8月28日", normalizedBox: CGRect(x: 0.15, y: 0.7, width: 0.2, height: 0.02), confidence: 1),
            OCRService.Line(text: "7月8日-", normalizedBox: CGRect(x: 0.15, y: 0.6, width: 0.2, height: 0.02), confidence: 1),
            OCRService.Line(text: "5", normalizedBox: CGRect(x: 0.6, y: 0.7, width: 0.05, height: 0.02), confidence: 1),
            OCRService.Line(text: "跨格说明", normalizedBox: CGRect(x: 0.48, y: 0.55, width: 0.1, height: 0.02), confidence: 1)
        ]
        let blocks = lines.map { ScreenshotTextBlock(text: $0.text, box: $0.normalizedBox) }
        let plan = ScreenshotDocumentAssembler.makePlan(textBlocks: blocks, lines: lines, tables: [table], tentativeTables: [table])
        for text in ["8月28日", "7月8日-", "5", "跨格说明"] {
            XCTAssertTrue(plan.sourceTexts.contains(text), "Unmatched text must remain: \(text)")
        }
        XCTAssertTrue(plan.sourceTexts.contains("−5"))
    }

    func testReviewedTableKeepsCloseButVerticallySeparatedLinesInReadingOrder() {
        let rect = CGRect(x: 0.1, y: 0.5, width: 0.4, height: 0.2)
        let table = ScreenshotTable(rows: [["7月8日-8月28日"]], normalizedBox: rect,
                                    hasMergedCells: false, cellRects: [[rect]])
        let lines = [
            OCRService.Line(text: "8月28日", normalizedBox: CGRect(x: 0.23, y: 0.604, width: 0.1, height: 0.002), confidence: 1),
            OCRService.Line(text: "7月8日-", normalizedBox: CGRect(x: 0.2, y: 0.6, width: 0.1, height: 0.002), confidence: 1)
        ]
        let blocks = lines.map { ScreenshotTextBlock(text: $0.text, box: $0.normalizedBox) }
        let plan = ScreenshotDocumentAssembler.makePlan(textBlocks: blocks, lines: lines, tables: [table], tentativeTables: [table])
        XCTAssertTrue(plan.sourceTexts.contains("8月28日"))
        XCTAssertTrue(plan.sourceTexts.contains("7月8日-"))
    }

    func testReviewedTableKeepsFragmentsWhenReadingOrderIsAmbiguous() {
        let rect = CGRect(x: 0.1, y: 0.5, width: 0.4, height: 0.2)
        let table = ScreenshotTable(rows: [["Alpha Beta"]], normalizedBox: rect,
                                    hasMergedCells: false, cellRects: [[rect]])
        let lines = [
            OCRService.Line(text: "Alpha", normalizedBox: CGRect(x: 0.15, y: 0.6, width: 0.12, height: 0.04), confidence: 1),
            OCRService.Line(text: "Beta", normalizedBox: CGRect(x: 0.29, y: 0.625, width: 0.1, height: 0.04), confidence: 1)
        ]
        let blocks = lines.map { ScreenshotTextBlock(text: $0.text, box: $0.normalizedBox) }
        let plan = ScreenshotDocumentAssembler.makePlan(textBlocks: blocks, lines: lines, tables: [table], tentativeTables: [table])
        XCTAssertTrue(plan.sourceTexts.contains("Alpha"))
        XCTAssertTrue(plan.sourceTexts.contains("Beta"))
        XCTAssertTrue(plan.sourceTexts.contains("Alpha Beta"))
    }

    func testReviewedTableKeepsSideBySideRightToLeftFragments() {
        let rect = CGRect(x: 0.1, y: 0.5, width: 0.6, height: 0.2)
        let table = ScreenshotTable(rows: [["الثاني الأول"]], normalizedBox: rect,
                                    hasMergedCells: false, cellRects: [[rect]])
        let lines = [
            OCRService.Line(text: "الأول", normalizedBox: CGRect(x: 0.45, y: 0.6, width: 0.1, height: 0.03), confidence: 1),
            OCRService.Line(text: "الثاني", normalizedBox: CGRect(x: 0.2, y: 0.6, width: 0.1, height: 0.03), confidence: 1)
        ]
        let blocks = lines.map { ScreenshotTextBlock(text: $0.text, box: $0.normalizedBox) }
        let plan = ScreenshotDocumentAssembler.makePlan(textBlocks: blocks, lines: lines, tables: [table], tentativeTables: [table])
        XCTAssertTrue(plan.sourceTexts.contains("الأول"))
        XCTAssertTrue(plan.sourceTexts.contains("الثاني"))
        XCTAssertTrue(plan.sourceTexts.contains("الثاني الأول"))
    }

    func testReviewedTableGroupsOnlyCompleteGradesAndPreservesOtherWordSpacing() {
        let rects: [[CGRect?]] = [[CGRect(x: 0.1, y: 0.5, width: 0.4, height: 0.3),
                                   CGRect(x: 0.5, y: 0.5, width: 0.4, height: 0.3)]]
        let table = ScreenshotTable(rows: [["一/二年级", "therapist"]],
                                    normalizedBox: CGRect(x: 0.1, y: 0.5, width: 0.8, height: 0.3),
                                    hasMergedCells: false, cellRects: rects)
        let lines = [
            OCRService.Line(text: "一/二", normalizedBox: CGRect(x: 0.15, y: 0.7, width: 0.2, height: 0.02), confidence: 1),
            OCRService.Line(text: "年级", normalizedBox: CGRect(x: 0.15, y: 0.6, width: 0.2, height: 0.02), confidence: 1),
            OCRService.Line(text: "the", normalizedBox: CGRect(x: 0.55, y: 0.7, width: 0.2, height: 0.02), confidence: 1),
            OCRService.Line(text: "rapist", normalizedBox: CGRect(x: 0.55, y: 0.6, width: 0.2, height: 0.02), confidence: 1)
        ]
        let blocks = lines.map { ScreenshotTextBlock(text: $0.text, box: $0.normalizedBox) }
        let plan = ScreenshotDocumentAssembler.makePlan(textBlocks: blocks, lines: lines, tables: [table], tentativeTables: [table])
        XCTAssertEqual(plan.sourceTexts.filter { $0 == "一/二年级" }.count, 1)
        XCTAssertFalse(plan.sourceTexts.contains("一/二"))
        XCTAssertFalse(plan.sourceTexts.contains("年级"))
        XCTAssertTrue(plan.sourceTexts.contains("the"))
        XCTAssertTrue(plan.sourceTexts.contains("rapist"))
        XCTAssertTrue(plan.sourceTexts.contains("therapist"))
    }

    func testTextFallbackKeepsDocumentOnlyTitleAndRepeatedOCRValues() {
        let title = ScreenshotTextBlock(text: "Document-only title", box: CGRect(x: 0.1, y: 0.9, width: 0.6, height: 0.04), style: .heading(1))
        let block = ScreenshotTextBlock(text: "5", box: CGRect(x: 0.1, y: 0.6, width: 0.3, height: 0.2))
        let lines = [
            OCRService.Line(text: "5", normalizedBox: CGRect(x: 0.12, y: 0.74, width: 0.05, height: 0.03), confidence: 1),
            OCRService.Line(text: "5", normalizedBox: CGRect(x: 0.12, y: 0.64, width: 0.05, height: 0.03), confidence: 1),
            OCRService.Line(text: "Other", normalizedBox: CGRect(x: 0.5, y: 0.4, width: 0.2, height: 0.03), confidence: 1)
        ]
        let plan = ScreenshotDocumentAssembler.makePlan(textBlocks: [title, block], lines: lines, tables: [], hasRejectedTable: true)
        XCTAssertTrue(plan.originalMarkdown.contains("# Document\\-only title"))
        XCTAssertTrue(plan.originalMarkdown.contains("Other"))
        XCTAssertGreaterThanOrEqual(plan.originalMarkdown.components(separatedBy: "5").count - 1, 2)
        let ordinary = ScreenshotDocumentAssembler.makePlan(textBlocks: [block], lines: Array(lines.prefix(2)), tables: [])
        XCTAssertGreaterThanOrEqual(ordinary.originalMarkdown.components(separatedBy: "5").count - 1, 2)
    }

    func testDocumentBlockConsumesOnlyAnExactlyMatchedLineGroup() {
        let block = ScreenshotTextBlock(text: "Alpha Beta", box: CGRect(x: 0.1, y: 0.6, width: 0.4, height: 0.2))
        let lines = [
            OCRService.Line(text: "Alpha", normalizedBox: CGRect(x: 0.12, y: 0.74, width: 0.15, height: 0.03), confidence: 1),
            OCRService.Line(text: "Beta", normalizedBox: CGRect(x: 0.12, y: 0.64, width: 0.15, height: 0.03), confidence: 1)
        ]
        let plan = ScreenshotDocumentAssembler.makePlan(textBlocks: [block], lines: lines, tables: [], hasRejectedTable: true)
        XCTAssertEqual(plan.sourceTexts, ["Alpha Beta"])
    }

    func testShortNumberDoesNotMatchPartOfADifferentNumber() {
        let block = ScreenshotTextBlock(text: "15", box: CGRect(x: 0.1, y: 0.6, width: 0.4, height: 0.2))
        let line = OCRService.Line(text: "5", normalizedBox: CGRect(x: 0.12, y: 0.7, width: 0.05, height: 0.03), confidence: 1)
        let plan = ScreenshotDocumentAssembler.makePlan(textBlocks: [block], lines: [line], tables: [])
        XCTAssertTrue(plan.sourceTexts.contains("15"))
        XCTAssertTrue(plan.sourceTexts.contains("5"))
    }

    func testOCRDisagreementInOrderAndNumericPunctuationIsPreserved() {
        let box = CGRect(x: 0.1, y: 0.6, width: 0.5, height: 0.2)
        let reversed = ScreenshotTextBlock(text: "拒绝 批准", box: box)
        let lines = [
            OCRService.Line(text: "批准", normalizedBox: CGRect(x: 0.12, y: 0.74, width: 0.15, height: 0.03), confidence: 1),
            OCRService.Line(text: "拒绝", normalizedBox: CGRect(x: 0.12, y: 0.64, width: 0.15, height: 0.03), confidence: 1)
        ]
        let plan = ScreenshotDocumentAssembler.makePlan(textBlocks: [reversed], lines: lines, tables: [])
        XCTAssertTrue(plan.sourceTexts.contains("批准"))
        XCTAssertTrue(plan.sourceTexts.contains("拒绝"))

        for (document, ocr) in [("5.9", "5"), ("−5", "5"), ("− 5", "5"), ("1,000", "000")] {
            let block = ScreenshotTextBlock(text: document, box: box)
            let line = OCRService.Line(text: ocr, normalizedBox: CGRect(x: 0.12, y: 0.7, width: 0.1, height: 0.03), confidence: 1)
            let candidate = ScreenshotDocumentAssembler.makePlan(textBlocks: [block], lines: [line], tables: [])
            XCTAssertTrue(candidate.sourceTexts.contains(ocr), "OCR difference must remain visible for \(document)")
        }
    }

    func testConsumingPunctuationCannotCreateANewTextMatch() {
        let block = ScreenshotTextBlock(text: "A,B", box: CGRect(x: 0.1, y: 0.6, width: 0.4, height: 0.2))
        let lines = [
            OCRService.Line(text: ",", normalizedBox: CGRect(x: 0.12, y: 0.74, width: 0.05, height: 0.03), confidence: 1),
            OCRService.Line(text: "A B", normalizedBox: CGRect(x: 0.12, y: 0.64, width: 0.15, height: 0.03), confidence: 1)
        ]
        let plan = ScreenshotDocumentAssembler.makePlan(textBlocks: [block], lines: lines, tables: [])
        XCTAssertTrue(plan.sourceTexts.contains(","))
        XCTAssertTrue(plan.sourceTexts.contains("A B"))
    }

    @available(macOS 26.0, *)
    func testRegionRecoveryTargetsUncoveredHalfAndMapsCoordinates() {
        let upperTable = CGRect(x: 0.1, y: 0.65, width: 0.8, height: 0.25)
        let lowerLines = (0..<8).map { index in
            OCRService.Line(text: "Line \(index)", normalizedBox: CGRect(x: 0.2, y: 0.1 + CGFloat(index) * 0.03, width: 0.3, height: 0.02), confidence: 1)
        }
        let insideUpper = OCRService.Line(text: "Inside", normalizedBox: CGRect(x: 0.2, y: 0.7, width: 0.3, height: 0.02), confidence: 1)
        let regions = ScreenshotRegionRecovery.candidateRegions(lines: lowerLines + [insideUpper], rawRegions: [upperTable])
        XCTAssertEqual(regions, [CGRect(x: 0, y: 0, width: 1, height: 0.5)])
        XCTAssertTrue(ScreenshotRegionRecovery.candidateRegions(lines: lowerLines, rawRegions: []).isEmpty)

        let local = CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4)
        let mapped = ScreenshotRegionRecovery.map(local, into: regions[0])
        XCTAssertEqual(mapped.minY, 0.1, accuracy: 0.0001)
        XCTAssertEqual(mapped.height, 0.2, accuracy: 0.0001)
        XCTAssertTrue(ScreenshotRegionRecovery.overlaps(mapped, mapped))
        XCTAssertFalse(ScreenshotRegionRecovery.overlaps(mapped, upperTable))
        XCTAssertTrue(ScreenshotRegionRecovery.isSeparateCandidate(local, region: regions[0], rawRegions: [upperTable], existing: []))
        XCTAssertFalse(ScreenshotRegionRecovery.isSeparateCandidate(local, region: regions[0], rawRegions: [mapped], existing: []))
        XCTAssertFalse(ScreenshotRegionRecovery.isSeparateCandidate(CGRect(x: 0.1, y: 0.8, width: 0.3, height: 0.2),
                                                                     region: regions[0], rawRegions: [], existing: []))
    }

    func testTallTableSortsByTopEdgeInsteadOfMidpoint() {
        let table = ScreenshotTable(rows: [["Header", "Value"], ["A", "1"]],
                                    normalizedBox: CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.8), hasMergedCells: false)
        let aside = ScreenshotTextBlock(text: "Side note", box: CGRect(x: 0.6, y: 0.65, width: 0.3, height: 0.08))
        let plan = ScreenshotDocumentAssembler.makePlan(textBlocks: [aside], lines: [], tables: [table])
        let output = plan.originalMarkdown
        XCTAssertLessThan(output.range(of: "Header")!.lowerBound, output.range(of: "Side note")!.lowerBound)
    }
}

private actor ScreenshotTranslatorCounter {
    var calls = 0
    func record() { calls += 1 }
}

private struct ScreenshotFakeOwnKey: ScreenshotStyledTranslator {
    let response: ScreenshotStyledText
    let counter: ScreenshotTranslatorCounter

    func translate(_ texts: [String], to target: TargetLanguage, context: SelectionFetcher.TextContext?) async throws -> [String] {
        await counter.record()
        return [response.text]
    }

    func translateStyled(_ items: [ScreenshotStyledText], to target: TargetLanguage, context: SelectionFetcher.TextContext?) async throws -> [ScreenshotStyledText] {
        await counter.record()
        return [response]
    }
}

private struct ScreenshotFakeTrial: ScreenshotStyledTranslator, ScreenshotTrialBillingRoute {
    let response: ScreenshotStyledText
    let counter: ScreenshotTranslatorCounter
    var didSettle = true

    func translateScreenshot(_ items: [ScreenshotStyledText], to target: TargetLanguage, context: SelectionFetcher.TextContext?) async throws -> ScreenshotTrialResult {
        await counter.record()
        return .init(items: [response], didSettle: didSettle)
    }

    func translate(_ texts: [String], to target: TargetLanguage, context: SelectionFetcher.TextContext?) async throws -> [String] {
        await counter.record()
        return [response.text]
    }

    func translateStyled(_ items: [ScreenshotStyledText], to target: TargetLanguage, context: SelectionFetcher.TextContext?) async throws -> [ScreenshotStyledText] {
        await counter.record()
        return [response]
    }
}
