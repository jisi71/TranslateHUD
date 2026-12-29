import AppKit
import CoreGraphics
import XCTest
@testable import TranslateHUD

final class ScreenshotFocusedOCRTests: XCTestCase {
    private typealias Focus = ScreenshotFocusedOCR

    private func line(_ text: String, confidence: Float = 1, x: CGFloat = 0.1,
                      y: CGFloat = 0.5) -> OCRService.Line {
        .init(text: text, normalizedBox: CGRect(x: x, y: y, width: 0.46, height: 0.06),
              confidence: confidence)
    }

    private func candidates(_ lines: OCRService.Line...) -> [Focus.Candidate] {
        Focus.candidates(lines, width: 1200, height: 600)
    }

    func testDistinctiveBrandCanTriggerDespiteHighInitialConfidence() throws {
        let item = try XCTUnwrap(candidates(line("Route via CIoudflare.")).first)
        XCTAssertEqual(item.replacement, "Route via Cloudflare.")
        XCTAssertTrue(item.brand)
        XCTAssertFalse(item.weak)
        XCTAssertFalse(item.edge)
        XCTAssertTrue(Focus.agrees(item, reading: "Route via Cloudflare.", confidence: 0.5))
        XCTAssertFalse(Focus.agrees(item, reading: "Route via Cloudflare.", confidence: 0.49))
        XCTAssertFalse(Focus.agrees(item, reading: "Cloudflare", confidence: 1))
        XCTAssertFalse(Focus.agrees(item, reading: "Route via CIoudflare.", confidence: 1))
        XCTAssertFalse(Focus.agrees(item, reading: "Route via cloudflare.", confidence: 1))
    }

    func testSingleGlyphMustRecoverTheExactCatalogSpelling() {
        XCTAssertEqual(candidates(line("Calls via TwiIio")).map(\.replacement), ["Calls via Twilio"])
        XCTAssertEqual(candidates(line("Use 0mniFocus")).map(\.replacement), ["Use OmniFocus"])
        for text in ["Cloudflare", "CIoudfIare", "CIoudFlare", "TwiIIO", "CIoudflareTools"] {
            XCTAssertTrue(candidates(line(text)).isEmpty, text)
        }
    }

    func testLiteralIdentifiersAndAmbiguousTermsStayUntouched() {
        for text in ["VLM", "URI", "URL", "DL", "SLO", "OAuth", "SIack", "OutIook",
                     "1000101", "CIoudflare_ID", "https://CIoudflare.example/path",
                     "support@CIoudflare.example", "Run `CIoudflare` here.", "/usr/share/CIoudflare"] {
            XCTAssertTrue(candidates(line(text, confidence: 0.52, x: 0.001)).isEmpty, text)
        }
    }

    func testOrdinaryWordNeedsCorroborationAndAnIndependentRisk() throws {
        let witness = line("The building opens soon.", y: 0.75)
        let weak = line("Old bui1ding entrance", confidence: 0.72)
        XCTAssertTrue(candidates(weak).isEmpty)
        XCTAssertTrue(candidates(line(weak.text), witness).isEmpty)
        let candidate = try XCTUnwrap(candidates(weak, witness).first)
        XCTAssertEqual(candidate.replacement, "Old building entrance")
        XCTAssertTrue(candidate.weak)
        XCTAssertFalse(candidate.edge)
        XCTAssertFalse(candidate.brand)

        // The same horizontal margin is 6 px against a 36 px line height.
        let near = try XCTUnwrap(candidates(line(weak.text, x: 0.005), witness).first)
        XCTAssertEqual(near.replacement, candidate.replacement)
        XCTAssertTrue(near.edge)
        XCTAssertFalse(near.weak)
        XCTAssertTrue(candidates(line(weak.text, x: 0.04), witness).isEmpty)
    }

    func testCorrectingHeadingPreservesStrongRunAndHeadingLevel() throws {
        let item = try XCTUnwrap(candidates(line("Contact TwiIio")).first)
        let plan = ScreenshotTranslationPlan(blocks: [.text(runs: [
            .init(text: "Contact ", isStrong: false), .init(text: "TwiIio", isStrong: true)
        ], heading: 2)])
        let corrected = try XCTUnwrap(Focus.apply(item, to: plan))
        XCTAssertEqual(corrected.sourceTexts, ["Contact Twilio"])
        XCTAssertEqual(corrected.sourceItems[0].boldRanges, [.init(start: 8, end: 14)])
        guard case .text(_, let heading) = corrected.blocks.first else { return XCTFail("Lost heading") }
        XCTAssertEqual(heading, 2)
        XCTAssertTrue(corrected.sourceIsRepresentable)
    }

