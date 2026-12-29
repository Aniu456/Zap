import AppKit
import Carbon
import Combine

/// One session for the opt-in pre-27 feature. The arrow never reserves a slot.
/// A transient width change is scoped to one verified foreign press.
@MainActor
final class InlineOverflowSession {
    private struct Model: @unchecked Sendable {
        let row: OverflowRow
        let titles: OverflowTitles
        let arrow: CGRect
        let tone: (Bool, CGFloat)
        let images: [(OverflowTarget, OverflowSurface)]
        let reveal: CGRect
        let backdrop: CGImage
    }
    private struct State {
        var model: Model
        let button: OverflowStrip
    }
    private let worker = DispatchQueue(label: "Zap.InlineOverflow", qos: .userInitiated)
    private weak var status: StatusItemController?
    private var states = [CGDirectDisplayID: State]()
    private var expanded: CGDirectDisplayID?
    private var strip: OverflowStrip?
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var observations = Set<AnyCancellable>()
    private var timer: Timer?
    private var generation = 0
    private var busy = false
    private var running = false
    private var lastOwner: pid_t?
    private var lastScan = Date.distantPast
    private var lastRows = [OverflowRow]()
    private var retryMissingItems = false
    private var windowIndex = OverflowWindowIndex()
    private var press: Task<Void, Never>?
    private var awaitingRelease: Int?
    private var releaseWaiter: CheckedContinuation<Void, Never>?
    private var preparation: (request: OverflowProtection, start: TimeInterval, task: Task<CGImage?, Never>)?
    private var selection = OverflowSelection()
    private var trackedParent: pid_t?
    private var trackingMenu: Bool { selection.phase == .tracking }
    private var dismissal: Task<Void, Never>?
    private var alignment: OverflowAlignment?
    private var action: Task<Void, Never>?
    private var liveFrames: Task<Void, Never>?
    private var hoverWork: Task<Void, Never>?
    private var hoverExpiry: Task<Void, Never>?
    private var hovered: Int?
    private var armed: (row: OverflowRow, shift: CGFloat)?

    init(status: StatusItemController) { self.status = status }

