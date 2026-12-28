import AppKit
import Carbon

/// A nonactivating panel keeps the front application's menus and focus intact.
@MainActor
final class MenuBarPanel: NSPanel {
    private let interactive: Bool
    private var buttons: [NSButton] = []
    private var selection: Int?
    var onSelect: ((Int) -> Void)?
    var onDismiss: (() -> Void)?
    override var canBecomeKey: Bool { interactive }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect // AppKit normally keeps panels below the menu bar.
    }

    init(frame: CGRect, floating: Bool, interactive: Bool = false) {
        self.interactive = interactive
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        WindowSpaces.apply(to: self)
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isOpaque = false
        isMovable = false
        backgroundColor = .clear
        hasShadow = floating
        animationBehavior = .none
        let background = NSVisualEffectView(frame: CGRect(origin: .zero, size: frame.size))
        background.material = .menu
        background.state = .active
        background.blendingMode = .behindWindow
        background.wantsLayer = true
        background.layer?.cornerRadius = floating ? 12 : 6
        background.layer?.masksToBounds = true
        contentView = background
        setFrame(frame, display: false)
    }

    func setExpanded(_ expanded: Bool) {
        let name = expanded ? L10n.overflowClose : L10n.overflowOpen
        let symbol = expanded ? "chevron.right.2" : "chevron.left.2"
        let button = buttons.first ?? addButton(frame: CGRect(origin: .zero, size: frame.size))
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: name)
        button.contentTintColor = .labelColor
        button.toolTip = name
        button.setAccessibilityLabel(name)
    }

    func populate(_ items: [OverflowItem], layout: MenuBarGeometry.Strip, keyboard: Bool) {
        let size = MenuBarGeometry.tile
        let inset = layout.floating ? MenuBarGeometry.padding : 0
        let height = layout.floating ? size : frame.height
        for (index, item) in items.enumerated() {
            let application = NSRunningApplication(processIdentifier: item.pid)
            let name = application?.localizedName ?? L10n.overflow
            let label = item.label.flatMap { $0.isEmpty || $0 == name ? nil : $0 }
            let rowStart = index / layout.columns * layout.columns
            let rowCount = min(layout.columns, items.count - rowStart)
            let x = ((frame.width - CGFloat(rowCount) * size) / 2).rounded() + CGFloat(index % layout.columns) * size
            let y = frame.height - inset - CGFloat(index / layout.columns + 1) * height
            let button = addButton(frame: CGRect(x: x, y: y, width: size, height: height))
            let icon = item.pid == getpid() ? NSImage(named: "MenuBarIcon") : application?.icon
            let image = icon?.copy() as? NSImage ?? NSImage(systemSymbolName: "app", accessibilityDescription: name)
            image?.size = NSSize(width: 18, height: 18)
            button.image = image
            button.toolTip = label.map { "\(name) · \($0)" } ?? name
            button.setAccessibilityLabel(button.toolTip)
        }
        if keyboard { highlight(0) }
    }

    private func addButton(frame: CGRect) -> NSButton {
        let button = NSButton(frame: frame)
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.setButtonType(.momentaryChange)
        button.wantsLayer = true
        button.layer?.cornerRadius = 6
        button.tag = buttons.count
        button.target = self
        button.action = #selector(clicked(_:))
        contentView?.addSubview(button)
        buttons.append(button)
        return button
    }

    @objc private func clicked(_ sender: NSButton) { onSelect?(sender.tag) }

    override func resignKey() {
        super.resignKey()
        if interactive { onDismiss?() }
    }

    private func highlight(_ index: Int) {
        if let selection { buttons[selection].layer?.backgroundColor = nil }
        selection = index
        buttons[index].layer?.backgroundColor = NSColor.selectedContentBackgroundColor.withAlphaComponent(0.5).cgColor
    }

    override func sendEvent(_ event: NSEvent) {
        guard interactive, event.type == .keyDown, !buttons.isEmpty else {
            super.sendEvent(event)
            return
        }
        switch Int(event.keyCode) {
        case kVK_Escape: onDismiss?()
        case kVK_Return, kVK_ANSI_KeypadEnter, kVK_Space: onSelect?(selection ?? 0)
        case kVK_LeftArrow, kVK_UpArrow:
            highlight(((selection ?? 0) + buttons.count - 1) % buttons.count)
        case kVK_RightArrow, kVK_DownArrow, kVK_Tab:
            highlight(((selection ?? -1) + 1) % buttons.count)
        default: super.sendEvent(event)
        }
    }
}
