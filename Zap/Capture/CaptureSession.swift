import AppKit
import Carbon
import UniformTypeIdentifiers
import OSLog

/// Selection and editing model; window ownership belongs to CaptureWindowGroup.
@MainActor
final class CaptureSession: NSObject, NSTextFieldDelegate, CapturePresenting {
    struct PinSnapshot {
        let image: NSImage
        let rendered: CGImage?
        let base: CGImage
        let marks: [CaptureMark]
        let undo: [[CaptureMark]]
        let redo: [[CaptureMark]]

        init(image: NSImage, base: CGImage, marks: [CaptureMark], undo: [[CaptureMark]],
             redo: [[CaptureMark]], rendered: CGImage? = nil) {
            self.image = image
            self.rendered = rendered
            self.base = base
            self.marks = marks
            self.undo = undo
            self.redo = redo
        }
    }

    private(set) var exportedPin: PinSnapshot?

    enum Outcome {
        case copied(Data)
        case colorCopied
        case saved
        case pinned(PinSnapshot, NSRect)
    }

    let loupe = PixelLoupe()
    private let shots: [ScreenGrabber.Shot]
    private let onFinish: (Outcome?) -> Void
    typealias SaveDestinationPicker = (String, NSWindow, @escaping (URL?) -> Void) -> Void
    private let chooseSaveURL: SaveDestinationPicker
    private weak var saveOwner: NSWindow?
    var isChoosingSaveLocation: Bool { saveOwner != nil }
    private(set) var exportTask: Task<Void, Never>?
    private var acceptsEdits: Bool { !finished && !isChoosingSaveLocation && exportTask == nil }
    private var windowGroup: CaptureWindowGroup?
    private weak var pinCanvas: CaptureOverlayView?
    private var windows: [CGDirectDisplayID: NSWindow] {
        if let pinCanvas, let window = pinCanvas.window { return [pinCanvas.displayID: window] }
        return windowGroup?.windows ?? [:]
    }
    private var views: [CGDirectDisplayID: CaptureOverlayView] {
        if let pinCanvas { return [pinCanvas.displayID: pinCanvas] }
        return windowGroup?.views ?? [:]
    }
    private var phase: Phase = .selecting
    private var activeDisplay: CGDirectDisplayID?
    private var dragStart: CGPoint?
    private var selection: CGRect?
    private var crop: CGImage? {
        didSet {
            if oldValue !== crop {
                previewMosaics.removeAll()
                mosaicPatches.removeAll()
                preview = nil
            }
        }
    }
    private var cachedRender: (base: CGImage, marks: [CaptureMark], image: CGImage)?
    private var previewMosaics: [CaptureMark] = []
    private var preview: CaptureMosaicPreview?
    private var mosaicPatches: [(mark: CaptureMark, patch: CaptureRenderer.MosaicPatch?)] = []
    private var marks: [CaptureMark] = []
    private var undoStack: [[CaptureMark]] = []
    private var redoStack: [[CaptureMark]] = []
    private var draft: CaptureMark?
    private(set) var tool: CaptureTool = .arrow
    private var textField: NSTextField?
    private var textEditor: CaptureTextEditor?
    private var movingText: (index: Int, bounds: CGRect, before: [CaptureMark])?
    private var toolbar: CaptureToolbar?
    private var finished = false
    private let logger = Logger(subsystem: "com.aniu456.Zap", category: "Capture")
    private var eraserSnapshotTaken = false

    private enum Phase {
        case selecting
        case editing
    }

    init(shots: [ScreenGrabber.Shot], preparedWindows: CaptureWindowGroup? = nil,
         chooseSaveURL: SaveDestinationPicker? = nil,
         onFinish: @escaping (Outcome?) -> Void) {
        self.shots = shots
        self.windowGroup = preparedWindows
        self.onFinish = onFinish
        self.chooseSaveURL = chooseSaveURL ?? Self.presentSavePanel
    }

    func begin() {
        guard !finished else { return }
        let group = windowGroup ?? CaptureWindowGroup(displays: shots.map { ($0.displayID, $0.frame) })
        windowGroup = group
        group.present(session: self) { [weak self] event in self?.routeGlobal(event) }
    }