    func testCorrectingMergedCellKeepsStyledTextInSyncWithRows() throws {
        let item = try XCTUnwrap(candidates(line("Via CIoudflare")).first)
        let span = ScreenshotCellSpan(row: 1, column: 0, rowCount: 2, columnCount: 1)
        let rows = [["Provider", "Region"], ["Via CIoudflare", "East"], ["", "West"]]
        var styles = rows.map { $0.map { [ScreenshotTextRun(text: $0, isStrong: false)] } }
        styles[1][0] = [.init(text: "Via ", isStrong: false), .init(text: "CIoudflare", isStrong: true)]
        styles[2][0] = []
        let plan = ScreenshotTranslationPlan(blocks: [.table(rows: rows, cellRuns: styles, spans: [span])])
        let corrected = try XCTUnwrap(Focus.apply(item, to: plan))
        XCTAssertTrue(corrected.sourceIsRepresentable)
        XCTAssertEqual(corrected.tableSpans, [[span]])
        XCTAssertEqual(corrected.sourceTexts, ["Provider", "Region", "Via Cloudflare", "East", "West"])
        XCTAssertEqual(corrected.sourceItems[2].boldRanges, [.init(start: 4, end: 14)])
        XCTAssertNoThrow(try corrected.render(corrected.sourceItems))
    }

    func testRepeatedAndMissingSourceLinesCannotBeReplacedGlobally() throws {
        let item = try XCTUnwrap(candidates(line("Via CIoudflare")).first)
        let block = ScreenshotTranslationPlan.Block.text(runs: [.init(text: "Via CIoudflare", isStrong: false)],
                                                       heading: nil)
        let table = ScreenshotTranslationPlan.Block.table(rows: [["Provider", "Status"], ["Via CIoudflare", "Up"]])
        XCTAssertNil(Focus.apply(item, to: .init(blocks: [block, table])))
        XCTAssertNil(Focus.apply(item, to: .init(blocks: [.text(runs: [
            .init(text: "Only CIoudflare", isStrong: false)
        ], heading: nil)])))
    }
    func testCellEdgeIsIndependentOfScreenshotEdge() throws {
        let lines = [line("Old bui1ding entrance"), line("Enter the building", y: 0.75)]
        XCTAssertTrue(Focus.candidates(lines, width: 1200, height: 600).isEmpty)
        let near = CGRect(x: 0.096, y: 0.4, width: 0.6, height: 0.28)
        let picks = Focus.candidates(lines, width: 1200, height: 600, cells: [near])
        XCTAssertEqual(picks.first?.edge, true)
        XCTAssertEqual(picks.first?.replacement, "Old building entrance")
        XCTAssertTrue(Focus.candidates([lines[0]], width: 1200, height: 600, cells: [near]).isEmpty)
    }

    func testBlankCheckKeepsSingleFaintPixelAndBorderText() throws {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 120, height: 90,
            bitsPerComponent: 8, bytesPerRow: 480, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let bounds = CGRect(x: 0, y: 0, width: 120, height: 90)
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(bounds)
        ctx.setStrokeColor(CGColor(gray: 0, alpha: 1))
        ctx.stroke(bounds, width: 2)
        XCTAssertTrue(OCRService.hasBlankInterior(try XCTUnwrap(ctx.makeImage())))
        ctx.setFillColor(CGColor(red: 1, green: 0.99, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 3, y: 45, width: 1, height: 1))
        XCTAssertFalse(OCRService.hasBlankInterior(try XCTUnwrap(ctx.makeImage())))
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        ctx.fill(CGRect(x: 58, y: 30, width: 2, height: 17))
        XCTAssertFalse(OCRService.hasBlankInterior(try XCTUnwrap(ctx.makeImage())))
    }

    func testExistingCodePlanCannotBeCorrected() throws {
        let item = try XCTUnwrap(candidates(line("Via CIoudflare")).first)
        let plan = ScreenshotTranslationPlan(blocks: [.text(runs: [
            .init(text: "Via CIoudflare", isStrong: false)
        ], heading: nil)], isCodeListing: true)
        XCTAssertNil(Focus.apply(item, to: plan))
    }

    func testUniformCellsSkipVisionWithoutAddingAReviewNotice() async throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 100, height: 80, bitsPerComponent: 8,
            bytesPerRow: 400, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 100, height: 80))
        let image = NSImage(cgImage: try XCTUnwrap(context.makeImage()), size: NSSize(width: 100, height: 80))
        let table = ScreenshotTable(rows: [["Item", "Notes"], ["Oak", ""]],
                                    normalizedBox: CGRect(x: 0, y: 0, width: 1, height: 1),
                                    hasMergedCells: false,
                                    cellRects: [[nil, nil], [nil, CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5)]])
        let counters = ScreenshotOCRMetrics()
        let result = await ScreenshotOCRMetrics.$current.withValue(counters) {
            await OCRService.recoverEmptyCells(image: image, table: table)
        }
        XCTAssertEqual(result.table, table)
        XCTAssertFalse(result.needsTextReview)
        XCTAssertEqual(counters.snapshot, ["blankSkipped": 1])
    }
}

