import AppKit

/// Checks WindowServer's actual layout after the transient width has been released.
/// The caller owns the deadline and cancellation policy.
struct OverflowRestoration: Sendable {
    private let original: OverflowRow
    private let anchor: OverflowSlot
    private var consecutive = 0

    init(row: OverflowRow, anchor: OverflowSlot) {
        original = row
        self.anchor = anchor
    }

    /// Missing WindowServer data breaks the run of verified frames.
    mutating func sample(_ row: OverflowRow?) -> Bool {
        guard let row, isRestored(row) else {
            consecutive = 0
            return false
        }
        consecutive = min(3, consecutive + 1)
        return consecutive == 3
    }

    private func isRestored(_ row: OverflowRow) -> Bool {
        guard row.screen == original.screen, row.bounds == original.bounds,
            original.items.contains(anchor)
        else { return false }

        let current = Dictionary(grouping: row.items, by: \.id)
        let tolerance = 0.5 / max(1, row.screen.scale)
        var extraWidth: CGFloat = 0
        // When Zap was itself hidden, a visible system indicator may have
        // moved to its right. Check the entire local row in that case.
        var affected = !anchor.shown
        // Right-aligned items keep their right edge when their own width changes.
        // Only neighbours further left absorb that change, including an item's exit.
        for old in original.items.reversed() {
            let isAnchor = old.id == anchor.id
            if isAnchor { affected = true }
            guard let matches = current[old.id], let item = matches.first else {
                if isAnchor { return false }
                extraWidth -= old.rect.width
                continue
            }
            guard matches.count == 1, item.host == old.host, item.name == old.name else { return false }
            if affected {
                let expectedRight = old.rect.maxX - extraWidth
                guard abs(item.rect.maxX - expectedRight) <= tolerance,
                    item.rect.minY == old.rect.minY, item.rect.height == old.rect.height
                else { return false }
                // The temporary width itself must never count as dynamic content.
                if isAnchor && abs(item.rect.width - old.rect.width) > tolerance { return false }
            }
            extraWidth += item.rect.width - old.rect.width
        }
        return affected
    }
}
