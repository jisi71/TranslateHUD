import AppKit
import ImageIO
import Vision
import XCTest
@testable import TranslateHUD

final class ScreenshotTableRecognizerTests: XCTestCase {
    private let expected = [["Product", "Quarter", "Revenue"], ["Alpha", "Q1", "100"],
                            ["Beta", "", "200"], ["Gamma", "Q3", "300"]]

    func testTranslatedCellsKeepRowsColumnsAndEmptyCells() throws {
        let input = ScreenshotTable(rows: [["Name", "Name | ID", "Value"], ["A", "", "10"], ["B", "Q3", "two\nlines"]],
                                    normalizedBox: CGRect(x: 0, y: 0, width: 1, height: 1), hasMergedCells: false)
        let translated = ["名称", "名称 | 编号", "数值", "甲", "10", "乙", "第三季", "两\n行"]
        let output = try XCTUnwrap(input.replacingNonEmptyCells(translated))
        XCTAssertEqual(output.rows, [["名称", "名称 | 编号", "数值"], ["甲", "", "10"], ["乙", "第三季", "两\n行"]])
        XCTAssertNil(input.replacingNonEmptyCells(Array(translated.dropLast())))
        XCTAssertNil(input.replacingNonEmptyCells(translated + ["额外译文"]))

        let pieces = MarkdownDisplay.prosePieces(from: output.markdown)
        guard case let .table(rows) = pieces.first else { return XCTFail("Expected a visible Markdown table") }
        XCTAssertEqual(rows.count, 3)
        XCTAssertTrue(rows.allSatisfy { $0.count == 3 })
        XCTAssertEqual(rows[1], ["甲", "", "10"])
        XCTAssertEqual(rows[2], ["乙", "第三季", "两 行"])
        let rendered = MarkdownDisplay.styled(rows[0][1], role: .translation, colors: .dark)
        XCTAssertEqual(String(rendered.characters), "名称 | 编号")
    }