extension ScreenshotFocusedOCRTests {
    private func hanPair(_ a: String, _ b: String, sameColumn: Bool = true,
                         duplicate: Bool = false) -> [ScreenshotHanCellReview.Pair] {
        let first = CGRect(x: 0.05, y: 0.45, width: 0.35, height: 0.25)
        let second = first.offsetBy(dx: sameColumn ? 0 : 0.5, dy: -0.32)
        let table = ScreenshotTable(rows: [["甲", "乙"], [duplicate ? a + a : a + "备注", "其他"],
                                          sameColumn ? [b, ""] : ["", b]],
                                    normalizedBox: CGRect(x: 0, y: 0, width: 1, height: 1),
                                    hasMergedCells: false, cellRects: [[nil, nil], [first, nil],
                                        sameColumn ? [second, nil] : [nil, second]])
        func entry(_ value: String, _ cell: CGRect) -> OCRService.Line {
            .init(text: value, normalizedBox: CGRect(x: cell.minX + 0.02, y: cell.midY - 0.03,
                                                     width: 0.025 * CGFloat(value.count), height: 0.06),
                  confidence: 1)
        }
        return ScreenshotHanCellReview.pairs(table, lines: [entry(a, first), entry(b, second)], width: 800, height: 400)
    }

    func testShortHanComparisonRequiresOneUnambiguousDifferenceInOneColumn() {
        XCTAssertEqual(hanPair("工程进度", "工程迸度").count, 1)
        XCTAssertTrue(hanPair("工程进度", "工程迸度", sameColumn: false).isEmpty)
        XCTAssertTrue(hanPair("工程进度", "工程迸度", duplicate: true).isEmpty)
        XCTAssertTrue(hanPair("工程进度", "工程结果").isEmpty)
        XCTAssertTrue(hanPair("工程进度", "工程进度").isEmpty)
        XCTAssertTrue(hanPair("预计第1期", "预计第2期").isEmpty)
        XCTAssertTrue(hanPair("型号A系列", "型号B系列").isEmpty)
    }

    func testDifferentReadingsAndNovelTextCannotOverrideTableContent() throws {
        let a = "线路检修", b = "线路检俢"
        let pair = try XCTUnwrap(hanPair(a, b).first)
        XCTAssertNil(ScreenshotHanCellReview.correction(pair, first: a, second: b))
        XCTAssertNil(ScreenshotHanCellReview.correction(pair, first: a, second: nil))
        XCTAssertNil(ScreenshotHanCellReview.correction(pair, first: "线路检查", second: "线路检查"))
        let result = try XCTUnwrap(ScreenshotHanCellReview.correction(pair, first: a, second: a))
        XCTAssertEqual(result.0.row, 2)
        XCTAssertEqual(result.1, a)
    }

    func testPoorVisualEvidenceDoesNotMergeSimilarPhrases() throws {
        let pair = try XCTUnwrap(hanPair("检查前门", "检查后门").first)
        let context = try XCTUnwrap(CGContext(data: nil, width: 800, height: 400, bitsPerComponent: 8,
            bytesPerRow: 800, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 800, height: 400))
        XCTAssertFalse(ScreenshotHanCellReview.similar(pair, image: try XCTUnwrap(context.makeImage())))
        context.setFillColor(gray: 0.2, alpha: 1)
        for entry in [pair.first, pair.second] {
            let x = entry.box.minX + 2.5 * entry.pitch - 6
            context.fill(CGRect(x: x, y: 400 - entry.box.midY - 7, width: 3, height: 14))
        }
        XCTAssertTrue(ScreenshotHanCellReview.similar(pair, image: try XCTUnwrap(context.makeImage())))
        context.fill(CGRect(x: pair.second.box.minX + 2.5 * pair.second.pitch - 7,
                            y: 400 - pair.second.box.midY - 7, width: 14, height: 5))
        XCTAssertFalse(ScreenshotHanCellReview.similar(pair, image: try XCTUnwrap(context.makeImage())))
    }

    func testOnlyConfirmationReadsCanStopOnFirstUncertainty() {
        let rows = [["负责人", "日期"], ["甲", "今天"], ["乙", "明天"]]
        let cells = [OCRService.TableCell(row: 1, column: 1), .init(row: 2, column: 1)]
        for merged in [true, false] {
            for empty in [true, false] {
                let table = ScreenshotTable(rows: rows, normalizedBox: .zero, hasMergedCells: merged)
                var reads = 0
                let got = OCRService.collectCellReadings(table: table, cells: cells, emptyCheck: empty) {
                    reads += 1
                    return $0.row == 1 ? nil : "明天"
                }
                XCTAssertEqual(reads, merged || empty ? 2 : 1)
                XCTAssertEqual(got.count, cells.count)
                let conflicts = cells.map { ScreenshotTableReconciler.CellConflict(cell: $0,
                    text: rows[$0.row][$0.column], documentText: "未知") }
                let result = ScreenshotTableReconciler.resolveConflicts(table, conflicts: conflicts, focused: got)
                XCTAssertTrue(result.needsTextReview)
                XCTAssertEqual(result.table.rows, rows)
            }
        }
    }
}
