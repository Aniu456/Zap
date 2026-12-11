import AppKit
import ObjectiveC
import Translation
import XCTest
@testable import Zap

/// Run the same file on both revisions in Release with test parallelism disabled.
@MainActor
final class PerformanceBaselineTests: XCTestCase {
    private let clock = ContinuousClock()

    func testClipboardTypingAndBackspacingThroughLongLogs() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = (0..<160).map { i in
            let line = i.isMultiple(of: 2) ? "INFO worker completed task, waiting for next request.\n"
                : "INFO 任务处理完成，waiting for next request.\n"
            let text = String(repeating: line, count: 90) + "ticket ZK-\(1000 + i)"
            return ClipboardItem(id: UUID(), kind: .text, text: text, contentHash: String(i),
                                 createdAt: Date(timeIntervalSince1970: Double(i)), byteCount: text.utf8.count)
        }
        try JSONEncoder().encode(items).write(to: directory.appendingPathComponent("history.json"))
        let store = ClipboardStore(testingDirectory: directory)
        store.load(from: directory)
        func search(_ query: String) async -> Double {
            let start = clock.now
            store.search(query)
            await store.searchTask?.value
            return ms(since: start)
        }
        let first = await search("zk")
        XCTAssertEqual(store.visibleRows.count, items.count)
        print("ZAP_BENCH clipboard_long_first_ms=\(first)")
        var typed = [Double](), backspaced = [Double]()
        for i in 0..<23 {
            let prefix = "zk-\(100 + i % 16)"
            _ = await search(prefix)
            let ids = store.visibleRows.map(\.id)
            let matches = store.visibleRows.map(\.match)
            let ticket = 1000 + (i % 16) * 10 + i / 16
            typed.append(await search("zk-\(ticket)"))
            XCTAssertEqual(store.visibleRows.first?.id, items[ticket - 1000].id)
            backspaced.append(await search(prefix))
            XCTAssertEqual(store.visibleRows.map(\.id), ids)
            XCTAssertEqual(store.visibleRows.map(\.match), matches)
        }
        report("clipboard_long_typed", typed)
        report("clipboard_long_backspace", backspaced)
    }

    func testClipboardMutationsWithActiveQuery() async throws {
        let directory = try makeHistory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ClipboardStore(testingDirectory: directory)
        store.load(from: directory)
        store.search("xcode release")
        await store.searchTask?.value
        var insertion = [Double](), edit = [Double](), pin = [Double](), deletion = [Double]()
        for sample in 0..<33 {
            var start = clock.now
            store.recordText("xcode release \(sample)")
            await store.searchTask?.value
            insertion.append(ms(since: start))
            let row = try XCTUnwrap(store.visibleRows.first)
            XCTAssertEqual(row.item.text, "xcode release \(sample)")
            XCTAssertEqual(row.match.indices, Array(0...4) + Array(6...12))

            start = clock.now
            XCTAssertTrue(store.edit(row.item, text: "xcode release updated \(sample)"))
            await store.searchTask?.value
            edit.append(ms(since: start))
            XCTAssertEqual(store.visibleRows.first?.item.text, "xcode release updated \(sample)")

            start = clock.now
            store.togglePin(row.id)
            await store.searchTask?.value
            pin.append(ms(since: start))
            XCTAssertNotNil(store.visibleRows.first?.item.pinnedAt)

            start = clock.now
            store.delete([row.id])
            await store.searchTask?.value
            deletion.append(ms(since: start))
            XCTAssertTrue(store.visibleRows.isEmpty)
        }
        XCTAssertTrue(store.flush())
        report("clipboard_insert", insertion)
        report("clipboard_edit", edit)
        report("clipboard_pin", pin)
        report("clipboard_delete", deletion)
    }

    func testLauncherPrefixChain() async throws {
        let apps = (0..<1_000).map { id in
            let names = ["Xcode Studio", "Xoc Notes", "Xon Code", "项目笔记", "Calendar Pro", "Text Editor"]
            return LaunchableApp(name: "\(names[id % names.count]) \(id)", bundleName: "Bundle \(id)",
                                 path: "/Fixture/Utility \(id).app", bundleIdentifier: "fixture.\(id)")
        }
        let index = AppIndex()
        await index.installCatalog(apps)
        // Fresh indexes avoid measuring the exact-query result cache.
        var prefix = [Double](), typo = [Double](), rapid = [Double]()
        for _ in 0..<23 {
            let fresh = AppIndex()
            await fresh.installCatalog(index.apps)
            for query in ["x", "xc", "xco", "xcode", "xcodex12"] {
                let start = clock.now
                fresh.search(query)
                await fresh.waitForResults()
                if query == "xc" { prefix.append(ms(since: start)) }
                if query == "xco" {
                    typo.append(ms(since: start))
                    XCTAssertTrue(fresh.visibleRows.contains { $0.app.name.hasPrefix("Xoc Notes") })
                    let exact = try XCTUnwrap(fresh.visibleRows.first { $0.app.name.hasPrefix("Xcode Studio") })
                    XCTAssertEqual(exact.match.indices, [0, 1, 2])
                }
            }
            let start = clock.now
            for query in ["x", "xo", "xoc", "xocd", "xocde"] { fresh.search(query) }
            await fresh.waitForResults()
            rapid.append(ms(since: start))
            XCTAssertTrue(fresh.visibleRows.contains { $0.app.name.hasPrefix("Xcode Studio") })
        }
        report("launcher_xc_after_x", prefix)
        report("launcher_xco_after_xc", typo)
        report("launcher_rapid_final", rapid)
    }

    func testPersistOneMutation() throws {
        let directory = try makeHistory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ClipboardStore(testingDirectory: directory)
        store.load(from: directory)
        store.recordText("mutable row")
        XCTAssertTrue(store.flush())
        let id = try XCTUnwrap(store.items.first?.id)
        var pin = [Double](), edit = [Double](), deletion = [Double]()
        for sample in 0..<33 {
            pin.append(diskSample {
                store.togglePin(id)
                XCTAssertTrue(store.flush())
            })
            let item = try XCTUnwrap(store.items.first { $0.id == id })
            edit.append(diskSample {
                XCTAssertTrue(store.edit(item, text: "sample \(sample)"))
                XCTAssertTrue(store.flush())
            })
            store.recordText("temporary \(sample)")
            XCTAssertTrue(store.flush())
            let temporary = try XCTUnwrap(store.items.first?.id)
            deletion.append(diskSample {
                store.delete([temporary])
                XCTAssertTrue(store.flush())
            })
        }
        let reloaded = ClipboardStore(testingDirectory: directory)
        reloaded.load(from: directory)
        XCTAssertEqual(reloaded.items, store.items)
        report("disk_pin_flush", pin)
        report("disk_edit_flush", edit)
        report("disk_delete_flush", deletion)
    }

    func test4KEditingAndImageReuse() async throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 3840, height: 2160, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        for band in 0..<64 {
            context.setFillColor(red: CGFloat(band) / 64, green: 0.36, blue: 0.72, alpha: 1)
            context.fill(CGRect(x: band * 60, y: 0, width: 60, height: 2160))
        }
        let image = try XCTUnwrap(context.makeImage())
        let frame = CGRect(x: 50, y: 50, width: 960, height: 540)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        let shot = ScreenGrabber.Shot(displayID: 1, frame: frame, image: image)
        let marks: [CaptureMark] = [
            .mosaic(CGRect(x: 420, y: 410, width: 620, height: 510)),
            .mosaic(CGRect(x: 670, y: 520, width: 375, height: 280)),
            .text("移动文字", origin: CGPoint(x: 900, y: 750), fontSize: 64)
        ]
        let snapshot = CaptureSession.PinSnapshot(image: NSImage(cgImage: image, size: frame.size),
            base: image, marks: marks, undo: [], redo: [])
        let session = CaptureSession(shots: [shot]) { _ in }
        defer { session.cancel(); window.orderOut(nil) }
        session.editPin(snapshot, in: window)
        let view = try XCTUnwrap(window.contentView)
        let annotations = try XCTUnwrap(view.subviews.first)
        func displayAnnotations() { annotations.displayIfNeededIgnoringOpacity() }
        displayAnnotations()
        let damage = try DrawProbe(view: annotations)
        defer { damage.restore() }

        func drag(_ name: String, _ tool: CaptureTool, from point: CGPoint, moves: Int) {
            session.setTool(tool)
            session.mouseDown(displayID: 1, point: point)
            var samples: [Double] = []
            var areas: [Double] = []
            var frames = 0
            var end = point
            for i in 1...moves {
                end = CGPoint(x: point.x + CGFloat(i) * 2, y: point.y + CGFloat(i) / 2)
                damage.reset()
                let start = clock.now
                session.mouseDragged(displayID: 1, point: end)
                displayAnnotations()
                samples.append(ms(since: start))
                let rect = damage.request.intersection(annotations.bounds)
                areas.append(rect.isNull ? 0 : Double(rect.width * rect.height))
                frames += damage.draws
            }
            session.mouseUp(displayID: 1, point: end)
            displayAnnotations()
            report(name, samples, warmups: 5)
            let sorted = areas.dropFirst(5).sorted()
            XCTAssertGreaterThan(sorted[sorted.count / 2], 0)
            print("ZAP_BENCH_DAMAGE \(name) p50_pt2=\(sorted[sorted.count / 2]) p95_pt2=\(sorted[Int(ceil(Double(sorted.count) * 0.95)) - 1]) draw_callbacks=\(frames)")
        }

        drag("4k_arrow_drag", .arrow, from: CGPoint(x: 150, y: 290), moves: 60)
        drag("4k_pencil_drag", .pencil, from: CGPoint(x: 170, y: 300), moves: 60)
        drag("4k_text_drag", .text, from: CGPoint(x: 228, y: 344), moves: 60)
        let before = try XCTUnwrap(session.canvasState(for: 1)?.marks)
        XCTAssertEqual(before.count, marks.count + 2)
        XCTAssertNotEqual(before[2], marks[2], "The text fixture must actually move")
        session.setTool(.mosaic)
        var mosaic = [Double](), undo = [Double]()
        for _ in 0..<23 {
            let end = CGPoint(x: 260, y: 440)
            session.mouseDown(displayID: 1, point: CGPoint(x: 170, y: 320))
            session.mouseDragged(displayID: 1, point: end)
            var start = clock.now
            session.mouseUp(displayID: 1, point: end)
            displayAnnotations()
            mosaic.append(ms(since: start))
            start = clock.now
            session.undo()
            displayAnnotations()
            undo.append(ms(since: start))
        }
        XCTAssertEqual(session.canvasState(for: 1)?.marks, before)
        report("4k_mosaic_commit", mosaic)
        report("4k_mosaic_undo", undo)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        let first = try await CaptureRenderer.exportPNG(image, to: url)
        var png = [Double](), preview = [Double]()
        for _ in 0..<23 {
            var start = clock.now
            let next = try await CaptureRenderer.exportPNG(image)
            png.append(ms(since: start))
            XCTAssertEqual(next, first)
            start = clock.now
            let thumbnail = await ClipboardStore.decodePreview(url: url, pixels: 320)
            preview.append(ms(since: start))
            XCTAssertEqual(thumbnail?.width, 320)
        }
        report("4k_png_repeat", png)
        report("4k_preview_repeat", preview)
    }

    func testTranslationRepeat() async throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Standalone Apple Translation session requires macOS 26") }
        let from = Locale.Language(identifier: "en")
        let to = Locale.Language(identifier: "zh-Hans")
        guard await LanguageAvailability().status(from: from, to: to) == .installed else {
            throw XCTSkip("English and Simplified Chinese Apple Translation models are unavailable")
        }
        let session = TranslationSession(installedSource: from, target: to)
        let engine = TranslationEngine()
        let text = "The application is ready."
        var times: [Double] = []
        var engineCalls = 0
        var lastValue: String?
        for _ in 0..<13 {
            let start = clock.now
            for _ in 0..<3 {
                engine.submit(text: text, route: .translate(from: "en", to: "zh-Hans"), pair: .default)
            }
            let deadline = clock.now.advanced(by: .seconds(5))
            while engine.phase == .checking && clock.now < deadline { await Task.yield() }
            if engine.phase == .running {
                engineCalls += 1
                await engine.perform(session)
            }
            guard case .result(let translated) = engine.phase else {
                return XCTFail("Apple Translation did not return a result: \(engine.phase)")
            }
            times.append(ms(since: start))
            if let lastValue { XCTAssertEqual(lastValue, translated) }
            lastValue = translated
        }
        print("ZAP_BENCH_TRANSLATION first_ms=\(times[0]) engine_calls=\(engineCalls)")
        report("translation_repeat", times)
    }

    func testPaletteShowToSearchFocus() async throws {
        let palette = PaletteController.shared
        var samples: [Double] = []
        defer { palette.hide() }
        for _ in 0..<23 {
            let start = clock.now
            palette.show(.launcher)
            let deadline = clock.now.advanced(by: .seconds(1))
            var focused = false
            repeat {
                if let panel = NSApp.keyWindow as? PalettePanel, let editor = panel.searchField?.currentEditor(),
                   panel.firstResponder === editor {
                    focused = true
                    break
                }
                await Task.yield()
            } while clock.now < deadline
            guard focused else { throw XCTSkip("AppKit did not give the test host a key search field") }
            samples.append(ms(since: start))
            palette.hide()
        }
        report("palette_show_to_focus", samples)
    }

    private func makeHistory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let body = String(repeating: "周五项目周报 meeting notes ", count: 450)
        let items = (0..<190).map { id in
            ClipboardItem(id: UUID(), kind: .text, text: body + String(id), contentHash: String(id),
                          createdAt: Date(timeIntervalSince1970: Double(10_000 - id)), byteCount: body.utf8.count + 3)
        }
        try JSONEncoder().encode(items).write(to: directory.appendingPathComponent("history.json"))
        return directory
    }

    private func diskSample(_ body: () -> Void) -> Double {
        let start = clock.now
        body()
        return ms(since: start)
    }

    private func ms(since start: ContinuousClock.Instant) -> Double {
        let elapsed = start.duration(to: clock.now).components
        return Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15
    }

    private func report(_ name: String, _ samples: [Double], warmups: Int = 3) {
        let sorted = samples.dropFirst(warmups).sorted()
        let median = (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
        let p95 = sorted[Int(ceil(Double(sorted.count) * 0.95)) - 1]
        print("ZAP_BENCH \(name) n=\(sorted.count) p50_ms=\(median) p95_ms=\(p95)")
    }
}


