import AppKit
import SwiftUI
import XCTest
@testable import TranslateHUD

@MainActor
final class SpeechControllerTests: XCTestCase {
    private final class Player: SpeechAudioPlaying {
        var stopped = false
        var played = Data()
        func enqueue(_ pcm: Data, rate: Double) async throws { played.append(pcm) }
        func finish() async throws {}
        func stop() { stopped = true }
    }

    private final class Service: SpeechStreaming {
        var requests: [MOSSSpeechRequest] = []
        var wait = false
        var failure: SpeechServiceError?
        func stream(_ request: MOSSSpeechRequest,
                    receive: @escaping @MainActor (Data) async throws -> Void) async throws {
            requests.append(request)
            if let failure { throw failure }
            if wait { try? await Task.sleep(for: .seconds(10)) }
            // Deliberately deliver late audio even after cancellation.
            try await receive(Data([0, 1, 0, 1]))
        }
    }

    private struct Terms: TermExplainer {
        func explain(texts: [String], in language: TargetLanguage,
                     context: SelectionFetcher.TextContext?) async throws -> [TermExplanation] { [] }
    }

    private func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Speech state did not arrive in time")
    }

    func testCatalogDefaultsAndLegacyOrRemovedVoices() throws {
        let zh = MOSSSpeechVoice.options(for: .chinese)
        let en = MOSSSpeechVoice.options(for: .english)
        XCTAssertGreaterThan(zh.count, 1)
        XCTAssertGreaterThan(en.count, 1)
        XCTAssertEqual(Set((zh + en).map(\.id)).count, zh.count + en.count)
        XCTAssertTrue((zh + en).allSatisfy { UUID(uuidString: $0.id) != nil })
        XCTAssertEqual(MOSSSpeechVoice.resolve(nil, for: .chinese).name, "暖暖")
        XCTAssertEqual(MOSSSpeechVoice.resolve("com.apple.voice.old", for: .english).name, "Flavia")
        XCTAssertEqual(MOSSSpeechVoice.resolve(zh.first?.id, for: .english).name, "Flavia")
        for voice in zh + en {
            XCTAssertEqual(MOSSSpeechVoice.resolve(voice.id, for: voice.language).id, voice.id)
        }
    }

    func testLanguageSelectionKeepsMixedContentInOneVoice() throws {
        let zh = try XCTUnwrap(MOSSSpeechVoice.options(for: .chinese).last)
        let en = try XCTUnwrap(MOSSSpeechVoice.options(for: .english).last)
        for (text, expected, mixed) in [("请检查新消息", zh, false), ("Good morning!", en, false),
                                        ("把 Bluetooth 打开", zh, true), ("The Chinese word for cat is 猫.", en, true)] {
            let parts = try MOSSSpeechRequest.parts(text, chinese: zh.id, english: en.id)
            XCTAssertEqual(parts.count, 1)
            XCTAssertEqual(parts.first?.input, text)
            XCTAssertEqual(parts.first?.voiceID, expected.id)
            XCTAssertEqual(parts.first?.model, mixed ? .pro : .flash)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(parts[0])) as? [String:String])
            XCTAssertEqual(Set(json.keys), ["voice_id", "model", "input"])
        }
    }

    func testLongPassageIsCompleteAndEveryPartFits() throws {
        let text = String(repeating: "半夜，海边只剩下灯塔。 Good evening! 🌙\n", count: 150)
        let parts = try MOSSSpeechRequest.parts(text, chinese: "", english: "")
        XCTAssertGreaterThan(parts.count, 1)
        XCTAssertTrue(parts.allSatisfy { $0.input.unicodeScalars.count <= 1500 && $0.model == .pro })
        XCTAssertEqual(parts.map(\.input).joined(), text)
    }

    func testNoRequestOnDisplayOrEditingAndOnlyClickedSideIsSent() async throws {
        let service = Service()
        let speech = SpeechController(makeService: { service }, makePlayer: { Player() })
        let progress = TranslationProgress()
        let panel = TranslationPanel(original: "Original word", progress: progress,
            termProgress: TermExplanationProgress(explainer: Terms(), texts: ["Private context"]),
            speech: speech, onClose: {}, onRetry: {}, onPin: { _ in })
        let host = NSHostingController(rootView: panel)
        _ = host.sizeThatFits(in: NSSize(width: 460, height: 700))
        progress.editSource("Updated **word**")
        progress.editTranslation("最新的**译文**")
        _ = host.sizeThatFits(in: NSSize(width: 460, height: 700))
        await Task.yield()
        XCTAssertTrue(service.requests.isEmpty)
        XCTAssertEqual(panel.originalSpeechText, "Updated word")
        XCTAssertEqual(panel.translatedSpeechText, "最新的译文")
        speech.toggle(text: panel.originalSpeechText, id: "translation.original")
        try await eventually { speech.speakingID == nil }
        XCTAssertEqual(service.requests.map(\.input), ["Updated word"])
        speech.toggle(text: panel.translatedSpeechText, id: "translation.translated")
        try await eventually { speech.speakingID == nil }
        XCTAssertEqual(service.requests.map(\.input), ["Updated word", "最新的译文"])
    }

    func testChangingPreferencesDoesNotSpeakAndPreviewOnlyUsesFixedText() async throws {
        let store = SettingsStore.shared
        let prev = (store.chineseVoiceIdentifier, store.englishVoiceIdentifier)
        defer { store.chineseVoiceIdentifier = prev.0; store.englishVoiceIdentifier = prev.1 }
        let service = Service()
        let speech = SpeechController(makeService: { service }, makePlayer: { Player() })
        let zh = try XCTUnwrap(MOSSSpeechVoice.options(for: .chinese).last)
        let en = try XCTUnwrap(MOSSSpeechVoice.options(for: .english).last)
        store.chineseVoiceIdentifier = zh.id
        store.englishVoiceIdentifier = en.id
        await Task.yield()
        XCTAssertEqual(UserDefaults.standard.string(forKey: "speech.moss.chineseVoiceIdentifier"), zh.id)
        XCTAssertEqual(UserDefaults.standard.string(forKey: "speech.moss.englishVoiceIdentifier"), en.id)
        XCTAssertTrue(service.requests.isEmpty)
        speech.preview(.chinese)
        try await eventually { speech.speakingID == nil }
        speech.preview(.english)
        try await eventually { speech.speakingID == nil }
        XCTAssertEqual(service.requests.map(\.voiceID), [zh.id, en.id])
        XCTAssertEqual(service.requests.map(\.input), [MOSSSpeechLanguage.chinese.sample, MOSSSpeechLanguage.english.sample])
    }

    func testStopWhileLoadingCancelsRemainingPartsAndDiscardsLateBytes() async throws {
        let service = Service(), player = Player()
        service.wait = true
        let speech = SpeechController(makeService: { service }, makePlayer: { player })
        let long = String(repeating: "long sentence. ", count: 180)
        speech.toggle(text: long, id: "test")
        try await eventually { service.requests.count == 1 }
        XCTAssertEqual(speech.loadingID, "test")
        speech.toggle(text: long, id: "test")
        try await Task.sleep(for: .milliseconds(35))
        XCTAssertTrue(player.stopped)
        XCTAssertNil(speech.speakingID)
        XCTAssertTrue(player.played.isEmpty)
        XCTAssertEqual(service.requests.count, 1)
    }

    func testSwitchingPanelsStopsOnlyPreviousOwner() async throws {
        let service = Service(), first = Player(), second = Player()
        service.wait = true
        let panel = SpeechController(makeService: { service }, makePlayer: { first })
        let settings = SpeechController(makeService: { service }, makePlayer: { second })
        panel.toggle(text: "Hello", id: "translation.original")
        try await eventually { service.requests.count == 1 }
        settings.preview(.english)
        try await eventually { service.requests.count == 2 }
        panel.stop()
        XCTAssertTrue(first.stopped)
        XCTAssertNil(panel.speakingID)
        XCTAssertEqual(settings.speakingID, "settings.en")
        XCTAssertFalse(second.stopped)
        settings.stop()
        XCTAssertTrue(second.stopped)
    }

    func testFailureDoesNotRetryAndNextClickWorks() async throws {
        let service = Service()
        var reports: [String] = []
        let speech = SpeechController(makeService: { service }, makePlayer: { Player() }, report: { reports.append($0) })
        service.failure = .throttled
        speech.preview(.english)
        try await eventually { speech.speakingID == nil }
        XCTAssertEqual(reports, [SpeechServiceError.throttled.message])
        XCTAssertEqual(service.requests.count, 1)
        service.failure = nil
        speech.preview(.english)
        try await eventually { speech.speakingID == nil }
        XCTAssertEqual(service.requests.count, 2)
        XCTAssertEqual(reports.count, 1)
    }

    func testUnexpectedAudioFormatAndRedirectsAreRejected() throws {
        let headers = ["Content-Type":"audio/pcm", "X-PCM-Sample-Rate":"48000",
                       "X-PCM-Channels":"2", "X-PCM-Format":"s16le"]
        let url = try XCTUnwrap(URL(string: "https://example.invalid/test"))
        func validate(_ code: Int, _ h: [String:String]) throws {
            try SpeechService.validate(XCTUnwrap(HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: h)))
        }
        try validate(200, headers)
        for key in headers.keys { XCTAssertThrowsError(try validate(200, headers.filter { $0.key != key })) }
        for code in [307,401,403,429,503] { XCTAssertThrowsError(try validate(code, headers)) }
    }

    // An offscreen NSHostingView does not expose SwiftUI accessibility children.
    // Dispatch only to the test window, without moving the user's mouse or posting global events.
    private func click(_ window: NSWindow, x: CGFloat, fromTop: CGFloat) async throws {
        let point = NSPoint(x: x, y: try XCTUnwrap(window.contentView).bounds.height - fromTop)
        for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point,
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            window.sendEvent(event)
            await Task.yield()
        }
    }

    private func renderedWindow<V: View>(_ view: V, size: NSSize, name: String) async throws -> NSWindow {
        let host = NSHostingController(rootView: view)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        window.setContentSize(size)
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderFrontRegardless()
        window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        let content = host.view
        let fitting = host.sizeThatFits(in: size)
        window.setContentSize(fitting)
        content.layoutSubtreeIfNeeded()
        content.displayIfNeeded()
        let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        return window
    }

    func testPlaybackControlsInSettingsAndTranslationWindow() async throws {
        let service = Service()
        let speech = SpeechController(makeService: { service }, makePlayer: { Player() })
        let nav = SettingsNavigation()
        nav.show(.speech)
        let settings = try await renderedWindow(SettingsView(navigation: nav, speechPreview: speech),
                                                size: NSSize(width: 760, height: 560), name: "MOSS-settings")
        defer { settings.close() }
        let progress = TranslationProgress()
        progress.editTranslation("请在周五下午三点前确认发货日期。")
        let panel = TranslationPanel(original: "Please confirm the shipping date by three on Friday afternoon.",
            progress: progress, termProgress: TermExplanationProgress(explainer: Terms(), texts: ["Hidden context"]),
            speech: speech, onClose: {}, onRetry: {}, onPin: { _ in })
        let window = try await renderedWindow(panel, size: NSSize(width: 500, height: 345), name: "MOSS-panel")
        defer { window.close() }
        XCTAssertTrue(service.requests.isEmpty)
        for (y, text) in [(119.0, MOSSSpeechLanguage.chinese.sample),
                          (170.0, MOSSSpeechLanguage.english.sample)] {
            let count = service.requests.count
            try await click(settings, x: 670, fromTop: y)
            try await eventually { service.requests.count == count + 1 && speech.speakingID == nil }
            XCTAssertEqual(service.requests.last?.input, text)
        }
        try await verifyFirstLineButtons(in: window, panel: panel, service: service)
        XCTAssertEqual(service.requests.count, 4)
    }

    private func verifyFirstLineButtons(in window: NSWindow, panel: TranslationPanel,
                                        service: Service) async throws {
        let view = try XCTUnwrap(window.contentView)
        let start = service.requests.count
        for (area, text) in [(PanelArea.source, panel.originalSpeechText),
                             (.translation, panel.translatedSpeechText)] {
            let marker = try XCTUnwrap(PanelAreaView.find(area, in: view))
            let frame = marker.convert(marker.bounds, to: nil)
            let count = service.requests.count
            // The two controls must be clickable in the same trailing column at the top
            // of each text area, regardless of the source height or the footer position.
            try await click(window, x: frame.maxX - 13, fromTop: view.bounds.height - frame.maxY + 12)
            try await eventually { service.requests.count == count + 1 && panel.speech.speakingID == nil }
            XCTAssertEqual(service.requests.last?.input, text)
        }
        XCTAssertEqual(service.requests.count, start + 2)
    }

    func testMultilineScreenshotKeepsBothSpeechButtonsAboveTheFold() async throws {
        let original = """
        You can now read the original passage and its translation side by side in the same window. Open the document, select the paragraphs you want to read, and choose a voice in Settings.

        To hear the translation, click the speaker next to the first line. To change languages, click the speaker next to the original passage. You can stop reading at any time.
        """
        let translation = """
        现在，你可以在同一个窗口中对照阅读原文和译文。打开文档，选中想要阅读的段落，再到设置中选择喜欢的声音。

        点击译文第一行旁边的扬声器即可听到译文。想听原文时，点击原文旁边的扬声器。你可以随时停止朗读。
        """
        let state = ScreenshotSourceState(plan: .init(blocks: [
            .text(runs: [.init(text: original, isStrong: false)], heading: nil)
        ]))
        state.progress.editTranslation(translation)
        let service = Service()
        let speech = SpeechController(makeService: { service }, makePlayer: { Player() })
        let panel = TranslationPanel(original: original, image: NSImage(size: NSSize(width: 220, height: 160)),
            progress: state.progress, termProgress: state.termProgress, speech: speech,
            screenshotSource: state, onClose: {}, onRetry: {}, onPin: { _ in })
        let window = try await renderedWindow(panel, size: NSSize(width: 500, height: 640), name: "MOSS-multiline")
        defer { window.close() }
        let view = try XCTUnwrap(window.contentView)
        for area in [PanelArea.source, .translation] {
            XCTAssertGreaterThan(try XCTUnwrap(PanelAreaView.find(area, in: view)).bounds.height, 90)
        }
        XCTAssertTrue(service.requests.isEmpty)
        try await verifyFirstLineButtons(in: window, panel: panel, service: service)
    }
}
