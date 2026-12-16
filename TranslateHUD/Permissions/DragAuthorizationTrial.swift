import AppKit
import ApplicationServices
import CoreGraphics

/// 本机试用：点「去授权」后打开对应的系统设置权限页，并把一张无边框卡片贴在该窗口底部。
/// 拖动时放上剪贴板的是当前正在运行的 .app。正式产品尚未决定借用开源实现还是自写，这里不引入第三方权限库。
enum DragAuthorizationTrial {
    @MainActor
    static func begin(_ permission: PermissionManager.Permission) {
        DragAuthorizationSession.shared.begin(permission)
    }
}

enum DragAuthorizationLinks {
    /// 打开「隐私与安全性」里的具体权限页。手动按钮仍走 `PermissionManager.systemSettingsURL`。
    static func settingsURL(for permission: PermissionManager.Permission) -> URL {
        let anchor: String
        switch permission {
        case .accessibility:
            anchor = "Privacy_Accessibility"
        case .screenRecording:
            anchor = "Privacy_ScreenCapture"
        }
        guard let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(anchor)") else {
            preconditionFailure("无效的系统设置链接")
        }
        return url
    }
}

enum DragAuthorizationCopy {
    static let dragInstruction = "把 TranslateHUD 拖进上方列表，以允许「%@」。"
    static let statusGranted = "系统查询：已授权"
    static let statusDenied = "系统查询：尚未授权"
    static let hide = "收起"
    static let missingWindow = "没有找到系统设置窗口。卡片仍可拖拽。"
    static let screenRecordingCheck = "屏幕录制的开关即使已经打开，这次查询仍可能显示尚未授权。退出 TranslateHUD 再打开后会重新查询。"

    static func detailKeys(permission: PermissionManager.Permission, windowMissing: Bool) -> [String] {
        var lines: [String] = []
        if windowMissing {
            lines.append(missingWindow)
        }
        if permission == .screenRecording {
            lines.append(screenRecordingCheck)
        }
        return lines
    }
}

enum DragAuthorizationMetrics {
    static let cardSize = CGSize(width: 520, height: 232)
    /// 只用来把卡片大致对准权限列表，不是系统给的边栏宽度。
    static let sidebarWidth: CGFloat = 170
    static let bottomInset: CGFloat = 14
    static let edgeMargin: CGFloat = 8
    static let horizontalNudge: CGFloat = 8
    static let fallbackBottomInset: CGFloat = 24
    static let minimumWindowWidth: CGFloat = 320
    static let minimumWindowHeight: CGFloat = 240
    static let missingWindowGrace: TimeInterval = 1.5
    static let appearTimeout: TimeInterval = 8
    static let pollInterval: TimeInterval = 0.12
    static let grantedDismissDelay: TimeInterval = 0.6
}

struct DragAuthorizationDisplay: Equatable {
    var frame: CGRect
    var visibleFrame: CGRect
    var quartzBounds: CGRect
}

struct DragAuthorizationWindowCandidate: Equatable {
    var ownerPID: Int32
    var ownerName: String
    var layer: Int
    var quartzBounds: CGRect
}

struct DragAuthorizationWindow: Equatable {
    var ownerPID: Int32
    var frame: CGRect
    var visibleFrame: CGRect
}

enum DragAuthorizationSystemSettings {
    static let bundleIdentifiers = ["com.apple.systempreferences", "com.apple.SystemSettings"]
    /// 窗口标题随系统语言变化，定位时优先用进程，名称只作后备。
    static let ownerNames: Set<String> = ["System Settings", "System Preferences", "系统设置", "系统偏好设置"]
}

enum DragAuthorizationGeometry {
    static func locateWindow(
        in windowInfo: [NSDictionary],
        preferredPID: Int32?
    ) -> DragAuthorizationWindowCandidate? {
        let candidates = windowInfo.compactMap(parseCandidate)
        if let preferredPID {
            let owned = candidates.filter { $0.ownerPID == preferredPID }
            if let match = largestWindow(owned) {
                return match
            }
        }
        let named = candidates.filter { DragAuthorizationSystemSettings.ownerNames.contains($0.ownerName) }
        return largestWindow(named)
    }

