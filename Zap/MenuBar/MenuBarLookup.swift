import AppKit
import ApplicationServices

/// A proxy keeps the exact accessibility object that was displayed. Never send
/// a mouse click to a guessed coordinate when an item moves or disappears.
struct OverflowItem: Sendable {
    let pid: pid_t
    let slot: CGRect
    let label: String?
    let action: OverflowAction?

    static func zap(slot: CGRect) -> Self {
        Self(pid: getpid(), slot: slot, label: L10n.appName, action: nil)
    }
}

actor OverflowAction {
    private let element: AXUIElement

    init(element: AXUIElement) {
        self.element = element
    }

    func press(ownerPID: pid_t) -> Bool {
        guard AXIsProcessTrusted(), !Task.isCancelled else { return false }
        var owner: pid_t = 0
        guard AXUIElementGetPid(element, &owner) == .success, owner == ownerPID else { return false }
        AXUIElementSetMessagingTimeout(element, 1)
        let result = AXUIElementPerformAction(element, kAXPressAction as CFString)
        // A synchronous tracking menu may not reply until the user closes it.
        // Retrying in this case can toggle it straight back off.
        return result == .success || result == .cannotComplete
    }
}

enum MenuBarLookup {
    // Run WindowServer and AX calls off the main actor. The window list supplies
    // geometry only; on Tahoe many different apps share the same window owner.
    static func windows(primaryHeight: CGFloat) async -> [MenuBarGeometry.Window] {
        let level = Int(CGWindowLevelForKey(.statusWindow))
        let list = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { entry in
            guard entry[kCGWindowLayer as String] as? Int == level,
                  let bounds = entry[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  (16...48).contains(rect.height), rect.width >= 4 else { return nil }
            return .init(frame: TranslationAnchorGeometry.appKitRect(fromAX: rect, mainDisplayHeight: primaryHeight),
                         visible: entry[kCGWindowIsOnscreen as String] as? Bool == true)
        }
    }

    static func menuFrames(pid: pid_t, primaryHeight: CGFloat) async -> [CGRect] {
        children(pid: pid, attribute: kAXMenuBarAttribute).compactMap {
            frame(of: $0, primaryHeight: primaryHeight)
        }
    }

    static func find(in bars: [MenuBarGeometry], pids: [pid_t], primaryHeight: CGFloat) async -> [OverflowItem] {
        guard !bars.isEmpty, AXIsProcessTrusted() else { return [] }
        // Limit simultaneous IPC. Some background apps never reply to AX requests.
        return await withTaskGroup(of: [OverflowItem].self) { group in
            var pending = pids.makeIterator()
            func schedule(_ pid: pid_t) {
                group.addTask {
                    guard !Task.isCancelled else { return [] }
                    return children(pid: pid, attribute: kAXExtrasMenuBarAttribute).compactMap { element in
                        guard !Task.isCancelled, let rect = frame(of: element, primaryHeight: primaryHeight),
                              let slot = bars.lazy.compactMap({ $0.slot(for: rect) }).first,
                              value(kAXRoleAttribute, of: element) as? String == kAXMenuBarItemRole else { return nil }
                        var actions: CFArray?
                        guard AXUIElementCopyActionNames(element, &actions) == .success,
                              (actions as? [String])?.contains(kAXPressAction) == true else { return nil }
                        let label = value(kAXDescriptionAttribute, of: element) as? String
                        return OverflowItem(pid: pid, slot: slot, label: label, action: OverflowAction(element: element))
                    }
                }
            }
            for _ in 0..<6 {
                if let pid = pending.next() { schedule(pid) }
            }
            var found: [OverflowItem] = []
            for await batch in group {
                if Task.isCancelled { break }
                found += batch
                if let pid = pending.next() { schedule(pid) }
            }
            return found
        }
    }

    private static func children(pid: pid_t, attribute: String) -> [AXUIElement] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.12)
        guard !Task.isCancelled, let bar = value(attribute, of: app),
              CFGetTypeID(bar) == AXUIElementGetTypeID() else { return [] }
        let menu = bar as! AXUIElement
        AXUIElementSetMessagingTimeout(menu, 0.12)
        return value(kAXChildrenAttribute, of: menu) as? [AXUIElement] ?? []
    }

    private static func value(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
        return result
    }

    private static func frame(of element: AXUIElement, primaryHeight: CGFloat) -> CGRect? {
        AXUIElementSetMessagingTimeout(element, 0.12)
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard let position = value(kAXPositionAttribute, of: element),
              CFGetTypeID(position) == AXValueGetTypeID(),
              AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              let dimensions = value(kAXSizeAttribute, of: element),
              CFGetTypeID(dimensions) == AXValueGetTypeID(),
              AXValueGetValue(dimensions as! AXValue, .cgSize, &size),
              size.width > 0, size.height > 0 else { return nil }
        return TranslationAnchorGeometry.appKitRect(fromAX: CGRect(origin: origin, size: size),
                                                   mainDisplayHeight: primaryHeight)
    }
}
