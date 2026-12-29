import AppKit
import SwiftUI

/// 截图翻译结果浮窗：截图完成后立即显示（loading 状态），翻译完成 / 超时 / 失败 切换状态。
/// 从顶部标题区域拖动。未置顶时点窗口外关闭；已置顶点外不关闭。右上 X、ESC、取消按钮始终可关。
@MainActor
final class FloatingScreenshotWindow {
    private let window: TranslationPanelWindow
    private let source: ScreenshotSourceState
    private let speech = SpeechController()
    private let dismissal: FloatingPanelDismissal
    private var hostingController: NSHostingController<ResultView>?
    private let fitter: ContentFittingWindow

    init(
        image: NSImage,
        source: ScreenshotSourceState,
        recognitionNotice: String? = nil,
        mouseLocation: NSPoint = NSEvent.mouseLocation,
        dismissEvents: (any FloatingPanelEventSource)? = nil
    ) {
        dismissal = FloatingPanelDismissal(events: dismissEvents)
        self.source = source

        let placement = PopoverPlacementContext(selectionRectTopLeft: nil, mouseLocation: mouseLocation)
        let budget = PanelSizeBudget(visibleHeight: PanelScreenPicker.visibleHeight(placement: placement))
        let initialSize = NSSize(width: PopoverContent.fixedWidth, height: PopoverContent.minHeight)
        window = TranslationPanelWindow(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.borderless, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.hidesOnDeactivate = false
        window.title = "TranslateHUD"
        window.identifier = NSUserInterfaceItemIdentifier("screenshot-translation-panel")
        // The header handles moving; native background dragging can steal divider events.
        window.isMovable = false
        window.isMovableByWindowBackground = false
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: PopoverContent.fixedWidth, height: PopoverContent.minHeight)
        window.maxSize = NSSize(width: PopoverContent.fixedWidth, height: budget.budget.panelMax)
        fitter = ContentFittingWindow(window: window, sizeBudget: budget, placement: placement)

        var closeRef: (@MainActor () -> Void)?
        var retryRef: (@MainActor () -> Void)?
        var pinRef: (@MainActor (Bool) -> Void)?
        var layoutRef: (@MainActor () -> Void)?
        let view = ResultView(
            image: image,
            source: source,
            speech: speech,
            recognitionNotice: recognitionNotice,
            sizeBudget: budget,
            onClose:  { closeRef?() },
            onRetry:  { retryRef?() },
            onPin: { pinRef?($0) },
            onLayoutChange: { layoutRef?() }
        )
        let host = NSHostingController(rootView: view)
        // The fitter owns the window size, including manual changes.
        host.sizingOptions = [.intrinsicContentSize]
        host.view.frame = NSRect(origin: .zero, size: initialSize)
        window.contentView = host.view
        hostingController = host

        window.closeHandler = { [weak self] in self?.close(reason: .explicit) }
        window.escapeHandler = { [weak self] in self?.close(reason: .escape) }
        closeRef = { [weak self] in self?.close(reason: .explicit) }
        retryRef = { [weak self] in self?.source.retry() }
        pinRef = { [weak self] pinned in
            self?.dismissal.isPinned = pinned
        }
        layoutRef = { [weak self] in self?.scheduleContentSizeAdjustment() }
    }

    func show() {
        WindowRegistry.shared.add(self)
        adjustToContentSize()
        window.orderFrontRegardless()
        dismissal.start(window: window) { [weak self] reason in self?.close(reason: reason) }
        scheduleContentSizeAdjustment()
        AppLog.info("screenshot_panel_shown")
    }

    /// Explicitly requested local snapshot; no persistence or global observer.
    /// Strings are actual hosted NSTextViews, in view-tree order (not inferred roles).
    func contentTextSnapshot() -> [String] {
        guard let view = hostingController?.view else { return [] }
        view.layoutSubtreeIfNeeded()
        func texts(_ view: NSView) -> [String] {
            if let text = view as? NSTextView { return [text.string] }
            return view.subviews.flatMap(texts)
        }
        return texts(view)
    }

    func dismiss() { close(reason: .explicit) }

    private func close(reason: FloatingPanelCloseReason) {
        guard hostingController != nil else { return }
        if reason == .escape, source.progress.dismissFeedback() { return }

        let phase = source.isRecognizing ? "recognition" : (source.progress.isTranslating ? "translation" : "idle")
        let dragging = window.isHandlingDrag
        source.cancel()
        source.cancelEditing()
        speech.stop()
        dismissal.stop()
        window.closeHandler = nil
        window.escapeHandler = nil
        window.close()
        window.contentView = nil
        hostingController = nil
        WindowRegistry.shared.remove(self)
        AppLog.info("screenshot_panel_closed reason=\(reason.logValue) phase=\(phase) pinned=\(dismissal.isPinned) dragging=\(dragging)")
    }

    private func scheduleContentSizeAdjustment() {
        fitter.scheduleApply { [weak self] probe in
            guard let host = self?.hostingController else { return nil }
            let fitting = host.sizeThatFits(in: probe)
            guard fitting.width.isFinite, fitting.height.isFinite else { return nil }
            return fitting
        }
    }

    private func adjustToContentSize() {
        fitter.applyNow { [weak self] probe in
            guard let host = self?.hostingController else { return nil }
            let fitting = host.sizeThatFits(in: probe)
            guard fitting.width.isFinite, fitting.height.isFinite else { return nil }
            return fitting
        }
    }
}

private struct ResultView: View {
    let image: NSImage
    @ObservedObject var source: ScreenshotSourceState
    @ObservedObject var speech: SpeechController
    let recognitionNotice: String?
    @ObservedObject var sizeBudget: PanelSizeBudget
    var onClose: @MainActor () -> Void
    var onRetry: @MainActor () -> Void
    var onPin: @MainActor (Bool) -> Void
    var onLayoutChange: @MainActor () -> Void = {}

    var body: some View {
        TranslationPanel(
            original: source.plan.originalMarkdown,
            image: image,
            progress: source.progress,
            termProgress: source.termProgress,
            speech: speech,
            heightBudget: sizeBudget.budget,
            panelWidth: sizeBudget.width,
            isUserSized: sizeBudget.userSize != nil,
            translationHeight: sizeBudget.translationHeight,
            recognitionNotice: source.recognitionNotice ?? recognitionNotice,
            screenshotSource: source,
            sourceEditor: source.editor,
            sourceEditError: source.editError,
            onClose: onClose,
            onRetry: onRetry,
            onPin: onPin,
            onLayoutChange: onLayoutChange,
            onFeedbackResize: sizeBudget.setFeedbackHeight,
            onSourceResizeStart: { sizeBudget.beginSourceResize($0, translationHeight: $1) }
        )
        .frame(width: sizeBudget.width, height: sizeBudget.presentedSize?.height, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: sizeBudget.userSize == nil)
        .frame(maxHeight: sizeBudget.userSize == nil ? nil : .infinity, alignment: .topLeading)
    }
}
