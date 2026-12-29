import AppKit
import ApplicationServices

private func attr(_ el: AXUIElement, _ key: String) -> CFTypeRef? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(el, key as CFString, &v) == .success ? v : nil
}
private let geometryKeys = [kAXPositionAttribute, kAXSizeAttribute] as CFArray
private let statusKeys = [kAXPositionAttribute, kAXSizeAttribute, kAXRoleAttribute, kAXEnabledAttribute] as CFArray
private let pressKeys = [kAXPositionAttribute, kAXSizeAttribute, kAXEnabledAttribute] as CFArray
private let queryTimeout: Float = 0.09

private func attributes(_ el: AXUIElement, _ keys: CFArray) -> [AnyObject]? {
    var values: CFArray?
    guard AXUIElementCopyMultipleAttributeValues(el, keys, [], &values) == .success,
        let values, CFArrayGetCount(values) == CFArrayGetCount(keys)
    else { return nil }
    return values as [AnyObject]
}

private func frame(_ el: AXUIElement, values: [AnyObject]? = nil) -> CGRect? {
    var p = CGPoint.zero
    var s = CGSize.zero
    let pair = values ?? attributes(el, geometryKeys)
    let valid = pair.map { CFGetTypeID($0[0]) == AXValueGetTypeID() && CFGetTypeID($0[1]) == AXValueGetTypeID() } == true
    guard let v = valid ? pair?[0] : attr(el, kAXPositionAttribute),
        let z = valid ? pair?[1] : attr(el, kAXSizeAttribute),
        CFGetTypeID(v) == AXValueGetTypeID(), CFGetTypeID(z) == AXValueGetTypeID(),
        AXValueGetValue(v as! AXValue, .cgPoint, &p), AXValueGetValue(z as! AXValue, .cgSize, &s),
        s.width > 0, s.height > 0
    else { return nil }
    return CGRect(origin: p, size: s)
}
private func children(_ pid: pid_t, _ key: String) -> [AXUIElement] {
    let root = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(root, queryTimeout)
    guard let bar = attr(root, key), CFGetTypeID(bar) == AXUIElementGetTypeID() else { return [] }
    let b = bar as! AXUIElement
    AXUIElementSetMessagingTimeout(b, queryTimeout)
    let list = attr(b, kAXChildrenAttribute) as? [AXUIElement] ?? []
    for item in list { AXUIElementSetMessagingTimeout(item, queryTimeout) }
    return list
}
/// Translate the AX title positions (available on one display) to each menu bar.
/// Preserve the Apple menu and the application name, including long app names.
struct OverflowTitles: Equatable, Sendable {
    let frames: [CGRect]
    var end: CGFloat { frames.last!.maxX }
    var reservedEnd: CGFloat { frames[1].maxX }

    init?(_ titles: [CGRect], on screen: OverflowScreen, screens: [OverflowScreen]) {
        guard let start = titles.min(by: { $0.minX < $1.minX }),
            let src = screens.first(where: { $0.frame.contains(CGPoint(x: start.midX, y: start.midY)) }),
            start.minX - src.frame.minX < 55
        else { return nil }
        let local = titles.filter {
            abs($0.minY - src.frame.minY) < 10 && $0.minX >= src.frame.minX && $0.maxX <= src.frame.maxX
        }
        .sorted { $0.minX < $1.minX }
        guard local.count >= 2 else { return nil }
        var offset = screen.frame.minX - src.frame.minX
        var moved = false
        var result = [CGRect]()
        for r in local {
            if src.id != screen.id, let left = screen.left, let right = screen.right, !moved,
                r.maxX + offset > left
            {
                offset = right - r.minX
                moved = true
            }
            result.append(r.offsetBy(dx: offset, dy: screen.frame.minY - src.frame.minY))
        }
        frames = result
    }

    func reveal(_ icons: CGRect) -> CGRect? {
        guard icons.minX >= reservedEnd else { return nil }
        let start = frames.first(where: { $0.maxX > icons.minX && $0.minX < icons.maxX })?.minX ?? icons.minX
        return CGRect(
            x: min(start, icons.minX), y: icons.minY, width: icons.maxX - min(start, icons.minX),
            height: icons.height)
    }
    static func read(_ pid: pid_t?) -> [CGRect] {
        guard let pid else { return [] }
        return children(pid, kAXMenuBarAttribute).compactMap { frame($0) }
    }
}

struct OverflowTarget: @unchecked Sendable {
    let pid: pid_t
    let ax: AXUIElement?
    let native: OverflowSlot
    let presentation: OverflowSlot
    let alternate: OverflowSlot?
    var initialAX: CGRect? = nil

    // Prefer the visible mirror when it actually supplies pixels. Some
    // WindowServer mirrors report "on screen" but always return a blank image.
    // Re-evaluate on each layout/identity scan and fall back within this frame.
    var preferNative = false

