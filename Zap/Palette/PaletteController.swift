import AppKit
import Carbon
import Combine
import Observation
import SwiftUI

enum PaletteMode: String, Equatable {
    case launcher
    case clipboard
}

@MainActor
@Observable
final class PaletteController {
    static let shared = PaletteController(launcher: .shared, openApp: AppIndex.shared.launch)
    private let launcher: AppIndex
    private let openApp: (LaunchableApp) -> Void

    private(set) var mode: PaletteMode = .launcher
    var query: String = "" {
        didSet {
            guard query != oldValue else { return }
            InteractionActivity.mark()
            pendingCommit?.cancel()
            resetLauncherInput()
            if selectedIndex != 0 { selectedIndex = 0 }
            if mode == .clipboard {
                closePreview()
                ClipboardStore.shared.search(query)
                if isPresented, !ClipboardStore.shared.isReplacingResults {
                    updateVisibleClips(ClipboardStore.shared.visibleRows.map(\.id))
                }
            } else {
                launcher.search(query)
            }
            if isPresented { scrollRequests.send(0) }
        }
    }
    let scrollRequests = PassthroughSubject<Int, Never>()
    private(set) var selectedClipIDs: [UUID] = []
    private(set) var previewID: UUID?
    var editingClip = false
    @ObservationIgnored private var selectionAnchorID: UUID?

    var orderedSelection: [ClipboardItem] {
        guard !selectedClipIDs.isEmpty else { return [] }
        let byID = Dictionary(ClipboardStore.shared.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return selectedClipIDs.compactMap { byID[$0] }
    }

    private func closePreview() {
        if previewID != nil { previewID = nil }
        if editingClip { editingClip = false }
        clearSelection()
    }

    private func clearSelection() {
        if !selectedClipIDs.isEmpty { selectedClipIDs.removeAll() }
    }

    func selectAllClips() {
        let ids = ClipboardStore.shared.visibleRows.map(\.id)
        guard !ids.isEmpty else { return }
        editingClip = false
        selectedClipIDs = ids
        if previewID == nil || !ids.contains(previewID!) { previewID = ids.first }
    }
    private(set) var selectedIndex = 0
    @ObservationIgnored private var lastHoverLocation: NSPoint?

    func selectHoveredRow(_ index: Int) {
        let location = NSEvent.mouseLocation
        defer { lastHoverLocation = location }
        guard lastHoverLocation != location, selectedIndex != index else { return }
        selectedIndex = index
    }
    @ObservationIgnored private(set) var isPresented = false
    @ObservationIgnored private var pendingCommit: Task<Void, Never>?
    @ObservationIgnored private var pasteTask: Task<Void, Never>?
    @ObservationIgnored private var panel: PalettePanel?
    @ObservationIgnored private var panelReady = false
    @ObservationIgnored private var localMonitor: Any?
    @ObservationIgnored private var clickMonitor: Any?

    init(launcher: AppIndex, openApp: @escaping (LaunchableApp) -> Void) {
        self.launcher = launcher
        self.openApp = openApp
    }

    func toggle(_ mode: PaletteMode) {
        guard isPresented, self.mode == mode else {
            show(mode)
            return
        }
        if let panel, panel.isVisible, !panel.isKeyWindow {
            // Another Zap window took the keyboard. Keep the current query and selection.
            panel.presentSearch()
        } else {
            dismiss()
        }
    }

    func show(_ mode: PaletteMode) {
        InteractionActivity.mark()
        resetLauncherInput()
        lastHoverLocation = NSEvent.mouseLocation
        pendingCommit?.cancel()
        pasteTask?.cancel()
        if !query.isEmpty { query = "" }
        closePreview()
        if self.mode != mode { self.mode = mode }
        if #available(macOS 14.4, *) {
            TranslationWindowController.shared.dismiss()
        }
        let panel = ensurePanel()
        if let field = panel.searchField {
            if let editor = field.currentEditor() as? NSTextView,
               !editor.string.isEmpty || editor.hasMarkedText() || editor.undoManager?.canUndo == true || editor.undoManager?.canRedo == true {
                field.abortEditing()
            }
            if !field.stringValue.isEmpty { field.stringValue = "" }
        }
        if selectedIndex != 0 { selectedIndex = 0 }
        if mode == .clipboard, let first = ClipboardStore.shared.visibleRows.first {
            previewID = first.id
        }
        position(panel)
        isPresented = true
        if panelReady { panel.presentSearch() }
        installLocalMonitor()
        installClickMonitor()
        scrollRequests.send(0)
        if mode == .launcher { launcher.refreshIfStale() }
    }

