import AppKit
import XCTest
@testable import TranslateHUD

@MainActor
final class PermissionIntroTests: XCTestCase {
    func testFirstLaunchAppearsOnceForANewUserAndNotForSomeoneWhoAlreadyUsesTheApp() {
        let missing = PermissionManager.Status()
        XCTAssertTrue(PermissionIntro.shouldShowFirstLaunch(record: nil, existingUser: false, permissions: missing))
        XCTAssertFalse(PermissionIntro.shouldShowFirstLaunch(record: nil, existingUser: true, permissions: missing))
        XCTAssertFalse(PermissionIntro.shouldShowFirstLaunch(record: .deferred, existingUser: false, permissions: missing))
        XCTAssertFalse(PermissionIntro.shouldShowFirstLaunch(record: .opened, existingUser: false, permissions: missing))
        let both = PermissionManager.Status(accessibility: true, screenRecording: true)
        XCTAssertFalse(PermissionIntro.shouldShowFirstLaunch(record: nil, existingUser: false, permissions: both))
    }

    func testDeferringRemembersOnlyTheIntroChoice() throws {
        let name = "TranslateHUD.PermissionIntroTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(OnboardingHistory.Status.skipped.rawValue, forKey: "onboarding.status")
        let store = PermissionIntroStore(defaults: defaults)
        XCTAssertNil(store.record)
        store.record = .deferred
        XCTAssertEqual(store.record, .deferred)
        XCTAssertEqual(defaults.string(forKey: "onboarding.status"), OnboardingHistory.Status.skipped.rawValue)
        XCTAssertFalse(PermissionIntro.shouldShowFirstLaunch(
            record: store.record,
            existingUser: false,
            permissions: PermissionManager.Status()
        ))
    }

    func testAfterDeferralEachMissingFeatureStillPromptsAndAGrantedOneDoesNot() {
        let skipped = PermissionManager.Status()
        XCTAssertFalse(PermissionIntro.shouldShowFirstLaunch(record: .deferred, existingUser: false, permissions: skipped))
        XCTAssertTrue(PermissionIntro.shouldPromptForFeature(.accessibility, status: skipped))
        XCTAssertTrue(PermissionIntro.shouldPromptForFeature(.screenRecording, status: skipped))

        let accessibilityOnly = PermissionManager.Status(accessibility: true, screenRecording: false)
        XCTAssertFalse(PermissionIntro.shouldPromptForFeature(.accessibility, status: accessibilityOnly))
        XCTAssertTrue(PermissionIntro.shouldPromptForFeature(.screenRecording, status: accessibilityOnly))
        XCTAssertEqual(PermissionIntro.authorizeButtons(for: accessibilityOnly), [.screenRecording])

        let screenOnly = PermissionManager.Status(accessibility: false, screenRecording: true)
        XCTAssertEqual(PermissionIntro.authorizeButtons(for: screenOnly), [.accessibility])
        XCTAssertTrue(PermissionIntro.authorizeButtons(for: PermissionManager.Status(accessibility: true, screenRecording: true)).isEmpty)
    }

    func testFirstLaunchChoicesMatchTheVisibleAuthorizeButtons() {
        let missing = PermissionManager.Status()
        XCTAssertEqual(PermissionIntro.choice(responseIndex: 0, permissions: missing), .authorize(.accessibility))
        XCTAssertEqual(PermissionIntro.choice(responseIndex: 1, permissions: missing), .authorize(.screenRecording))
        XCTAssertEqual(PermissionIntro.choice(responseIndex: 2, permissions: missing), .later)
        XCTAssertEqual(PermissionIntro.responseIndex(.alertFirstButtonReturn), 0)
        XCTAssertEqual(PermissionIntro.responseIndex(.alertSecondButtonReturn), 1)
        XCTAssertEqual(PermissionIntro.responseIndex(.alertThirdButtonReturn), 2)

        let screenOnly = PermissionManager.Status(accessibility: true, screenRecording: false)
        XCTAssertEqual(PermissionIntro.choice(responseIndex: 0, permissions: screenOnly), .authorize(.screenRecording))
        XCTAssertEqual(PermissionIntro.choice(responseIndex: 1, permissions: screenOnly), .later)

        let both = PermissionManager.Status(accessibility: true, screenRecording: true)
        XCTAssertEqual(PermissionIntro.choice(responseIndex: 0, permissions: both), .later)
    }

    func testAlertsHideGrantedAuthorizeButtonsAndKeepADeferChoice() throws {
        let (store, defaults, name) = try englishStore()
        defer { defaults.removePersistentDomain(forName: name) }

        let bothMissing = PermissionIntro.makeFirstLaunchAlert(language: store, permissions: PermissionManager.Status())
        XCTAssertEqual(bothMissing.messageText, "TranslateHUD Needs Two Permissions")
        XCTAssertEqual(
            bothMissing.buttons.map(\.title),
            ["Authorize: Accessibility", "Authorize: Screen Recording", "Not now"]
        )
        XCTAssertEqual(bothMissing.buttons.last?.keyEquivalent, "\u{1b}")

        let screenMissing = PermissionIntro.makeFirstLaunchAlert(
            language: store,
            permissions: PermissionManager.Status(accessibility: true, screenRecording: false)
        )
        XCTAssertEqual(screenMissing.buttons.map(\.title), ["Authorize: Screen Recording", "Not now"])
        XCTAssertFalse(screenMissing.buttons.map(\.title).contains("Authorize: Accessibility"))

        let granted = PermissionIntro.makeFirstLaunchAlert(
            language: store,
            permissions: PermissionManager.Status(accessibility: true, screenRecording: true)
        )
        XCTAssertEqual(granted.messageText, "Both Permissions Are On")
        XCTAssertEqual(granted.buttons.map(\.title), ["Not now"])
        XCTAssertFalse(granted.buttons.contains { $0.title.contains("Authorize") })

        let selection = PermissionIntro.makeFeatureAlert(language: store, permission: .accessibility)
        XCTAssertEqual(selection.messageText, "Accessibility Access Required")
        XCTAssertEqual(selection.buttons.map(\.title), ["Authorize", "Later"])
        XCTAssertTrue(selection.informativeText.contains("below the window"))

        let screenshot = PermissionIntro.makeFeatureAlert(language: store, permission: .screenRecording)
        XCTAssertEqual(screenshot.messageText, "Screen Recording Required")
        XCTAssertEqual(screenshot.buttons.map(\.title), ["Authorize", "Later"])

        store.language = .chinese
        let chinese = PermissionIntro.makeFirstLaunchAlert(language: store, permissions: PermissionManager.Status())
        XCTAssertEqual(chinese.buttons.map(\.title), ["去授权：辅助功能", "去授权：屏幕录制", "先不授权"])
        XCTAssertEqual(store.text(PermissionIntro.trialPreviewTitle), "试用：查看首次权限提醒")
    }

    private func englishStore() throws -> (InterfaceLanguageStore, UserDefaults, String) {
        let name = "TranslateHUD.PermissionIntroTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let store = InterfaceLanguageStore(defaults: defaults)
        store.language = .english
        return (store, defaults, name)
    }
}
