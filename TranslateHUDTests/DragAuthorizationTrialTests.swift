import AppKit
import CoreGraphics
import XCTest
@testable import TranslateHUD

@MainActor
final class DragAuthorizationTrialTests: XCTestCase {
    func testTrialOpensThePrivacyPaneWhileManualButtonsKeepTheOldLink() {
        XCTAssertEqual(
            DragAuthorizationLinks.settingsURL(for: .accessibility).absoluteString,
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility"
        )
        XCTAssertEqual(
            DragAuthorizationLinks.settingsURL(for: .screenRecording).absoluteString,
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture"
        )
        XCTAssertEqual(
            PermissionManager.shared.systemSettingsURL(for: .accessibility)?.absoluteString,
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        )
        XCTAssertEqual(
            PermissionManager.shared.systemSettingsURL(for: .screenRecording)?.absoluteString,
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        )
    }

    func testScreenRecordingCardKeepsTheLiveCheckNoteAndAccessibilityDoesNot() {
        XCTAssertEqual(
            DragAuthorizationCopy.detailKeys(permission: .accessibility, windowMissing: false),
            []
        )
        XCTAssertEqual(
            DragAuthorizationCopy.detailKeys(permission: .accessibility, windowMissing: true),
            [DragAuthorizationCopy.missingWindow]
        )
        XCTAssertEqual(
            DragAuthorizationCopy.detailKeys(permission: .screenRecording, windowMissing: false),
            [DragAuthorizationCopy.screenRecordingCheck]
        )
        XCTAssertEqual(
            DragAuthorizationCopy.detailKeys(permission: .screenRecording, windowMissing: true),
            [DragAuthorizationCopy.missingWindow, DragAuthorizationCopy.screenRecordingCheck]
        )
        XCTAssertFalse(DragAuthorizationCopy.screenRecordingCheck.contains("必须退出"))
    }

    func testTrialCopyLocalizesIntoEnglish() throws {
        let name = "TranslateHUD.DragAuthorizationTrialTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = InterfaceLanguageStore(defaults: defaults)
        store.language = .english
        XCTAssertEqual(store.text("去授权"), "Authorize")
        XCTAssertEqual(store.text("去授权：辅助功能"), "Authorize: Accessibility")
        XCTAssertEqual(store.text("去授权：屏幕录制"), "Authorize: Screen Recording")
        XCTAssertEqual(
            store.format(DragAuthorizationCopy.dragInstruction, store.text("辅助功能")),
            "Drag TranslateHUD into the list above to allow Accessibility."
        )
        XCTAssertEqual(store.text(DragAuthorizationCopy.statusGranted), "System check: allowed")
        XCTAssertEqual(store.text(DragAuthorizationCopy.statusDenied), "System check: not allowed")
        XCTAssertEqual(store.text(DragAuthorizationCopy.hide), "Hide")
        XCTAssertEqual(
            store.text(DragAuthorizationCopy.missingWindow),
            "System Settings window was not found. You can still drag this card."
        )
        XCTAssertTrue(store.text(DragAuthorizationCopy.screenRecordingCheck).contains("Quit TranslateHUD"))
    }

    func testLocatorPrefersTheSettingsProcessAndFallsBackToLocalizedWindowName() {
        let settings = windowInfo(pid: 42, name: "系统设置", layer: 0, rect: CGRect(x: 10, y: 20, width: 800, height: 600))
        let biggerOther = windowInfo(pid: 7, name: "Mail", layer: 0, rect: CGRect(x: 0, y: 0, width: 2000, height: 1400))
        let overlay = windowInfo(pid: 42, name: "系统设置", layer: 3, rect: CGRect(x: 0, y: 0, width: 2000, height: 1400))
        let tiny = windowInfo(pid: 42, name: "系统设置", layer: 0, rect: CGRect(x: 0, y: 0, width: 120, height: 80))
        let located = DragAuthorizationGeometry.locateWindow(
            in: [biggerOther, overlay, tiny, settings],
            preferredPID: 42
        )
        XCTAssertEqual(located?.ownerPID, 42)
        XCTAssertEqual(located?.quartzBounds, CGRect(x: 10, y: 20, width: 800, height: 600))

        let namedOnly = DragAuthorizationGeometry.locateWindow(
            in: [biggerOther, settings],
            preferredPID: 99
        )
        XCTAssertEqual(namedOnly?.ownerPID, 42)
        XCTAssertEqual(namedOnly?.ownerName, "系统设置")
        XCTAssertNil(DragAuthorizationGeometry.locateWindow(in: [biggerOther, tiny], preferredPID: nil))
    }

    func testQuartzWindowOnPrimaryAndUpperDisplayConvertsToAppKit() {
        let primary = DragAuthorizationDisplay(
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 40, width: 1440, height: 860),
            quartzBounds: CGRect(x: 0, y: 0, width: 1440, height: 900)
        )
        let upper = DragAuthorizationDisplay(
            frame: CGRect(x: 0, y: 900, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 900, width: 1440, height: 860),
            quartzBounds: CGRect(x: 0, y: -900, width: 1440, height: 900)
        )
        let onPrimary = DragAuthorizationGeometry.appKitWindow(
            quartzFrame: CGRect(x: 100, y: 50, width: 800, height: 600),
            ownerPID: 1,
            displays: [primary, upper]
        )
        XCTAssertEqual(onPrimary.frame, CGRect(x: 100, y: 250, width: 800, height: 600))
        XCTAssertEqual(onPrimary.visibleFrame, primary.visibleFrame)

