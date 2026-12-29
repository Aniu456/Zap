import AppKit

/// Refresh only changed glyphs on top of the original local menu bar. All
/// drawing stays at the pre-alignment positions, even while the sources move.
struct OverflowShield {
    struct Frame: Sendable {
        let background: CGImage
        var tiles = [CGWindowID: (rect: CGRect, image: CGImage)]()
    }

    private let region: CGRect
    private let bar: CGRect
    private let scale: CGFloat
    private let originals: [OverflowSlot]
    private var reader = OverflowSurfaceReader()
    private var frame: Frame

    init?(_ protection: OverflowProtection) {
        let row = protection.row
        let rect = protection.rect
        let slots = row.items.filter {
            $0.shown && $0.id != protection.anchor.id && rect.contains($0.rect)
        }
        guard !slots.isEmpty, !Task.isCancelled, CGPreflightScreenCaptureAccess() else { return nil }
        // The WindowServer list is front to back. Look below the last status
        // window on this display so that no glyphs are baked into the backdrop.
        guard let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) else { return nil }
        let layer = Int(CGWindowLevelForKey(.statusWindow))
        var bottom: CGWindowID?
        for case let info as NSDictionary in (windows as NSArray).reversed() {
            guard info[kCGWindowLayer] as? Int == layer, let data = info[kCGWindowBounds] as? NSDictionary,
                let bounds = CGRect(dictionaryRepresentation: data), bounds.intersects(row.bounds)
            else { continue }
            bottom = info[kCGWindowNumber] as? CGWindowID
            break
        }
        guard !Task.isCancelled, let id = bottom,
            let background = CGWindowListCreateImage(rect, .optionOnScreenBelowWindow, id, .bestResolution),
            abs(CGFloat(background.width) - rect.width * row.screen.scale) <= 1,
            abs(CGFloat(background.height) - rect.height * row.screen.scale) <= 1
        else { return nil }
        region = rect
        bar = row.bounds
        scale = row.screen.scale
        originals = slots
        frame = Frame(background: background)
    }

    /// Query only our small set of source IDs. Hidden sources can continue
    /// updating behind the notch. Never fall back to a different display.
    private func positions() -> [CGWindowID: OverflowSlot] {
        OverflowSlot.current(originals).filter { bar.contains($0.value.rect) }
    }

    mutating func changedFrame() -> (frame: Frame, dirty: [CGRect])? {
        guard !Task.isCancelled, CGPreflightScreenCaptureAccess() else { return nil }
        let before = positions()
        guard !before.isEmpty else { return nil }
        let slots = Array(before.values)
        var surfaces = reader.batch(slots)
        for slot in slots where surfaces[slot.id] == nil {
            guard !Task.isCancelled else { return nil }
            surfaces[slot.id] = reader.read(slot)
        }
        // Reject a crop taken across an animation step or a change of owner.
        let after = positions()
        var dirty = [CGRect]()
        for old in originals {
            guard let surface = surfaces[old.id], let current = before[old.id], current == after[old.id],
                CGFloat(surface.image.width) == old.rect.width * scale,
                CGFloat(surface.image.height) == old.rect.height * scale
            else { continue }
            // Keep static icons pixel-identical to the initial capture. Do not
            // repaint with an inactive or differently tinted transient frame.
            if let prior = reader.previous[old.id] {
                guard !prior.hasSamePixels(as: surface), prior.white == surface.white,
                    abs(prior.opacity - surface.opacity) < 0.1
                else { continue }
                let rect = old.rect.offsetBy(dx: -region.minX, dy: -region.minY)
                frame.tiles[old.id] = (rect, surface.image)
                dirty.append(rect)
            }
            reader.previous[old.id] = surface
        }
        return dirty.isEmpty ? nil : (frame, dirty)
    }

}