    func editPin(_ snapshot: PinSnapshot, in window: NSWindow) {
        guard let shot = shots.first else { return }
        let view = CaptureOverlayView(displayID: shot.displayID)
        view.session = self
        window.contentView = view
        pinCanvas = view
        activeDisplay = shot.displayID
        selection = view.bounds
        crop = snapshot.base
        phase = .editing
        marks = snapshot.marks
        if let rendered = snapshot.rendered { cachedRender = (snapshot.base, marks, rendered) }
        undoStack = snapshot.undo
        redoStack = snapshot.redo
        refreshPreview()
        redraw()
        window.makeKeyAndOrderFront(nil)
        makeOverlayFirstResponder()
    }

    var canZoomPin: Bool {
        pinCanvas != nil && acceptsEdits && dragStart == nil && textField == nil
    }

    func pinDidResize() {
        guard let pinCanvas, selection != pinCanvas.bounds else { return }
        // Marks stay in source pixels; only their mapping to the canvas changes.
        selection = pinCanvas.bounds
        pinCanvas.invalidateCanvas()
    }

    func cancel() { cancel(reason: "controller") }

    func cancel(reason: String) {
        guard !finished else { return }
        logger.notice("Capture cancellation source: \(reason, privacy: .public)")
        finish(nil)
    }

    func usesCrosshair(on _: CGDirectDisplayID) -> Bool {
        phase == .selecting
    }

    func canvasState(for displayID: CGDirectDisplayID) -> CaptureCanvasState? {
        guard let shot = shots.first(where: { $0.displayID == displayID }) else { return nil }
        let isActive = displayID == activeDisplay
        return CaptureCanvasState(
            background: shot.image,
            selection: isActive ? selection : nil,
            preview: isActive ? preview : nil,
            marks: isActive ? marks : [],
            draft: isActive ? draft : nil,
            cropSize: isActive ? crop.map { CGSize(width: $0.width, height: $0.height) } : nil,
            hint: pinCanvas == nil && (isActive || phase == .selecting) ? hint : ""
        )
    }

    func mouseDown(displayID: CGDirectDisplayID, point: CGPoint) {
        guard acceptsEdits, textField == nil else { return }
        InteractionActivity.mark()
        switch phase {
        case .selecting:
            activeDisplay = displayID
            dragStart = point
            selection = CGRect(origin: point, size: .zero)
            if let view = views[displayID], let window = view.window {
                if !window.isKeyWindow { window.makeKey() }
                if window.firstResponder !== view { window.makeFirstResponder(view) }
            }
            redraw()
        case .editing:
            guard displayID == activeDisplay, let selection, selection.contains(point) else { return }
            if tool == .text {
                if let (index, bounds) = textMark(at: point) {
                    dragStart = point
                    movingText = (index, bounds, marks)
                    loupe.hide()
                    return
                }
                presentTextField(at: point)
                return
            }
            if tool == .eraser {
                dragStart = point
                eraserSnapshotTaken = false
                erase(at: point)
                return
            }
            dragStart = point
            draft = nil
            redraw()
        }
    }

    func mouseDragged(displayID: CGDirectDisplayID, point: CGPoint) {
        guard acceptsEdits, textField == nil, let dragStart, let local = pointInActiveView(from: displayID, point: point) else { return }
        InteractionActivity.mark()
        switch phase {
        case .selecting:
            guard let activeDisplay else { return }
            selection = rect(from: dragStart, to: local, displayID: activeDisplay)
            redraw()
        case .editing:
            if movingText != nil {
                moveText(to: local, from: dragStart)
                return
            }
            guard let selection, selection.contains(dragStart) else { return }
            if tool == .eraser {
                erase(at: local)
                return
            }
            if tool == .pencil || tool == .marker {
                let segment = appendStroke(to: local, from: dragStart)
                if let segment { redraw(strokeSegment: segment, updateToolbar: false) }
                return
            } else {
                draft = mark(from: dragStart, to: local)
            }
            redraw(updateToolbar: false)
        }
    }

