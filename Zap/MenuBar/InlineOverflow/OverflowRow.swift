import AppKit

struct OverflowScreen: Equatable, Sendable {
    let id: CGDirectDisplayID
    let frame: CGRect  // Quartz global coordinates, points
    let top: CGFloat
    let left: CGFloat?
    let right: CGFloat?
    let scale: CGFloat
    func cocoa(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: top - r.maxY, width: r.width, height: r.height)
    }
    @MainActor static func current() -> [OverflowScreen] {
        let screens = NSScreen.screens
        guard let top = screens.first?.frame.maxY else { return [] }
        return screens.compactMap { s in
            let f = s.frame
            guard let id = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return nil
            }
            let l = s.auxiliaryTopLeftArea?.maxX
            let r = s.auxiliaryTopRightArea?.minX
            guard (l == nil) == (r == nil), s.safeAreaInsets.top == 0 || r != nil else { return nil }
            if let l, let r, !(f.minX < l && l < r && r < f.maxX) { return nil }
            return OverflowScreen(
                id: id.uint32Value, frame: CGRect(x: f.minX, y: top - f.maxY, width: f.width, height: f.height),
                top: top, left: l, right: r, scale: s.backingScaleFactor)
        }
    }
}

struct OverflowSlot: Equatable, Sendable {
    let id: CGWindowID
    let rect: CGRect
    let shown: Bool
    let name: String
    let host: pid_t
    func matches(_ bounds: CGRect) -> Bool {
        abs(rect.midX - bounds.midX) <= 6 && abs(rect.midY - bounds.midY) <= 5
            && rect.contains(CGPoint(x: bounds.midX, y: bounds.midY))
    }

    /// Follow known windows through a local reflow without enumerating every
    /// window or consulting another app's AX tree on each video frame.
    static func current(_ originals: [Self]) -> [CGWindowID: Self] {
        guard !originals.isEmpty else { return [:] }
        var pointers = originals.map { UnsafeRawPointer(bitPattern: UInt($0.id)) }
        let ids = pointers.withUnsafeMutableBufferPointer { CFArrayCreate(nil, $0.baseAddress, $0.count, nil) }
        guard let ids, let list = CGWindowListCreateDescriptionFromArray(ids) else {
            return [:]
        }
        let layer = Int(CGWindowLevelForKey(.statusWindow))
        var slots = [CGWindowID: Self](minimumCapacity: originals.count)
        for case let item as NSDictionary in list as NSArray {
            guard let id = item[kCGWindowNumber] as? CGWindowID,
                let original = originals.first(where: { $0.id == id }),
                item[kCGWindowOwnerPID] as? pid_t == original.host,
                (item[kCGWindowName] as? String ?? "") == original.name,
                item[kCGWindowLayer] as? Int == layer,
                let data = item[kCGWindowBounds] as? NSDictionary,
                let rect = CGRect(dictionaryRepresentation: data),
                rect.size == original.rect.size, rect.minY == original.rect.minY
            else { continue }
            slots[id] = Self(id: id, rect: rect, shown: item[kCGWindowIsOnscreen] as? Bool == true,
                             name: original.name, host: original.host)
        }
        return slots
    }
}

struct OverflowRow: Equatable, Sendable {
    let screen: OverflowScreen
    let bounds: CGRect
    let items: [OverflowSlot]
    var first: OverflowSlot? { items.first(where: { $0.shown }) }
    var hidden: [OverflowSlot] {
        guard var edge = first?.rect.minX else { return [] }
        var result = [OverflowSlot]()
        for w in items.reversed() where !w.shown && w.rect.maxX <= edge + 1 {
            guard abs(edge - w.rect.maxX) <= 2, w.rect.width < screen.frame.width / 2 else { break }
            result.append(w)
            edge = w.rect.minX
        }
        return result.reversed()
    }

    func arrow(menuEnd: CGFloat?) -> CGRect? {
        guard let first, !hidden.isEmpty, bounds.contains(first.rect) else { return nil }
        let edge = first.rect.minX
        guard let start = screen.right ?? menuEnd else { return nil }
        let free = edge - max(start, menuEnd ?? start)
        guard free >= 16 else { return nil }
        let width = min(free, min(38, max(28, bounds.height + 4)))
        return CGRect(x: edge - width, y: bounds.minY, width: width, height: bounds.height)
    }
    func expanded(width: CGFloat, arrow: CGRect) -> CGRect? {
        guard bounds.contains(arrow), arrow.minY == bounds.minY, arrow.height == bounds.height else { return nil }
        let end = screen.left ?? arrow.minX
        guard width > 0, end - width >= bounds.minX + 75 else { return nil }
        return CGRect(x: end - width, y: bounds.minY, width: width, height: bounds.height)
    }
}

