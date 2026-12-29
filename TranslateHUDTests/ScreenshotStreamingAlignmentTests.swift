import XCTest
@testable import TranslateHUD

@MainActor
final class ScreenshotStreamingAlignmentTests: XCTestCase {
    func testMatchingParagraphsKeepOneToOneLayout() async throws {
        let plan = Self.plainPlan(
            "Plan overview",
            "Instant stays unlimited.",
            "Usage resets every month."
        )
        let rendered = try await Self.stream(plan, output: "方案概览\n\n即时用量保持不限。\n\n用量每月重置。")
        XCTAssertEqual(rendered, "方案概览\n\n即时用量保持不限。\n\n用量每月重置。")
        XCTAssertEqual(rendered.components(separatedBy: "\n\n").count, 3)
    }

    func testExtraBlankLineInsideUnfinishedSentenceIsMergedBack() async throws {
        let plan = Self.plainPlan(
            "Plan overview",
            "First benefit stays available.",
            "Second benefit stays available.",
            "Third benefit stays available.",
            "Instant stays unlimited and does not draw from your usage."
        )
        let output = """
        方案概览

        第一项权益仍然可用。

        第二项权益仍然可用。

        第三项权益仍然可用。

        即时用量保持不限，且不消耗你的

        用量。
        """
        let rendered = try await Self.stream(plan, output: output)
        XCTAssertEqual(
            rendered.components(separatedBy: "\n\n"),
            [
                "方案概览",
                "第一项权益仍然可用。",
                "第二项权益仍然可用。",
                "第三项权益仍然可用。",
                "即时用量保持不限，且不消耗你的用量。"
            ]
        )
        XCTAssertFalse(rendered.contains("无法与截图对应"))
    }

    func testSingleNewlineInsideParagraphIsJoinedWhenCountsMatch() async throws {
        let plan = Self.plainPlan(
            "Plan overview",
            "Instant stays unlimited and does not draw from your usage."
        )
        let rendered = try await Self.stream(
            plan,
            output: "方案概览\n\n即时用量保持不限，且不消耗你的\n用量。"
        )
        XCTAssertEqual(rendered, "方案概览\n\n即时用量保持不限，且不消耗你的用量。")
    }

    func testFewerParagraphsFallBackWithoutDroppingTranslation() async throws {
        let plan = Self.plainPlan("First paragraph", "Second paragraph", "Third paragraph")
        let output = "第一段和第二段被模型合成了一段。\n\n第三段仍在。"
        let rendered = try await Self.stream(plan, output: output)
        XCTAssertTrue(rendered.contains("第一段和第二段被模型合成了一段。"))
        XCTAssertTrue(rendered.contains("第三段仍在。"))
        XCTAssertFalse(rendered.contains("请手动重译"))
    }

    func testExtraCompleteParagraphsFallBackWithoutDroppingTranslation() async throws {
        let plan = Self.plainPlan("First paragraph", "Second paragraph")
        let output = "第一段完整句子。\n\n第二段完整句子。\n\n模型多写出的第三段。"
        let rendered = try await Self.stream(plan, output: output)
        XCTAssertTrue(rendered.contains("第一段完整句子。"))
        XCTAssertTrue(rendered.contains("第二段完整句子。"))
        XCTAssertTrue(rendered.contains("模型多写出的第三段。"))
        XCTAssertFalse(rendered.contains("请手动重译"))
    }

    func testLongScreenshotRejectsMissingOrExtraParagraphs() async throws {
        let plan = ScreenshotTranslationPlan(blocks: (1...12).map {
            .text(runs: [.init(text: "section \($0)", isStrong: false)], heading: nil)
        })
        for count in [11, 13] {
            let output = (1...count).map { "段落\($0)" }.joined(separator: "\n\n")
            do {
                _ = try await Self.stream(plan, output: output)
                XCTFail("A mismatched long translation should not be displayed as complete")
            } catch TranslationError.qualityFailures(let failures) {
                XCTAssertTrue(failures.contains(.lineStructureChanged))
            }
        }
    }

    func testEmptyTranslationStillFails() async throws {
        let plan = Self.plainPlan("First paragraph", "Second paragraph")
        do {
            _ = try await Self.stream(plan, output: "  \n\n  ")
            XCTFail("Empty screenshot translations must still fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("空译文") || error.localizedDescription.contains("译文"))
        }
    }

    func testProgressShowsMergedTranslationInsteadOfFailing() async throws {
        let plan = Self.plainPlan(
            "Plan overview",
            "Instant stays unlimited and does not draw from your usage."
        )
        let feed = AsyncThrowingStream<TranslationStreamEvent, Error>.makeStream()
        let translator = ScreenshotPlanTranslator(base: AlignmentStream(stream: feed.stream), plan: plan)
        let progress = TranslationProgress()
        defer { progress.cancel() }
        progress.startStreaming(translator: translator, original: plan.originalMarkdown, target: .chinese)
        feed.continuation.yield(.delta("方案概览\n\n即时用量保持不限，且不消耗你的\n\n用量。"))
        feed.continuation.finish()
        try await waitUntil { !progress.isTranslating }
        guard case .success = progress.state else {
            return XCTFail("Expected fallback or merged display, got \(progress.state)")
        }
        XCTAssertEqual(progress.displayedTranslation, "方案概览\n\n即时用量保持不限，且不消耗你的用量。")
    }

    func testTableScreenshotStillUsesBatchTranslation() {
        let plan = ScreenshotTranslationPlan(blocks: [.table(rows: [["Name", "Value"], ["Alpha", "1"]])])
        XCTAssertFalse(plan.supportsStreaming)
        XCTAssertNil(plan.streamingSource)
    }

    private func waitUntil(_ done: () -> Bool) async throws {
        for _ in 0..<500 {
            if done() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Screenshot streaming alignment did not finish")
    }

    private static func plainPlan(_ paragraphs: String...) -> ScreenshotTranslationPlan {
        .init(blocks: paragraphs.map { .text(runs: [.init(text: $0, isStrong: false)], heading: nil) })
    }

    private static func stream(_ plan: ScreenshotTranslationPlan, output: String) async throws -> String {
        let feed = AsyncThrowingStream<TranslationStreamEvent, Error>.makeStream()
        let translator = ScreenshotPlanTranslator(base: AlignmentStream(stream: feed.stream), plan: plan)
        feed.continuation.yield(.delta(output))
        feed.continuation.finish()
        var last = ""
        for try await event in translator.translateStreaming(plan.streamingSource ?? "", to: .chinese, context: nil) {
            switch event {
            case .delta(let value), .validated(let value):
                last = value
            case .reset:
                last = ""
            }
        }
        return last
    }
}

private struct AlignmentStream: Translator {
    let stream: AsyncThrowingStream<TranslationStreamEvent, Error>

    func translateStreaming(_ text: String, to target: TargetLanguage,
                            context: SelectionFetcher.TextContext?) -> AsyncThrowingStream<TranslationStreamEvent, Error> {
        stream
    }

    func translate(_ texts: [String], to target: TargetLanguage, context: SelectionFetcher.TextContext?) async throws -> [String] {
        throw TranslationError.parse("Unexpected batch request")
    }
}
