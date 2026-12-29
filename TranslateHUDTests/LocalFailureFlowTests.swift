#if TRANSLATEHUD_LOCAL_FAILURES
import AppKit
import XCTest
@testable import TranslateHUD

@MainActor
final class LocalFailureFlowTests: XCTestCase {
    private struct Record: Decodable {
        let original: String
        let category: String
        let stage: String
        let target: String?
        let hasScreenshot: Bool
    }

    private func withArchive(_ run: (LocalFailureStore, URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let store = LocalFailureStore(root: root)
        defer {
            store.flush()
            try? FileManager.default.removeItem(at: root)
        }
        try await run(store, root)
    }

    private func children(_ directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
    }

    private func records(_ store: LocalFailureStore, _ root: URL, count: Int) throws -> [Record] {
        store.flush()
        let sessions = try children(root)
        XCTAssertEqual(sessions.count, 1)
        let session = try XCTUnwrap(sessions.first)
        XCTAssertNotNil(UUID(uuidString: session.lastPathComponent))
        let files = try children(session).filter { $0.pathExtension == "json" }
        XCTAssertEqual(files.count, count)
        return try files.map { file in
            XCTAssertNotNil(UUID(uuidString: file.deletingPathExtension().lastPathComponent))
            let bytes = try Data(contentsOf: file)
            XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("context-only-marker"))
            let row = try JSONDecoder().decode(Record.self, from: bytes)
            XCTAssertFalse(row.stage.isEmpty)
            let image = session.appendingPathComponent("screenshot.png")
            XCTAssertEqual(FileManager.default.fileExists(atPath: image.path), row.hasScreenshot)
            if row.hasScreenshot { XCTAssertNotNil(NSImage(contentsOf: image)) }
            return row
        }
    }

    private func waitFor(_ predicate: () -> Bool) async throws {
        for _ in 0..<300 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("The local translator did not reach the expected state")
    }

    private func screenshot() -> NSImage {
        let image = NSImage(size: NSSize(width: 48, height: 32))
        image.lockFocus()
        NSColor.blue.setFill()
        NSRect(origin: .zero, size: image.size).fill()
        image.unlockFocus()
        return image
    }

    func testBatchFailureAndBlockedEditedRetryUseSeparateSnapshotsInOneSession() async throws {
        try await withArchive { store, root in
            let original = "First paragraph.\n\nSecond paragraph."
            let edited = "Revised draft."
            let progress = TranslationProgress()
            progress.feedbackOwnerAtStart = { nil }
            progress.localFailures = LocalFailureSession(store: store, original: original)
            progress.start(translator: LocalBatchFailure(error: URLError(.notConnectedToInternet)),
                           originals: [original], target: .chinese,
                           context: .init(before: "context-only-marker", after: "context-only-marker"))
            try await waitFor { !progress.isTranslating }
            guard case .failed = progress.state else { return XCTFail("Expected a batch failure") }
            progress.editSource(edited)
            progress.prepareRetry = { text in
                XCTAssertEqual(text, edited)
                return .blocked(title: "Source too long", message: TrialCopy.lengthLimit)
            }
            progress.retry(target: .japanese)
            guard case .failed = progress.state else { return XCTFail("Expected the retry to be blocked") }
            let rows = try records(store, root, count: 2)
            let first = try XCTUnwrap(rows.first { $0.category == "network" })
            XCTAssertEqual(first.original, original)
            XCTAssertEqual(first.target, TargetLanguage.chinese.rawValue)
            let retry = try XCTUnwrap(rows.first { $0.category == "length" })
            XCTAssertEqual(retry.original, edited)
            XCTAssertEqual(retry.target, TargetLanguage.japanese.rawValue)
            XCTAssertTrue(rows.allSatisfy { !$0.hasScreenshot })
        }
    }

