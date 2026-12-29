import AppKit

/// Discovery can build this without reading any pixels, even on a cold launch.
struct OverflowLayout: Sendable {
    let row: OverflowRow
    let titles: OverflowTitles
    let arrow: CGRect
    let targets: [OverflowTarget]

    func reveal(for items: [OverflowTarget]) -> CGRect? {
        let width = items.reduce(CGFloat.zero) { $0 + $1.presentation.rect.width }
        guard let icons = row.expanded(width: width, arrow: arrow) else { return nil }
        return titles.reveal(icons)
    }

    func matches(_ other: Self) -> Bool {
        row.screen == other.row.screen && row.bounds == other.row.bounds &&
            targets.count == other.targets.count && zip(targets, other.targets).allSatisfy(Self.sameSource)
    }

    static func sameSource(_ a: OverflowTarget, _ b: OverflowTarget) -> Bool {
        // The privacy indicator can shift the native row horizontally. Reuse
        // pixels across that shift, never the old click coordinates or AX object.
        func sameSlot(_ a: OverflowSlot, _ b: OverflowSlot) -> Bool {
            a.id == b.id && a.host == b.host && a.name == b.name && a.shown == b.shown &&
                a.rect.size == b.rect.size && a.rect.minY == b.rect.minY
        }
        guard sameSlot(a.presentation, b.presentation), sameSlot(a.native, b.native),
            a.sameItem(as: b) else { return false }
        if let lhs = a.alternate, let rhs = b.alternate { return sameSlot(lhs, rhs) }
        return a.alternate == nil && b.alternate == nil
    }
}

/// Keep normal frames 48 ms apart. An overrun must still yield to pending
/// input rather than immediately starting another WindowServer request.
struct OverflowFrameInterval {
    private let deadline = ContinuousClock.now.advanced(by: .milliseconds(48))

    func wait() async {
        let resume = max(deadline, ContinuousClock.now.advanced(by: .milliseconds(4)))
        try? await Task.sleep(until: resume, clock: .continuous)
    }
}

/// Only one frame per display, in memory. Never retain the click shield or
/// a desktop screenshot. The backdrop is a two-point menu bar color sample.
struct OverflowPreview: Sendable {
    var images: [(OverflowTarget, OverflowSurface)]
    let reveal: CGRect
    var backdrop: CGImage
    var tone: (Bool, CGFloat)

    func rebound(to layout: OverflowLayout) -> Self? {
        // When the privacy indicator goes away, fewer icons may be hidden.
        // Keep matching items in the new order with the current hit boxes.
        var items = [(OverflowTarget, OverflowSurface)]()
        for var current in layout.targets {
            guard let (old, surface) = images.first(where: { OverflowLayout.sameSource($0.0, current) })
            else { continue }
            current.preferNative = old.preferNative
            items.append((current, surface))
        }
        guard let rect = layout.reveal(for: items.map(\.0)) else { return nil }
        return Self(images: items, reveal: rect, backdrop: backdrop, tone: tone)
    }

    static func background(_ reveal: CGRect, below: CGWindowID? = nil) async -> CGImage? {
        guard !Task.isCancelled, CGPreflightScreenCaptureAccess() else { return nil }
        let sample = CGRect(x: reveal.minX, y: reveal.minY + 1, width: reveal.width, height: 2)
        return CGWindowListCreateImage(sample, below == nil ? .optionOnScreenOnly : .optionOnScreenBelowWindow,
                                       below ?? kCGNullWindowID, .bestResolution)
    }

    static func capture(_ layout: OverflowLayout, reusing preview: Self?, tone: (Bool, CGFloat),
                        below: CGWindowID? = nil) async -> Self? {
        guard !Task.isCancelled, CGPreflightScreenCaptureAccess(),
            let expected = layout.reveal(for: layout.targets) else { return nil }
        // Start both reads at once. AX discovery has already finished before
        // the arrow became clickable. Never fetch a full-screen image.
        async let firstSample = Self.background(expected, below: below)
        // The caller has rebound each cached image to a verified target.
        // Fetch just the added/resized sources, keeping the order of the row.
        let cached = preview?.images ?? []
        let known = Set(cached.map { $0.0.presentation.id })
        let missing = layout.targets.filter { !known.contains($0.presentation.id) }
        let fresh = OverflowTarget.liveImages(missing, screen: layout.row.screen)
        let available = cached + fresh
        let images = layout.targets.compactMap { target in
            available.first { $0.0.presentation.id == target.presentation.id }
        }
        guard !Task.isCancelled, let reveal = layout.reveal(for: images.map(\.0)) else { return nil }
        let sample = reveal == expected ? await firstSample : await Self.background(reveal, below: below)
        guard !Task.isCancelled, let sample else { return nil }
        return Self(images: images, reveal: reveal, backdrop: sample, tone: tone)
    }
}