    func mouseUp(displayID: CGDirectDisplayID, point: CGPoint) {
        guard acceptsEdits, textField == nil, let dragStart, let local = pointInActiveView(from: displayID, point: point) else { return }
        let start = dragStart
        self.dragStart = nil
        switch phase {
        case .selecting:
            guard let activeDisplay else { return }
            let rect = rect(from: start, to: local, displayID: activeDisplay)
            selection = rect
            if CaptureGeometry.isUsable(rect) {
                enterEditing()
            } else {
                selection = nil
                redraw()
            }
        case .editing:
            if let movingText {
                moveText(to: local, from: start)
                if marks != movingText.before {
                    undoStack.append(movingText.before)
                    if undoStack.count > 40 { undoStack.removeFirst() }
                    redoStack.removeAll()
                }
                self.movingText = nil
                redraw()
                return
            }
            if tool == .eraser {
                eraserSnapshotTaken = false
                self.dragStart = nil
                redraw()
                return
            }
            guard let draft else {
                redraw()
                return
            }
            let keep: Bool
            if case .stroke(let points, _, _) = draft {
                keep = points.count >= 2
            } else {
                keep = CaptureGeometry.isDrag(from: start, to: local)
            }
            guard keep else {
                self.draft = nil
                redraw()
                return
            }
            let committed = draft
            self.draft = nil
            commitMark(committed)
        }
    }

    func updateLoupe(in view: CaptureOverlayView, point: CGPoint) {
        guard pinCanvas == nil, !finished, !isChoosingSaveLocation, textField == nil, movingText == nil, view.hitTest(point) === view,
              let shot = shots.first(where: { $0.displayID == view.displayID }) else {
            loupe.hide()
            return
        }
        loupe.update(image: shot.image, in: view, point: point)
    }

