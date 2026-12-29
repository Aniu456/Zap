import AppKit
import Carbon
import Combine

/// Use the system control on 27+. Earlier versions have a separate, opt-in
/// session that displays the live contents of overflowing status windows.
@MainActor
final class MenuBarOverflowController {
    static let shared = MenuBarOverflowController()

    static var supportsDismissal: Bool {
        // Earlier releases either lack the control or reject AXPress on it.
        if #available(macOS 27.2, *) { return true }
        return false
    }

    private let lookup = MenuBarLookup()
    private var inline: InlineOverflowSession?
    private var enabledObservation: AnyCancellable?
    private var observers = Set<AnyCancellable>()
    private var sessionObservers = Set<AnyCancellable>()
    private var expanded: NativeOverflowButton?
    private var pending: Task<Void, Never>?
    private static let clicks: NSEvent.EventTypeMask = [.leftMouseUp, .rightMouseUp, .otherMouseUp]

    func start(status: StatusItemController?) {
        guard enabledObservation == nil else { return }
        if #unavailable(macOS 27) {
            guard let status else { return }
            let session = InlineOverflowSession(status: status)
            inline = session
            enabledObservation = SettingsStore.shared.$inlineOverflowEnabled
                .combineLatest(AccessibilityPermission.shared.$isTrusted, ScreenRecordingPermission.shared.$isTrusted,
                               CaptureController.shared.acquiringImages)
                .map { enabled, trusted, recording, capturing in enabled && trusted && recording && !capturing }
                .removeDuplicates()
                .sink { [weak session] active in
                    if active { session?.start() } else { session?.stop() }
                }
            return
        }
        guard Self.supportsDismissal else { return }
        enabledObservation = SettingsStore.shared.$overflowDismissalEnabled
            .combineLatest(AccessibilityPermission.shared.$isTrusted, CaptureController.shared.acquiringImages)
            .map { enabled, trusted, capturing in enabled && trusted && !capturing }
            .removeDuplicates()
            .sink { [weak self] active in
                self?.stopWatching()
                if active { self?.watch() }
            }
    }

    func stop() {
        enabledObservation = nil
        inline?.stop()
        inline = nil
        stopWatching()
    }

    private func stopWatching() {
        observers.removeAll()
        reset()
    }

    private func reset() {
        pending?.cancel()
        pending = nil
        expanded = nil
        sessionObservers.removeAll()
    }

    private func watch() {
        let workspace = NSWorkspace.shared.notificationCenter
        let changes = [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didActivateApplicationNotification,
                       NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                       NSWorkspace.sessionDidResignActiveNotification]
        Publishers.MergeMany(changes.map { workspace.publisher(for: $0) })
            .merge(with: NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.reset() }
            .store(in: &observers)

        guard let clicks = NSEvent.addGlobalMonitorForEvents(matching: Self.clicks, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.clicked(event) }
        }) else { return }
        AnyCancellable { NSEvent.removeMonitor(clicks) }.store(in: &observers)
    }

    private func clicked(_ event: NSEvent) {
        guard let point = event.cgEvent?.location else { return }
        if let expanded {
            switch expanded.click(at: point) {
            case .systemToggle:
                reset() // The user's second click belongs entirely to macOS.
                return
            case .menuBar:
                return // Let the original items handle clicks.
            case .outside:
                guard MenuBarGeometry.at(point) != nil else {
                    dismiss()
                    return
                }
                // A click in another menu bar can open its own overflow.
                // Forget the old screen before inspecting the new click.
                reset()
            }
        }
        pending?.cancel()
        guard event.type == .leftMouseUp, !event.modifierFlags.contains(.command),
              let bar = MenuBarGeometry.at(point), point.x >= (bar.rightStart ?? bar.row.minX),
              let pid = agentPID else { return }
        pending = Task {
            defer { if !Task.isCancelled { pending = nil } }
            // Let macOS finish changing the button's state and laying out the row.
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled,
                  let button = await lookup.expandedButton(at: point, on: bar, agentPID: pid),
                  !Task.isCancelled, MenuBarGeometry.at(point) == bar, pid == agentPID else { return }
            expanded = button
            observeDismissal()
        }
    }

    private var agentPID: pid_t? {
        let agents = NSRunningApplication.runningApplications(withBundleIdentifier: NativeOverflowButton.agentID)
        return agents.count == 1 ? agents.first?.processIdentifier : nil
    }

    private func observeDismissal() {
        // Observe Escape only during a confirmed session. Never consume input.
        if let keys = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.keyDown(event) }
        }) {
            AnyCancellable { NSEvent.removeMonitor(keys) }.store(in: &sessionObservers)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: Self.clicks.union(.keyDown), handler: { [weak self] event in
            MainActor.assumeIsolated {
                if event.type == .keyDown { self?.keyDown(event) }
                else { self?.clicked(event) }
            }
            return event
        }) {
            AnyCancellable { NSEvent.removeMonitor(local) }.store(in: &sessionObservers)
        }
    }

    private func keyDown(_ event: NSEvent) {
        guard !event.isARepeat, event.keyCode == kVK_Escape else { return }
        dismiss()
    }

    private func dismiss() {
        guard let expected = expanded else { return }
        guard MenuBarGeometry.at(expected.center) == expected.bar, agentPID == expected.pid else {
            reset()
            return
        }
        guard pending == nil else { return }
        pending = Task {
            let result = await lookup.dismiss(expected)
            guard !Task.isCancelled else { return }
            pending = nil
            if result == .finished { reset() }
        }
    }
}