// Both revisions use an identical probe. It records the bounding rectangle of
// AppKit invalidation requests even when the test host queues drawing for later.
@MainActor
private final class DrawProbe {
    private typealias Draw = @convention(c) (NSView, Selector, NSRect) -> Void
    private typealias Callback = @convention(block) (NSView, NSRect) -> Void
    private var replacements: [(method: Method, before: IMP, installed: IMP)] = []

    private(set) var request = CGRect.null
    private(set) var draws = 0

    init(view: NSView) throws {
        let invalidation = #selector(NSView.setNeedsDisplay(_:))
        let draw = #selector(NSView.draw(_:))
        let invalidationMethod = try XCTUnwrap(class_getInstanceMethod(NSView.self, invalidation))
        let drawMethod = try XCTUnwrap(class_getInstanceMethod(type(of: view), draw))
        replace(invalidationMethod, selector: invalidation) { [weak self, weak view] target, rect in
            if target === view { self?.request = self?.request.union(rect) ?? rect }
        }
        replace(drawMethod, selector: draw) { [weak self, weak view] target, _ in
            if target === view { self?.draws += 1 }
        }
    }

    func reset() {
        request = .null
        draws = 0
    }

    func restore() {
        for change in replacements.reversed() {
            method_setImplementation(change.method, change.before)
            imp_removeBlock(change.installed)
        }
        replacements.removeAll()
    }

    private func replace(_ method: Method, selector: Selector, record: @escaping Callback) {
        let original = method_getImplementation(method)
        let call = unsafeBitCast(original, to: Draw.self)
        let callback: Callback = { view, rect in
            record(view, rect)
            call(view, selector, rect)
        }
        let installed = imp_implementationWithBlock(callback)
        method_setImplementation(method, installed)
        replacements.append((method, original, installed))
    }
}