    func testBorderlessCandidateIsSeparateFromAutomaticFallback() throws {
        for name in ["borderless", "aligned-prose"] {
            let image = try fixture(name)
            let lines = try recognizeLines(image)
            XCTAssertTrue(ScreenshotTableRecognizer.inferredTables(from: image, lines: lines).isEmpty)
            let candidate = try XCTUnwrap(ScreenshotTableRecognizer.borderlessCandidate(from: image, lines: lines))
            XCTAssertEqual(candidate.rows, expected)
            XCTAssertNotNil(candidate.table.cellRects[0][0])
            XCTAssertNil(candidate.table.cellRects[2][1], "An empty unruled cell has no observed text bounds")
        }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/ScreenshotTables")
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("borderless.png")),
                       try Data(contentsOf: root.appendingPathComponent("aligned-prose.png")))
    }

    func testUnrelatedTitleRejectsBorderlessCandidate() throws {
        let image = try fixture("unruled")
        XCTAssertNil(ScreenshotTableRecognizer.borderlessCandidate(from: image, lines: try recognizeLines(image)))
    }

    func testCellMarkdownTreatsOCRContentAsLiteralText() throws {
        let cells = ["*Required*", "[label](url)", "`a|b`", "&#124;", "A < B & C"]
        let input = ScreenshotTable(rows: [cells], normalizedBox: .zero, hasMergedCells: false)
        guard case let .table(rows) = MarkdownDisplay.prosePieces(from: input.markdown).first else {
            return XCTFail("Expected a Markdown table")
        }
        XCTAssertEqual(rows[0].count, cells.count)
        for (cell, expected) in zip(rows[0], cells) {
            XCTAssertEqual(String(MarkdownDisplay.styled(cell, role: .translation, colors: .dark).characters), expected)
        }
    }

    func testSingleMissingBorderIsRejectedIn36RowGrid() throws {
        let lines = [OCRService.Line(text: "A", normalizedBox: CGRect(x: 0.1, y: 0.96, width: 0.03, height: 0.01), confidence: 1),
                     OCRService.Line(text: "B", normalizedBox: CGRect(x: 0.39, y: 0.96, width: 0.03, height: 0.01), confidence: 1)]
        let intact = ScreenshotTableRecognizer.inferredTables(from: try fixture("36rows"), lines: lines)
        XCTAssertEqual(intact.first?.rows.count, 36)
        let merged = ScreenshotTableRecognizer.inferredTables(from: try fixture("36rows-merged"), lines: lines)
        XCTAssertTrue(merged.isEmpty)
    }

    func testRuledGridFallbackUsesRealVisionTextAndRetainsEmptyCell() throws {
        let image = try fixture("ruled")
        let lines = try recognizeLines(image)
        let table = try XCTUnwrap(ScreenshotTableRecognizer.inferredTables(from: image, lines: lines).first)
        XCTAssertEqual(table.rows, expected)
        XCTAssertFalse(table.hasMergedCells)
        let firstCell = try XCTUnwrap(table.cellRects[0][0])
        let product = try XCTUnwrap(lines.first { $0.text == "Product" })
        XCTAssertTrue(firstCell.contains(CGPoint(x: product.normalizedBox.midX, y: product.normalizedBox.midY)))
        XCTAssertNotNil(table.cellRects[2][1], "A ruled blank cell has known grid boundaries")
        let replaced = try XCTUnwrap(table.replacingNonEmptyCells(table.nonEmptyCells))
        XCTAssertEqual(replaced.cellRects, table.cellRects)
    }

    func testUnruledAndMergedGridFallbackDeclinesToGuess() throws {
        for name in ["unruled", "merged"] {
            let image = try fixture(name)
            let lines = try recognizeLines(image)
            XCTAssertTrue(ScreenshotTableRecognizer.inferredTables(from: image, lines: lines).isEmpty, name)
        }
    }

    func testMixedChineseEnglishAndLightGrid() async throws {
        let image = try fixture("mixed-zh")
        let lines = try recognizeLines(image)
        let expected = [["产品", "Quarter", "金额"], ["苹果", "Q1", "100"], ["香蕉", "", "200"], ["橙子", "Q3", "300"]]
        XCTAssertEqual(ScreenshotTableRecognizer.inferredTables(from: image, lines: lines).first?.rows, expected)
        if #available(macOS 26, *) {
            let documents = try await RecognizeDocumentsRequest().perform(on: image)
            let assessment = try XCTUnwrap(documents.map { ScreenshotTableRecognizer.assess(from: $0.document, image: image, lines: lines) }.first)
            XCTAssertEqual(assessment.tables.first?.rows, expected)
        }
    }

    func testRuledMultilineCellStaysInItsCell() async throws {
        let image = try fixture("multiline")
        let lines = try recognizeLines(image)
        let table = try XCTUnwrap(ScreenshotTableRecognizer.inferredTables(from: image, lines: lines).first)
        XCTAssertEqual(table.rows[1], ["Alpha Plus", "Q1", "100"])
        if #available(macOS 26, *) {
            let documents = try await RecognizeDocumentsRequest().perform(on: image)
            let assessment = try XCTUnwrap(documents.map { ScreenshotTableRecognizer.assess(from: $0.document, image: image, lines: lines) }.first)
            XCTAssertEqual(assessment.tables.first?.rows[1], ["Alpha Plus", "Q1", "100"])
        }
    }

    func testSeparatedGridsAreNotAssumedToBeSeparateTables() async throws {
        for name in ["two-tables", "merged-fullwidth"] {
        let image = try fixture(name)
        let lines = try recognizeLines(image)
        let fallback = ScreenshotTableRecognizer.assessFallback(from: image, lines: lines)
        XCTAssertTrue(fallback.tables.isEmpty)
        XCTAssertTrue(fallback.rejected.contains(.ambiguousGrid))
        if #available(macOS 26, *) {
            let documents = try await RecognizeDocumentsRequest().perform(on: image)
            let assessment = try XCTUnwrap(documents.map { ScreenshotTableRecognizer.assess(from: $0.document, image: image, lines: lines) }.first)
            XCTAssertTrue(assessment.tables.isEmpty)
            XCTAssertTrue(assessment.rejected.contains(.ambiguousGrid))
        }
        }
    }

    func testFalseSpansAcrossVisibleDividersAreRejected() async throws {
        let image = try fixture("merged-fullwidth-framed")
        let lines = try recognizeLines(image)
        XCTAssertTrue(ScreenshotTableRecognizer.inferredTables(from: image, lines: lines).isEmpty)
        if #available(macOS 26, *) {
            let documents = try await RecognizeDocumentsRequest().perform(on: image)
            let assessment = try XCTUnwrap(documents.map { ScreenshotTableRecognizer.assess(from: $0.document, image: image, lines: lines) }.first)
            XCTAssertTrue(assessment.tables.isEmpty)
            XCTAssertTrue(assessment.reviewRequired.allSatisfy {
                !ScreenshotTableRecognizer.supportsAutomaticCandidate($0, image: image)
            })
        }
    }

    func testRuleEvidenceIsLocalToEachTable() async throws {
        guard #available(macOS 26, *) else { throw XCTSkip("RecognizeDocumentsRequest requires macOS 26") }
        let image = try fixture("ruled-and-borderless")
        let lines = try recognizeLines(image)
        let documents = try await RecognizeDocumentsRequest().perform(on: image)
        let assessment = try XCTUnwrap(documents.map { ScreenshotTableRecognizer.assess(from: $0.document, image: image, lines: lines) }.first)
        XCTAssertEqual(assessment.tables.count, 1)
        XCTAssertEqual(assessment.reviewRequired.count, 1)
        XCTAssertTrue(assessment.tables.allSatisfy { $0.rows == expected })
        XCTAssertTrue(assessment.reviewRequired.allSatisfy { $0.rows == expected })
        XCTAssertTrue(assessment.rejected.isEmpty)
    }

    func testMacOS26RequiresConfirmationForBorderlessGridAndIdenticalProse() async throws {
        guard #available(macOS 26, *) else { throw XCTSkip("RecognizeDocumentsRequest requires macOS 26") }
        for name in ["borderless", "aligned-prose"] {
        let image = try fixture(name)
        let lines = try recognizeLines(image)
        let documents = try await RecognizeDocumentsRequest().perform(on: image)
        let assessment = try XCTUnwrap(documents.map { ScreenshotTableRecognizer.assess(from: $0.document, image: image, lines: lines) }.first)
        XCTAssertTrue(assessment.tables.isEmpty)
        XCTAssertEqual(assessment.reviewRequired.first?.rows, expected)
        XCTAssertNotNil(assessment.reviewRequired.first?.cellRects[0][0])
        XCTAssertTrue(assessment.rejected.isEmpty)
        }
    }

    func testMacOS26DocumentVisionReadsRealGrid() async throws {
        guard #available(macOS 26, *) else { throw XCTSkip("RecognizeDocumentsRequest requires macOS 26") }
        let image = try fixture("ruled")
        let lines = try recognizeLines(image)
        let documents = try await RecognizeDocumentsRequest().perform(on: image)
        let assessment = try XCTUnwrap(documents.map { ScreenshotTableRecognizer.assess(from: $0.document, image: image, lines: lines) }.first)
        XCTAssertTrue(assessment.rejected.isEmpty)
        let table = try XCTUnwrap(assessment.tables.first)
        XCTAssertEqual(table.rows, expected)
        XCTAssertFalse(table.hasMergedCells)
    }

    func testWhitespaceOnlyOCRDisagreementRequiresCellReview() async throws {
        guard #available(macOS 26, *) else { throw XCTSkip("RecognizeDocumentsRequest requires macOS 26") }
        let image = try fixture("ruled")
        let lines = try recognizeLines(image)
        XCTAssertEqual(lines.filter { $0.text == "Product" }.count, 1)
        let documents = try await RecognizeDocumentsRequest().perform(on: image)
        let document = try XCTUnwrap(documents.first?.document)
        for changed in ["Pro duct", "Pro  duct"] {
            let revised = lines.map { line in
                line.text == "Product" ? OCRService.Line(text: changed, normalizedBox: line.normalizedBox, confidence: line.confidence) : line
            }
            let assessment = ScreenshotTableRecognizer.assess(from: document, image: image, lines: revised)
            XCTAssertTrue(assessment.tables.isEmpty)
            XCTAssertTrue(assessment.rejected.isEmpty)
            let table = try XCTUnwrap(assessment.reviewRequired.first)
            XCTAssertEqual(assessment.reviewRequired.count, 1)
            XCTAssertEqual(table.rows, expected)
            XCTAssertNotNil(table.cellRects[0][0])
            XCTAssertNotNil(table.cellRects[2][1], "Empty cells keep their grid position")
        }
    }

    func testDifferentOCRTextIsNotPromotedToReviewCandidate() async throws {
        guard #available(macOS 26, *) else { throw XCTSkip("RecognizeDocumentsRequest requires macOS 26") }
        let image = try fixture("ruled")
        let lines = try recognizeLines(image)
        XCTAssertEqual(lines.filter { $0.text == "Product" }.count, 1)
        let revised = lines.map { line in
            line.text == "Product" ? OCRService.Line(text: "Proxuct", normalizedBox: line.normalizedBox, confidence: line.confidence) : line
        }
        let documents = try await RecognizeDocumentsRequest().perform(on: image)
        let document = try XCTUnwrap(documents.first?.document)
        let assessment = ScreenshotTableRecognizer.assess(from: document, image: image, lines: revised)
        XCTAssertTrue(assessment.tables.isEmpty)
        XCTAssertTrue(assessment.reviewRequired.isEmpty)
        XCTAssertEqual(assessment.rejected, [.textMismatch])
    }

    func testMissingDocumentTablesOfferFallbackOnlyOnceWithoutOverridingOtherResults() {
        let table = ScreenshotTable(rows: [["A", "B"], ["C", ""]], normalizedBox: CGRect(x: 0, y: 0, width: 1, height: 1), hasMergedCells: false)
        let empty = ScreenshotTableRecognizer.Assessment(tables: [], rejected: [])
        let fallback = ScreenshotTableRecognizer.Assessment(tables: [table], rejected: [])
        let combined = ScreenshotTableRecognizer.combinedDocumentAssessments([empty, empty], tableCounts: [0, 0], fallback: fallback)
        XCTAssertTrue(combined.tables.isEmpty)
        XCTAssertEqual(combined.reviewRequired, [table])

        let accepted = ScreenshotTableRecognizer.Assessment(tables: [table], rejected: [])
        let mixed = ScreenshotTableRecognizer.combinedDocumentAssessments([accepted, empty], tableCounts: [1, 0], fallback: fallback)
        XCTAssertEqual(mixed.tables, [table])
        XCTAssertTrue(mixed.reviewRequired.isEmpty)

        let rejected = ScreenshotTableRecognizer.Assessment(tables: [], rejected: [.mergedCells])
        let unsafe = ScreenshotTableRecognizer.combinedDocumentAssessments([rejected, empty], tableCounts: [1, 0], fallback: fallback)
        XCTAssertEqual(unsafe.rejected, [.mergedCells])
        XCTAssertTrue(unsafe.reviewRequired.isEmpty)

        let uncertainFallback = ScreenshotTableRecognizer.Assessment(tables: [table], rejected: [.ambiguousGrid])
        let uncertain = ScreenshotTableRecognizer.combinedDocumentAssessments([empty], tableCounts: [0], fallback: uncertainFallback)
        XCTAssertTrue(uncertain.tables.isEmpty)
        XCTAssertTrue(uncertain.reviewRequired.isEmpty)
        XCTAssertEqual(uncertain.rejected, [.ambiguousGrid])
    }

    func testDuplicateObservationsAreDeduplicatedButSeparateTablesArePreserved() {
        let top = ScreenshotTable(rows: [["Name", "Value"], ["One", "1"]],
                                  normalizedBox: CGRect(x: 0.1, y: 0.6, width: 0.8, height: 0.3), hasMergedCells: false)
        let bottom = ScreenshotTable(rows: top.rows, normalizedBox: CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.3), hasMergedCells: false)
        let duplicate = ScreenshotTable(rows: top.rows, normalizedBox: CGRect(x: 0.1, y: 0.6, width: 0.8, height: 0.3), hasMergedCells: false)
        let result = ScreenshotTableRecognizer.consolidate(accepted: [top], review: [duplicate, bottom], rejected: [])
        XCTAssertEqual(result.tables, [top])
        XCTAssertEqual(result.reviewRequired, [bottom])
        XCTAssertTrue(result.rejected.isEmpty)
    }

    func testConflictingOverlappingObservationsFallBackToText() {
        let box = CGRect(x: 0.1, y: 0.5, width: 0.8, height: 0.3)
        let first = ScreenshotTable(rows: [["Name", "Value"], ["One", "1"]], normalizedBox: box, hasMergedCells: false)
        let conflicting = ScreenshotTable(rows: [["Name", "Value"], ["One", "2"]], normalizedBox: box, hasMergedCells: false)
        let result = ScreenshotTableRecognizer.consolidate(accepted: [], review: [first, conflicting], rejected: [])
        XCTAssertTrue(result.tables.isEmpty)
        XCTAssertTrue(result.reviewRequired.isEmpty)
        XCTAssertEqual(result.rejected, [.ambiguousGrid])
        let secondDocument = ScreenshotTableRecognizer.Assessment(tables: [], rejected: [], reviewRequired: [first])
        let combined = ScreenshotTableRecognizer.combinedDocumentAssessments([result, secondDocument], tableCounts: [2, 1],
                                                                            fallback: .init(tables: [], rejected: []))
        XCTAssertTrue(combined.tables.isEmpty)
        XCTAssertTrue(combined.reviewRequired.isEmpty)
        XCTAssertEqual(combined.rejected, [.ambiguousGrid])
    }

    func testMacOS26DeclinesUnruledAndMergedTableCandidates() async throws {
        guard #available(macOS 26, *) else { throw XCTSkip("RecognizeDocumentsRequest requires macOS 26") }
        for name in ["unruled", "merged"] {
            let image = try fixture(name)
            let lines = try recognizeLines(image)
            let documents = try await RecognizeDocumentsRequest().perform(on: image)
            let assessment = try XCTUnwrap(documents.map { ScreenshotTableRecognizer.assess(from: $0.document, image: image, lines: lines) }.first)
            XCTAssertTrue(assessment.tables.isEmpty, name)
            XCTAssertFalse(assessment.rejected.isEmpty, "Expected an explicit rejection for \(name)")
        }
    }

    private func fixture(_ name: String) throws -> CGImage {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let url = root.appendingPathComponent("Fixtures/ScreenshotTables/\(name).png")
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    private func recognizeLines(_ image: CGImage) throws -> [OCRService.Line] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US", "ja-JP", "ko-KR", "fr-FR", "de-DE", "es-ES", "it-IT", "pt-BR", "ru-RU"]
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { item in
            guard let text = item.topCandidates(1).first else { return nil }
            return OCRService.Line(text: text.string, normalizedBox: item.boundingBox, confidence: text.confidence)
        }
    }
}