    static func largestWindow(
        _ candidates: [DragAuthorizationWindowCandidate]
    ) -> DragAuthorizationWindowCandidate? {
        candidates
            .filter {
                $0.layer == 0
                    && $0.quartzBounds.width > DragAuthorizationMetrics.minimumWindowWidth
                    && $0.quartzBounds.height > DragAuthorizationMetrics.minimumWindowHeight
            }
            .max { lhs, rhs in
                lhs.quartzBounds.width * lhs.quartzBounds.height
                    < rhs.quartzBounds.width * rhs.quartzBounds.height
            }
    }

    /// Quartz 窗口坐标原点在主显示器左上，AppKit 原点在左下。贴卡片前要换成 AppKit 坐标。
    static func appKitWindow(
        quartzFrame: CGRect,
        ownerPID: Int32,
        displays: [DragAuthorizationDisplay]
    ) -> DragAuthorizationWindow {
        let matched = displays
            .filter { $0.quartzBounds.intersects(quartzFrame) }
            .max { lhs, rhs in
                let left = lhs.quartzBounds.intersection(quartzFrame)
                let right = rhs.quartzBounds.intersection(quartzFrame)
                return left.width * left.height < right.width * right.height
            }
        guard let matched else {
            return DragAuthorizationWindow(ownerPID: ownerPID, frame: quartzFrame, visibleFrame: quartzFrame)
        }
        let localX = quartzFrame.minX - matched.quartzBounds.minX
        let localY = quartzFrame.minY - matched.quartzBounds.minY
        let frame = CGRect(
            x: matched.frame.minX + localX,
            y: matched.frame.maxY - localY - quartzFrame.height,
            width: quartzFrame.width,
            height: quartzFrame.height
        )
        return DragAuthorizationWindow(ownerPID: ownerPID, frame: frame, visibleFrame: matched.visibleFrame)
    }

    static func anchoredOrigin(settingsFrame: CGRect, visibleFrame: CGRect) -> CGPoint {
        let card = DragAuthorizationMetrics.cardSize
        let contentMinX = settingsFrame.minX + DragAuthorizationMetrics.sidebarWidth
        let contentWidth = max(settingsFrame.width - DragAuthorizationMetrics.sidebarWidth, card.width)
        let preferred = CGPoint(
            x: contentMinX + ((contentWidth - card.width) / 2) - DragAuthorizationMetrics.horizontalNudge,
            y: settingsFrame.minY + DragAuthorizationMetrics.bottomInset
        )
        return clampedOrigin(preferred, visibleFrame: visibleFrame)
    }

    static func fallbackOrigin(visibleFrame: CGRect) -> CGPoint {
        let card = DragAuthorizationMetrics.cardSize
        let preferred = CGPoint(
            x: visibleFrame.midX - card.width / 2,
            y: visibleFrame.minY + DragAuthorizationMetrics.fallbackBottomInset
        )
        return clampedOrigin(preferred, visibleFrame: visibleFrame)
    }

    static func clampedOrigin(_ preferred: CGPoint, visibleFrame: CGRect) -> CGPoint {
        let card = DragAuthorizationMetrics.cardSize
        let margin = DragAuthorizationMetrics.edgeMargin
        let minX = visibleFrame.minX + margin
        let maxX = visibleFrame.maxX - card.width - margin
        let minY = visibleFrame.minY + margin
        let maxY = visibleFrame.maxY - card.height - margin
        let x = maxX >= minX ? min(max(preferred.x, minX), maxX) : visibleFrame.midX - card.width / 2
        let y = maxY >= minY ? min(max(preferred.y, minY), maxY) : visibleFrame.midY - card.height / 2
        return CGPoint(x: x, y: y)
    }