    /// Esc, or the same hotkey again. Returns focus to the app the user was in.
    func dismiss() {
        let target = FrontmostTracker.shared.targetApp()
        hide()
        guard let target else { return }
        NSApp.yieldActivation(to: target)
        _ = target.activate(from: .current, options: [])
    }

    func hide() {
        resetLauncherInput()
        pendingCommit?.cancel()
        isPresented = false
        if let panel, panel.isVisible { panel.orderOut(nil) }
        closePreview()
        if !query.isEmpty { query = "" }
        removeLocalMonitor()
        removeClickMonitor()
    }

    /// Explicitly order out the panel when the user activates another app.
    func handleResign() {
        guard isPresented else { return }
        hide()
    }

    private enum LauncherInput {
        case move(Int)
        case launch
    }

    @ObservationIgnored private var launcherInput: [LauncherInput] = []
    @ObservationIgnored private var waitingForLauncher: Task<Void, Never>?

    private func resetLauncherInput() {
        waitingForLauncher?.cancel()
        waitingForLauncher = nil
        launcherInput.removeAll()
    }

    private func handleLauncherInput(_ input: LauncherInput) {
        let index = launcher
        if !index.hasPendingResults && waitingForLauncher == nil {
            performLauncherInput(input)
            return
        }
        launcherInput.append(input)
        guard waitingForLauncher == nil else { return }
        waitingForLauncher = Task {
            await index.waitForResults()
            guard !Task.isCancelled, mode == .launcher else { return }
            let inputs = launcherInput
            launcherInput.removeAll()
            waitingForLauncher = nil
            for input in inputs {
                performLauncherInput(input)
                if case .launch = input { break }
            }
        }
    }

    private func performLauncherInput(_ input: LauncherInput) {
        let rows = launcher.visibleRows
        guard !rows.isEmpty else { return }
        switch input {
        case .move(let delta):
            moveVisibleSelection(delta)
        case .launch:
            let app = rows[min(selectedIndex, rows.count - 1)].app
            hide()
            openApp(app)
        }
    }

    func clickLauncherRow(_ app: LaunchableApp, index: Int) {
        let catalog = launcher
        guard !catalog.hasPendingResults, catalog.visibleRows.indices.contains(index),
              catalog.visibleRows[index].id == app.id else { return }
        selectedIndex = index
        hide()
        catalog.launch(app)
    }

    func moveSelection(_ delta: Int) {
        if mode == .launcher { handleLauncherInput(.move(delta)) }
        else { moveVisibleSelection(delta) }
    }

    private func moveVisibleSelection(_ delta: Int) {
        let count = currentCount()
        guard count > 0 else { return }
        clearSelection()
        let next = min(max(0, selectedIndex + delta), count - 1)
        if selectedIndex != next { selectedIndex = next }
        if mode == .clipboard { previewID = ClipboardStore.shared.visibleRows[selectedIndex].id }
        scrollRequests.send(selectedIndex)
    }

    func commitSelection() {
        switch mode {
        case .launcher:
            handleLauncherInput(.launch)
        case .clipboard:
            let store = ClipboardStore.shared
            if store.searchTask != nil {
                pendingCommit?.cancel()
                pendingCommit = Task {
                    while let pending = store.searchTask, !Task.isCancelled { await pending.value }
                    guard !Task.isCancelled, isPresented, mode == .clipboard else { return }
                    updateVisibleClips(store.visibleRows.map(\.id))
                    commitSelection()
                }
                return
            }
            if !selectedClipIDs.isEmpty {
                pasteInOrder(orderedSelection)
            } else if let item = selectedClipboardItem() {
                paste { await ClipboardStore.shared.placeOnPasteboard(item) }
            }
        }
    }