/// Every poll checks current IDs, including hidden and newly created items.
/// Only unrelated IDs are cached. Clicks re-read all menu window descriptions
/// and require the entire local row to match before changing the width.
struct OverflowWindowIndex: Sendable {
    private var unrelated = Set<CGWindowID>()

    mutating func rows(on screens: [OverflowScreen], rescan: Bool) -> [OverflowRow] {
        if !rescan, !unrelated.isEmpty, let ids = ZapCopyWindowIDs() {
            var retained = Set<CGWindowID>(minimumCapacity: unrelated.count)
            var request = [UnsafeRawPointer?]()
            for index in 0..<CFArrayGetCount(ids) {
                let id = ZapWindowIDAtIndex(ids, index)
                if unrelated.contains(id) {
                    retained.insert(id)
                } else {
                    request.append(UnsafeRawPointer(bitPattern: UInt(id)))
                }
            }
            let query = request.withUnsafeMutableBufferPointer {
                CFArrayCreate(nil, $0.baseAddress, $0.count, nil)
            }
            if !request.isEmpty, let query, let list = CGWindowListCreateDescriptionFromArray(query),
                CFArrayGetCount(list) == request.count
            {
                unrelated = retained
                return parseRows(list as NSArray, screens: screens, unrelated: &unrelated)
            }
        }
        unrelated.removeAll(keepingCapacity: true)
        guard let list = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) else { return [] }
        return parseRows(list as NSArray, screens: screens, unrelated: &unrelated)
    }
}

private func parseRows(_ list: NSArray, screens: [OverflowScreen], unrelated: inout Set<CGWindowID>) -> [OverflowRow] {
    let status = Int(CGWindowLevelForKey(.statusWindow))
    let menu = Int(CGWindowLevelForKey(.mainMenuWindow))
    var bars = [CGRect]()
    var items = [OverflowSlot]()
    for case let w as NSDictionary in list {
        guard let layer = w[kCGWindowLayer] as? Int, let id = w[kCGWindowNumber] as? CGWindowID else { continue }
        guard layer == menu || layer == status else {
            unrelated.insert(id)
            continue
        }
        guard let data = w[kCGWindowBounds] as? NSDictionary,
            let r = CGRect(dictionaryRepresentation: data), r.width >= 4, r.height >= 16,
            let pid = w[kCGWindowOwnerPID] as? pid_t
        else { continue }
        let visible = w[kCGWindowIsOnscreen] as? Bool == true
        if layer == menu {
            if visible { bars.append(r) }
        } else {
            items.append(
                OverflowSlot(
                    id: id, rect: r, shown: visible, name: w[kCGWindowName] as? String ?? "", host: pid))
        }
    }
    return screens.compactMap { s in
        guard
            let bar = bars.first(where: {
                abs($0.minX - s.frame.minX) < 1 && abs($0.minY - s.frame.minY) < 1
                    && abs($0.width - s.frame.width) < 2 && $0.height < 100
            })
        else { return nil }
        let slots = items.filter {
            abs($0.rect.height - bar.height) <= 1 && abs($0.rect.minY - bar.minY) <= 1
                && bar.contains(CGPoint(x: $0.rect.midX, y: $0.rect.midY))
        }.sorted { $0.rect.minX < $1.rect.minX }
        return OverflowRow(screen: s, bounds: bar, items: slots)
    }
}

// Capture individual status windows, including transparency. No display image,
// Dock icon, synthetic glyph or saved icon is used as a status item.
struct OverflowSurface: Sendable {
    let image: CGImage
    let white: Bool
    let opacity: CGFloat
    let template: Bool
    let height: CGFloat
    // The image provider and the comparison share a single immutable slot.
    fileprivate let pixels: Data
    let sourceID: CGWindowID

    init(image: CGImage, white: Bool, opacity: CGFloat, template: Bool, height: CGFloat,
         pixels: Data = Data(), sourceID: CGWindowID = kCGNullWindowID) {
        self.image = image
        self.white = white
        self.opacity = opacity
        self.template = template
        self.height = height
        self.pixels = pixels
        self.sourceID = sourceID
    }

    func hasSamePixels(as other: Self) -> Bool {
        height == other.height && (image === other.image ||
            (image.width == other.image.width && image.height == other.image.height &&
                !pixels.isEmpty && pixels == other.pixels))
    }
}

/// One reader per capture loop. Scratch storage is never handed to the UI.
/// Compare the normalized RGBA bytes before doing any per-pixel classification.
struct OverflowSurfaceReader {
    var previous = [CGWindowID: OverflowSurface]()
    private var scratch = Data()
    private static let rgb = CGColorSpaceCreateDeviceRGB()