    func testStreamResetThenFinalQualityFailureSavesOnlyOriginalSelection() async throws {
        try await withArchive { store, root in
            let original = "Read the `file_name` field."
            let progress = TranslationProgress()
            progress.feedbackOwnerAtStart = { nil }
            progress.localFailures = LocalFailureSession(store: store, original: original)
            let feed = LocalFailureStream.Feed.makeStream()
            progress.startStreaming(translator: LocalFailureStream(feed.stream),
                                    original: "Read the ⟦MD:icode:0⟧ field.", target: .french)
            feed.continuation.yield(.delta("Incomplete"))
            feed.continuation.yield(.reset(reason: "retry"))
            try await waitFor { progress.retryReason == "retry" }
            store.flush()
            XCTAssertTrue(try children(root).isEmpty)
            feed.continuation.finish(throwing: TranslationError.quality("Invalid output"))
            try await waitFor { !progress.isTranslating }
            guard case .failed = progress.state else { return XCTFail("Expected final quality failure") }
            let row = try XCTUnwrap(records(store, root, count: 1).first)
            XCTAssertEqual(row.category, "quality")
            XCTAssertEqual(row.original, original)
            XCTAssertEqual(row.target, TargetLanguage.french.rawValue)
            XCTAssertFalse(row.hasScreenshot)
        }
    }

    func testTimeoutDependsOnWhetherTheStreamWasValidated() async throws {
        for validated in [true, false] {
            try await withArchive { store, root in
                let progress = TranslationProgress()
                progress.feedbackOwnerAtStart = { nil }
                progress.localFailures = LocalFailureSession(store: store, original: "Sample")
                let feed = LocalFailureStream.Feed.makeStream()
                progress.startStreaming(translator: LocalFailureStream(feed.stream), original: "Sample", target: .chinese)
                feed.continuation.yield(validated ? .validated("示例") : .delta("示"))
                feed.continuation.finish(throwing: TranslationTimeoutError(reason: .idle))
                try await waitFor { !progress.isTranslating }
                if validated {
                    guard case .success = progress.state else { return XCTFail("Expected the verified result") }
                    XCTAssertEqual(progress.displayedTranslation, "示例")
                    store.flush()
                    XCTAssertTrue(try children(root).isEmpty)
                } else {
                    guard case .timedOut = progress.state else { return XCTFail("Expected timeout") }
                    let row = try XCTUnwrap(records(store, root, count: 1).first)
                    XCTAssertEqual(row.category, "timeout")
                }
            }
        }
    }

    func testCancelledAndSupersededStreamsNeverCreateRecords() async throws {
        try await withArchive { store, root in
            let progress = TranslationProgress()
            progress.feedbackOwnerAtStart = { nil }
            progress.localFailures = LocalFailureSession(store: store, original: "Example")
            let first = LocalFailureStream.Feed.makeStream()
            let next = LocalFailureStream.Feed.makeStream()
            progress.startStreaming(translator: LocalFailureStream(first.stream), original: "Example", target: .chinese)
            first.continuation.yield(.delta("早"))
            try await waitFor { progress.displayedTranslation == "早" }
            progress.startStreaming(translator: LocalFailureStream(next.stream), original: "Example", target: .english)
            first.continuation.finish(throwing: URLError(.networkConnectionLost))
            next.continuation.yield(.delta("Later"))
            try await waitFor { progress.displayedTranslation == "Later" }
            progress.cancel()
            next.continuation.finish(throwing: TranslationTimeoutError())
            await Task.yield()
            XCTAssertFalse(progress.isTranslating)
            store.flush()
            XCTAssertTrue(try children(root).isEmpty)
        }
    }

    func testScreenshotQuotaFailureUsesCurrentPlanAndExcludesQRText() async throws {
        try await withArchive { store, root in
            let text = "Recognized paragraph"
            let source = ScreenshotSourceState(plan: .init(blocks: [
                .text(runs: [.init(text: text, isStrong: false)], heading: nil)
            ]), prepare: { submitted in
                XCTAssertEqual(submitted, text)
                return .blocked(title: "Unavailable", message: TrialCopy.balanceExhausted)
            })
            source.progress.feedbackOwnerAtStart = { nil }
            source.progress.localFailures = LocalFailureSession(store: store, image: screenshot())
            source.showCodes([.init(payload: "context-only-marker", box: .zero)])
            source.retry(target: .german)
            try await waitFor { !source.progress.isTranslating }
            guard case .failed = source.progress.state else { return XCTFail("Expected trial quota failure") }
            let row = try XCTUnwrap(records(store, root, count: 1).first)
            XCTAssertTrue(row.hasScreenshot)
            XCTAssertEqual(row.original, text)
            XCTAssertEqual(row.category, "quota")
            XCTAssertEqual(row.target, TargetLanguage.german.rawValue)
        }
    }

