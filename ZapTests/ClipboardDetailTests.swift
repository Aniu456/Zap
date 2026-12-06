import AppKit
import XCTest
@testable import Zap

@MainActor
final class ClipboardDetailTests: XCTestCase {
    func testBoundedDisplayTextPreservesWhitespaceAndUnicode() {
        for text in ["  hello\n\tworld  ", String(repeating: "你好 👩🏽‍💻\n", count: 1000),
                     String(repeating: "a", count: 179) + " \n b", " \t\n"] {
            let item = ClipboardItem(id: UUID(), kind: .text, text: text,
                contentHash: "test", createdAt: Date(), byteCount: text.utf8.count)
            let collapsed = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            XCTAssertEqual(item.displayText, String(collapsed.prefix(180)))
            XCTAssertEqual(item.searchableText, String(collapsed.prefix(8000)))
        }
    }

    func testOrderedPasteAndClipboardFeedback() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = ClipboardStore(directory: dir, pasteboard: board)
        for value in ["first", "second", "third"] { store.recordText(value, source: "com.apple.Notes") }
        let order = [store.items[1], store.items[2], store.items[0]]
        let joined = try XCTUnwrap(ClipboardItem.joinedText(order))
        XCTAssertEqual(joined, "second\nfirst\nthird")
        let placedFirst = await store.placeOnPasteboard(order[0])
        XCTAssertTrue(placedFirst)
        XCTAssertEqual(store.pasteboardItemID, order[0].id)
        XCTAssertTrue(store.placeTextOnPasteboard(joined))
        XCTAssertNil(store.pasteboardItemID)
        XCTAssertEqual(board.string(forType: .string), joined)
        let placedSecond = await store.placeOnPasteboard(order[1])
        XCTAssertTrue(placedSecond)
        board.clearContents()
        board.setString("external copy", forType: .string)
        XCTAssertTrue(store.edit(order[1], text: "updated"))
        XCTAssertEqual(board.string(forType: .string), "external copy")
        XCTAssertTrue(store.flush())
        let restored = ClipboardStore(directory: dir, pasteboard: board)
        restored.load()
        XCTAssertEqual(restored.items.first { $0.id == order[1].id }?.sourceBundleID, "com.apple.Notes")
        XCTAssertEqual(restored.items.first { $0.id == order[1].id }?.text, "updated")
    }

    func testLegacyScreenshotIndexedAndSearchableAfterRestart() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let images = dir.appendingPathComponent("images")
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let image = NSImage(size: NSSize(width: 800, height: 160), flipped: false) { rect in
            NSColor.white.setFill()
            NSBezierPath(rect: rect).fill()
            ("Clipboard search example" as NSString).draw(at: CGPoint(x: 20, y: 30),
                withAttributes: [.font: NSFont.systemFont(ofSize: 50), .foregroundColor: NSColor.black])
            return true
        }
        let bitmap = try XCTUnwrap(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let name = UUID().uuidString + ".png"
        try png.write(to: images.appendingPathComponent(name))
        let item = ClipboardItem(id: UUID(), kind: .image, text: nil, imageFilename: name,
                                 contentHash: "old", createdAt: Date(), byteCount: png.count)
        try JSONEncoder().encode([item]).write(to: dir.appendingPathComponent("history.json"))
        let store = ClipboardStore(directory: dir)
        store.load()
        XCTAssertEqual(store.items.first?.id, item.id)
        for _ in 0..<900 where store.items.first?.recognizedText == nil {
            try await Task.sleep(for: .milliseconds(100))
        }
        let recognized = try XCTUnwrap(store.items.first?.recognizedText, "OCR did not finish")
        XCTAssertFalse(recognized.isEmpty)
        XCTAssertEqual(store.ranked(matching: "Clipboard search").first?.id, item.id)
        XCTAssertNil(ClipboardItem.joinedText(store.items))
        XCTAssertTrue(store.flush())
        let restored = ClipboardStore(directory: dir)
        restored.load()
        XCTAssertEqual(restored.ranked(matching: "example").first?.id, item.id)
        XCTAssertNil(restored.items.first?.sourceBundleID)
    }

    func testIdenticalImagesShareOneOCRRequestAndRemainSearchable() async throws {
        actor Recognizer {
            var calls = 0

            func scan(_ url: URL) async -> String? {
                calls += 1
                return "Shared image transcript"
            }
        }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let recognizer = Recognizer()
        let legacy = directory.appendingPathComponent("history.json")
        let rows = (0..<2).map { id in
            ClipboardItem(id: UUID(), kind: .image, imageFilename: "image-\(id).png",
                          contentHash: "same-data", createdAt: Date(), byteCount: 10)
        }
        try JSONEncoder().encode(rows).write(to: legacy)
        let store = ClipboardStore(directory: directory, recognizeImage: { await recognizer.scan($0) })
        store.load()
        store.search("transcript")
        for _ in 0..<100 where store.items.contains(where: { $0.recognizedText == nil }) {
            try await Task.sleep(for: .milliseconds(20))
        }
        await store.searchTask?.value
        let calls = await recognizer.calls
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(Set(store.visibleRows.map(\.id)), Set(rows.map(\.id)))
        XCTAssertTrue(store.flush())
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
    }

    func testShiftClickSelectsContiguousRangeInListOrder() {
        let ids = (0..<5).map { _ in UUID() }
        XCTAssertEqual(ClipSelection.range(in: ids, from: ids[1], to: ids[3]), Array(ids[1...3]))
        XCTAssertEqual(ClipSelection.range(in: ids, from: ids[3], to: ids[1]), Array(ids[1...3]))
        XCTAssertEqual(ClipSelection.range(in: ids, from: UUID(), to: ids[2]), [ids[2]])
        XCTAssertEqual(ClipSelection.range(in: ids, from: ids[0], to: UUID()), [])
    }

    func testDeselectingOneKeepsTheRestInOrder() {
        let ids = (0..<4).map { _ in UUID() }
        let picked = [ids[2], ids[0], ids[3]]
        XCTAssertEqual(ClipSelection.toggle(ids[0], in: picked), [ids[2], ids[3]])
        XCTAssertEqual(ClipSelection.toggle(ids[1], in: picked), picked + [ids[1]])
        XCTAssertEqual(ClipSelection.union([ids[3]], Array(ids[0...3])), [ids[3], ids[0], ids[1], ids[2]])
    }

    func testMixedSelectionPastesInPickOrder() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = ClipboardStore(directory: dir, pasteboard: board)
        for value in ["a", "b", "c"] { store.recordText(value, source: nil) }
        let texts = store.items
        let image = ClipboardItem(id: UUID(), kind: .image, text: nil, imageFilename: nil, contentHash: "img", createdAt: Date(), byteCount: 0)
        let segments = ClipboardItem.pasteSegments([texts[0], texts[1], image, texts[2]])
        XCTAssertEqual(segments.count, 3)
        guard case .text(let first) = segments[0], case .image = segments[1], case .text(let last) = segments[2] else {
            return XCTFail("order lost: \(segments)")
        }
        XCTAssertEqual(first, (texts[0].text ?? "") + "\n" + (texts[1].text ?? ""))
        XCTAssertEqual(last, texts[2].text)
    }

    func testMixedSelectionPastesAsTextAndImageSteps() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("images"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = ClipboardStore(directory: dir, pasteboard: board)
        for size in [4, 6] {
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            await store.ingestPNG(try XCTUnwrap(bitmap.representation(using: .png, properties: [:])), caption: nil)
        }
        store.recordText("after")
        store.recordText("before")
        let before = try XCTUnwrap(store.items.first { $0.text == "before" })
        let after = try XCTUnwrap(store.items.first { $0.text == "after" })
        let images = store.items.filter { $0.kind == .image }
        XCTAssertEqual(images.count, 2)
        let steps = ClipboardItem.pasteSteps([before, images[0], images[1], after])
        XCTAssertEqual(steps, [.text("before"), .images([images[0]]), .images([images[1]]), .text("after")])
        // Model an input that only imports the first attachment for each ⌘V.
        var received: [Data] = []
        for step in steps {
            let wrote = await store.placeStepOnPasteboard(step)
            XCTAssertTrue(wrote)
            let entries = try XCTUnwrap(board.pasteboardItems)
            XCTAssertEqual(entries.count, 1)
            if let image = entries.first?.data(forType: .png) { received.append(image) }
        }
        XCTAssertEqual(received, try images.map { try Data(contentsOf: XCTUnwrap(store.imageURL(for: $0))) })

        let manual = ClipboardItem.pasteSteps([before, images[0], images[1], after], groupAdjacentImages: true)
        XCTAssertEqual(manual, [.text("before"), .images(images), .text("after")])
        var reads = 0
        let wrote = await store.placeStepOnPasteboard(manual[1], onRead: { reads += 1 })
        XCTAssertTrue(wrote)
        let pasted = try XCTUnwrap(board.pasteboardItems)
        XCTAssertEqual(pasted.count, 2)
        for item in pasted {
            let tiff = try XCTUnwrap(item.data(forType: .tiff))
            let png = try XCTUnwrap(item.data(forType: .png))
            let decodedTIFF = try XCTUnwrap(NSBitmapImageRep(data: tiff))
            let decodedPNG = try XCTUnwrap(NSBitmapImageRep(data: png))
            XCTAssertEqual(decodedTIFF.pixelsWide, decodedPNG.pixelsWide)
            XCTAssertEqual(decodedTIFF.pixelsHigh, decodedPNG.pixelsHigh)
            let url = try XCTUnwrap(item.string(forType: .fileURL).flatMap(URL.init(string:)))
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        }
        let read = expectation(description: "read reported once")
        DispatchQueue.main.async { read.fulfill() }
        await fulfillment(of: [read], timeout: 1)
        XCTAssertEqual(reads, 1)

        // Image steps in one batch never reuse a file name.
        store.beginPasteBatch()
        var names: [String] = []
        for step in [ClipboardItem.PasteStep.images([images[0]]), .images([images[1]])] {
            let wrote = await store.placeStepOnPasteboard(step)
            XCTAssertTrue(wrote)
            for item in board.pasteboardItems ?? [] {
                names += [item.string(forType: .fileURL).flatMap(URL.init(string:))?.lastPathComponent].compactMap { $0 }
            }
        }
        XCTAssertEqual(names, ["image-0001.png", "image-0002.png"])

        // Once a single item replaces the batch on the clipboard, its files are gone.
        XCTAssertTrue(FileManager.default.fileExists(atPath: ClipboardStore.pasteRoot.path))
        let replaced = await store.placeOnPasteboard(before)
        XCTAssertTrue(replaced)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ClipboardStore.pasteRoot.path))
    }
}