    private static func parseCandidate(_ info: NSDictionary) -> DragAuthorizationWindowCandidate? {
        guard let layer = intValue(info[kCGWindowLayer as String]) else { return nil }
        guard let bounds = info[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: bounds) else { return nil }
        let pid = int32Value(info[kCGWindowOwnerPID as String]) ?? -1
        let name = info[kCGWindowOwnerName as String] as? String ?? ""
        return DragAuthorizationWindowCandidate(
            ownerPID: pid,
            ownerName: name,
            layer: layer,
            quartzBounds: rect
        )
    }

    private static func intValue(_ value: Any?) -> Int? {
        (value as? NSNumber)?.intValue
    }

    private static func int32Value(_ value: Any?) -> Int32? {
        (value as? NSNumber)?.int32Value
    }
}

struct DragAuthorizationObservation: Equatable {
    var granted: Bool
    var sawDenied: Bool
    var settingsFrontmost: Bool
    var window: DragAuthorizationWindow?
    var seenWindow: Bool
    /// 已经见过系统设置窗口、当前又找不到它时，距离开始找不到过了多久。
    var secondsSinceWindowMissing: TimeInterval?
    var secondsSinceStart: TimeInterval
}

enum DragAuthorizationDismissReason: Equatable {
    case granted
    case settingsClosed
}

enum DragAuthorizationStep: Equatable {
    case wait
    case hide
    case show(DragAuthorizationWindow)
    case showFallback
    case dismiss(DragAuthorizationDismissReason)
}

enum DragAuthorizationPlacement {
    static func step(_ observation: DragAuthorizationObservation) -> DragAuthorizationStep {
        if observation.sawDenied && observation.granted {
            return .dismiss(.granted)
        }
        if let window = observation.window {
            return observation.settingsFrontmost ? .show(window) : .hide
        }
        if observation.seenWindow {
            if let missing = observation.secondsSinceWindowMissing,
               missing >= DragAuthorizationMetrics.missingWindowGrace {
                return .dismiss(.settingsClosed)
            }
            return .hide
        }
        if observation.secondsSinceStart >= DragAuthorizationMetrics.appearTimeout {
            return .showFallback
        }
        return .wait
    }
}

@MainActor
private final class DragAuthorizationSession {
    static let shared = DragAuthorizationSession()

    private var panel: NSPanel?
    private var card: DragAuthorizationCardView?
    private var timer: Timer?
    private var permission: PermissionManager.Permission?
    private var bundleURL: URL?
    private var sawDenied = false
    private var seenWindow = false
    private var missingSince: Date?
    private var startedAt: Date?
    private var grantDismissScheduled = false
    private var loggedWindow = false
    private var loggedFallback = false
    private var dragInProgress = false
    private var generation = 0

