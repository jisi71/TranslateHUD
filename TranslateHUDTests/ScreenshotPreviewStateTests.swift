import AppKit
import XCTest
@testable import TranslateHUD

private actor PreviewBatchStub: BatchPreviewTranslator {
    nonisolated let supportsBatchPreview: Bool
    private let response = AsyncThrowingStream<[String], Error>.makeStream()
    private var publish: (@Sendable (String) async -> Void)?
    private let preview: String

    init(_ preview: String, enabled: Bool = true) {
        self.preview = preview
        supportsBatchPreview = enabled
    }

    func translate(_ texts: [String], to target: TargetLanguage, context: SelectionFetcher.TextContext?) async throws -> [String] {
        ["普通批量结果"]
    }

    func translateWithPreview(_ texts: [String], to target: TargetLanguage, context: SelectionFetcher.TextContext?,
                              onPreview: @escaping @Sendable (String) async -> Void) async throws -> [String] {
        publish = onPreview
        await onPreview(preview)
        for try await result in response.stream { return result }
        throw CancellationError()
    }

    // Keep the callback after completion to exercise late provider events.
    func send(_ value: String) async { await publish?(value) }
    func finish(_ values: [String]) { response.continuation.yield(values); response.continuation.finish() }
    func fail(_ error: Error) { response.continuation.finish(throwing: error) }
}

@MainActor
final class ScreenshotPreviewStateTests: XCTestCase {
    private let partial = "| 品名 | 数量 |\n| --- | --- |\n|  |  |"
    private let complete = "| 品名 | 数量 |\n| --- | --- |\n| 苹果 | 5 |"

