import AppKit
import ApplicationServices

/// A confirmed click on a system overflow button. Never identify status items
/// by their order, image, description, or coordinates on another display.
struct NativeOverflowButton: Equatable, Sendable {
    static let agentID = "com.apple.MenuBarAgent"
    static let expandedID = "menu-bar-overflow-indicator-expanded"

    let pid: pid_t
    let bar: MenuBarGeometry
    let frame: CGRect
    var center: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }

    enum Click { case systemToggle, menuBar, outside }

    func click(at point: CGPoint) -> Click {
        if frame.contains(point) { return .systemToggle }
        return bar.row.contains(point) ? .menuBar : .outside
    }

    init?(agentPID: pid_t, ownerPID: pid_t, role: String?, identifier: String?,
          bar: MenuBarGeometry, frame: CGRect, click: CGPoint) {
        guard agentPID > 0, agentPID == ownerPID, role == kAXButtonRole, identifier == Self.expandedID,
              bar.accepts(frame, click: click) else { return nil }
        self.pid = ownerPID
        self.bar = bar
        self.frame = frame
    }
}

/// AX is synchronous. Keep it off the main thread and limit it to a hit test
/// on the system control. Never enumerate applications or press a status item.
actor MenuBarLookup {
    func expandedButton(at point: CGPoint, on bar: MenuBarGeometry, agentPID: pid_t) -> NativeOverflowButton? {
        hit(at: point, on: bar, agentPID: agentPID)?.button
    }

    enum Result { case menuTracking, finished }

    func dismiss(_ expected: NativeOverflowButton) -> Result {
        guard !Task.isCancelled, AXIsProcessTrusted() else { return .finished }
        guard !hasTrackingMenu() else { return .menuTracking }
        guard let match = hit(at: expected.center, on: expected.bar, agentPID: expected.pid),
              match.button == expected,
              value(kAXIdentifierAttribute, of: match.element) as? String == NativeOverflowButton.expandedID,
              !Task.isCancelled else { return .finished }
        // This action toggles the system control. A timeout may still mean it
        // handled the action, so never retry or fall back to a synthetic click.
        AXUIElementPerformAction(match.element, kAXPressAction as CFString)
        return .finished
    }

    private func hit(at point: CGPoint, on bar: MenuBarGeometry, agentPID: pid_t)
        -> (button: NativeOverflowButton, element: AXUIElement)? {
        guard !Task.isCancelled, AXIsProcessTrusted() else { return nil }
        let agent = AXUIElementCreateApplication(agentPID)
        AXUIElementSetMessagingTimeout(agent, 0.15)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(agent, Float(point.x), Float(point.y), &hit) == .success,
              var element = hit else { return nil }
        // The glyph can be an image child of the button. Reject a foreign
        // owner before inspecting attributes, even for a matching AX identifier.
        for _ in 0..<4 {
            var owner: pid_t = 0
            guard !Task.isCancelled, AXUIElementGetPid(element, &owner) == .success, owner == agentPID else { return nil }
            AXUIElementSetMessagingTimeout(element, 0.15)
            let role = value(kAXRoleAttribute, of: element) as? String
            if role == kAXButtonRole {
                guard let frame = frame(of: element),
                      let button = NativeOverflowButton(agentPID: agentPID, ownerPID: owner, role: role,
                          identifier: value(kAXIdentifierAttribute, of: element) as? String,
                          bar: bar, frame: frame, click: point) else { return nil }
                return (button, element)
            }
            guard let parent = value(kAXParentAttribute, of: element),
                  CFGetTypeID(parent) == AXUIElementGetTypeID() else { return nil }
            element = parent as! AXUIElement
        }
        return nil
    }

    private func hasTrackingMenu() -> Bool {
        // Other processes do not post NSMenu tracking notifications to Zap.
        guard let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
                as? [[String: Any]] else { return true }
        let menuLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))
        return windows.contains { $0[kCGWindowLayer as String] as? Int == menuLevel }
    }

    private func value(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
        return result
    }

    private func frame(of element: AXUIElement) -> CGRect? {
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard let position = value(kAXPositionAttribute, of: element),
              CFGetTypeID(position) == AXValueGetTypeID(),
              AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              let dimensions = value(kAXSizeAttribute, of: element),
              CFGetTypeID(dimensions) == AXValueGetTypeID(),
              AXValueGetValue(dimensions as! AXValue, .cgSize, &size),
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: origin, size: size)
    }
}
