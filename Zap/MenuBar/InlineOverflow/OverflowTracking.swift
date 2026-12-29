import AppKit

/// The expanded row and an application's menu have independent lifetimes.
/// A repeated click while opening is folded into the original request. A
/// repeat after the menu appears belongs to that same window until it closes.
struct OverflowSelection {
    enum Phase { case idle, positioning, issued, tracking }
    private(set) var phase = Phase.idle
    private var id: CGWindowID?
    private var repeatDown = false
    private var releasedAt: TimeInterval?
    private var dismissalSent = false
    private var keepRow = false
    private var outside = false

    mutating func begin(_ window: CGWindowID) -> Bool {
        if id == window {
            keepRow = true
            outside = false
            repeatDown = phase == .tracking && !dismissalSent
            return false
        }
        self = Self()
        id = window
        phase = .positioning
        return true
    }

    mutating func sent() { phase = .issued }
    mutating func opened() { phase = .tracking }

    mutating func releaseRepeat(at time: TimeInterval) {
        guard repeatDown else { return }
        repeatDown = false
        releasedAt = time
    }

    mutating func cancelRepeat() { repeatDown = false }

    mutating func dismissRowAfterMenu() {
        outside = true
        repeatDown = false
        releasedAt = nil
    }

    /// Give the native click-away handler first refusal. Never issue a
    /// second action merely because an AX request timed out.
    mutating func takeDismissal(at time: TimeInterval) -> Bool {
        guard phase == .tracking, !outside, !dismissalSent, let releasedAt,
            time - releasedAt >= 0.12
        else { return false }
        dismissalSent = true
        return true
    }

    func shouldKeepRow(pointerInStrip: Bool) -> Bool {
        !outside && (keepRow || pointerInStrip || phase != .tracking)
    }
}

/// AXPress can block until the menu closes. Observe the original app's
/// window independently, including menus hosted by a helper's parent.
struct OverflowTracking {
    let pid: pid_t
    let row: CGRect
    let previous: Set<CGWindowID>
    let anchor: CGRect?
    let owners: Set<pid_t>
    private(set) var root: CGWindowID?
    private(set) var rootWindow: Window?
    private(set) var stableRoot = false

    struct Window: Equatable {
        let id: CGWindowID
        let pid: pid_t
        let frame: CGRect
        let level: Int
    }

    init(pid: pid_t, row: CGRect, before: [Window], anchor: CGRect? = nil, parent: pid_t? = nil) {
        self.init(pid: pid, row: row, previous: Set(before.map(\.id)), anchor: anchor, parent: parent)
    }

    init(pid: pid_t, row: CGRect, previous: Set<CGWindowID>, anchor: CGRect?, parent: pid_t?) {
        self.pid = pid
        self.row = row
        self.anchor = anchor
        owners = Set([pid, parent].compactMap { $0 })
        self.previous = previous
    }

    mutating func isOpen(_ windows: [Window]) -> Bool {
        // Once identified, an animated popup may change its frame. It is
        // still the same window until the owner, layer or ID changes.
        if let rootWindow {
            let current = windows.first {
                $0.id == rootWindow.id && $0.pid == rootWindow.pid && $0.level == rootWindow.level
                    && !$0.frame.isEmpty
            }
            stableRoot = current == rootWindow
            guard let current else { return false }
            self.rootWindow = current
            return true
        }
        let menus = windows.filter { window in
            guard owners.contains(window.pid), !previous.contains(window.id), !window.frame.isEmpty else {
                return false
            }
            if window.level == Int(CGWindowLevelForKey(.popUpMenuWindow)), window.pid == pid { return true }
            // Some menu bar helpers show a floating window from the enclosing
            // app. Never keep selection for an unrelated inspector or document.
            guard let anchor,
                window.level == Int(CGWindowLevelForKey(.floatingWindow))
                    || window.level == Int(CGWindowLevelForKey(.popUpMenuWindow))
            else { return false }
            return abs(window.frame.minY - row.maxY) <= 8 && window.frame.minX <= anchor.midX
                && window.frame.maxX >= anchor.midX
                && abs(window.frame.minX - anchor.minX) <= max(32, anchor.width)
        }
        let candidates = menus.filter {
            $0.frame.maxX > row.minX && $0.frame.minX < row.maxX && abs($0.frame.minY - row.maxY) < 20
        }
        guard let first = candidates.first else { return false }
        root = first.id
        rootWindow = first
        return true
    }