    private func waitUntil(_ done: () -> Bool) async throws {
        for _ in 0..<300 {
            if done() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Preview state did not advance")
    }

    func testFloatingWindowGrowsForGridBeforeTheBatchCompletes() async throws {
        let plan = ScreenshotTranslationPlan(blocks: [.table(rows: [["Name", "Count"], ["Apple", "5"]])])
        let source = ScreenshotSourceState(plan: plan)
        let hud = FloatingScreenshotWindow(image: NSImage(size: NSSize(width: 300, height: 200)), source: source,
                                              dismissEvents: ControlledPanelEvents())
        hud.show() // orderFrontRegardless, never makeKeyAndOrderFront
        defer { hud.dismiss() }
        let window = try XCTUnwrap(NSApp.windows.first { $0.identifier?.rawValue == "screenshot-translation-panel" && $0.isVisible })
        let content = try XCTUnwrap(window.contentView)
        try await waitUntil { hud.contentTextSnapshot().contains("Name") }
        let initialHeight = window.frame.height
        XCTAssertNil(PanelAreaView.find(.translation, in: content))
        let provider = PreviewBatchStub(partial)
        source.progress.start(translator: provider, originals: [plan.originalMarkdown], target: .chinese)
        try await waitUntil {
            content.layoutSubtreeIfNeeded()
            guard let grid = PanelAreaView.find(.translation, in: content) else { return false }
            let frame = grid.convert(grid.bounds, to: content).intersection(content.bounds)
            return window.frame.height > initialHeight + 20 && frame.height > 40 && frame.width > 200
        }
        guard case .loading = source.progress.state else { return XCTFail("Expected the batch to be pending") }
        let grid = try XCTUnwrap(PanelAreaView.find(.translation, in: content))
        let frame = grid.convert(grid.bounds, to: content).intersection(content.bounds)
        let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: frame))
        content.cacheDisplay(in: frame, to: bitmap)
        let image = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])), uniformTypeIdentifier: "public.png")
        image.name = "read-only-grid-before-completion"
        image.lifetime = .keepAlways
        add(image)
        await provider.finish([complete])
        try await waitUntil { hud.contentTextSnapshot().contains("苹果") }
        XCTAssertEqual(source.resultText, complete)
    }

    func testGridPreviewIsReadOnlyAndDoesNotReplaceClipboardOrQRCode() async throws {
        let plan = ScreenshotTranslationPlan(blocks: [.table(rows: [["Name", "Count"], ["Apple", "5"]])])
        let source = ScreenshotSourceState(plan: plan)
        let progress = source.progress, provider = PreviewBatchStub(partial)
        defer { source.cancel() }
        progress.start(translator: provider, originals: [plan.originalMarkdown], target: .chinese)
        try await waitUntil { progress.tablePreview == self.partial }
        guard case .loading = progress.state else { return XCTFail("Preview must not publish a result") }
        XCTAssertEqual(MarkdownDisplay.prosePieces(from: try XCTUnwrap(progress.tablePreview)),
                       [.table(rows: [["品名", "数量"], ["", ""]])])
        let board = NSPasteboard(name: .init("batch-preview-\(UUID())"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("保留", forType: .string)
        progress.focusTranslation(partial)
        progress.editTranslation(partial)
        progress.copyTranslation(to: board)
        XCTAssertEqual(board.string(forType: .string), "保留")
        XCTAssertNil(progress.translationDraft)
        XCTAssertTrue(progress.isTranslating)
        XCTAssertTrue(progress.displayedTranslation.isEmpty)
        XCTAssertTrue(source.resultText.isEmpty)
        source.showCodes([.init(payload: "QR", box: .zero)])
        XCTAssertEqual(source.resultText, "QR")
        await provider.send("")
        XCTAssertNil(progress.tablePreview)
        await provider.send(complete)
        XCTAssertEqual(progress.tablePreview, complete)
        XCTAssertEqual(source.resultText, "QR")
        await provider.finish([complete])
        try await waitUntil { !progress.isTranslating }
        await provider.send(partial)
        XCTAssertNil(progress.tablePreview)
        XCTAssertEqual(source.resultText, "QR\n\n" + complete)
    }

    func testReplacementCancellationAndOptOutRejectLatePreviews() async throws {
        let progress = TranslationProgress(), first = PreviewBatchStub(partial), next = PreviewBatchStub("新预览")
        defer { progress.cancel() }
        progress.start(translator: first, originals: ["One"], target: .chinese)
        try await waitUntil { progress.tablePreview != nil }
        progress.prepareRetry = { _ in .ready(.init(translator: next, explainer: FailingTermExplainer(message: "unused"))) }
        progress.retry()
        XCTAssertNil(progress.tablePreview)
        try await waitUntil { progress.tablePreview == "新预览" }
        await first.send("旧预览")
        XCTAssertEqual(progress.tablePreview, "新预览")
        progress.cancel()
        await next.send("迟到")
        XCTAssertNil(progress.tablePreview)
        XCTAssertTrue(progress.displayedTranslation.isEmpty)
        progress.start(translator: PreviewBatchStub(partial, enabled: false), originals: ["One"], target: .chinese)
        try await waitUntil { !progress.isTranslating }
        XCTAssertEqual(progress.displayedTranslation, "普通批量结果")
    }

    func testIncompleteResultAndTimeoutDiscardPreviewButCompleteWarningSurvives() async throws {
        let progress = TranslationProgress(timeoutSeconds: 1)
        defer { progress.cancel() }
        let invalid = PreviewBatchStub(partial)
        progress.start(translator: invalid, originals: ["One"], target: .chinese)
        try await waitUntil { progress.tablePreview != nil }
        await invalid.finish([])
        try await waitUntil { !progress.isTranslating }
        guard case .failed = progress.state else { return XCTFail("Incomplete result committed") }
        XCTAssertNil(progress.tablePreview)
        XCTAssertTrue(progress.displayedTranslation.isEmpty)
        let stalled = PreviewBatchStub(partial)
        progress.start(translator: stalled, originals: ["One"], target: .chinese)
        try await waitUntil { !progress.isTranslating }
        guard case .timedOut = progress.state else { return XCTFail("Preview extended the batch deadline") }
        await stalled.send("迟到")
        XCTAssertNil(progress.tablePreview)
        let soft = PreviewBatchStub(partial)
        let warning = try XCTUnwrap(TranslationSoftWarning.make(
            sources: ["One"], candidates: [complete], target: .chinese,
            failures: [[.underTranslated]], model: "test", origin: "provider.styledBatch"))
        progress.start(translator: soft, originals: ["One"], target: .chinese)
        try await waitUntil { progress.tablePreview != nil }
        await soft.fail(warning)
        try await waitUntil { !progress.isTranslating }
        XCTAssertNil(progress.tablePreview)
        XCTAssertEqual(progress.qualityWarning?.resultID, warning.resultID)
        XCTAssertEqual(progress.displayedTranslation, complete)
    }
}