    func clickClipboardRow(_ item: ClipboardItem, index: Int, modifiers: NSEvent.ModifierFlags) {
        pendingCommit?.cancel()
        pasteTask?.cancel()
        let rows = ClipboardStore.shared.visibleRows
        guard rows.indices.contains(index), rows[index].id == item.id,
              rows[index].item.contentHash == item.contentHash else { return }
        selectedIndex = index
        editingClip = false
        if modifiers.contains(.shift) {
            let ids = ClipboardStore.shared.visibleRows.map(\.id)
            // ⇧ and ⌘⇧ both select the contiguous run from the anchor; ⌘⇧ keeps what was already picked.
            let anchor = selectionAnchorID ?? previewID ?? item.id
            let run = ClipSelection.range(in: ids, from: anchor, to: item.id)
            selectedClipIDs = modifiers.contains(.command) ? ClipSelection.union(selectedClipIDs, run) : run
            previewID = item.id
            return
        }
        selectionAnchorID = item.id
        if modifiers.contains(.command) || !selectedClipIDs.isEmpty {
            // In multi-select a plain click toggles one row instead of dropping the whole selection.
            if selectedClipIDs.isEmpty, let previewID, previewID != item.id {
                selectedClipIDs.append(previewID)
            }
            selectedClipIDs = ClipSelection.toggle(item.id, in: selectedClipIDs)
            if selectedClipIDs.isEmpty {
                previewID = nil
            } else if !selectedClipIDs.contains(previewID ?? item.id) || selectedClipIDs.contains(item.id) {
                previewID = selectedClipIDs.contains(item.id) ? item.id : selectedClipIDs.last
            }
            return
        }
        previewID = item.id
        pasteTask = Task { _ = await ClipboardStore.shared.placeOnPasteboard(item) }
    }

    /// Esc leaves editing or multi-select first; otherwise it closes the panel (an open preview closes with it).
    func escape() {
        if editingClip {
            editingClip = false
        } else if !selectedClipIDs.isEmpty {
            let keep = previewID
            clearSelection()
            previewID = keep
        } else {
            dismiss()
        }
    }

    func deleteSelectedClipboardItem() {
        guard mode == .clipboard else { return }
        guard let item = selectedClipboardItem() else { return }
        ClipboardStore.shared.delete(selectedClipIDs.isEmpty ? [item.id] : Set(selectedClipIDs))
        closePreview()
        selectedIndex = min(selectedIndex, max(0, currentCount() - 1))
        updateVisibleClips(ClipboardStore.shared.visibleRows.map(\.id))
    }

    func updateVisibleClips(_ ids: [UUID]) {
        if let previewID, !ids.contains(previewID) {
            editingClip = false
            self.previewID = nil
        }
        let visible = selectedClipIDs.isEmpty ? [] : Set(ids)
        let remaining = selectedClipIDs.filter(visible.contains)
        if remaining != selectedClipIDs { selectedClipIDs = remaining }
        if previewID == nil {
            previewID = remaining.last ?? (ids.isEmpty ? nil : ids[min(selectedIndex, ids.count - 1)])
        }
        if let previewID, let index = ids.firstIndex(of: previewID), selectedIndex != index { selectedIndex = index }
    }

    private func selectedClipboardItem() -> ClipboardItem? {
        if let previewID, let row = ClipboardStore.shared.visibleRows.first(where: { $0.id == previewID }) { return row.item }
        let rows = ClipboardStore.shared.visibleRows
        guard !rows.isEmpty else { return nil }
        return rows[min(selectedIndex, rows.count - 1)].item
    }

