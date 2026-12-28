import AppKit
import Combine

@MainActor
final class MenuBarOverflowController {
    static let shared = MenuBarOverflowController()
    static var isSupported: Bool {
        if #available(macOS 27, *) { return false }
        return true
    }

    private struct Display {
        let frame: CGRect
        let geometry: MenuBarGeometry
        let menus: [CGRect]
        let items: [OverflowItem]
        let handle: MenuBarPanel
    }

    private weak var statusItem: StatusItemController?
    private var enabledObservation: AnyCancellable?
    private var observers = Set<AnyCancellable>()
    private var watcher: Task<Void, Never>?
    private var activation: Task<Void, Never>?
    private var displays: [Display] = []
    private var cachedBars: [MenuBarGeometry] = []
    private var cachedItems: [OverflowItem] = []
    private var lastLookup = Date.distantPast
    private var expanded: MenuBarPanel?
    private var pendingOpen = false
    private var clickMonitors: [Any] = []
    private var message: Task<Void, Never>?

    func start(statusItem: StatusItemController) {
        guard Self.isSupported else { return }
        self.statusItem = statusItem
        enabledObservation = SettingsStore.shared.$overflowEnabled
            .combineLatest(AccessibilityPermission.shared.$isTrusted)
            .map { $0 && $1 }
            .removeDuplicates()
            .sink { [weak self] active in
                self?.stopWatching()
                if active { self?.startWatching() }
            }
    }

    func stop() {
        enabledObservation = nil
        stopWatching()
    }

