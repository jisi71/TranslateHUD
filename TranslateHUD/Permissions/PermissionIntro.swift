import AppKit

/// 首次打开时的权限说明，以及之后在划词或截图真正缺权限时的单项说明。
/// 只查询授权状态。不清除使用记录，也不改系统权限。
enum PermissionIntro {
    enum Record: String {
        case deferred
        case opened
    }

    enum Choice: Equatable {
        case authorize(PermissionManager.Permission)
        case later
    }

    static let stateKey = "permissionIntro.state"
    static let deferTitle = "先不授权"
    static let firstLaunchBody = "辅助功能用于划词翻译，屏幕录制用于截图翻译。点「去授权」会打开对应的系统设置，窗口外侧会出现 TranslateHUD，拖进权限列表即可。"
    static let bothGrantedTitle = "两项权限都已打开"
    static let bothGrantedBody = "辅助功能和屏幕录制都已允许 TranslateHUD。"
    static let screenRecordingTitle = "需要屏幕录制权限"
    static let accessibilityBody = "划词翻译需要辅助功能，用来读取其他应用中的选中文字。点「去授权」会打开系统设置，窗口外侧会出现 TranslateHUD。"
    static let screenRecordingBody = "截图翻译需要屏幕录制，用来截取你选定的区域。点「去授权」会打开系统设置，窗口外侧会出现 TranslateHUD。"

    static func showsDragAuthorization(
        _ permission: PermissionManager.Permission,
        status: PermissionManager.Status
    ) -> Bool {
        !status.allows(permission)
    }

    static func authorizeButtons(for status: PermissionManager.Status) -> [PermissionManager.Permission] {
        PermissionManager.Permission.allCases.filter { showsDragAuthorization($0, status: status) }
    }

    static func authorizeTitle(for permission: PermissionManager.Permission) -> String {
        switch permission {
        case .accessibility: return "去授权：辅助功能"
        case .screenRecording: return "去授权：屏幕录制"
        }
    }

    /// 全新用户、还没对这个说明做过选择、并且至少还有一项没开时，启动时弹出。
    /// 已经用过的安装不会因为这条记录为空而再弹一次。
    static func shouldShowFirstLaunch(
        record: Record?,
        existingUser: Bool,
        permissions: PermissionManager.Status
    ) -> Bool {
        guard record == nil, !existingUser else { return false }
        return !authorizeButtons(for: permissions).isEmpty
    }

    /// 首次选择了先不授权，或这台电脑本来就不会自动弹出首次说明时，
    /// 真正用到划词或截图且缺对应权限，仍然弹出这一项。
    static func shouldPromptForFeature(
        _ permission: PermissionManager.Permission,
        status: PermissionManager.Status
    ) -> Bool {
        showsDragAuthorization(permission, status: status)
    }

    static func choice(responseIndex: Int, permissions: PermissionManager.Status) -> Choice {
        let missing = authorizeButtons(for: permissions)
        guard missing.indices.contains(responseIndex) else { return .later }
        return .authorize(missing[responseIndex])
    }

    static func responseIndex(_ response: NSApplication.ModalResponse) -> Int {
        switch response {
        case .alertFirstButtonReturn: return 0
        case .alertSecondButtonReturn: return 1
        case .alertThirdButtonReturn: return 2
        default: return Int.max
        }
    }

    static func makeFirstLaunchAlert(
        language: InterfaceLanguageStore,
        permissions: PermissionManager.Status
    ) -> NSAlert {
        let missing = authorizeButtons(for: permissions)
        let alert = NSAlert()
        if missing.isEmpty {
            alert.messageText = language.text(bothGrantedTitle)
            alert.informativeText = language.text(bothGrantedBody)
        } else {
            alert.messageText = language.text("TranslateHUD 需要两项权限")
            alert.informativeText = language.text(firstLaunchBody)
        }
        alert.alertStyle = .informational
        for permission in missing {
            alert.addButton(withTitle: language.text(authorizeTitle(for: permission)))
        }
        alert.addButton(withTitle: language.text(deferTitle))
        alert.buttons.last?.keyEquivalent = "\u{1b}"
        return alert
    }

    static func makeFeatureAlert(
        language: InterfaceLanguageStore,
        permission: PermissionManager.Permission
    ) -> NSAlert {
        let alert = NSAlert()
        switch permission {
        case .accessibility:
            alert.messageText = language.text("需要辅助功能权限")
            alert.informativeText = language.text(accessibilityBody)
        case .screenRecording:
            alert.messageText = language.text(screenRecordingTitle)
            alert.informativeText = language.text(screenRecordingBody)
        }
        alert.alertStyle = .informational
        alert.addButton(withTitle: language.text("去授权"))
        alert.addButton(withTitle: language.text("稍后"))
        alert.buttons.last?.keyEquivalent = "\u{1b}"
        return alert
    }
}

struct PermissionIntroStore {
    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var record: PermissionIntro.Record? {
        get { defaults.string(forKey: PermissionIntro.stateKey).flatMap(PermissionIntro.Record.init(rawValue:)) }
        nonmutating set { defaults.set(newValue?.rawValue, forKey: PermissionIntro.stateKey) }
    }
}

@MainActor
enum PermissionIntroPresenter {
    static func showOnLaunch(previousUse: Bool) {
        let permissions = PermissionManager.shared.status()
        let store = PermissionIntroStore()
        guard PermissionIntro.shouldShowFirstLaunch(
            record: store.record,
            existingUser: isExistingUser(previousUse: previousUse, permissions: permissions),
            permissions: permissions
        ) else { return }
        presentFirstLaunch(permissions: permissions, store: store)
    }

    static func promptForMissing(_ permission: PermissionManager.Permission) {
        let permissions = PermissionManager.shared.status()
        guard PermissionIntro.shouldPromptForFeature(permission, status: permissions) else { return }
        let alert = PermissionIntro.makeFeatureAlert(language: .shared, permission: permission)
        if alert.runModal() == .alertFirstButtonReturn {
            DragAuthorization.begin(permission)
        }
    }

    private static func presentFirstLaunch(permissions: PermissionManager.Status, store: PermissionIntroStore) {
        let alert = PermissionIntro.makeFirstLaunchAlert(language: .shared, permissions: permissions)
        let choice = PermissionIntro.choice(
            responseIndex: PermissionIntro.responseIndex(alert.runModal()),
            permissions: permissions
        )
        switch choice {
        case .authorize(let permission):
            store.record = .opened
            DragAuthorization.begin(permission)
        case .later:
            store.record = .deferred
        }
    }

    private static func isExistingUser(previousUse: Bool, permissions: PermissionManager.Status) -> Bool {
        if previousUse || permissions.accessibility || permissions.screenRecording { return true }
        let settings = SettingsStore.shared
        return settings.hasOwnAPIKey
            || TrialAccountStore.shared.isLoggedIn
            || TranslationRoute.isLocalHost(settings.baseURL)
    }
}

/// 菜单栏权限项依赖可观察状态。打开菜单时重新查询，避免停留在旧的授权结果。
@MainActor
final class PermissionMenuStatus: ObservableObject {
    static let shared = PermissionMenuStatus()
    @Published private(set) var status = PermissionManager.Status()
    private var timer: Timer?

    private init() {
        refresh()
    }

    func refresh() {
        let next = PermissionManager.shared.status()
        if next != status { status = next }
    }

    func startWatching() {
        refresh()
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }
}