    func begin(_ permission: PermissionManager.Permission) {
        end(reason: "改试另一项")
        generation += 1
        let token = generation
        let bundleURL = Bundle.main.bundleURL
        self.permission = permission
        self.bundleURL = bundleURL
        sawDenied = !PermissionManager.shared.status().allows(permission)
        seenWindow = false
        missingSince = nil
        startedAt = Date()
        grantDismissScheduled = false
        dragInProgress = false
        loggedWindow = false
        loggedFallback = false

        let card = DragAuthorizationCardView(bundleURL: bundleURL, appName: Self.hostDisplayName(bundleURL: bundleURL))
        card.onClose = { [weak self] in
            Task { @MainActor in
                self?.end(reason: "收起")
            }
        }
        card.onDragChange = { [weak self] dragging in
            MainActor.assumeIsolated {
                self?.dragInProgress = dragging
            }
        }
        let panel = Self.makePanel(card: card)
        self.card = card
        self.panel = panel

        let url = DragAuthorizationLinks.settingsURL(for: permission)
        let pathNote = bundleURL.pathExtension == "app" ? bundleURL.path : "\(bundleURL.path)（不是 .app，系统设置可能不接受）"
        AppLog.info("拖拽授权试用：打开\(permission.title)，拖拽文件 \(pathNote)")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.addsToRecentItems = false
        NSWorkspace.shared.open(url, configuration: configuration) { _, error in
            if let error {
                AppLog.error("拖拽授权试用：打开系统设置失败 \(error.localizedDescription)")
            }
        }

        let timer = Timer(timeInterval: DragAuthorizationMetrics.pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.generation == token else { return }
                self.tick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        tick()
    }

    private func tick() {
        guard let permission, let startedAt else { return }
        let granted = PermissionManager.shared.status().allows(permission)
        if !granted {
            sawDenied = true
        }
        let settingsApp = Self.runningSettingsApplication()
        let located = DragAuthorizationGeometry.locateWindow(
            in: Self.windowList(),
            preferredPID: settingsApp?.processIdentifier
        )
        let window = located.map {
            DragAuthorizationGeometry.appKitWindow(
                quartzFrame: $0.quartzBounds,
                ownerPID: $0.ownerPID,
                displays: Self.currentDisplays()
            )
        }
        if window != nil {
            seenWindow = true
            missingSince = nil
        } else if seenWindow, missingSince == nil {
            missingSince = Date()
        }
        let frontmost = Self.isSettingsFrontmost(windowOwnerPID: window?.ownerPID)
        let observation = DragAuthorizationObservation(
            granted: granted,
            sawDenied: sawDenied,
            settingsFrontmost: frontmost,
            window: window,
            seenWindow: seenWindow,
            secondsSinceWindowMissing: missingSince.map { Date().timeIntervalSince($0) },
            secondsSinceStart: Date().timeIntervalSince(startedAt)
        )
        apply(DragAuthorizationPlacement.step(observation), permission: permission, granted: granted)
    }

    private func apply(
        _ step: DragAuthorizationStep,
        permission: PermissionManager.Permission,
        granted: Bool
    ) {
        switch step {
        case .wait:
            hideCard()
            refreshCard(permission: permission, granted: granted, windowMissing: false)
        case .hide:
            hideCard()
            refreshCard(permission: permission, granted: granted, windowMissing: false)
        case .show(let window):
            if !loggedWindow {
                loggedWindow = true
                AppLog.info("拖拽授权试用：已找到系统设置窗口")
            }
            place(origin: DragAuthorizationGeometry.anchoredOrigin(
                settingsFrame: window.frame,
                visibleFrame: window.visibleFrame
            ))
            refreshCard(permission: permission, granted: granted, windowMissing: false)
        case .showFallback:
            if !loggedFallback {
                loggedFallback = true
                AppLog.info("拖拽授权试用：超时后仍未找到系统设置窗口")
            }
            let visible = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
            place(origin: DragAuthorizationGeometry.fallbackOrigin(visibleFrame: visible))
            refreshCard(permission: permission, granted: granted, windowMissing: true)
        case .dismiss(let reason):
            switch reason {
            case .granted:
                refreshCard(permission: permission, granted: true, windowMissing: false)
                scheduleGrantedDismiss()
            case .settingsClosed:
                end(reason: "系统设置窗口已关闭")
            }
        }
    }

    private func hideCard() {
        guard !dragInProgress else { return }
        panel?.orderOut(nil)
    }

    private func place(origin: CGPoint) {
        guard let panel else { return }
        let size = DragAuthorizationMetrics.cardSize
        let frame = NSRect(x: origin.x, y: origin.y, width: size.width, height: size.height)
        if panel.frame.integral != frame.integral {
            panel.setFrame(frame, display: true)
        }
        panel.orderFrontRegardless()
    }

    private func refreshCard(
        permission: PermissionManager.Permission,
        granted: Bool,
        windowMissing: Bool
    ) {
        guard let card, let bundleURL else { return }
        let language = InterfaceLanguageStore.shared
        let details = DragAuthorizationCopy.detailKeys(permission: permission, windowMissing: windowMissing)
            .map { language.text($0) }
            .joined(separator: "\n")
        card.update(
            title: language.format(DragAuthorizationCopy.dragInstruction, language.text(permission.title)),
            status: language.text(granted ? DragAuthorizationCopy.statusGranted : DragAuthorizationCopy.statusDenied),
            statusGranted: granted,
            detail: details,
            path: bundleURL.path,
            closeTitle: language.text(DragAuthorizationCopy.hide)
        )
    }

    private func scheduleGrantedDismiss() {
        guard !grantDismissScheduled else { return }
        grantDismissScheduled = true
        let token = generation
        let delay = DragAuthorizationMetrics.grantedDismissDelay
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == token, self.grantDismissScheduled else { return }
                self.end(reason: "系统查询变为已授权")
            }
        }
    }

    private func end(reason: String) {
        guard permission != nil else {
            timer?.invalidate()
            timer = nil
            return
        }
        generation += 1
        AppLog.info("拖拽授权试用：收起卡片（\(reason)）")
        timer?.invalidate()
        timer = nil
        grantDismissScheduled = false
        dragInProgress = false
        card?.onClose = {}
        card?.onDragChange = { _ in }
        panel?.orderOut(nil)
        panel = nil
        card = nil
        permission = nil
        bundleURL = nil
        startedAt = nil
        missingSince = nil
        seenWindow = false
    }

    private static func makePanel(card: NSView) -> NSPanel {
        let size = DragAuthorizationMetrics.cardSize
        let panel = DragAuthorizationPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.title = "TranslateHUD"
        panel.contentView = card
        return panel
    }

    private static func runningSettingsApplication() -> NSRunningApplication? {
        for identifier in DragAuthorizationSystemSettings.bundleIdentifiers {
            let apps = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            if let app = apps.first(where: { $0.activationPolicy != .prohibited }) ?? apps.first {
                return app
            }
        }
        return nil
    }

    private static func isSettingsFrontmost(windowOwnerPID: pid_t?) -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication else { return false }
        if let windowOwnerPID, front.processIdentifier == windowOwnerPID {
            return true
        }
        if let identifier = front.bundleIdentifier,
           DragAuthorizationSystemSettings.bundleIdentifiers.contains(identifier) {
            return true
        }
        if let name = front.localizedName, DragAuthorizationSystemSettings.ownerNames.contains(name) {
            return true
        }
        return false
    }

    private static func windowList() -> [NSDictionary] {
        guard let raw = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) else {
            return []
        }
        var windows: [NSDictionary] = []
        for item in raw as NSArray {
            if let window = item as? NSDictionary {
                windows.append(window)
            }
        }
        return windows
    }

    private static func currentDisplays() -> [DragAuthorizationDisplay] {
        NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return nil
            }
            return DragAuthorizationDisplay(
                frame: screen.frame,
                visibleFrame: screen.visibleFrame,
                quartzBounds: CGDisplayBounds(CGDirectDisplayID(number.uint32Value))
            )
        }
    }

    private static func hostDisplayName(bundleURL: URL) -> String {
        let bundle = Bundle(url: bundleURL) ?? .main
        let displayName = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
        let bundleName = bundle.object(forInfoDictionaryKey: kCFBundleNameKey as String) as? String
        return displayName ?? bundleName ?? bundleURL.deletingPathExtension().lastPathComponent
    }
}

