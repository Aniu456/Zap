import CoreGraphics

/// All layout and matching use global AppKit coordinates, including displays above the primary.
struct MenuBarGeometry: Equatable, Sendable {
    struct Window: Equatable, Sendable {
        let frame: CGRect
        let visible: Bool
    }

    struct Strip: Equatable {
        let frame: CGRect
        let columns: Int
        let floating: Bool
    }

    let bar: CGRect
    let leftEnd: CGFloat
    let rightStart: CGFloat?
    let hidden: [CGRect]

    init?(screen: CGRect, leftEnd: CGFloat?, rightStart: CGFloat?, windows: [Window]) {
        let row = windows.filter {
            abs($0.frame.maxY - screen.maxY) <= 1 && screen.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY))
        }
        guard let first = row.filter(\.visible).min(by: { $0.frame.minX < $1.frame.minX })?.frame else {
            return nil // Never overlay an auto-hidden menu bar or a full-screen app.
        }
        bar = CGRect(x: screen.minX, y: screen.maxY - first.height,
                     width: first.minX - screen.minX, height: first.height)
        self.leftEnd = min(leftEnd ?? first.minX, first.minX)
        self.rightStart = rightStart

        // A detached off-screen panel can also be at status level. Only follow the
        // adjacent run of hidden slots immediately preceding the visible status items.
        var slots: [CGRect] = []
        var edge = first.minX
        for window in row.sorted(by: { $0.frame.maxX > $1.frame.maxX }) {
            let frame = window.frame
            guard !window.visible, abs(frame.height - first.height) <= 1,
                  abs(frame.maxX - edge) <= 2 else { continue }
            slots.append(frame)
            edge = frame.minX
        }
        guard !slots.isEmpty else { return nil }
        hidden = slots.reversed()
    }

    func slot(for frame: CGRect) -> CGRect? {
        guard frame.width > 0, frame.height > 0 else { return nil }
        return hidden.first {
            $0.contains(CGPoint(x: frame.midX, y: frame.midY)) &&
                abs($0.midX - frame.midX) <= 6 && abs($0.midY - frame.midY) <= 4
        }
    }

    /// Avoid taking the click target of a visible icon or a foreground app menu.
    func handle(menuEnd: CGFloat?) -> CGRect {
        let size = min(26, bar.height)
        let y = (bar.midY - size / 2).rounded()
        if let menuEnd {
            if let rightStart, bar.maxX - max(menuEnd, rightStart) >= size {
                return CGRect(x: max(menuEnd, rightStart), y: y, width: size, height: size)
            }
            if leftEnd - menuEnd >= size {
                return CGRect(x: leftEnd - size, y: y, width: size, height: size)
            }
        }
        // With both sides full, keep the handle below the bar and leave its menus usable.
        let center = rightStart.map { (leftEnd + $0) / 2 } ?? leftEnd
        return CGRect(x: max(bar.minX, center - size / 2), y: bar.minY - size - 2, width: size, height: size)
    }

    static let tile: CGFloat = 32
    static let padding: CGFloat = 5

    func strip(count: Int, handle: CGRect, screen: CGRect, menus: [CGRect] = []) -> Strip {
        precondition(count > 0)
        let end = handle.intersects(bar) && handle.minX < leftEnd ? handle.minX : leftEnd
        let start = end - CGFloat(count) * Self.tile
        // If the edge crosses a title, cover that title in full instead of slicing a glyph.
        let edge = menus.first { $0.intersects(bar) && $0.minX < start && $0.maxX > start }?.minX ?? start
        // Reserve the Apple menu while temporarily covering trailing application menus.
        if edge >= bar.minX + 44 {
            return Strip(frame: CGRect(x: edge, y: bar.minY, width: end - edge, height: bar.height),
                         columns: count, floating: false)
        }
        let capacity = max(1, Int((screen.width - 32) / Self.tile))
        let rows = (count + capacity - 1) / capacity
        let columns = (count + rows - 1) / rows
        let size = CGSize(width: CGFloat(columns) * Self.tile + 2 * Self.padding,
                          height: CGFloat(rows) * Self.tile + 2 * Self.padding)
        let center = min(max(handle.midX, screen.minX + size.width / 2 + 8),
                         screen.maxX - size.width / 2 - 8)
        let frame = CGRect(x: (center - size.width / 2).rounded(),
                           y: min(bar.minY, handle.minY) - size.height - 5,
                           width: size.width, height: size.height)
        return Strip(frame: frame, columns: columns, floating: true)
    }
}
