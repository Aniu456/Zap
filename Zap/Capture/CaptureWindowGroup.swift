import AppKit

/// A single-use set of capture windows. Preparation never makes windows visible;
/// presentation happens after the triggering menu/key event has finished.
@MainActor
final class CaptureWindowGroup {
    enum State { case prepared, scheduled, visible, closed }
    private(set) var state: State = .prepared
    private(set) var windows: [CGDirectDisplayID: CaptureWindow] = [:]
    private(set) var views: [CGDirectDisplayID: CaptureOverlayView] = [:]
    private let displayOrder: [CGDirectDisplayID]
    private var mouseMonitor: Any?

    init(displays: [(id: CGDirectDisplayID, frame: CGRect)]) {
        displayOrder = displays.map(\.id)
        for display in displays {
            let window = CaptureWindow(contentRect: display.frame, styleMask: [.borderless, .nonactivatingPanel],
                                       backing: .buffered, defer: false)
            if window.frame != display.frame { window.setFrame(display.frame, display: false) }
            window.level = .screenSaver
            WindowSpaces.apply(to: window)
            window.animationBehavior = .none
            window.isReleasedWhenClosed = false
            window.isOpaque = true
            window.backgroundColor = .black
            window.hasShadow = false
            window.hidesOnDeactivate = false
            window.isMovable = false
            window.acceptsMouseMovedEvents = true
            let view = CaptureOverlayView(displayID: display.id)
            view.frame = CGRect(origin: .zero, size: display.frame.size)
            window.contentView = view
            window.initialFirstResponder = view
            windows[display.id] = window
            views[display.id] = view
        }
    }

    func present(session: CaptureSession, routeMouse: @escaping (NSEvent) -> Void) {
        guard state == .prepared else { return }
        state = .scheduled
        for view in views.values { view.session = session }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.state == .scheduled else { return }
            // Prime every frozen canvas before exposing any display's window.
            for id in self.displayOrder {
                self.views[id]?.prepareCanvasForDisplay()
                self.windows[id]?.displayIfNeeded()
            }
            self.state = .visible
            // The panel can take keyboard focus while the source app remains active.
            for id in self.displayOrder { self.windows[id]?.orderFrontRegardless() }
            let mouse = NSEvent.mouseLocation
            let key = self.displayOrder.compactMap { self.windows[$0] }
                .first { $0.frame.contains(mouse) } ?? self.displayOrder.first.flatMap { self.windows[$0] }
            key?.makeKey()
            if let view = key?.contentView { key?.makeFirstResponder(view) }
            self.mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp, .leftMouseDragged]) { event in
                MainActor.assumeIsolated { routeMouse(event) }
            }
            if key != nil { NSCursor.crosshair.set() }
        }
    }

    func close() {
        guard state != .closed else { return }
        state = .closed
        if let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
            self.mouseMonitor = nil
        }
        let retired = Array(windows.values)
        windows.removeAll()
        views.removeAll()
        for window in retired where window.isVisible { window.orderOut(nil) }
        // Release only this group's views after the input callback unwinds.
        DispatchQueue.main.async {
            for window in retired { window.contentView = nil }
        }
    }
}
