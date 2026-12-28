import XCTest
@testable import Zap

@MainActor
final class ClipboardSearchUpdateTests: XCTestCase {
    func testSearchTextAndRowTitlePreserveGraphemesAtTheCutoff() {
        let separators = "\r\n\t\u{00a0} \u{3000}"
        let unicode = "e\u{301} 工具 👩🏽‍💻 🏳️‍🌈 🇨🇳 #️⃣"
        for limit in [180, 8_000] {
            let prefix = String(repeating: "x", count: limit - 1)
            for text in [prefix + unicode, prefix + separators + unicode, prefix + separators,
                         separators + unicode + separators, "abc\r\n" + unicode, String(repeating: "a ", count: limit)] {
                let item = ClipboardItem(id: UUID(), kind: .text, text: text, contentHash: "", createdAt: Date(), byteCount: text.utf8.count)
                let expected = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                XCTAssertEqual(item.displayText, String(expected.prefix(180)))
                XCTAssertEqual(item.searchableText, String(expected.prefix(8_000)))
            }
        }
    }

    func testIndexedScoresAndHighlightOffsetsMatchFullScan() {
        let padding = String(repeating: "工作 log ", count: 50)
        let names = ["abcdfegh", "A_bc-deFgh", "微 信开发", "👩🏽‍💻Cafe\u{301} 工具", "xbcdefghz", "abaabbba"]
        let queries = ["", "ab", "ab c", "abcdefg", "abcdefgh", "abbba", "abaaz", "zzzz",
                       "abcxdefgh", "微信开法", "👩🏽‍💻Café", "CAFÉ工具", "👩🏽‍💻fe", "工具", "log微"]
        for name in names {
            for text in [name, padding + name, name + padding, padding + name + padding,
                         padding + name + String(repeating: " ", count: 200) + name] {
                let indexed = FuzzyMatcher.LongCandidate(text)
                for query in queries {
                    let prepared = FuzzyMatcher.PreparedQuery(query)
                    XCTAssertEqual(indexed.match(prepared), FuzzyMatcher.match(query: prepared, candidate: text),
                                   "Candidate \(name), query \(query), length \(text.count)")
                }
            }
        }
    }

    func testReturningToAQueryReflectsHistoryChangesAndCancelsPendingSearch() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ClipboardStore(testingDirectory: dir)
        store.recordText("ticket one")
        let one = try XCTUnwrap(store.items.first)
        store.recordText("ticket two")
        store.search("ticket")
        await store.searchTask?.value
        let initialIDs = store.visibleRows.map(\.id)
        store.search("other")
        XCTAssertEqual(store.displayRows.map(\.id), initialIDs)
        XCTAssertTrue(store.visibleRows.isEmpty, "Previous results must not accept actions during a new search")
        let pending = store.searchTask
        store.search("ticket")
        await pending?.value
        XCTAssertEqual(store.visibleRows.map(\.id), initialIDs)
        store.search("other")
        store.togglePin(one.id)
        store.search("ticket")
        await store.searchTask?.value
        XCTAssertEqual(store.visibleRows.first?.id, one.id)
        XCTAssertNotNil(store.visibleRows.first?.item.pinnedAt)
        store.search("")
        XCTAssertTrue(store.edit(one, text: "entirely different"))
        store.delete(Set(initialIDs).subtracting([one.id]))
        store.search("ticket")
        await store.searchTask?.value
        XCTAssertTrue(store.visibleRows.isEmpty)
        XCTAssertTrue(store.flush())
    }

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