private final class DragAuthorizationPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class DragAuthorizationCardView: NSView {
    var onClose: () -> Void = {}
    var onDragChange: (Bool) -> Void = { _ in }

    private let titleLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(wrappingLabelWithString: "")
    private let pathLabel = NSTextField(labelWithString: "")
    private let closeControl = DragAuthorizationCloseControl()
    private let dragRow: DragAuthorizationDragRow
    private let tint = NSView()

    init(bundleURL: URL, appName: String) {
        dragRow = DragAuthorizationDragRow(bundleURL: bundleURL, appName: appName)
        super.init(frame: NSRect(origin: .zero, size: DragAuthorizationMetrics.cardSize))
        wantsLayer = true
        let material = NSVisualEffectView()
        material.translatesAutoresizingMaskIntoConstraints = false
        material.material = .popover
        material.blendingMode = .behindWindow
        material.state = .active
        material.wantsLayer = true
        material.layer?.cornerRadius = 16
        material.layer?.masksToBounds = true
        addSubview(material)

        tint.translatesAutoresizingMaskIntoConstraints = false
        tint.wantsLayer = true
        material.addSubview(tint)

        let arrow = NSImageView()
        arrow.translatesAutoresizingMaskIntoConstraints = false
        arrow.image = NSImage(systemSymbolName: "arrow.up", accessibilityDescription: nil)
        arrow.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 18, weight: .bold)
        arrow.contentTintColor = NSColor(calibratedRed: 0.15, green: 0.54, blue: 0.98, alpha: 1)
        material.addSubview(arrow)

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        material.addSubview(titleLabel)

