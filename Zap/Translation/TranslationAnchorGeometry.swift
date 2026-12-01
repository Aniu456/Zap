import CoreGraphics

/// Positioning for the system translation popover. Pure so it can be unit-tested
/// without a screen or an accessibility session.
enum TranslationAnchorGeometry {
    /// Accessibility rects use the top-left of the main display as the origin and grow downward.
    /// AppKit screen coordinates use the bottom-left of that display and grow upward.
    static func appKitRect(fromAX rect: CGRect, mainDisplayHeight: CGFloat) -> CGRect {
        CGRect(
            x: rect.origin.x,
            y: mainDisplayHeight - rect.origin.y - rect.height,
            width: rect.width,
            height: rect.height
        )
    }

    /// A rectangle the system popover can attach to.
    /// A selection that intersects a visible screen wins; otherwise a 2×2 point at the pointer.
    static func anchorRect(selection: CGRect?, mouse: CGPoint, visibleFrames: [CGRect]) -> CGRect {
        if let selection, let fitted = fittedSelection(selection, mouse: mouse, visibleFrames: visibleFrames) {
            return fitted
        }
        let point = clamp(mouse, to: visibleFrames)
        return CGRect(x: point.x, y: point.y, width: 2, height: 2)
    }

    /// Places the text composer near the pointer without covering it, then keeps the frame on screen.
    static func composerFrame(size: CGSize, mouse: CGPoint, visible: CGRect) -> CGRect {
        let gap: CGFloat = 8
        let margin: CGFloat = 4
        var origin = CGPoint(x: mouse.x - size.width / 2, y: mouse.y - size.height - gap)
        if origin.y < visible.minY + margin {
            origin.y = mouse.y + gap
        }
        if origin.x < visible.minX + margin {
            origin.x = visible.minX + margin
        } else if origin.x + size.width > visible.maxX - margin {
            origin.x = visible.maxX - margin - size.width
        }
        if origin.y + size.height > visible.maxY - margin {
            origin.y = visible.maxY - margin - size.height
        }
        if origin.y < visible.minY + margin {
            origin.y = visible.minY + margin
        }
        return CGRect(x: origin.x.rounded(), y: origin.y.rounded(), width: size.width, height: size.height)
    }

    /// Keep the top line of a tall selection, and a pointer-biased slice of a very wide one.
    private static func fittedSelection(_ selection: CGRect, mouse: CGPoint, visibleFrames: [CGRect]) -> CGRect? {
        guard selection.width > 0, selection.height > 0,
              visibleFrames.contains(where: { $0.intersects(selection) }) else { return nil }
        var rect = selection
        if rect.height > 28 {
            rect = CGRect(x: rect.minX, y: rect.maxY - 22, width: rect.width, height: 22)
        }
        if rect.width > 420 {
            let maxX = rect.maxX
            let leading: CGFloat
            if mouse.x >= rect.minX, mouse.x <= maxX {
                leading = min(max(mouse.x - 30, rect.minX), maxX - 40)
            } else {
                leading = rect.minX
            }
            rect = CGRect(x: leading, y: rect.minY, width: min(420, maxX - leading), height: rect.height)
        }
        guard let screen = visibleFrames.first(where: { $0.intersects(rect) })
                ?? visibleFrames.first(where: { $0.intersects(selection) }) else { return nil }
        let clipped = rect.intersection(screen)
        guard clipped.width >= 1, clipped.height >= 1 else { return nil }
        return clipped
    }

    private static func clamp(_ point: CGPoint, to visibleFrames: [CGRect]) -> CGPoint {
        guard let screen = visibleFrames.first(where: { $0.contains(point) }) ?? visibleFrames.first else {
            return point
        }
        return CGPoint(
            x: min(max(point.x, screen.minX), max(screen.minX, screen.maxX - 2)),
            y: min(max(point.y, screen.minY), max(screen.minY, screen.maxY - 2))
        )
    }
}
