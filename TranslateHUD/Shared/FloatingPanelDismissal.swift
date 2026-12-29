import AppKit

enum FloatingPanelEvent {
    case globalMouseDown
    case localMouseDown(NSWindow?)
    case keyDown(UInt16)
}

@MainActor
protocol FloatingPanelEventSource: AnyObject {
    func start(_ handler: @escaping @MainActor (FloatingPanelEvent) -> Void)
    func stop()
}

/// Each panel owns its monitors. Local mouse events must continue to their target.
@MainActor
private final class AppKitPanelEvents: FloatingPanelEventSource {
    private var monitors: [Any] = []

    func start(_ handler: @escaping @MainActor (FloatingPanelEvent) -> Void) {
        let mouse = FloatingPanelDismissPolicy.outsideMouseDown
        let global = NSEvent.addGlobalMonitorForEvents(matching: mouse) { _ in
            Task { @MainActor in handler(.globalMouseDown) }
        }
        let local = NSEvent.addLocalMonitorForEvents(matching: mouse) { event in
            handler(.localMouseDown(event.window))
            return event
        }
        let key = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
            let code = event.keyCode
            if FloatingPanelDismissPolicy.shouldCloseOnKeyDown(keyCode: code) {
                Task { @MainActor in handler(.keyDown(code)) }
            }
        }
        monitors = [global, local, key].compactMap { $0 }
    }

    func stop() {
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
    }
}

enum FloatingPanelCloseReason: String {
    case explicit, escape, outsideApp, otherWindow

    var logValue: String {
        switch self {
        case .outsideApp, .otherWindow: return "outside origin=\(rawValue)"
        case .explicit, .escape: return rawValue
        }
    }
}

@MainActor
final class FloatingPanelDismissal {
    private let events: any FloatingPanelEventSource
    private var observation: UUID?
    var isPinned = false

    init(events: (any FloatingPanelEventSource)? = nil) {
        self.events = events ?? AppKitPanelEvents()
    }

    func start(window: NSWindow, onDismiss: @escaping @MainActor (FloatingPanelCloseReason) -> Void) {
        guard observation == nil else { return }
        let id = UUID()
        observation = id
        events.start { [weak self, weak window] event in
            guard let self, self.observation == id, let window else { return }
            switch event {
            case .globalMouseDown:
                if FloatingPanelDismissPolicy.shouldCloseOnMouseDown(
                    isPinned: isPinned, occurredOutsideThisApp: true, clickedWindow: nil, panelWindow: window
                ) { onDismiss(.outsideApp) }
            case .localMouseDown(let other):
                guard FloatingPanelDismissPolicy.shouldCloseOnMouseDown(
                    isPinned: isPinned, occurredOutsideThisApp: false, clickedWindow: other, panelWindow: window
                ) else { return }
                // Decide at mouse-down, then leave the AppKit dispatch stack before closing.
                Task { @MainActor [weak self] in
                    guard self?.observation == id else { return }
                    onDismiss(.otherWindow)
                }
            case .keyDown(let code):
                guard window.attachedSheet == nil else { return }
                if FloatingPanelDismissPolicy.shouldCloseOnKeyDown(keyCode: code) { onDismiss(.escape) }
            }
        }
    }

    func stop() {
        guard observation != nil else { return }
        observation = nil
        events.stop()
    }
}