    actor LiveFrames {
        private var reader = OverflowSurfaceReader()

        init(initial: [OverflowSurface]) {
            for surface in initial { reader.previous[surface.sourceID] = surface }
        }

        func updates(_ targets: [OverflowTarget], screen: OverflowScreen) -> [CGWindowID: OverflowSurface] {
            guard !Task.isCancelled, CGPreflightScreenCaptureAccess() else { return [:] }
            let sources = targets.flatMap { [$0.native, $0.alternate].compactMap { $0 } }
            let current = OverflowSlot.current(sources)
            let pairs = targets.map { $0.sources(current, screen: screen) }
            let images = OverflowTarget.capture(pairs, reader: &reader)
            // Key the cache by actual source, even when a mirror supplies the pixels.
            reader.previous = images
            var result = [CGWindowID: OverflowSurface]()
            for (target, pair) in zip(targets, pairs) {
                result[target.presentation.id] = pair.first.flatMap { images[$0.id] }
                    ?? pair.second.flatMap { images[$0.id] }
            }
            return result
        }
    }

    typealias Sources = (first: OverflowSlot?, second: OverflowSlot?)

    func sources(_ current: [CGWindowID: OverflowSlot], screen: OverflowScreen) -> Sources {
        let peer = alternate.flatMap { current[$0.id] == $0 && $0.shown ? $0 : nil }
        let real = current[native.id].flatMap { slot -> OverflowSlot? in
            // A local reflow may move only the native item on this screen.
            guard slot.host == native.host, slot.name == native.name,
                slot.rect == native.rect ||
                (screen.frame.contains(native.rect) && screen.frame.contains(slot.rect)) else { return nil }
            return slot
        }
        return (native.shown || preferNative) ? (real, peer) : (peer, real)
    }

    private static func capture(_ pairs: [Sources], reader: inout OverflowSurfaceReader) -> [CGWindowID: OverflowSurface] {
        var images = [CGWindowID: OverflowSurface]()
        var individual = Set<CGWindowID>()
        for fallback in [false, true] {
            let slots = pairs.compactMap { pair -> OverflowSlot? in
                if !fallback { return pair.first }
                if let first = pair.first, images[first.id] != nil { return nil }
                return pair.second
            }
            if slots.isEmpty { continue }
            for group in Dictionary(grouping: slots, by: { $0.rect.minY }).values {
                guard !Task.isCancelled else { return [:] }
                if group.count == 1, let slot = group.first {
                    individual.insert(slot.id)
                    images[slot.id] = reader.read(slot)
                } else {
                    images.merge(reader.batch(group)) { old, _ in old }
                }
            }
        }
        // A batch can fail if items overlap mid-reflow. Never fan out into
        // individual reads until both batched sources have been exhausted.
        for pair in pairs where !Task.isCancelled {
            if let a = pair.first, images[a.id] != nil { continue }
            if let b = pair.second, images[b.id] != nil { continue }
            for slot in [pair.first, pair.second].compactMap({ $0 }) {
                guard individual.insert(slot.id).inserted else { continue }
                if let image = reader.read(slot) {
                    images[slot.id] = image
                    break
                }
            }
        }
        return images
    }

    static func liveImages(_ targets: [Self], screen: OverflowScreen) -> [(Self, OverflowSurface)] {
        // Discovery may predate the click. Revalidate source IDs and owners
        // without rescanning the AX trees or sampling unrelated windows.
        guard !targets.isEmpty, !Task.isCancelled else { return [] }
        var slots = targets.flatMap { [$0.native, $0.alternate].compactMap { $0 } }
        for target in targets where target.presentation.id != target.native.id &&
            target.presentation.id != target.alternate?.id {
            slots.append(target.presentation)
        }
        let current = OverflowSlot.current(slots)
        let pairs = targets.map { $0.sources(current, screen: screen) }
        var reader = OverflowSurfaceReader()
        let frames = capture(pairs, reader: &reader)
        let images: [(Self, OverflowSurface)] = zip(targets, pairs).compactMap { item, pair in
            guard !Task.isCancelled, let local = current[item.presentation.id],
                screen.frame.contains(local.rect) else { return nil }
            var target = item
            if let slot = pair.first, let image = frames[slot.id] { return (target, image) }
            if let slot = pair.second, let image = frames[slot.id] {
                target.preferNative = slot.id == target.native.id
                return (target, image)
            }
            if item.presentation.id != item.native.id, item.presentation.id != item.alternate?.id,
                let image = reader.read(local) {
                return (target, image)
            }
            return nil
        }
        // A newly displayed privacy indicator may reflow the row during the
        // first read. Reject only crops whose own source moved or disappeared.
        guard !images.isEmpty, !Task.isCancelled else { return [] }
        let after = OverflowSlot.current(slots)
        return images.filter { item, image in
            guard let source = current[image.sourceID], let local = after[item.presentation.id] else { return false }
            return source == after[image.sourceID] && screen.frame.contains(local.rect)
        }
    }
    func sameItem(as other: OverflowTarget) -> Bool {
        guard pid == other.pid && native.id == other.native.id else { return false }
        if let ax, let otherAX = other.ax { return CFEqual(ax, otherAX) }
        return ax == nil && other.ax == nil && pid == getpid()
    }
    func verifiedFrame() -> CGRect? {
        var owner: pid_t = 0
        guard let ax, !Task.isCancelled, AXUIElementGetPid(ax, &owner) == .success,
            owner == pid, let rect = frame(ax), native.matches(rect)
        else { return nil }
        return rect
    }

