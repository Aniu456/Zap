import AppKit

/// The system owns layout. These bounds only reject off-bar or cross-display
/// Accessibility hits. CGEvent and AX both use global, top-left coordinates.
struct MenuBarGeometry: Equatable, Sendable {
    let displayID: CGDirectDisplayID
    let row: CGRect
    let rightStart: CGFloat?

    @MainActor
    static func at(_ point: CGPoint) -> Self? {
        let screens = NSScreen.screens
        guard let top = screens.first?.frame.maxY else { return nil }
        for screen in screens {
            let frame = screen.frame
            let height = max(frame.maxY - screen.visibleFrame.maxY,
                             screen.safeAreaInsets.top + 1, NSStatusBar.system.thickness)
            let row = CGRect(x: frame.minX, y: top - frame.maxY, width: frame.width, height: height)
            guard row.contains(point),
                  let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
            else { continue }
            let right = screen.auxiliaryTopRightArea?.minX
            guard screen.safeAreaInsets.top == 0 || right != nil else { return nil }
            return Self(displayID: id, row: row, rightStart: right)
        }
        return nil
    }

    func accepts(_ frame: CGRect, click: CGPoint) -> Bool {
        !frame.isEmpty && row.contains(frame) && frame.contains(click) &&
            frame.minX >= (rightStart ?? row.minX)
    }
}