extension ScreenshotTableRecognizerTests {
    func testPartialRulesJoinWrappedTextOnlyWithinItsCell() throws {
        func line(_ value: String, _ x: CGFloat, _ y: CGFloat) -> OCRService.Line {
            .init(text: value, normalizedBox: CGRect(x: x, y: y, width: 0.14, height: 0.04), confidence: 1)
        }
        let lines = [
            line("Team", 0.1, 0.91), line("Task", 0.4, 0.91), line("Notes", 0.7, 0.91),
            line("North", 0.1, 0.62), line("Build", 0.4, 0.72), line("材料", 0.7, 0.72),
            line("清单", 0.7, 0.65), line("Review", 0.4, 0.48), line("on site", 0.7, 0.48),
            line("South", 0.1, 0.2), line("Ship", 0.4, 0.2), line("by train", 0.7, 0.2)
        ]
        let rules = [CGRect(x: 0, y: 0.84, width: 1, height: 0.002),
                     CGRect(x: 0.3, y: 0.56, width: 0.7, height: 0.002),
                     CGRect(x: 0, y: 0.34, width: 1, height: 0.002)]
        let table = try XCTUnwrap(ScreenshotTableRecognizer.ruledTable(lines: lines.reversed(), rules: rules))
        XCTAssertEqual(table.rows, [["Team", "Task", "Notes"], ["North", "Build", "材料清单"],
                                    ["", "Review", "on site"], ["South", "Ship", "by train"]])
        XCTAssertEqual(table.spans, [.init(row: 1, column: 0, rowCount: 2, columnCount: 1)])
        XCTAssertNil(ScreenshotTableRecognizer.ruledTable(lines: lines, rules: []))
        XCTAssertNil(ScreenshotTableRecognizer.ruledTable(lines: lines + [line("crossing", 0.4, 0.55)], rules: rules))
        XCTAssertNil(ScreenshotTableRecognizer.ruledTable(lines: Array(lines.dropLast()), rules: rules))
    }
}