    func testInvalidScreenshotRetranslationKeepsEditedInputAndReusesOnePNG() async throws {
        try await withArchive { store, root in
            let source = ScreenshotSourceState(plan: .init(blocks: [
                .table(rows: [["Name", "Price"], ["One", "2"]], spans: [])
            ]), prepare: { _ in
                XCTFail("Invalid structure must not reach the translation service")
                return .blocked(title: "Unavailable", message: TrialCopy.balanceExhausted)
            })
            source.progress.localFailures = LocalFailureSession(store: store, image: screenshot())
            for text in ["Only one column", "Missing table"] {
                source.retranslate(markdown: text, target: .german)
                XCTAssertNotNil(source.editError)
            }
            let rows = try records(store, root, count: 2)
            XCTAssertEqual(Set(rows.map(\.original)), ["Only one column", "Missing table"])
            XCTAssertTrue(rows.allSatisfy { $0.hasScreenshot && $0.category == "parse" })
            let folder = try XCTUnwrap(children(root).first)
            XCTAssertEqual(try children(folder).filter { $0.pathExtension == "png" }.count, 1)
        }
    }

    func testCompleteSoftWarningDoesNotCreateFailureRecord() async throws {
        try await withArchive { store, root in
            let warning = try XCTUnwrap(TranslationSoftWarning.make(
                sources: ["Save the draft"], candidates: ["保存 draft"], target: .chinese,
                failures: [[.underTranslated]], model: "offline", origin: "selection"
            ))
            let progress = TranslationProgress()
            progress.feedbackOwnerAtStart = { nil }
            progress.localFailures = LocalFailureSession(store: store, original: "Save the draft")
            progress.start(translator: LocalBatchFailure(error: warning), originals: ["Save the draft"], target: .chinese)
            try await waitFor { !progress.isTranslating }
            guard case .success = progress.state else { return XCTFail("The complete candidate should remain visible") }
            XCTAssertNotNil(progress.qualityWarning)
            store.flush()
            XCTAssertTrue(try children(root).isEmpty)
        }
    }

    func testOCRFailureRetainsImageAfterClosingButNoTextOrQRPayload() async throws {
        try await withArchive { store, root in
            let source = ScreenshotSourceState(plan: .init(blocks: []))
            source.progress.localFailures = LocalFailureSession(store: store, image: screenshot())
            source.beginRecognition()
            source.showCodes([.init(payload: "context-only-marker", box: .zero)])
            source.finishRecognition(plan: nil, error: "Recognition failed")
            guard case .failed = source.progress.state else { return XCTFail("Expected OCR failure") }
            source.cancel()
            let row = try XCTUnwrap(records(store, root, count: 1).first)
            XCTAssertTrue(row.hasScreenshot)
            XCTAssertTrue(row.original.isEmpty)
        }
    }

    func testQROnlyAndDismissedRecognitionNeverCreateRecords() async throws {
        try await withArchive { store, root in
            for cancelled in [false, true] {
                let source = ScreenshotSourceState(plan: .init(blocks: []))
                source.progress.localFailures = LocalFailureSession(store: store, image: screenshot())
                source.beginRecognition()
                source.showCodes([.init(payload: "context-only-marker", box: .zero)])
                if cancelled { source.cancel() }
                source.finishRecognition(plan: nil, error: cancelled ? "Late error" : nil)
                if !cancelled {
                    XCTAssertTrue(source.isQRCodeOnly)
                    guard case .success = source.progress.state else { return XCTFail("QR-only must succeed locally") }
                }
            }
            store.flush()
            XCTAssertTrue(try children(root).isEmpty)
        }
    }
}

private struct LocalBatchFailure: Translator {
    let error: Error
    func translate(_ texts: [String], to target: TargetLanguage,
                   context: SelectionFetcher.TextContext?) async throws -> [String] {
        throw error
    }
}

private struct LocalFailureStream: Translator {
    typealias Feed = AsyncThrowingStream<TranslationStreamEvent, Error>
    private let stream: Feed
    init(_ stream: Feed) { self.stream = stream }
    func translateStreaming(_ text: String, to target: TargetLanguage, context: SelectionFetcher.TextContext?) -> Feed {
        stream
    }
    func translate(_ texts: [String], to target: TargetLanguage,
                   context: SelectionFetcher.TextContext?) async throws -> [String] {
        throw TranslationError.parse("Unexpected batch fallback")
    }
}
#endif
