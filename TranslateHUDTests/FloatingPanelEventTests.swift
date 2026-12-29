import AppKit
import XCTest
@testable import TranslateHUD

/// Stop the test at the first unexpected dismissal rather than continuing to
/// read detached views. Owners log the close reason and interaction state.
@MainActor
func requireLivePanel(_ window: NSWindow, during stage: String,
                      file: StaticString = #filePath, line: UInt = #line) throws {
    _ = try XCTUnwrap(window.isVisible && window.contentView != nil ? window : nil,
                      "Panel disappeared during \(stage). See panel_closed in the test log.",
                      file: file, line: line)
}

@MainActor
final class ControlledPanelEvents: FloatingPanelEventSource {
    private(set) var handler: (@MainActor (FloatingPanelEvent) -> Void)?

    func start(_ handler: @escaping @MainActor (FloatingPanelEvent) -> Void) {
        self.handler = handler
    }

    func stop() { handler = nil }
    func emit(_ event: FloatingPanelEvent) { handler?(event) }
}

@MainActor
final class FloatingPanelEventTests: XCTestCase {
    private func blankWindow(level: NSWindow.Level = .normal) -> NSWindow {
        let window = NSPanel(contentRect: NSRect(x: 40, y: 80, width: 40, height: 40),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.level = level
        window.isReleasedWhenClosed = false
        window.isMovable = false
        return window
    }

    private func shownWindow(_ identifier: String, excluding previous: Set<ObjectIdentifier>) throws -> NSWindow {
        return try XCTUnwrap(NSApp.windows.first {
            !previous.contains(ObjectIdentifier($0)) && $0.isVisible && $0.identifier?.rawValue == identifier
        })
    }

    private func waitForClose(_ window: NSWindow) async throws {
        for _ in 0..<100 {
            if !window.isVisible && window.contentView == nil { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Panel did not close and release its content")
    }

    func testBothPanelsHandleOutsideEventsIndependentlyAndReleaseTheirHandlers() async throws {
        let other = blankWindow(), menu = blankWindow(level: .popUpMenu)
        defer { other.close(); menu.close() }
        for trigger in [FloatingPanelEvent.localMouseDown(other), .globalMouseDown, .keyDown(53)] {
            let screenshotEvents = ControlledPanelEvents(), selectionEvents = ControlledPanelEvents()
            let source = ScreenshotSourceState(plan: .init(blocks: []))
            let previous = Set(NSApp.windows.map(ObjectIdentifier.init))
            let screenshot = FloatingScreenshotWindow(
                image: NSImage(size: NSSize(width: 80, height: 60)), source: source, dismissEvents: screenshotEvents
            )
            let selection = FloatingTranslationPopover(
                original: "Hello", progress: TranslationProgress(),
                termProgress: TermExplanationProgress(explainer: FailingTermExplainer(message: "unused"), texts: ["Hello"]),
                rectTopLeft: nil, fallbackPoint: NSPoint(x: 500, y: 500), dismissEvents: selectionEvents
            )
            defer { screenshot.dismiss(); selection.close() }
            screenshot.show()
            let first = try shownWindow("screenshot-translation-panel", excluding: previous)
            selection.show()
            let second = try shownWindow("selection-translation-panel", excluding: previous)
            for (events, window) in [(screenshotEvents, first), (selectionEvents, second)] {
                events.emit(.localMouseDown(window))
                events.emit(.localMouseDown(menu))
                events.emit(.localMouseDown(nil))
                events.emit(.keyDown(36))
            }
            await Task.yield()
            XCTAssertTrue(first.isVisible && second.isVisible)
            screenshotEvents.emit(trigger)
            try await waitForClose(first)
            XCTAssertTrue(source.isCancelled)
            XCTAssertNil(screenshotEvents.handler)
            screenshotEvents.emit(.keyDown(53))
            XCTAssertTrue(second.isVisible)
            selectionEvents.emit(trigger)
            try await waitForClose(second)
            XCTAssertNil(selectionEvents.handler)
        }
    }

    func testPinIgnoresOutsideClicksButAllowsEscape() async {
        let events = ControlledPanelEvents()
        let dismissal = FloatingPanelDismissal(events: events)
        let panel = blankWindow(), other = blankWindow()
        defer { dismissal.stop(); panel.close(); other.close() }
        var reasons: [FloatingPanelCloseReason] = []
        dismissal.start(window: panel) { reasons.append($0) }
        dismissal.isPinned = true
        events.emit(.globalMouseDown)
        events.emit(.localMouseDown(other))
        await Task.yield()
        XCTAssertTrue(reasons.isEmpty)
        events.emit(.keyDown(53))
        XCTAssertEqual(reasons, [.escape])
        dismissal.stop()
        XCTAssertNil(events.handler)
    }

    func testQueuedClicksCannotCloseAnotherObservation() async throws {
        let events = ControlledPanelEvents()
        let dismissal = FloatingPanelDismissal(events: events)
        let panel = blankWindow(), other = blankWindow()
        defer { dismissal.stop(); panel.close(); other.close() }
        var reasons: [FloatingPanelCloseReason] = []
        dismissal.start(window: panel) { reasons.append($0) }
        let late = try XCTUnwrap(events.handler)
        events.emit(.localMouseDown(other))
        dismissal.stop()
        dismissal.start(window: panel) { reasons.append($0) }
        late(.globalMouseDown)
        events.emit(.localMouseDown(other))
        for _ in 0..<100 {
            if !reasons.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(reasons, [.otherWindow])
    }

    func testSystemMonitorReceivesLocalClickOnAnotherAppKitWindow() async throws {
        let other = blankWindow()
        let source = ScreenshotSourceState(plan: .init(blocks: []))
        let previous = Set(NSApp.windows.map(ObjectIdentifier.init))
        let panel = FloatingScreenshotWindow(image: NSImage(size: NSSize(width: 80, height: 60)), source: source)
        defer { panel.dismiss(); other.close() }
        other.orderFrontRegardless()
        panel.show()
        let window = try shownWindow("screenshot-translation-panel", excluding: previous)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: 20, y: 20), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: other.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0
            ))
            XCTAssertTrue(event.window === other)
            NSApp.sendEvent(event)
        }
        try await waitForClose(window)
        XCTAssertTrue(source.isCancelled)
    }
}