    mutating func read(_ slot: OverflowSlot) -> OverflowSurface? {
        guard !Task.isCancelled else { return nil }
        var value = UnsafeRawPointer(bitPattern: UInt(slot.id))
        guard let ids = CFArrayCreate(nil, &value, 1, nil),
            let image = CGImage(
                windowListFromArrayScreenBounds: slot.rect, windowArray: ids,
                imageOption: [.boundsIgnoreFraming, .bestResolution])
        else { return nil }
        return inspect(image, slot: slot)
    }

    /// Read one row of disjoint real status windows in a single WindowServer
    /// request. Never sample the desktop, the notch or an adjacent app window.
    mutating func batch(_ slots: [OverflowSlot]) -> [CGWindowID: OverflowSurface] {
        guard !Task.isCancelled, slots.count > 1, let first = slots.first else { return [:] }
        let sorted = slots.sorted { $0.rect.minX < $1.rect.minX }
        guard sorted.allSatisfy({ $0.rect.minY == first.rect.minY && $0.rect.height == first.rect.height }),
            zip(sorted, sorted.dropFirst()).allSatisfy({ $0.rect.maxX <= $1.rect.minX })
        else { return [:] }
        let bounds = sorted.reduce(CGRect.null) { $0.union($1.rect) }
        guard bounds.width > 0, bounds.width < 4096 else { return [:] }
        var pointers = slots.map { UnsafeRawPointer(bitPattern: UInt($0.id)) }
        let ids = pointers.withUnsafeMutableBufferPointer { CFArrayCreate(nil, $0.baseAddress, $0.count, nil) }
        guard let ids,
            let row = CGImage(
                windowListFromArrayScreenBounds: bounds, windowArray: ids,
                imageOption: [.boundsIgnoreFraming, .bestResolution])
        else { return [:] }
        let scale = CGFloat(row.width) / bounds.width
        guard abs(bounds.height * scale - CGFloat(row.height)) < 0.5 else { return [:] }
        var images = [CGWindowID: OverflowSurface]()
        for slot in sorted {
            guard !Task.isCancelled else { return [:] }
            let pixels = slot.rect.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
                .applying(CGAffineTransform(scaleX: scale, y: scale))
            guard let image = row.cropping(to: pixels) else { continue }
            images[slot.id] = inspect(image, slot: slot)
        }
        return images
    }

    private mutating func inspect(_ image: CGImage, slot: OverflowSlot) -> OverflowSurface? {
        let w = image.width
        let h = image.height
        guard w > 1, h > 1, w <= 8192, h <= 320 else { return nil }
        let length = w * h * 4
        if scratch.count < length { scratch = Data(count: length) }
        let drawn = scratch.withUnsafeMutableBytes { ptr -> Bool in
            guard let c = CGContext(
                data: ptr.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 4 * w,
                space: Self.rgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            c.setBlendMode(.copy)
            c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        if let old = previous[slot.id], old.image.width == w, old.image.height == h,
            old.height == slot.rect.height, old.pixels.count == length,
            old.pixels == scratch.prefix(length)
        {
            return old
        }
        var count = 0
        var color = 0
        var light = 0
        var high = 0
        scratch.withUnsafeBytes { (data: UnsafeRawBufferPointer) in
            for i in stride(from: 0, to: length, by: 4) where data[i + 3] > 33 {
                let r = Int(data[i])
                let g = Int(data[i + 1])
                let b = Int(data[i + 2])
                let a = Int(data[i + 3])
                high = max(high, a)
                if max(r, g, b) - min(r, g, b) > 22 { color += 1 }
                if r + g + b > 3 * a / 2 { light += 1 }
                count += 1
            }
        }
        guard count > 6, count < w * h * 95 / 100 else { return nil }
        // Crops may retain the whole captured row, even when only one slot
        // changed. Copy that slot once and let the temporary row go.
        let pixels = scratch.withUnsafeBytes { NSData(bytes: $0.baseAddress, length: length) }
        guard let provider = CGDataProvider(data: pixels as CFData),
            let packed = CGImage(
                width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                space: Self.rgb, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return nil }
        return OverflowSurface(
            image: packed, white: light * 2 > count, opacity: CGFloat(high) / 255,
            template: color <= count / 30 && min(light, count - light) < count / 12 + 1,
            height: slot.rect.height, pixels: Data(referencing: pixels), sourceID: slot.id)
    }
}

func overflowInk(for row: OverflowRow) -> (Bool, CGFloat) {
    let slots = Array(row.items.filter { $0.shown && $0.rect.width <= 150 }.suffix(5))
    var reader = OverflowSurfaceReader()
    let batch = reader.batch(slots)
    let samples = slots.compactMap { batch[$0.id] ?? reader.read($0) }.filter(\.template)
    guard !samples.isEmpty else { return (true, 1) }
    return (samples.filter(\.white).count * 2 >= samples.count, samples.map(\.opacity).sorted()[samples.count / 2])
}