    /// Activation is asynchronous. Paste as soon as the intended recipient is frontmost.
    private func waitForPasteTarget(_ pid: pid_t) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .milliseconds(120))
        while !Task.isCancelled {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { return true }
            guard clock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(8))
        }
        return false
    }

    /// Pastes into the previous app with a single ⌘V. Without Accessibility access the content
    /// simply stays on the clipboard, silently.
    private func paste(write: @escaping @MainActor () async -> Bool) {
        pasteTask?.cancel()
        let target = FrontmostTracker.shared.targetApp()
        hide()
        if let target {
            NSApp.yieldActivation(to: target)
            _ = target.activate(from: .current, options: [])
        }
        AccessibilityPermission.shared.refresh()
        guard AccessibilityPermission.shared.isTrusted, let pid = target?.processIdentifier else {
            pasteTask = Task { if !Task.isCancelled { _ = await write() } }
            return
        }
        let startingCount = NSPasteboard.general.changeCount
        pasteTask = Task {
            guard await waitForPasteTarget(pid), !Task.isCancelled,
                  NSPasteboard.general.changeCount == startingCount else { return }
            guard await write(), !Task.isCancelled,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
            _ = PasteService.simulateCommandV(pid: pid)
        }
    }

    private func pasteInOrder(_ selection: [ClipboardItem]) {
        guard !selection.isEmpty else { return }
        if let text = ClipboardItem.joinedText(selection) {
            paste { ClipboardStore.shared.placeTextOnPasteboard(text) }
            return
        }
        pasteTask?.cancel()
        let target = FrontmostTracker.shared.targetApp()
        hide()
        if let target {
            NSApp.yieldActivation(to: target)
            _ = target.activate(from: .current, options: [])
        }
        let store = ClipboardStore.shared
        store.beginPasteBatch()
        AccessibilityPermission.shared.refresh()
        guard AccessibilityPermission.shared.isTrusted, let pid = target?.processIdentifier else {
            // Manual paste keeps the last run (including all its consecutive image files).
            if let last = ClipboardItem.pasteSteps(selection, groupAdjacentImages: true).last {
                pasteTask = Task { _ = await store.placeStepOnPasteboard(last) }
            }
            return
        }
        let steps = ClipboardItem.pasteSteps(selection)
        let board = NSPasteboard.general
        let startingCount = board.changeCount
        pasteTask = Task {
            guard await waitForPasteTarget(pid), board.changeCount == startingCount else { return }
            for step in steps {
                guard !Task.isCancelled, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
                var read = false
                guard await store.placeStepOnPasteboard(step, canPublish: {
                    NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
                }, onRead: { read = true }) else {
                    return
                }
                let count = board.changeCount
                guard PasteService.simulateCommandV(pid: pid) else {
                    return
                }
                let clock = ContinuousClock()
                let deadline = clock.now.advanced(by: .seconds(8))
                while !read {
                    guard !Task.isCancelled, board.changeCount == count else { return }
                    guard clock.now < deadline else {
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(25))
                }
                // Reading a representation can precede the input's asynchronous attachment import.
                try? await Task.sleep(for: .milliseconds(300))
                guard board.changeCount == count else { return }
            }
        }
    }

    private func currentCount() -> Int {
        switch mode {
        case .launcher:
            return launcher.visibleRows.count
        case .clipboard:
            return ClipboardStore.shared.visibleRows.count
        }
    }

    /// Prepare the first layout while the menu bar app is idle, without ordering the panel on screen.
    func prepareForFirstOpen() {
        guard panel == nil else { return }
        let panel = ensurePanel()
        position(panel)
        panel.contentView?.layoutSubtreeIfNeeded()
    }

    private func ensurePanel() -> PalettePanel {
        if let panel { return panel }
        let panel = PalettePanel()
        panel.palette = self
        let chrome = PaletteChrome(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        chrome.autoresizingMask = [.width, .height]
        let host = ClearHostingView(
            rootView: PaletteView(palette: self, apps: launcher)
                .environment(\.locale, Locale(identifier: "zh-Hans-SG"))
        )
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.frame = chrome.bounds
        host.autoresizingMask = [.width, .height]
        chrome.addSubview(host)
        panel.contentView = chrome
        self.panel = panel
        // AppKit cannot make the panel key on the turn that installs NSHostingView.
        // Defer the first presentation as a whole, so ordering and keying stay together.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            panelReady = true
            if isPresented { self.panel?.presentSearch() }
        }
        return panel
    }

    private func position(_ panel: NSPanel) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        guard let screen else { return }
        let visible = screen.visibleFrame
        let size = panel.frame.size
        let x = visible.midX - size.width / 2
        let y = visible.maxY - size.height - min(120, visible.height * 0.14)
        let origin = NSPoint(x: x, y: y)
        if panel.frame.origin != origin { panel.setFrameOrigin(origin) }
    }

    private func installLocalMonitor() {
        guard localMonitor == nil else { return }
        var mask: NSEvent.EventTypeMask = .keyDown
        if !panelReady { mask.formUnion([.leftMouseDown, .rightMouseDown, .otherMouseDown]) }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            if event.type != .keyDown {
                // A click during the first layout supersedes the pending shortcut.
                // AppKit restoring an old key window during activation does not.
                MainActor.assumeIsolated {
                    if let self, !self.panelReady { self.hide() }
                }
                return event
            }
            let code = event.keyCode
            let modifiers = event.modifierFlags.rawValue
            let consumed = MainActor.assumeIsolated {
                guard let self, let panel = self.panel, event.window === panel, panel.isKeyWindow else { return false }
                return self.handleKey(code: code, modifierRaw: modifiers)
            }
            return consumed ? nil : event
        }
    }

    private func installClickMonitor() {
        guard clickMonitor == nil else { return }
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.hideIfPointerOutsidePanel()
                }
            } else {
                Task { @MainActor in
                    self?.hideIfPointerOutsidePanel()
                }
            }
        }
    }

    private func hideIfPointerOutsidePanel() {
        guard isPresented, let panel else { return }
        if !panel.isVisible || !panel.frame.contains(NSEvent.mouseLocation) {
            hide()
        }
    }

    /// Returns true when the palette consumed the key. The event itself stays outside the actor.
    private func handleKey(code: UInt16, modifierRaw: UInt) -> Bool {
        guard isPresented else { return false }
        // NSText no longer exposes composition state. The field editor is an NSTextInputClient.
        if let client = panel?.firstResponder as? any NSTextInputClient, client.hasMarkedText() {
            return false
        }
        let flags = NSEvent.ModifierFlags(rawValue: modifierRaw).intersection([.command, .option, .control, .shift])
        if editingClip {
            if flags.isEmpty && Int(code) == kVK_Escape {
                editingClip = false
                panel?.focusSearch()
                return true
            }
            return false
        }
        // A focus change inside the launcher must not cost the first typed key or ⌘V.
        if mode == .launcher, !(panel?.firstResponder is NSTextView) {
            panel?.focusSearch()
        }
        if mode == .clipboard && flags == .command && Int(code) == kVK_ANSI_A && query.isEmpty {
            selectAllClips()
            return true
        }
        if mode == .clipboard && flags == .command && (code == UInt16(kVK_Delete) || code == UInt16(kVK_ForwardDelete)) {
            deleteSelectedClipboardItem()
            return true
        }
        if !flags.intersection([.command, .option, .control]).isEmpty { return false }
        switch Int(code) {
        case kVK_UpArrow:
            moveSelection(-1)
            return true
        case kVK_DownArrow:
            moveSelection(1)
            return true
        case kVK_Return, kVK_ANSI_KeypadEnter:
            commitSelection()
            return true
        case kVK_Escape:
            if mode == .clipboard { escape() } else { dismiss() }
            return true
        default:
            return false
        }
    }

    private func removeLocalMonitor() {
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
    }

    private func removeClickMonitor() {
        if let clickMonitor {
            NSEvent.removeMonitor(clickMonitor)
            self.clickMonitor = nil
        }
    }
}