        dragRow.translatesAutoresizingMaskIntoConstraints = false
        dragRow.onDragChange = { [weak self] dragging in
            self?.onDragChange(dragging)
        }
        material.addSubview(dragRow)

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        statusLabel.lineBreakMode = .byTruncatingTail
        material.addSubview(statusLabel)

        detailLabel.translatesAutoresizingMaskIntoConstraints = false
        detailLabel.font = .systemFont(ofSize: 12)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.maximumNumberOfLines = 4
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        detailLabel.preferredMaxLayoutWidth = DragAuthorizationMetrics.cardSize.width - 32
        material.addSubview(detailLabel)

        pathLabel.translatesAutoresizingMaskIntoConstraints = false
        pathLabel.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        pathLabel.textColor = .tertiaryLabelColor
        pathLabel.lineBreakMode = .byTruncatingMiddle
        pathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        material.addSubview(pathLabel)

        closeControl.translatesAutoresizingMaskIntoConstraints = false
        closeControl.onClick = { [weak self] in
            self?.onClose()
        }
        material.addSubview(closeControl)

        NSLayoutConstraint.activate([
            material.leadingAnchor.constraint(equalTo: leadingAnchor),
            material.trailingAnchor.constraint(equalTo: trailingAnchor),
            material.topAnchor.constraint(equalTo: topAnchor),
            material.bottomAnchor.constraint(equalTo: bottomAnchor),

            tint.leadingAnchor.constraint(equalTo: material.leadingAnchor),
            tint.trailingAnchor.constraint(equalTo: material.trailingAnchor),
            tint.topAnchor.constraint(equalTo: material.topAnchor),
            tint.bottomAnchor.constraint(equalTo: material.bottomAnchor),

            arrow.leadingAnchor.constraint(equalTo: material.leadingAnchor, constant: 16),
            arrow.topAnchor.constraint(equalTo: material.topAnchor, constant: 14),
            arrow.widthAnchor.constraint(equalToConstant: 18),
            arrow.heightAnchor.constraint(equalToConstant: 18),

            titleLabel.leadingAnchor.constraint(equalTo: arrow.trailingAnchor, constant: 8),
            titleLabel.centerYAnchor.constraint(equalTo: arrow.centerYAnchor),
            titleLabel.trailingAnchor.constraint(equalTo: material.trailingAnchor, constant: -16),

            dragRow.leadingAnchor.constraint(equalTo: material.leadingAnchor, constant: 16),
            dragRow.trailingAnchor.constraint(equalTo: material.trailingAnchor, constant: -16),
            dragRow.topAnchor.constraint(equalTo: arrow.bottomAnchor, constant: 10),
            dragRow.heightAnchor.constraint(equalToConstant: 44),

            statusLabel.leadingAnchor.constraint(equalTo: material.leadingAnchor, constant: 16),
            statusLabel.trailingAnchor.constraint(equalTo: material.trailingAnchor, constant: -16),
            statusLabel.topAnchor.constraint(equalTo: dragRow.bottomAnchor, constant: 8),

            detailLabel.leadingAnchor.constraint(equalTo: material.leadingAnchor, constant: 16),
            detailLabel.trailingAnchor.constraint(equalTo: material.trailingAnchor, constant: -16),
            detailLabel.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 4),
            detailLabel.bottomAnchor.constraint(lessThanOrEqualTo: pathLabel.topAnchor, constant: -6),

            pathLabel.leadingAnchor.constraint(equalTo: material.leadingAnchor, constant: 16),
            pathLabel.trailingAnchor.constraint(equalTo: closeControl.leadingAnchor, constant: -8),
            pathLabel.bottomAnchor.constraint(equalTo: material.bottomAnchor, constant: -14),

            closeControl.trailingAnchor.constraint(equalTo: material.trailingAnchor, constant: -16),
            closeControl.centerYAnchor.constraint(equalTo: pathLabel.centerYAnchor),
            closeControl.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
            closeControl.heightAnchor.constraint(equalToConstant: 22)
        ])
        updateChrome()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateChrome()
    }

    func update(title: String, status: String, statusGranted: Bool, detail: String, path: String, closeTitle: String) {
        titleLabel.stringValue = title
        statusLabel.stringValue = status
        statusLabel.textColor = statusGranted ? .systemGreen : .secondaryLabelColor
        detailLabel.stringValue = detail
        detailLabel.isHidden = detail.isEmpty
        pathLabel.stringValue = path
        pathLabel.toolTip = path
        closeControl.title = closeTitle
    }

    private func updateChrome() {
        tint.layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.78).cgColor
    }
}