    func start() {
        guard !running else { return }
        status?.prepareInlinePosition()
        running = true
        let ws = NSWorkspace.shared.notificationCenter
        let names = [
            NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.willSleepNotification,
            NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
        ]
        Publishers.MergeMany(names.map { ws.publisher(for: $0) })
            .merge(
                with: NotificationCenter.default.publisher(
                    for: NSApplication.didChangeScreenParametersNotification)
            )
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.reset() }.store(in: &observations)
        refresh()
    }
    func stop() {
        running = false
        observations.removeAll()
        timer?.invalidate()
        timer = nil
        reset()
    }

    private func reset() {
        alignment?.invalidate()
        alignment = nil
        press?.cancel()
        press = nil
        closeRow()
        for state in states.values { state.button.orderOut(nil) }
        states.removeAll()
        lastRows.removeAll()
        retryMissingItems = false
        windowIndex = OverflowWindowIndex()
        lastScan = .distantPast
        schedule(0.3)
    }

    private func schedule(_ interval: TimeInterval) {
        guard running else { return }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    private func refresh() {
        guard running else { return }
        if press != nil { return }
        if let alignment {
            guard alignment.finished else {
                schedule(0.03)
                return
            }
            self.alignment = nil
        }
        if busy {
            schedule(0.08)
            return
        }
        let screens = OverflowScreen.current()
        let owner = NSWorkspace.shared.menuBarOwningApplication?.processIdentifier
        if owner != lastOwner {
            closeRow()
            lastOwner = owner
            lastScan = .distantPast
        }
        let own = status?.statusFrame.flatMap { screens.first?.cocoa($0) }
        let revision = generation
        let active = expanded
        let retry = retryMissingItems && active != nil
        let prior = states.mapValues(\.model)
        let oldRows = lastRows
        let priorIndex = windowIndex
        let scan = Date().timeIntervalSince(lastScan) > 15
        busy = true
        worker.async { [weak self] in
            let allowed = AXIsProcessTrusted() && CGPreflightScreenCaptureAccess()
            var index = priorIndex
            let bars = allowed ? index.rows(on: screens, rescan: scan) : []
            let updatedIndex = index
            let changed = oldRows != bars
            let discover = changed || scan || retry
            var models = [Model]()
            var titles: [CGRect]?
            for row in bars where !row.hidden.isEmpty {
                let id = row.screen.id
                let previous = prior[id]
                let refresh = discover
                // A missing match or an empty window should not cause continuous
                // AX scans. Retry on the next layout change or periodic scan.
                if !refresh && previous == nil { continue }
                if refresh || active == id {
                    if titles == nil { titles = OverflowTitles.read(owner) }
                }
                guard
                    let menu = titles.flatMap({ OverflowTitles($0, on: row.screen, screens: screens) })
                        ?? (scan ? nil : previous?.titles),
                    let arrow = row.arrow(menuEnd: menu.end)
                else { continue }
                // Retain the surfaces already read to decide whether to show
                // the arrow. Opening the row must not wait for another AX scan.
                let images: [(OverflowTarget, OverflowSurface)]
                if !refresh, let previous {
                    images = previous.images
                } else {
                    images = OverflowTarget.liveImages(overflowTargets(row, bars, ownFrame: own))
                }
                let width = images.reduce(CGFloat.zero) { $0 + $1.0.presentation.rect.width }
                guard !images.isEmpty, let icons = row.expanded(width: width, arrow: arrow),
                    let reveal = menu.reveal(icons)
                else { continue }
                let backdrop: CGImage
                if let previous, previous.reveal == reveal, !scan || active == id {
                    backdrop = previous.backdrop
                } else {
                    let sample = CGRect(x: reveal.minX, y: reveal.minY + 1, width: reveal.width, height: 2)
                    guard let pixels = CGWindowListCreateImage(sample, .optionOnScreenOnly, 0, .bestResolution)
                    else { continue }
                    backdrop = pixels
                }
                let tone =
                    changed || (scan && active == id)
                    ? overflowInk(for: row) : previous?.tone ?? overflowInk(for: row)
                models.append(
                    Model(
                        row: row, titles: menu, arrow: arrow, tone: tone, images: images,
                        reveal: reveal, backdrop: backdrop))
            }
            let result = models
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.busy = false
                guard self.running else { return }
                guard self.generation == revision, self.press == nil, self.alignment == nil,
                    OverflowScreen.current() == screens,
                    owner == NSWorkspace.shared.menuBarOwningApplication?.processIdentifier
                else {
                    self.schedule(0.04)
                    return
                }
                if scan { self.lastScan = Date() }
                if discover {
                    // A newly created status window can precede its AX item or
                    // first pixels. Allow one follow-up while the row is open.
                    self.retryMissingItems = changed && result.contains { $0.images.count < $0.row.hidden.count }
                }
                self.windowIndex = allowed ? updatedIndex : OverflowWindowIndex()
                self.lastRows = bars
                if changed || scan || active != nil || !allowed || self.states.values.contains(where: { !$0.button.isVisible }) {
                    self.update(result)
                }
                self.schedule(self.expanded != nil ? 0.24 : 0.8)
            }
        }
    }

    private func update(_ models: [Model]) {
        for id in Array(states.keys) where !models.contains(where: { $0.row.screen.id == id }) {
            if expanded == id { closeRow() }
            states.removeValue(forKey: id)?.button.orderOut(nil)
        }
        for model in models {
            let s = model.row.screen
            let id = s.id
            let rect = s.cocoa(model.arrow)
            let existing = states[id]?.button
            let button = existing ?? OverflowStrip(rect: rect)
            if existing == nil {
                button.view.action = { [weak self] _ in self?.toggle(id) }
                button.view.setAccessibilityElement(true)
                button.view.setAccessibilityRole(.button)
                button.view.setAccessibilityLabel(L10n.inlineOverflowExpand)
            }
            if !button.isVisible || button.frame != rect || button.view.color != model.tone {
                button.view.color = model.tone
                button.present(rect)
            }
            states[id] = State(model: model, button: button)
            if expanded == id { showRow(model) }
        }
    }

    private func toggle(_ id: CGDirectDisplayID) {
        let same = expanded == id
        closeRow()
        guard !same, let state = states[id], CGPreflightScreenCaptureAccess(), AXIsProcessTrusted(),
            OverflowScreen.current().contains(state.model.row.screen)
        else { return }
        expanded = id
        state.button.view.expanded = true
        state.button.view.setAccessibilityLabel(L10n.inlineOverflowCollapse)
        state.button.view.needsDisplay = true
        let mask: NSEvent.EventTypeMask = [
            .leftMouseDown, .leftMouseUp, .rightMouseDown, .otherMouseDown, .keyDown,
        ]
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask.union(.mouseMoved)) { [weak self] e in
            MainActor.assumeIsolated { self?.handle(e, global: true) }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] e in
            MainActor.assumeIsolated { self?.handle(e) }
            return e
        }
        if lastOwner == NSWorkspace.shared.menuBarOwningApplication?.processIdentifier {
            showRow(state.model)
        }
        schedule(0.01)
    }

    private func handle(_ event: NSEvent, global: Bool = false) {
        guard let id = expanded else { return }
        // While an NSMenu owns the mouse, the dismissing click can be
        // delivered entirely to its process, or split between two processes.
        if global, event.type == .leftMouseDown || event.type == .leftMouseUp || event.type == .mouseMoved,
            let strip, strip.isVisible, let screen = states[id]?.model.row.screen,
            let location = event.cgEvent?.location
        {
            let point = NSPoint(x: location.x - strip.frame.minX, y: screen.top - location.y - strip.frame.minY)
            if event.type == .mouseMoved {
                if trackingMenu { strip.view.observeMenuHover(at: point) }
                return
            }
            if event.type == .leftMouseUp
                || ((trackingMenu || selection.phase == .issued) && strip.view.bounds.contains(point))
            {
                guard event.type != .leftMouseDown || strip.isUnobstructed(at: location) else { return }
                strip.view.observeMenuClick(at: point, pressed: event.type == .leftMouseDown)
                return
            }
        }
        guard event.type != .leftMouseUp, event.type != .mouseMoved else { return }
        if trackingMenu {
            if event.type == .keyDown {
                if event.keyCode == kVK_Escape { selection.dismissRowAfterMenu() }
            } else if event.window !== strip && event.window !== states[id]?.button {
                selection.dismissRowAfterMenu()
            }
            return
        }
        if event.type == .keyDown {
            if event.keyCode == kVK_Escape && !event.isARepeat { closeRow() }
        } else if event.window == nil || (event.window !== states[id]?.button && event.window !== strip) {
            closeRow()
        }
    }

    private func showRow(_ model: Model) {
        let images = model.images
        let screen = model.row.screen
        let qr = model.reveal
        let rect = screen.cocoa(qr)
        let opening = strip == nil
        let panel = strip ?? OverflowStrip(rect: rect)
        let own = status?.statusFrame.map { screen.cocoa($0) }
        let canResize = status?.statusButton.flatMap { OverflowAlignment.widthConstraint(for: $0) } != nil
        let previous = panel.view.entries
        let entries = images.map { target, surface in
            let limitation =
                target.pid == getpid()
                ? nil
                : OverflowLimitation.check(
                    row: model.row, ownFrame: own, source: target.presentation, canResize: canResize)
            let live = previous.first {
                $0.target.presentation == target.presentation && $0.target.sameItem(as: target)
            }
            return OverflowContents.Entry(
                target: target, surface: live?.surface ?? surface, limitation: limitation)
        }
        let layoutChanged = panel.frame != rect || previous.count != entries.count ||
            !zip(previous, entries).allSatisfy { old, new in
                old.target.presentation == new.target.presentation && old.target.sameItem(as: new.target)
                    && old.limitation == new.limitation
            }
        panel.view.entries = entries
        guard opening || layoutChanged || !panel.isVisible || panel.view.color != model.tone
            || panel.view.backdrop !== model.backdrop else { return }
        panel.view.backdrop = model.backdrop
        panel.view.leading = qr.width - images.reduce(CGFloat.zero) { $0 + $1.0.presentation.rect.width }
        panel.view.color = model.tone
        panel.view.updateHelp()
        panel.view.hover = { [weak self] index in self?.hover(index) }
        panel.view.prepare = { [weak self] index in self?.beginPress(index) }
        panel.view.cancelPreparation = { [weak self] in
            guard let self else { return }
            self.selection.cancelRepeat()
            if self.awaitingRelease != nil { self.finishPress(keepRow: true) }
        }
        panel.view.action = { [weak self] index in self?.release(index) }
        strip = panel
        if opening { panel.view.revealFromRight() }
        guard panel.present(rect) else {
            closeRow()
            return
        }
        if liveFrames == nil { startLiveFrames(panel, screen: screen) }
        // Every item in the same contiguous run has the same displacement.
        // Warm one narrow local sample while the pointer travels to the row.
        if let index = panel.view.entries.firstIndex(where: { $0.target.pid != getpid() && $0.limitation == nil })
        {
            prepare(index)
        }
    }

    private func finishPress(keepRow: Bool) {
        generation += 1
        let pending = press != nil
        if keepRow, let index = strip?.view.selected, let next = intent(index),
            let owner = NSWorkspace.shared.menuBarOwningApplication?.processIdentifier,
            owner == next.target.pid || owner == trackedParent
        {
            lastOwner = owner
        }
        trackedParent = nil
        endHold()
        hoverWork?.cancel()
        hoverWork = nil
        hoverExpiry?.cancel()
        hoverExpiry = nil
        hovered = nil
        selection = OverflowSelection()
        dismissal?.cancel()
        dismissal = nil
        action?.cancel()
        action = nil
        cancelPreparation()
        disarm()
        press?.cancel()
        press = nil
        let previous = strip?.view.selected
        strip?.view.selected = nil
        if pending { schedule(keepRow ? 0.04 : 0.2) }
        if keepRow {
            // Warm once after menu tracking ends, for an immediate follow-up
            // click. Never capture the protection window or rewarm on a timer.
            if let previous, alignment?.finished != false, strip?.frame.contains(NSEvent.mouseLocation) == true {
                prepare(previous)
            }
            return
        }
        liveFrames?.cancel()
        liveFrames = nil
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        globalMonitor = nil
        localMonitor = nil
        if let id = expanded {
            states[id]?.button.view.expanded = false
            states[id]?.button.view.setAccessibilityLabel(L10n.inlineOverflowExpand)
            states[id]?.button.view.needsDisplay = true
        }
        expanded = nil
        strip?.orderOut(nil)
        strip = nil
    }

    private func closeRow() { finishPress(keepRow: false) }

    private func cancelPreparation() {
        preparation?.task.cancel()
        preparation = nil
    }

    private func protection(for row: OverflowRow, shift: CGFloat) -> OverflowProtection? {
        guard let own = status?.statusFrame, let button = states[row.screen.id]?.button,
            button.isVisible, button.windowNumber > 0
        else { return nil }
        return OverflowProtection(
            row: row, ownFrame: row.screen.cocoa(own), shift: shift,
            below: CGWindowID(button.windowNumber))
    }

    /// Warm only the local pixels. Moving the pointer cannot alter layout.
    private func prepare(_ index: Int) {
        guard let strip, let id = expanded, let model = states[id]?.model, press == nil,
            strip.view.entries.indices.contains(index)
        else { return }
        let target = strip.view.entries[index].target
        let x = strip.view.entries.prefix(index).reduce(strip.frame.minX + strip.view.leading) {
            $0 + $1.target.presentation.rect.width
        }
        guard target.pid != getpid(),
            let request = protection(for: model.row, shift: target.presentation.rect.minX - x)
        else { return }
        if let preparation, preparation.request == request,
            ProcessInfo.processInfo.systemUptime - preparation.start < 0.22
        {
            return
        }
        cancelPreparation()
        preparation = (
            request, ProcessInfo.processInfo.systemUptime,
            Task.detached(priority: .userInitiated) {
                request.capture()
            }
        )
    }

    private func image(for request: OverflowProtection) async -> CGImage? {
        if let preparation, preparation.request == request,
            ProcessInfo.processInfo.systemUptime - preparation.start < 0.45
        {
            return await preparation.task.value
        }
        return await Task.detached(priority: .userInitiated) { request.capture() }.value
    }

    // Layout scans and AX calls can pause during a menu's nested event loop.
    // Sample the original window IDs separately, without changing hit targets.
    private func startLiveFrames(_ panel: OverflowStrip, screen: OverflowScreen) {
        liveFrames = Task { [weak panel] in
            while !Task.isCancelled {
                guard !Task.isCancelled, let panel, panel.isVisible else { return }
                // Charge the capture to the frame interval. Keep at most one
                // read in flight even when WindowServer misses the deadline.
                let nextFrame = ContinuousClock.now.advanced(by: .milliseconds(48))
                let targets = panel.view.entries.map(\.target)
                let frames = await Task.detached(priority: .userInitiated) {
                    OverflowTarget.updates(targets, screen: screen)
                }.value
                guard !Task.isCancelled, panel.isVisible else { return }
                var x = panel.view.leading
                for i in panel.view.entries.indices {
                    let entry = panel.view.entries[i]
                    let width = entry.target.presentation.rect.width
                    defer { x += width }
                    guard let surface = frames[entry.target.presentation.id], targets.indices.contains(i),
                        targets[i].sameItem(as: entry.target)
                    else { continue }
                    if !entry.surface.hasSamePixels(as: surface) {
                        panel.view.setNeedsDisplay(CGRect(x: x, y: 0, width: width, height: panel.view.bounds.height))
                    }
                    panel.view.entries[i] = OverflowContents.Entry(
                        target: entry.target, surface: surface, limitation: entry.limitation)
                }
                try? await Task.sleep(until: nextFrame, clock: .continuous)
            }
        }
    }

    private struct Intent {
        let target: OverflowTarget
        let row: OverflowRow
        let destination: CGRect

        var plan: OverflowAnchor? {
            OverflowAnchor(row: row, source: target.presentation, destination: destination)
        }
    }

    private func intent(_ index: Int) -> Intent? {
        guard let id = expanded, let model = states[id]?.model, let strip,
            strip.view.entries.indices.contains(index), strip.view.entries[index].limitation == nil
        else { return nil }
        let target = strip.view.entries[index].target
        let x = strip.view.entries.prefix(index).reduce(strip.frame.minX + strip.view.leading) {
            $0 + $1.target.presentation.rect.width
        }
        return Intent(
            target: target, row: model.row,
            destination: CGRect(
                origin: CGPoint(x: x, y: model.row.bounds.minY), size: target.presentation.rect.size))
    }

    private func disarm() {
        armed = nil
        alignment?.restore()
    }

    // Start the local reflow only on deliberate pointer entry. The AX action
    // still requires a complete click. A contiguous run shares one shift.
    private func hover(_ index: Int?) {
        guard index != hovered, press == nil || trackingMenu, awaitingRelease == nil else { return }
        hovered = index
        hoverWork?.cancel()
        hoverExpiry?.cancel()
        hoverWork = nil
        guard let index, let next = intent(index), next.target.pid != getpid(),
            strip?.view.selected != index, let plan = next.plan
        else {
            if armed != nil { disarm() }
            return
        }
        hoverWork = Task { [weak self] in
            guard let self, await self.position(next, plan: plan), !Task.isCancelled,
                self.awaitingRelease == nil, self.press == nil || self.trackingMenu
            else { return }
            self.hoverExpiry = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(850))
                guard !Task.isCancelled else { return }
                self?.disarm()
            }
        }
    }

    private func position(_ next: Intent, plan: OverflowAnchor) async -> Bool {
        let row = next.row
        let target = next.target
        guard target.native == target.presentation, target.initialAX != nil,
            !Task.isCancelled, expanded == row.screen.id
        else { return false }
        if let armed, armed.row == row, armed.shift == plan.shift { return true }
        if let previous = alignment {
            disarm()
            while !previous.finished {
                guard !Task.isCancelled else { return false }
                try? await Task.sleep(for: .milliseconds(10))
            }
            guard !Task.isCancelled else { return false }
            alignment = nil
        }
        guard let protection = self.protection(for: row, shift: plan.shift),
            protection.anchor.rect.minX >= target.native.rect.maxX
        else { return false }
        async let picture = image(for: protection)
        let valid = await Task.detached(priority: .userInitiated) {
            guard AXIsProcessTrusted(), CGPreflightScreenCaptureAccess(),
                let current = overflowRows(on: [row.screen]).first, current == row,
                target.verifiedFrame() != nil
            else { return false }
            return true
        }.value
        guard valid, let image = await picture, !Task.isCancelled,
            expanded == row.screen.id, OverflowScreen.current().contains(row.screen),
            let button = status?.statusButton
        else { return false }
        cancelPreparation()
        let lease = OverflowAlignment(protection: protection, windowIndex: windowIndex)
        guard lease.begin(plan: plan, button: button, image: image) else {
            lease.invalidate()
            return false
        }
        alignment = lease
        armed = (row, plan.shift)
        return true
    }

    private func release(_ index: Int) {
        if strip?.view.selected == index {
            selection.releaseRepeat(at: ProcessInfo.processInfo.systemUptime)
        }
        guard awaitingRelease == index else { return }
        endHold()
    }

    private func endHold() {
        awaitingRelease = nil
        releaseWaiter?.resume()
        releaseWaiter = nil
    }

    private func beginPress(_ index: Int) {
        guard let strip, let next = intent(index) else { return }
        guard selection.begin(next.target.presentation.id) else { return }
        // A newer verified mouse-down supersedes an unfinished press. Its
        // predecessor must never clear the new selection or close the strip.
        // Do not discard a capture and AX read already started on entry.
        // position() still checks the current row, target and displacement.
        hoverExpiry?.cancel()
        let entering = hovered == index ? hoverWork : nil
        if entering == nil { hoverWork?.cancel() }
        action?.cancel()
        action = nil
        dismissal?.cancel()
        dismissal = nil
        press?.cancel()
        endHold()
        enteredNewPress(index, strip: strip)
        let token = generation
        let target = next.target
        let screens = OverflowScreen.current()
        press = Task { [weak self] in
            guard let self, !Task.isCancelled, self.generation == token else { return }
            defer {
                if self.generation == token {
                    let inside = strip.frame.contains(NSEvent.mouseLocation)
                    self.finishPress(keepRow: self.selection.shouldKeepRow(pointerInStrip: inside))
                }
            }
            if target.pid == getpid() {
                self.disarm()
                guard await self.released(on: screens) else { return }
                self.selection.opened()
                self.status?.showMenu(at: NSPoint(x: next.destination.minX, y: strip.frame.minY))
                return
            }
            guard let plan = next.plan, let original = target.initialAX else { return }
            let baseline = Task.detached(priority: .userInitiated) {
                let parent = OverflowTracking.enclosingApplication(of: target.pid)
                let owners = Set([target.pid, parent].compactMap { $0 })
                return (parent, OverflowTracking.windows(of: owners))
            }
            await entering?.value
            guard await self.position(next, plan: plan), await self.released(on: screens) else { return }
            // A long hold releases the temporary width until mouse-up. The
            // positioning deadline is independent of how long a finger rests.
            if self.armed == nil {
                guard await self.position(next, plan: plan) else { return }
            }
            let deadline = ProcessInfo.processInfo.systemUptime + 0.8
            while ProcessInfo.processInfo.systemUptime < deadline {
                guard !Task.isCancelled, OverflowScreen.current() == screens else { return }
                let placed = await Task.detached(priority: .userInitiated) {
                    target.aligned(plan, originalAX: original, on: next.row.screen)
                }.value
                guard !Task.isCancelled else { return }
                if let placed {
                    await self.track(placed, on: next.row.bounds, baseline: await baseline.value)
                    return
                }
                try? await Task.sleep(for: .milliseconds(8))
            }
            // No fallback click at a guessed location, even on timeout.
        }
    }

    private func enteredNewPress(_ index: Int, strip: OverflowStrip) {
        generation += 1
        trackedParent = nil
        awaitingRelease = index
        strip.view.selected = index
        strip.view.displayIfNeeded()
    }

    private func released(on screens: [OverflowScreen]) async -> Bool {
        guard !Task.isCancelled else { return false }
        if awaitingRelease != nil {
            // Wake directly on mouse-up, drag cancellation or teardown.
            // A long press has one independent deadline for restoring width.
            let hold = generation
            let expiry = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(600))
                guard !Task.isCancelled, let self, self.generation == hold, self.releaseWaiter != nil else { return }
                self.disarm()
            }
            await withCheckedContinuation { releaseWaiter = $0 }
            expiry.cancel()
        }
        return !Task.isCancelled && OverflowScreen.current() == screens
    }

    private func track(
        _ match: OverflowTarget, on row: CGRect,
        baseline: (pid_t?, [OverflowTracking.Window])
    ) async {
        let (parent, before) = baseline
        let owners = Set([match.pid, parent].compactMap { $0 })
        guard !Task.isCancelled else { return }
        trackedParent = parent
        var tracking = OverflowTracking(
            pid: match.pid, row: row, before: before,
            anchor: match.native.rect, parent: parent)
        selection.sent()
        action = Task.detached(priority: .userInitiated) { match.press() }
        let start = ProcessInfo.processInfo.systemUptime
        var missing = 0
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(trackingMenu ? 56 : 12))
            guard !Task.isCancelled else { return }
            let rootID = tracking.root
            let windows: [OverflowTracking.Window] = await Task.detached(priority: .userInitiated) {
                OverflowTracking.windows(of: owners, root: rootID)
            }.value
            guard !Task.isCancelled else { return }
            if tracking.isOpen(windows) {
                missing = 0
                if !trackingMenu {
                    selection.opened()
                    disarm()
                }
                if tracking.stableRoot, let root = tracking.rootWindow, let i = strip?.view.selected,
                    let original = intent(i), original.target.sameItem(as: match),
                    alignment?.finished != false, selection.takeDismissal(at: ProcessInfo.processInfo.systemUptime)
                {
                    dismissal = Task.detached(priority: .userInitiated) {
                        original.target.dismiss(root, on: original.row.screen)
                    }
                }
            } else if trackingMenu {
                // Let a dismissing click delivered by another process reach
                // the event monitor before deciding the fate of the row.
                missing += 1
                if missing >= 2 { return }
            } else if ProcessInfo.processInfo.systemUptime - start > 0.9 {
                return
            } else if ProcessInfo.processInfo.systemUptime - start > 0.32 {
                // Action-only controls and custom windows may never create an NSMenu.
                disarm()
            }
        }
    }
}