    func canPosition(in row: OverflowRow, using index: OverflowWindowIndex) async -> Bool {
        guard !Task.isCancelled, AXIsProcessTrusted(), CGPreflightScreenCaptureAccess() else { return false }
        var current = index
        guard current.rows(on: [row.screen], rescan: false).first == row, !Task.isCancelled else { return false }
        return verifiedFrame() != nil
    }

    // A single cancellable worker follows the AX object through the reflow.
    // Screen changes tear down the session and are checked again before dispatch.
    func waitForAlignment(_ plan: OverflowAnchor, originalAX: CGRect, on screen: OverflowScreen) async -> Self? {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(800))
        while !Task.isCancelled, ContinuousClock.now < deadline {
            if let placed = aligned(plan, originalAX: originalAX, on: screen) {
                return ContinuousClock.now < deadline ? placed : nil
            }
            do { try await Task.sleep(for: .milliseconds(8)) } catch { return nil }
        }
        return nil
    }

    /// AX exposes the final layout before the WindowServer animation finishes.
    /// Require the same AX object and window ID on the original display. The
    /// item may no longer be in row.hidden while the spacer is installed.
    func aligned(_ plan: OverflowAnchor, originalAX: CGRect, on screen: OverflowScreen) -> Self? {
        guard let ax, !Task.isCancelled, let moved = frame(ax),
            plan.matches(originalAX: originalAX, movedAX: moved),
            let slot = OverflowSlot.current([native])[native.id], screen.frame.contains(slot.rect),
            slot.rect.minX < native.rect.minX, slot.rect.minX >= plan.destination.minX - 1
        else { return nil }
        let placed = OverflowSlot(
            id: slot.id, rect: plan.destination, shown: slot.shown, name: slot.name, host: slot.host)
        guard placed.matches(moved) else { return nil }
        return Self(pid: pid, ax: ax, native: placed, presentation: placed, alternate: nil)
    }

    /// False means no action was sent. A slow NSMenu may outlive the IPC
    /// timeout, so completion is observed independently and never retried.
    @discardableResult
    func press() -> Bool {
        var owner: pid_t = 0
        guard !Task.isCancelled, let ax, AXIsProcessTrusted(), CGPreflightScreenCaptureAccess(),
            AXUIElementGetPid(ax, &owner) == .success, owner == pid else { return false }
        let values = attributes(ax, pressKeys)
        guard let current = frame(ax, values: values), native.matches(current),
            (values?[2] as? Bool ?? attr(ax, kAXEnabledAttribute) as? Bool) != false,
            !Task.isCancelled else { return false }
        // Keep the cached object's short timeout, including while another
        // gesture is querying it. The action's return value is never awaited.
        AXUIElementPerformAction(ax, kAXPressAction as CFString)
        return true
    }

    /// Only called for a second completed gesture on a still-visible root.
    /// NSMenu normally dismisses itself. A helper's own floating panel may
    /// need its original status button to receive the user's toggle.
    func dismiss(_ root: OverflowTracking.Window, on screen: OverflowScreen) {
        guard !Task.isCancelled, AXIsProcessTrusted(), CGPreflightScreenCaptureAccess(),
            let ax, screen.frame.contains(native.rect),
            OverflowSlot.current([native])[native.id]?.rect == native.rect,
            verifiedFrame() != nil,
            OverflowTracking.windows(of: [root.pid], root: root.id).contains(root), !Task.isCancelled
        else { return }
        if root.level == Int(CGWindowLevelForKey(.popUpMenuWindow)) {
            guard root.pid == pid, let children = attr(ax, kAXChildrenAttribute) as? [AXUIElement],
                let menu = children.first(where: { child in
                    guard attr(child, kAXRoleAttribute) as? String == kAXMenuRole, let rect = frame(child)
                    else { return false }
                    return root.frame.contains(CGPoint(x: rect.midX, y: rect.midY))
                }), !Task.isCancelled
            else { return }
            AXUIElementPerformAction(menu, kAXCancelAction as CFString)
        } else if root.level == Int(CGWindowLevelForKey(.floatingWindow)),
            root.pid == pid || root.pid == OverflowTracking.enclosingApplication(of: pid)
        {
            press()
        }
    }
}