    /// Only accept an exact, unique outer application bundle containing this
    /// helper in Contents. Similar bundle identifiers alone are insufficient.
    static func enclosingApplication(of pid: pid_t) -> pid_t? {
        guard let url = NSRunningApplication(processIdentifier: pid)?.bundleURL,
            let outer = enclosingBundle(of: url.resolvingSymlinksInPath())
        else { return nil }
        let matches = NSWorkspace.shared.runningApplications.filter {
            $0.processIdentifier != pid && $0.bundleURL?.standardizedFileURL.path == outer.path
        }
        return matches.count == 1 ? matches.first?.processIdentifier : nil
    }

    static func enclosingBundle(of url: URL) -> URL? {
        var directory = url.deletingLastPathComponent()
        while directory.pathComponents.count > 1 {
            let parent = directory.deletingLastPathComponent()
            if directory.lastPathComponent == "Contents", parent.pathExtension == "app" { return parent }
            directory = parent
        }
        return nil
    }

    struct Baseline: Sendable {
        let parent: pid_t?
        let visible: Set<CGWindowID>
    }

    // Snapshot IDs only. Existing windows cannot become the new popup, even
    // if a different process reuses a window number during the gesture.
    static func baseline(for pid: pid_t) async -> Baseline? {
        guard !Task.isCancelled, let ids = ZapCopyVisibleWindowIDs(), CFArrayGetCount(ids) > 0 else { return nil }
        var visible = Set<CGWindowID>(minimumCapacity: CFArrayGetCount(ids))
        for i in 0..<CFArrayGetCount(ids) { visible.insert(ZapWindowIDAtIndex(ids, i)) }
        return Baseline(parent: enclosingApplication(of: pid), visible: visible)
    }

    // Keep WindowServer work off the main actor. Before identifying the popup,
    // fetch metadata only for newly visible IDs, in original z-order.
    func sample() async -> [Window] {
        guard !Task.isCancelled else { return [] }
        if let root { return Self.windows(of: owners, root: root) }
        guard let ids = ZapCopyVisibleWindowIDs() else { return [] }
        var newIDs = [UnsafeRawPointer?]()
        for i in 0..<CFArrayGetCount(ids) {
            let id = ZapWindowIDAtIndex(ids, i)
            if !previous.contains(id) { newIDs.append(UnsafeRawPointer(bitPattern: UInt(id))) }
        }
        guard !newIDs.isEmpty, !Task.isCancelled else { return [] }
        let query = newIDs.withUnsafeMutableBufferPointer { CFArrayCreate(nil, $0.baseAddress, $0.count, nil) }
        guard let query, let list = CGWindowListCreateDescriptionFromArray(query) else { return [] }
        return Self.parse(list, owners: owners)
    }

    static func windows(of owners: Set<pid_t>, root: CGWindowID) -> [Window] {
        guard let list = CGWindowListCopyWindowInfo(.optionIncludingWindow, root) else { return [] }
        return parse(list, owners: owners).filter { $0.id == root }
    }

    private static func parse(_ list: CFArray, owners: Set<pid_t>) -> [Window] {
        return (list as NSArray).compactMap { value in
            guard let w = value as? NSDictionary,
                let pid = w[kCGWindowOwnerPID] as? pid_t, owners.contains(pid),
                let id = w[kCGWindowNumber] as? CGWindowID,
                w[kCGWindowIsOnscreen] as? Bool == true,
                let level = w[kCGWindowLayer] as? Int,
                let info = w[kCGWindowBounds] as? NSDictionary,
                let rect = CGRect(dictionaryRepresentation: info)
            else { return nil }
            return Window(id: id, pid: pid, frame: rect, level: level)
        }
    }
}