    private func startWatching() {
        let workspace = NSWorkspace.shared.notificationCenter
        let notifications = [
            workspace.publisher(for: NSWorkspace.didActivateApplicationNotification),
            workspace.publisher(for: NSWorkspace.activeSpaceDidChangeNotification),
            workspace.publisher(for: NSWorkspace.didWakeNotification),
            NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
        ]
        Publishers.MergeMany(notifications).receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.dismiss()
            self?.clearHandles()
            self?.restart()
        }.store(in: &observers)
        restart()
    }

    private func stopWatching() {
        watcher?.cancel()
        watcher = nil
        activation?.cancel()
        activation = nil
        observers.removeAll()
        dismiss()
        clearHandles()
        cachedBars.removeAll()
        cachedItems.removeAll()
        lastLookup = .distantPast
    }

    private func clearHandles() {
        for display in displays { display.handle.orderOut(nil) }
        displays.removeAll()
    }

    /// AX is significantly slower than checking window positions. Reuse matches until
    /// the row changes, with an occasional refresh for apps that reuse the same slot.
    private func restart(immediate: Bool = false) {
        watcher?.cancel()
        watcher = Task(priority: .utility) {
            if !immediate { try? await Task.sleep(for: .milliseconds(220)) }
            var firstPass = true
            while !Task.isCancelled {
                await refresh(reposition: firstPass)
                firstPass = false
                try? await Task.sleep(for: .seconds(2), tolerance: .milliseconds(350))
            }
        }
    }

    private func refresh(reposition: Bool) async {
        guard let height = NSScreen.screens.first?.frame.height else { return }
        let windows = await MenuBarLookup.windows(primaryHeight: height)
        guard !Task.isCancelled else { return }
        let screens = NSScreen.screens.compactMap { screen -> (CGRect, MenuBarGeometry)? in
            guard let geometry = MenuBarGeometry(
                screen: screen.frame, leftEnd: screen.auxiliaryTopLeftArea?.maxX,
                rightStart: screen.auxiliaryTopRightArea?.minX, windows: windows
            ) else { return nil }
            return (screen.frame, geometry)
        }
        let bars = screens.map(\.1)
        let changed = bars != cachedBars
        let expired = !bars.isEmpty && expanded == nil &&
            Date().timeIntervalSince(lastLookup) > (cachedItems.isEmpty ? 8 : 45)
        guard reposition || changed || expired || pendingOpen else { return }
        if changed {
            if expanded != nil { dismiss() }
            clearHandles()
        }
        if bars.isEmpty {
            cachedBars = []
            cachedItems = []
        } else {
            let workspace = NSWorkspace.shared
            let front = workspace.frontmostApplication?.processIdentifier ?? getpid()
            async let menus = MenuBarLookup.menuFrames(pid: front, primaryHeight: height)
            if changed || expired || (pendingOpen && cachedItems.isEmpty) {
                let pids = workspace.runningApplications.filter {
                    $0.processIdentifier != getpid() && $0.activationPolicy != .prohibited
                }.map(\.processIdentifier)
                var items = await MenuBarLookup.find(in: bars, pids: pids, primaryHeight: height)
                guard !Task.isCancelled else { return }
                if let frame = statusItem?.frame, let slot = bars.lazy.compactMap({ $0.slot(for: frame) }).first {
                    items.append(.zap(slot: slot))
                }
                cachedBars = bars
                cachedItems = items
                lastLookup = Date()
            }
            let frames = await menus
            guard !Task.isCancelled, expanded == nil else { return }
            update(screens: screens, items: cachedItems, menus: frames)
        }
        if pendingOpen {
            pendingOpen = false
            if let display = preferredDisplay { present(display, keyboard: true) }
            else { notify(L10n.overflowMissing) }
        }
    }

    private func update(screens: [(CGRect, MenuBarGeometry)], items: [OverflowItem], menus: [CGRect]) {
        clearHandles()
        for (screen, bar) in screens {
            let matched = bar.hidden.compactMap { slot in items.first { $0.slot == slot } }
            guard !matched.isEmpty else { continue }
            let end = menus.filter { $0.intersects(bar.bar) }.map(\.maxX).max()
            let frame = bar.handle(menuEnd: end)
            let handle = MenuBarPanel(frame: frame, floating: !frame.intersects(bar.bar))
            handle.setExpanded(false)
            handle.onSelect = { [weak self] _ in
                guard let self, let display = self.displays.first(where: { $0.frame == screen }) else { return }
                if self.expanded != nil { self.dismiss() }
                else { self.present(display, keyboard: false) }
            }
            displays.append(Display(frame: screen, geometry: bar, menus: menus, items: matched, handle: handle))
            handle.orderFrontRegardless()
        }
    }

    private var preferredDisplay: Display? {
        displays.first { $0.frame.contains(NSEvent.mouseLocation) } ?? displays.first
    }

    func toggle() {
        guard SettingsStore.shared.overflowEnabled, !CaptureController.shared.reservesToolShortcuts else { return }
        if expanded != nil || pendingOpen { dismiss(); return }
        AccessibilityPermission.shared.refresh()
        guard AccessibilityPermission.shared.isTrusted else {
            SettingsWindowController.shared.show()
            return
        }
        if let display = preferredDisplay {
            present(display, keyboard: true)
        } else {
            pendingOpen = true
            restart(immediate: true)
        }
    }

    private func present(_ display: Display, keyboard: Bool) {
        guard !CaptureController.shared.reservesToolShortcuts else { return }
        dismiss()
        if PaletteController.shared.isPresented { PaletteController.shared.hide() }
        if #available(macOS 14.4, *) { TranslationWindowController.shared.dismiss() }
        let layout = display.geometry.strip(count: display.items.count, handle: display.handle.frame,
                                            screen: display.frame, menus: display.menus)
        let panel = MenuBarPanel(frame: layout.frame, floating: layout.floating, interactive: true)
        panel.populate(display.items, layout: layout, keyboard: keyboard)
        panel.onSelect = { [weak self] index in self?.activate(display.items[index], bar: display.geometry.bar) }
        panel.onDismiss = { [weak self] in self?.dismiss() }
        expanded = panel
        display.handle.setExpanded(true)
        panel.orderFrontRegardless()
        panel.makeKey()
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.dismiss() }
        }) { clickMonitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            MainActor.assumeIsolated {
                if event.window !== self?.expanded && event.window !== display.handle { self?.dismiss() }
            }
            return event
        }) { clickMonitors.append(local) }
    }

    func dismiss() {
        pendingOpen = false
        message?.cancel()
        message = nil
        for monitor in clickMonitors { NSEvent.removeMonitor(monitor) }
        clickMonitors.removeAll()
        guard let expanded else { return }
        self.expanded = nil
        expanded.onDismiss = nil
        expanded.orderOut(nil)
        for display in displays { display.handle.setExpanded(false) }
    }

    private func activate(_ item: OverflowItem, bar: CGRect) {
        dismiss()
        activation?.cancel()
        activation = Task {
            await Task.yield()
            guard !Task.isCancelled else { return }
            if item.pid == getpid() {
                statusItem?.showMenu(at: CGPoint(x: item.slot.midX, y: bar.minY))
            } else if await item.action?.press(ownerPID: item.pid) != true, !Task.isCancelled {
                notify(L10n.overflowFailed)
                lastLookup = .distantPast
                restart()
            }
        }
    }

    private func notify(_ text: String) {
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) else { return }
        message?.cancel()
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13)
        label.sizeToFit()
        let rect = CGRect(x: screen.frame.midX - label.frame.width / 2 - 14, y: screen.visibleFrame.maxY - 52,
                          width: label.frame.width + 28, height: label.frame.height + 16)
        let panel = MenuBarPanel(frame: rect, floating: true)
        label.setFrameOrigin(CGPoint(x: 14, y: 8))
        panel.contentView?.addSubview(label)
        panel.ignoresMouseEvents = true
        panel.orderFrontRegardless()
        message = Task {
            try? await Task.sleep(for: .seconds(2))
            panel.orderOut(nil)
        }
    }
}