    func keyDown(_ event: NSEvent) {
        if finished || isChoosingSaveLocation || textField != nil { return }
        if exportTask != nil {
            if event.keyCode == UInt16(kVK_Escape) { cancel(reason: "escape") }
            return
        }
        if loupe.copyColor(event) {
            finish(.colorCopied)
            return
        }
        let modifiers = event.modifierFlags.intersection([.command, .option, .shift, .control])
        if event.keyCode == UInt16(kVK_Escape) {
            cancel(reason: "escape")
            return
        }
        guard phase == .editing, movingText == nil else { return }
        if modifiers.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "z", !modifiers.contains(.shift) {
            undo()
            return
        }
        if modifiers.contains(.command), modifiers.contains(.shift), event.charactersIgnoringModifiers?.lowercased() == "z" {
            redo()
            return
        }
        if modifiers.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "s" {
            saveToFile()
            return
        }
        if modifiers.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "c" {
            commit(pin: false)
            return
        }
        if modifiers.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "p" {
            commit(pin: true)
            return
        }
        if event.keyCode == UInt16(kVK_Return) || event.keyCode == UInt16(kVK_ANSI_KeypadEnter) {
            commit(pin: false)
            return
        }
        guard modifiers.isEmpty, pinCanvas == nil else { return }
        switch Int(event.keyCode) {
        case kVK_ANSI_1: setTool(.arrow)
        case kVK_ANSI_2: setTool(.box)
        case kVK_ANSI_3: setTool(.text)
        case kVK_ANSI_4: setTool(.mosaic)
        case kVK_ANSI_5: setTool(.pencil)
        case kVK_ANSI_6: setTool(.marker)
        case kVK_ANSI_7: setTool(.eraser)
        default: break
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            commitText()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            discardText()
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        commitText()
    }

    private var hint: String {
        phase == .selecting ? L10n.captureSelectHint : L10n.captureEditHint
    }

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    func setTool(_ tool: CaptureTool) {
        guard acceptsEdits else { return }
        commitText()
        self.tool = tool
        toolbar?.setTool(tool)
        makeOverlayFirstResponder()
    }

    func undo() {
        guard acceptsEdits else { return }
        guard let previous = undoStack.popLast() else {
            NSSound.beep()
            return
        }
        redoStack.append(marks)
        marks = previous
        draft = nil
        refreshPreview()
        redraw()
    }

    func redo() {
        guard acceptsEdits else { return }
        guard let next = redoStack.popLast() else {
            NSSound.beep()
            return
        }
        undoStack.append(marks)
        marks = next
        draft = nil
        refreshPreview()
        redraw()
    }

    private func commitMark(_ mark: CaptureMark) {
        undoStack.append(marks)
        if undoStack.count > 40 {
            undoStack.removeFirst()
        }
        redoStack.removeAll()
        marks.append(mark)
        refreshPreview()
        redraw()
    }

    private func enterEditing() {
        guard let displayID = activeDisplay,
              let selection,
              let shot = shots.first(where: { $0.displayID == displayID }) else { return }
        let pixels = CaptureGeometry.cropPixels(
            selection: selection,
            screenSize: shot.frame.size,
            imageSize: CGSize(width: shot.image.width, height: shot.image.height)
        )
        guard !pixels.isEmpty,
              let cropped = shot.image.cropping(to: CGRect(x: pixels.x, y: pixels.y, width: pixels.width, height: pixels.height)) else {
            self.selection = nil
            redraw()
            return
        }
        crop = cropped
        phase = .editing
        // Leave preview nil. The overlay keeps painting the frozen screenshot inside
        // the selection, so finishing the drag does not swap in a new bitmap.
        preview = nil
        installToolbar()
        for view in views.values {
            view.invalidateCanvas()
            view.window?.invalidateCursorRects(for: view)
        }
        redraw()
        makeOverlayFirstResponder()
    }

    private func installToolbar() {
        guard let displayID = activeDisplay, let view = views[displayID], let selection,
              let shot = shots.first(where: { $0.displayID == displayID }) else { return }
        let toolbar = CaptureToolbar(frame: .zero)
        toolbar.onTool = { [weak self] tool in self?.setTool(tool) }
        toolbar.onUndo = { [weak self] in self?.undo() }
        toolbar.onRedo = { [weak self] in self?.redo() }
        toolbar.onCopy = { [weak self] in self?.commit(pin: false) }
        toolbar.onPin = { [weak self] in self?.commit(pin: true) }
        toolbar.onSave = { [weak self] in self?.saveToFile() }
        toolbar.onCancel = { [weak self] in self?.cancel(reason: "toolbar") }
        toolbar.setTool(tool)
        let size = toolbar.frame.size
        let bounds = view.bounds.width > 1 ? view.bounds : CGRect(origin: .zero, size: shot.frame.size)
        let origin = CaptureGeometry.toolbarOrigin(selection: selection, toolbarSize: size, bounds: bounds)
        toolbar.frame.origin = origin
        view.addSubview(toolbar)
        self.toolbar = toolbar
    }

    private func textBounds(_ mark: CaptureMark) -> CGRect? {
        guard case .text(let string, let origin, let fontSize) = mark,
              let selection, let crop else { return nil }
        let imageSize = CGSize(width: crop.width, height: crop.height)
        let topLeft = CaptureGeometry.viewPoint(fromCropPixel: origin, selection: selection, imageSize: imageSize)
        let font = NSFont.systemFont(ofSize: max(12, fontSize * selection.height / imageSize.height), weight: .semibold)
        let size = (string as NSString).size(withAttributes: [.font: font])
        return CGRect(x: topLeft.x, y: topLeft.y - font.ascender, width: size.width, height: size.height)
    }

    private func textMark(at point: CGPoint) -> (Int, CGRect)? {
        for index in marks.indices.reversed() {
            if let bounds = textBounds(marks[index]), bounds.insetBy(dx: -4, dy: -4).contains(point) {
                return (index, bounds)
            }
        }
        return nil
    }

    private func moveText(to point: CGPoint, from start: CGPoint) {
        guard let movingText, let selection, let crop,
              case .text(let string, let origin, let fontSize) = movingText.before[movingText.index] else { return }
        let bounds = movingText.bounds
        let x = min(max(bounds.minX + point.x - start.x, selection.minX), max(selection.minX, selection.maxX - bounds.width))
        let y = min(max(bounds.minY + point.y - start.y, selection.minY), max(selection.minY, selection.maxY - bounds.height))
        let moved = CGPoint(x: origin.x + (x - bounds.minX) * CGFloat(crop.width) / selection.width,
                            y: origin.y - (y - bounds.minY) * CGFloat(crop.height) / selection.height)
        let mark = CaptureMark.text(string, origin: moved, fontSize: fontSize)
        guard mark != marks[movingText.index] else { return }
        marks[movingText.index] = mark
        redraw(updateToolbar: false)
    }

    private func presentTextField(at point: CGPoint) {
        guard let displayID = activeDisplay, let view = views[displayID], let selection else { return }
        commitText()
        let size = CGSize(width: min(240, selection.width), height: min(28, selection.height))
        let frame = CGRect(x: min(max(selection.minX, point.x), selection.maxX - size.width),
                           y: min(max(selection.minY, point.y - size.height), selection.maxY - size.height),
                           width: size.width, height: size.height)
        let editor = CaptureTextEditor(frame: frame, movementBounds: selection)
        let field = editor.field
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.font = NSFont.systemFont(ofSize: 18, weight: .semibold)
        field.textColor = .systemRed
        field.backgroundColor = NSColor.white.withAlphaComponent(0.94)
        field.focusRingType = .none
        field.delegate = self
        view.addSubview(editor)
        textEditor = editor
        textField = field
        windows[displayID]?.makeFirstResponder(field)
    }

    private func commitText() {
        guard let field = textField else { return }
        textField = nil
        field.delegate = nil
        let string = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let topLeft = field.convert(CGPoint(x: field.bounds.minX, y: field.bounds.maxY), to: textEditor?.superview)
        textEditor?.removeFromSuperview()
        textEditor = nil
        if !string.isEmpty, let selection, let crop {
            let imageSize = CGSize(width: crop.width, height: crop.height)
            let origin = CaptureGeometry.cropPixel(fromViewPoint: topLeft, selection: selection, imageSize: imageSize)
            let fontPixels = 18 * imageSize.height / max(selection.height, 1)
            commitMark(.text(string, origin: origin, fontSize: fontPixels))
        } else {
            redraw()
        }
        makeOverlayFirstResponder()
    }

    private func discardText() {
        guard let field = textField else { return }
        textField = nil
        field.delegate = nil
        textEditor?.removeFromSuperview()
        textEditor = nil
        makeOverlayFirstResponder()
    }

    func commit(pin: Bool) {
        guard acceptsEdits else { return }
        commitText()
        guard let rendered = exportRender(), let crop else { return }
        if pin {
            finish(.pinned(pinSnapshot(rendered.image, size: rendered.screenFrame.size, base: crop), rendered.screenFrame))
        } else {
            export(rendered, base: crop, to: nil)
        }
    }

    private func export(_ rendered: (image: CGImage, screenFrame: NSRect), base: CGImage, to url: URL?) {
        exportTask = PendingFileOperations.shared.start { [self] in
            defer { exportTask = nil }
            do {
                let data = try await CaptureRenderer.exportPNG(rendered.image, to: url)
                guard !finished, !Task.isCancelled else { return }
                if pinCanvas != nil {
                    exportedPin = pinSnapshot(rendered.image, size: rendered.screenFrame.size, base: base)
                }
                finish(url == nil ? .copied(data) : .saved)
            } catch is CancellationError {
                return
            } catch {
                logger.error("Exporting capture failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    private func pinSnapshot(_ image: CGImage, size: CGSize, base: CGImage) -> PinSnapshot {
        PinSnapshot(image: NSImage(cgImage: image, size: size), base: base, marks: marks, undo: undoStack, redo: redoStack, rendered: image)
    }

    func saveToFile() {
        guard acceptsEdits else { return }
        commitText()
        guard let crop, let display = activeDisplay, let owner = windows[display],
              owner.attachedSheet == nil else { return }
        saveOwner = owner
        loupe.hide()
        let previousLevel = owner.level
        let otherWindows = windows.values.filter { $0 !== owner && $0.isVisible }
        otherWindows.forEach { $0.orderOut(nil) }
        if pinCanvas == nil { owner.level = .normal }
        chooseSaveURL(Self.defaultFileName(), owner) { [weak self, weak owner] url in
            guard let self, let owner, !finished, saveOwner === owner else { return }
            saveOwner = nil
            owner.level = previousLevel
            otherWindows.forEach { $0.orderFrontRegardless() }
            guard let url, let rendered = exportRender() else { return }
            export(rendered, base: crop, to: url)
        }
    }

    static func presentSavePanel(fileName: String, for owner: NSWindow, completion: @escaping (URL?) -> Void) {
        NSApp.activate()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = fileName
        panel.beginSheetModal(for: owner) { response in
            completion(response == .OK ? panel.url : nil)
        }
    }

    private func exportRender() -> (image: CGImage, screenFrame: NSRect)? {
        guard let crop, let selection, let displayID = activeDisplay,
              let shot = shots.first(where: { $0.displayID == displayID }) else { return nil }
        let rendered: CGImage
        if let cachedRender, cachedRender.base === crop, cachedRender.marks == marks {
            rendered = cachedRender.image
        } else {
            guard let image = CaptureRenderer.render(base: crop, marks: marks, mosaicPreview: preview) else {
                logger.error("Capture rendering failed")
                return nil
            }
            cachedRender = (crop, marks, image)
            rendered = image
        }
        let pointSize = NSSize(width: max(selection.width, 1), height: max(selection.height, 1))
        let screenFrame = NSRect(
            x: shot.frame.minX + selection.minX,
            y: shot.frame.minY + selection.minY,
            width: pointSize.width,
            height: pointSize.height
        )
        return (rendered, screenFrame)
    }

    static func defaultFileName() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh-Hans-SG")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return "截图 \(formatter.string(from: Date())).png"
    }

    private func refreshPreview() {
        guard let crop else { return }
        let mosaics = marks.filter { if case .mosaic = $0 { return true }; return false }
        guard mosaics != previewMosaics else {
            if redoStack.isEmpty { mosaicPatches.removeLast(mosaicPatches.count - mosaics.count) }
            return
        }
        let shared = zip(mosaics, mosaicPatches).prefix { $0 == $1.mark }.count
        var visible = mosaicPatches.prefix(shared).compactMap(\.patch)
        if shared < mosaics.count {
            // Overlapping patches depend on every preceding mosaic.
            mosaicPatches.removeLast(mosaicPatches.count - shared)
            for mark in mosaics.dropFirst(shared) {
                guard case .mosaic(let rect) = mark else { continue }
                let patch = CaptureRenderer.mosaicPatch(base: crop, rect: rect, after: visible)
                mosaicPatches.append((mark, patch))
                if let patch { visible.append(patch) }
            }
        } else if mosaicPatches.count > shared {
            // Keep only as much redo history as fits alongside the active preview.
            var remaining = redoStack.isEmpty ? 0 : 32 * 1024 * 1024
            for i in shared..<mosaicPatches.count {
                guard let image = mosaicPatches[i].patch?.image else { continue }
                remaining -= image.bytesPerRow * image.height
                if remaining < 0 {
                    mosaicPatches.removeLast(mosaicPatches.count - i)
                    break
                }
            }
        }
        previewMosaics = mosaics
        preview = mosaics.isEmpty ? nil : CaptureMosaicPreview(patches: visible)
    }

    private func mark(from start: CGPoint, to end: CGPoint) -> CaptureMark? {
        guard let selection, let crop else { return nil }
        let imageSize = CGSize(width: crop.width, height: crop.height)
        let from = CaptureGeometry.cropPixel(fromViewPoint: start, selection: selection, imageSize: imageSize)
        let to = CaptureGeometry.cropPixel(fromViewPoint: end, selection: selection, imageSize: imageSize)
        switch tool {
        case .arrow:
            return .arrow(from: from, to: to)
        case .box:
            return .box(CGRect(x: from.x, y: from.y, width: to.x - from.x, height: to.y - from.y))
        case .mosaic:
            return .mosaic(CGRect(x: from.x, y: from.y, width: to.x - from.x, height: to.y - from.y))
        case .pencil:
            return .stroke(points: [from, to], width: strokeWidth(2.4), alpha: 1)
        case .marker:
            return .stroke(points: [from, to], width: strokeWidth(14), alpha: 0.45)
        case .text, .eraser:
            return nil
        }
    }

    private func appendStroke(to viewPoint: CGPoint, from start: CGPoint) -> CaptureMark? {
        guard let selection, let crop else { return nil }
        let imageSize = CGSize(width: crop.width, height: crop.height)
        let pixel = CaptureGeometry.cropPixel(fromViewPoint: viewPoint, selection: selection, imageSize: imageSize)
        if case .stroke(var points, let width, let alpha) = draft {
            guard let last = points.last, hypot(last.x - pixel.x, last.y - pixel.y) >= 0.8 else { return nil }
            draft = nil  // Release the previous array owner before extending the stroke.
            points.append(pixel)
            draft = .stroke(points: points, width: width, alpha: alpha)
            return .stroke(points: [last, pixel], width: width, alpha: alpha)
        }
        let origin = CaptureGeometry.cropPixel(fromViewPoint: start, selection: selection, imageSize: imageSize)
        switch tool {
        case .pencil:
            draft = .stroke(points: [origin, pixel], width: strokeWidth(2.4), alpha: 1)
        case .marker:
            draft = .stroke(points: [origin, pixel], width: strokeWidth(14), alpha: 0.45)
        default:
            break
        }
        return draft
    }

    private func strokeWidth(_ points: CGFloat) -> CGFloat {
        guard let selection, let crop else { return points }
        return points * CGFloat(crop.height) / max(selection.height, 1)
    }

    private func erase(at viewPoint: CGPoint) {
        guard let selection, let crop else { return }
        let imageSize = CGSize(width: crop.width, height: crop.height)
        let pixel = CaptureGeometry.cropPixel(fromViewPoint: viewPoint, selection: selection, imageSize: imageSize)
        guard let index = marks.lastIndex(where: { markHits($0, point: pixel) }) else { return }
        if !eraserSnapshotTaken {
            undoStack.append(marks)
            if undoStack.count > 40 {
                undoStack.removeFirst()
            }
            redoStack.removeAll()
            eraserSnapshotTaken = true
        }
        marks.remove(at: index)
        refreshPreview()
        redraw()
    }

    private func markHits(_ mark: CaptureMark, point: CGPoint) -> Bool {
        switch mark {
        case .arrow(let from, let to):
            return distance(point, toSegmentFrom: from, to: to) < 14
        case .box(let rect), .mosaic(let rect):
            return CaptureGeometry.normalized(rect).insetBy(dx: -8, dy: -8).contains(point)
        case .text(let string, let origin, let fontSize):
            let width = max(fontSize, CGFloat(string.count) * fontSize * 0.9)
            return CGRect(x: origin.x - 4, y: origin.y - 4, width: width + 8, height: fontSize * 1.4 + 8).contains(point)
        case .stroke(let points, let width, _):
            guard points.count >= 2 else { return false }
            let limit = max(10, width)
            for index in 1..<points.count {
                if distance(point, toSegmentFrom: points[index - 1], to: points[index]) <= limit {
                    return true
                }
            }
            return false
        }
    }

    private func distance(_ point: CGPoint, toSegmentFrom start: CGPoint, to end: CGPoint) -> CGFloat {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let lengthSquared = dx * dx + dy * dy
        if lengthSquared < 0.01 {
            return hypot(point.x - start.x, point.y - start.y)
        }
        let t = min(1, max(0, ((point.x - start.x) * dx + (point.y - start.y) * dy) / lengthSquared))
        return hypot(point.x - (start.x + t * dx), point.y - (start.y + t * dy))
    }

    private func routeGlobal(_ event: NSEvent) {
        guard dragStart != nil, let activeDisplay else { return }
        let screenPoint = NSEvent.mouseLocation
        guard let window = windows[activeDisplay], let view = views[activeDisplay] else { return }
        let windowPoint = window.convertFromScreen(NSRect(origin: screenPoint, size: .zero)).origin
        let local = clamp(view.convert(windowPoint, from: nil), to: view.bounds)
        if event.type == .leftMouseDragged {
            mouseDragged(displayID: activeDisplay, point: local)
        } else if event.type == .leftMouseUp {
            mouseUp(displayID: activeDisplay, point: local)
        }
    }

    private func pointInActiveView(from displayID: CGDirectDisplayID, point: CGPoint) -> CGPoint? {
        guard let activeDisplay, let activeView = views[activeDisplay] else { return nil }
        if displayID == activeDisplay {
            return clamp(point, to: activeView.bounds)
        }
        guard let source = views[displayID], let sourceWindow = source.window, let activeWindow = activeView.window else {
            return nil
        }
        let sourceWindowPoint = source.convert(point, to: nil)
        let screenPoint = sourceWindow.convertToScreen(NSRect(origin: sourceWindowPoint, size: .zero)).origin
        let activeWindowPoint = activeWindow.convertFromScreen(NSRect(origin: screenPoint, size: .zero)).origin
        return clamp(activeView.convert(activeWindowPoint, from: nil), to: activeView.bounds)
    }

    private func clamp(_ point: CGPoint, to bounds: CGRect) -> CGPoint {
        CGPoint(
            x: min(max(point.x, bounds.minX), bounds.maxX),
            y: min(max(point.y, bounds.minY), bounds.maxY)
        )
    }

    private func rect(from start: CGPoint, to end: CGPoint, displayID: CGDirectDisplayID) -> CGRect {
        let raw = CGRect(x: start.x, y: start.y, width: end.x - start.x, height: end.y - start.y)
        let bounds = views[displayID]?.bounds ?? .zero
        let intersection = CaptureGeometry.normalized(raw).intersection(bounds)
        if intersection.isNull || intersection.isEmpty { return .zero }
        return intersection
    }

    private func redraw(strokeSegment: CaptureMark? = nil, updateToolbar: Bool = true) {
        if updateToolbar {
            keepToolbarOnScreen()
            toolbar?.setUndoEnabled(!undoStack.isEmpty)
            toolbar?.setRedoEnabled(!redoStack.isEmpty)
        }
        if let activeDisplay { views[activeDisplay]?.invalidateCanvas(strokeSegment: strokeSegment) }
    }

    /// A dragged toolbar stays where the user put it. Only an origin that would
    /// leave the screen is pulled back in.
    private func keepToolbarOnScreen() {
        guard let toolbar, let superview = toolbar.superview else { return }
        let origin = CaptureGeometry.clampedToolbarOrigin(
            toolbar.frame.origin,
            toolbarSize: toolbar.frame.size,
            bounds: superview.bounds, gap: 0
        )
        if origin != toolbar.frame.origin {
            toolbar.frame.origin = origin
        }
    }

    private func makeOverlayFirstResponder() {
        guard let displayID = activeDisplay, let view = views[displayID] else { return }
        windows[displayID]?.makeFirstResponder(view)
    }

    private func finish(_ outcome: Outcome?) {
        guard !finished else { return }
        finished = true
        if let owner = saveOwner {
            saveOwner = nil
            if let sheet = owner.attachedSheet { owner.endSheet(sheet, returnCode: .cancel) }
        }
        exportTask?.cancel()
        let result: String
        switch outcome {
        case .copied: result = "copied"
        case .colorCopied: result = "color copied"
        case .saved: result = "saved"
        case .pinned: result = "pinned"
        case nil: result = "cancelled"
        }
        logger.notice("Capture session ended: \(result, privacy: .public)")
        loupe.hide()
        textField?.delegate = nil
        textField = nil
        textEditor = nil
        movingText = nil
        toolbar = nil
        windowGroup?.close()
        windowGroup = nil
        onFinish(outcome)
    }
}