        let onUpper = DragAuthorizationGeometry.appKitWindow(
            quartzFrame: CGRect(x: 100, y: -850, width: 800, height: 500),
            ownerPID: 1,
            displays: [primary, upper]
        )
        XCTAssertEqual(onUpper.frame, CGRect(x: 100, y: 1250, width: 800, height: 500))
        XCTAssertEqual(onUpper.visibleFrame, upper.visibleFrame)
    }

    func testCardAnchorsToTheBottomOfSettingsAndClampsOntoTheVisibleScreen() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let settings = CGRect(x: 100, y: 200, width: 800, height: 600)
        let origin = DragAuthorizationGeometry.anchoredOrigin(settingsFrame: settings, visibleFrame: visible)
        XCTAssertEqual(origin.y - settings.minY, DragAuthorizationMetrics.bottomInset, accuracy: 0.01)
        XCTAssertGreaterThan(origin.x, settings.minX)
        XCTAssertLessThan(origin.x + DragAuthorizationMetrics.cardSize.width, visible.maxX)
        XCTAssertEqual(origin.x, 317, accuracy: 0.01)

        let clamped = DragAuthorizationGeometry.anchoredOrigin(
            settingsFrame: CGRect(x: -400, y: -100, width: 400, height: 500),
            visibleFrame: visible
        )
        XCTAssertEqual(clamped.x, DragAuthorizationMetrics.edgeMargin, accuracy: 0.01)
        XCTAssertEqual(clamped.y, DragAuthorizationMetrics.edgeMargin, accuracy: 0.01)

        let fallback = DragAuthorizationGeometry.fallbackOrigin(
            visibleFrame: CGRect(x: 0, y: 80, width: 1440, height: 800)
        )
        XCTAssertEqual(fallback.x, 460, accuracy: 0.01)
        XCTAssertEqual(fallback.y, 104, accuracy: 0.01)
    }

    func testCardStaysUntilANewGrantOrTheSettingsWindowIsGone() {
        let window = DragAuthorizationWindow(
            ownerPID: 5,
            frame: CGRect(x: 100, y: 200, width: 800, height: 600),
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 900)
        )
        let alreadyGranted = DragAuthorizationObservation(
            granted: true,
            sawDenied: false,
            settingsFrontmost: true,
            window: window,
            seenWindow: true,
            secondsSinceWindowMissing: nil,
            secondsSinceStart: 1
        )
        XCTAssertEqual(DragAuthorizationPlacement.step(alreadyGranted), .show(window))

        var becameGranted = alreadyGranted
        becameGranted.sawDenied = true
        XCTAssertEqual(DragAuthorizationPlacement.step(becameGranted), .dismiss(.granted))

        let behind = DragAuthorizationObservation(
            granted: false,
            sawDenied: true,
            settingsFrontmost: false,
            window: window,
            seenWindow: true,
            secondsSinceWindowMissing: nil,
            secondsSinceStart: 2
        )
        XCTAssertEqual(DragAuthorizationPlacement.step(behind), .hide)

        let brieflyMissing = DragAuthorizationObservation(
            granted: false,
            sawDenied: true,
            settingsFrontmost: false,
            window: nil,
            seenWindow: true,
            secondsSinceWindowMissing: 1.4,
            secondsSinceStart: 3
        )
        XCTAssertEqual(DragAuthorizationPlacement.step(brieflyMissing), .hide)

        var closed = brieflyMissing
        closed.secondsSinceWindowMissing = DragAuthorizationMetrics.missingWindowGrace
        XCTAssertEqual(DragAuthorizationPlacement.step(closed), .dismiss(.settingsClosed))

        let waiting = DragAuthorizationObservation(
            granted: false,
            sawDenied: true,
            settingsFrontmost: false,
            window: nil,
            seenWindow: false,
            secondsSinceWindowMissing: nil,
            secondsSinceStart: 7
        )
        XCTAssertEqual(DragAuthorizationPlacement.step(waiting), .wait)

        var timedOut = waiting
        timedOut.secondsSinceStart = DragAuthorizationMetrics.appearTimeout
        XCTAssertEqual(DragAuthorizationPlacement.step(timedOut), .showFallback)
    }

    private func windowInfo(pid: Int32, name: String, layer: Int, rect: CGRect) -> NSDictionary {
        let bounds: NSDictionary = [
            "X": NSNumber(value: Double(rect.origin.x)),
            "Y": NSNumber(value: Double(rect.origin.y)),
            "Width": NSNumber(value: Double(rect.size.width)),
            "Height": NSNumber(value: Double(rect.size.height))
        ]
        return [
            kCGWindowOwnerPID as String: NSNumber(value: pid),
            kCGWindowOwnerName as String: name,
            kCGWindowLayer as String: NSNumber(value: layer),
            kCGWindowBounds as String: bounds
        ]
    }
}