private final class DragAuthorizationDragRow: NSView, NSDraggingSource {
    var onDragChange: (Bool) -> Void = { _ in }

    private let bundleURL: URL
    private let appName: String
    private let iconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")

    init(bundleURL: URL, appName: String) {
        self.bundleURL = bundleURL
        self.appName = appName
        super.init(frame: NSRect(x: 0, y: 0, width: 480, height: 44))
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1

        let icon = NSWorkspace.shared.icon(forFile: bundleURL.path)
        icon.size = NSSize(width: 28, height: 28)
        iconView.image = icon
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        nameLabel.stringValue = appName
        nameLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        nameLabel.textColor = .labelColor
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(nameLabel)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 28),
            iconView.heightAnchor.constraint(equalToConstant: 28),

            nameLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
            nameLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            nameLabel.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        updateChrome()
        setAccessibilityLabel(appName)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateChrome()
    }

    override func mouseDown(with event: NSEvent) {
        // 交给系统设置的是这个 .app 的文件位置，不是图标图片。
        let item = NSDraggingItem(pasteboardWriter: bundleURL as NSURL)
        item.setDraggingFrame(bounds, contents: renderSnapshot() ?? iconView.image)
        let session = beginDraggingSession(with: [item], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
        session.draggingFormation = .none
    }

    @objc func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        .copy
    }

    @objc func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        onDragChange(true)
    }

    @objc func draggingSession(
        _ session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        onDragChange(false)
        AppLog.info("拖拽授权试用：拖拽结束，operation=\(operation.rawValue)")
    }

    private func renderSnapshot() -> NSImage? {
        guard bounds.width > 1, bounds.height > 1 else { return nil }
        guard let rep = bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
        cacheDisplay(in: bounds, to: rep)
        let image = NSImage(size: bounds.size)
        image.addRepresentation(rep)
        return image
    }

    private func updateChrome() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer?.backgroundColor = (dark ? NSColor.white.withAlphaComponent(0.10) : NSColor.white.withAlphaComponent(0.92)).cgColor
        layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
    }
}

private final class DragAuthorizationCloseControl: NSView {
    var onClick: () -> Void = {}
    var title: String = "" {
        didSet { label.stringValue = title }
    }

    private let label = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 6
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .labelColor
        label.alignment = .center
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        updateChrome()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseDown(with event: NSEvent) {}

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateChrome()
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point) else { return }
        onClick()
    }

    private func updateChrome() {
        layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.95).cgColor
    }
}