func overflowTargets(_ row: OverflowRow, _ all: [OverflowRow], ownFrame: CGRect?, only: pid_t? = nil)
    -> [OverflowTarget]
{
    let apps = NSWorkspace.shared.runningApplications.filter { a in
        a.processIdentifier != getpid() && (only == nil || only == a.processIdentifier)
            && (a.activationPolicy != .prohibited || a.bundleIdentifier == "com.apple.controlcenter")
    }
    let slots = all.flatMap(\.items)
    let overflow = row.hidden
    var targets = [OverflowTarget]()
    // Zap has one real NSStatusItem. Its own menu needs no AX round trip.
    if only == nil, let ownFrame, let token = Bundle.main.bundleIdentifier {
        let own = slots.filter { $0.matches(ownFrame) }
        if own.count == 1, let native = own.first {
            let peers = slots.filter {
                $0.name == token && $0.rect.width == native.rect.width && $0.id != native.id
            }
            let hidden = overflow.filter { $0.id == native.id || peers.contains($0) }
            if hidden.count == 1, let local = hidden.first {
                targets.append(
                    OverflowTarget(
                        pid: getpid(), ax: nil, native: native, presentation: local,
                        alternate: peers.first(where: { $0.shown })))
            }
        }
    }
    let relevantApps = apps.filter { a in
        overflow.contains { $0.name == a.bundleIdentifier || $0.name == String(a.processIdentifier) }
    }
    let mirrorOnly = overflow.allSatisfy { slot in
        relevantApps.contains { $0.bundleIdentifier == slot.name || String($0.processIdentifier) == slot.name }
    }
    let widths = Set(overflow.map { $0.rect.width })
    let markers = Set(slots.filter { widths.contains($0.rect.width) }.map(\.name))
    // Inactive-screen mirrors normally publish the bundle ID. Try those apps
    // first to avoid an AX round trip to every app on each layout change.
    let candidates = apps.filter {
        ($0.bundleIdentifier.map(markers.contains) ?? false) || markers.contains(String($0.processIdentifier))
    }
    let remaining = apps.filter { !candidates.contains($0) }
    for app in (mirrorOnly ? relevantApps : candidates + remaining) {
        if only == nil && !candidates.contains(app)
            && Set(targets.map { $0.presentation.id }).count == overflow.count
        {
            break
        }
        let pid = app.processIdentifier
        let token = app.bundleIdentifier ?? String(pid)
        let items = children(pid, kAXExtrasMenuBarAttribute).compactMap { el -> (AXUIElement, CGRect)? in
            let values = attributes(el, statusKeys)
            guard let r = frame(el, values: values),
                (values?[2] as? String ?? attr(el, kAXRoleAttribute) as? String) == kAXMenuBarItemRole,
                (values?[3] as? Bool ?? attr(el, kAXEnabledAttribute) as? Bool) != false
            else { return nil }
            var actions: CFArray?
            guard AXUIElementCopyActionNames(el, &actions) == .success,
                (actions as? [String])?.contains(kAXPressAction) == true
            else { return nil }
            return (el, r)
        }
        for (ax, rect) in items {
            let real = slots.filter { $0.matches(rect) }
            guard real.count == 1, let native = real.first else { continue }
            // A real item may have a differently positioned mirror on another
            // display. The bundle/PID marker must be unique in each direction.
            let sameWidth = items.filter { pair in
                slots.contains { $0.matches(pair.1) && $0.rect.width == native.rect.width }
            }
            let siblings = slots.filter {
                ($0.name == token || $0.name == String(pid)) && $0.rect.width == native.rect.width
                    && $0.id != native.id
            }
            let shown = siblings.filter(\.shown)
            let alternate = sameWidth.count == 1 && shown.count == 1 ? shown.first : nil
            let hidden = overflow.filter {
                $0.id == native.id || (sameWidth.count == 1 && siblings.contains($0))
            }
            guard hidden.count == 1, let local = hidden.first else { continue }
            if local.id == native.id && app.bundleIdentifier == "com.apple.controlcenter"
                && local.name.hasPrefix("Item-")
            {
                continue
            }
            targets.append(
                OverflowTarget(
                    pid: pid, ax: ax, native: native, presentation: local, alternate: alternate,
                    initialAX: rect))
        }
    }
    return overflow.compactMap { slot in
        let choices = targets.filter { $0.presentation.id == slot.id }
        return choices.count == 1 ? choices.first : nil
    }
}
