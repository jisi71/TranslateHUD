import SwiftUI

/// 菜单上这一项现在该显示什么。还没查过、没有更新，都是「检查更新…」。
enum UpdateMenuState: Equatable {
    case check
    case ready
}

/// 订阅查完之后怎么改菜单。断网保留上次的结果，避免把已经看到的更新藏起来。
enum UpdateFeedEvent: Equatable {
    case foundNewer
    case noNewerVersion
    case userSkipped
    case checkFailed
}

enum UpdateMenu {
    static let checkTitle = "检查更新…"
    static let readyTitle = "更新"
    /// 菜单项左侧的 SF Symbol。系统菜单会按模板图标绘制。
    static let readySymbolName = "arrow.down.circle.fill"

    static func reduce(_ state: UpdateMenuState, _ event: UpdateFeedEvent) -> UpdateMenuState {
        switch event {
        case .foundNewer:
            return .ready
        case .noNewerVersion, .userSkipped:
            return .check
        case .checkFailed:
            return state
        }
    }

    static func title(for state: UpdateMenuState) -> String {
        switch state {
        case .check:
            return checkTitle
        case .ready:
            return readyTitle
        }
    }

    static func symbolName(for state: UpdateMenuState) -> String? {
        switch state {
        case .check:
            return nil
        case .ready:
            return readySymbolName
        }
    }

    static func accessibilityLabel(for state: UpdateMenuState) -> String {
        switch state {
        case .check:
            return "检查更新"
        case .ready:
            return "有新版本，更新"
        }
    }

    static func settingsDetail(for state: UpdateMenuState, fallback: String) -> String {
        switch state {
        case .check:
            return fallback
        case .ready:
            return "有新版本。点「更新」查看说明并安装。"
        }
    }

    /// 设置里要不要再写一句说明。本机安装、调试包、开关关掉时不写，避免出现「已关闭在线更新」那段文案。
    /// 有没有打开在线更新仍由 `UpdatePolicy.decide` 决定。
    static func settingsCaption(state: UpdateMenuState, decision: UpdatePolicy.Decision) -> String? {
        switch state {
        case .ready:
            return settingsDetail(for: .ready, fallback: "")
        case .check:
            switch decision.reason {
            case .debugBuild, .switchedOff, .notDeveloperID:
                return nil
            case .missingPublicKey, .invalidFeedURL:
                return decision.statusMessage
            case .none:
                return decision.isEnabled ? decision.statusMessage : nil
            }
        }
    }
}

/// 给菜单和设置共用。Sparkle 的回调在主线程改它。
final class UpdateMenuModel: ObservableObject {
    static let shared = UpdateMenuModel()

    @Published private(set) var state: UpdateMenuState = .check

    func apply(_ event: UpdateFeedEvent) {
        let next = UpdateMenu.reduce(state, event)
        if next != state {
            state = next
        }
    }
}

struct UpdateMenuLabel: View {
    var state: UpdateMenuState

    var body: some View {
        if let symbol = UpdateMenu.symbolName(for: state) {
            Label(LocalizedStringKey(UpdateMenu.title(for: state)), systemImage: symbol)
                .labelStyle(.titleAndIcon)
        } else {
            Text(LocalizedStringKey(UpdateMenu.title(for: state)))
        }
    }
}

struct UpdateActionButton: View {
    @ObservedObject private var menu = UpdateMenuModel.shared

    var body: some View {
        Button {
            UpdateCenter.shared.checkForUpdates()
        } label: {
            UpdateMenuLabel(state: menu.state)
        }
        .accessibilityLabel(InterfaceLanguageStore.shared.text(UpdateMenu.accessibilityLabel(for: menu.state)))
    }
}

struct UpdateSettingsSection: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @Environment(\.panelColors) private var colors
    @ObservedObject private var menu = UpdateMenuModel.shared
    @ObservedObject var versions: UpdateVersionModel = .shared

    var body: some View {
        SettingsCard("软件更新") {
            HStack(spacing: 16) {
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 10) {
                    GridRow {
                        Text("当前版本").foregroundStyle(colors.muted)
                        Text(versions.installed?.display(in: language) ?? "—").monospacedDigit()
                    }
                    GridRow {
                        Text("最新版本").foregroundStyle(colors.muted)
                        latestVersion
                    }
                }
                Spacer(minLength: 0)
                if versions.policy.isEnabled {
                    UpdateActionButton()
                } else if versions.policy.versionInfoURL != nil {
                    Button(language.text(versions.status == .failed ? "重新检查" : "检查更新")) {
                        versions.refresh()
                    }
                    .disabled(versions.status == .checking)
                }
            }
            if let caption = UpdateMenu.settingsCaption(state: menu.state, decision: versions.policy) {
                Text(language.text(caption))
                    .font(.caption)
                    .foregroundStyle(colors.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear { versions.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: SettingsWindowController.willShowNotification)) { _ in
            versions.refresh()
        }
    }

    @ViewBuilder
    private var latestVersion: some View {
        switch versions.status {
        case .checking:
            Text("正在检查…").foregroundStyle(colors.muted)
        case .current:
            HStack(spacing: 5) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityHidden(true)
                Text("已是最新版本")
            }
        case .different(let latest):
            Text(latest.display(in: language)).monospacedDigit()
        case .failed:
            Text("暂时无法获取").foregroundStyle(colors.muted)
        case .unavailable:
            Text("无法检查更新").foregroundStyle(colors.muted)
        }
    }
}
