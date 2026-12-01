import XCTest
@testable import Zap

@MainActor
final class ClipboardSearchUpdateTests: XCTestCase {
    func testCopyAndEditWithIndexedHistory() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ClipboardStore(testingDirectory: dir)
        let body = String(repeating: "项目周报 meeting notes ", count: 400)
        let samples = (0..<190).map { i in
            ClipboardItem(id: UUID(), kind: .text, text: body + String(i), contentHash: String(i),
                          createdAt: Date(), byteCount: body.utf8.count + 3)
        }
        try JSONEncoder().encode(samples).write(to: dir.appendingPathComponent("history.json"))
        store.load(from: dir)
        store.search("zzzz")
        await store.searchTask?.value
        var times: [Double] = []
        for i in 0..<9 {
            let start = ProcessInfo.processInfo.systemUptime
            store.recordText("zzzz \(i)")
            await store.searchTask?.value
            times.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
            XCTAssertEqual(store.visibleRows.compactMap(\.item.text), (0...i).reversed().map { "zzzz \($0)" })
            XCTAssertTrue(store.visibleRows.allSatisfy { $0.match.indices == [0, 1, 2, 3] })
        }
        let newest = try XCTUnwrap(store.visibleRows.first?.item)
        XCTAssertTrue(store.edit(newest, text: "updated"))
        await store.searchTask?.value
        XCTAssertFalse(store.visibleRows.contains { $0.id == newest.id })
        print("SearchAfterCopyMedianMS", times.sorted()[4])
        XCTAssertTrue(store.flush())
    }
}
