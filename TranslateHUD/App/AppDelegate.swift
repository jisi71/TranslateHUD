import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    // Read before startup creates a device ID or writes the default shortcuts.
    private let previousUse = OnboardingHistory.hasPreviousUse()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // XCTest injects this class into the unit-test host. UI tests launch
        // the app normally, so they continue to exercise normal startup.
        guard NSClassFromString("XCTestCase") == nil else { return }
        AppLog.info("TranslateHUD 启动")
#if TRANSLATEHUD_LOCAL_FAILURES
        if LocalFailureStore.live != nil { AppLog.notice("本机失败样本记录已开启") }
#endif
        KeychainLaunch.prepare()
        HotkeyManager.shared.registerAll()
        TrialAccountStore.shared.restore()
        MainActor.assumeIsolated {
            UpdateCenter.shared.startIfEnabled()
            OnboardingController.shared.showIfNeeded(previousUse: previousUse)
            PermissionIntroPresenter.showOnLaunch(previousUse: previousUse)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
#if TRANSLATEHUD_LOCAL_FAILURES
        LocalFailureStore.live?.flush()
#endif
        AppLog.info("TranslateHUD 退出")
    }
}