final class PaletteChrome: NSView {
    static let radius: CGFloat = 16

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = Self.radius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

final class ClearHostingView<Content: View>: NSHostingView<Content> {
    override var isOpaque: Bool { false }

    required init(rootView: Content) {
        super.init(rootView: rootView)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

final class PalettePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    weak var palette: PaletteController?
    weak var searchField: NSTextField? {
        didSet {
            initialFirstResponder = searchField
            focusSearch()
        }
    }

    fileprivate func presentSearch() {
        if isVisible, isKeyWindow {
            focusSearch()
            return
        }
        // A nonactivating panel can take keyboard focus while activation is pending.
        // Finish the handoff inside this action; a later user action must always win.
        let activating = !NSApp.isActive
        orderFrontRegardless()
        if activating { NSApp.activate() }
        if !isKeyWindow { makeKey() }
    }

    override func becomeKey() {
        super.becomeKey()
        focusSearch()
    }

    func focusSearch() {
        guard isKeyWindow, palette?.editingClip != true,
              let searchField, searchField.window === self else { return }
        if let editor = searchField.currentEditor(), firstResponder === editor { return }
        makeFirstResponder(searchField)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let editor = firstResponder as? NSTextView, editor.isEditable,
              !editor.hasMarkedText() else { return super.performKeyEquivalent(with: event) }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()
        switch (flags, key) {
        case (.command, "a"): editor.selectAll(nil)
        case (.command, "c"): editor.copy(nil)
        case (.command, "x"): editor.cut(nil)
        case (.command, "v"): editor.paste(nil)
        case (.command, "z"): editor.undoManager?.undo()
        case ([.command, .shift], "z"): editor.undoManager?.redo()
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            // A global shortcut can arrive before macOS grants app activation.
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .popUpMenu
        WindowSpaces.apply(to: self)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        animationBehavior = .none
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovable = false
        becomesKeyOnlyIfNeeded = false
    }
}

/// Pure selection helpers, kept outside the controller so they can be unit-tested.
enum ClipSelection {
    /// The contiguous run between `anchor` and `target` in list order. Falls back to the target alone.
    static func range(in ids: [UUID], from anchor: UUID, to target: UUID) -> [UUID] {
        guard let end = ids.firstIndex(of: target) else { return [] }
        guard let start = ids.firstIndex(of: anchor) else { return [target] }
        return Array(ids[min(start, end)...max(start, end)])
    }

    /// Adds `extra` after `base`, keeping the original pick order and dropping duplicates.
    static func union(_ base: [UUID], _ extra: [UUID]) -> [UUID] {
        base + extra.filter { !base.contains($0) }
    }

    static func toggle(_ id: UUID, in ids: [UUID]) -> [UUID] {
        ids.contains(id) ? ids.filter { $0 != id } : ids + [id]
    }
}
