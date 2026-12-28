import XCTest
@testable import Zap

@MainActor
final class LauncherIndexPerformanceTests: XCTestCase {
    private func catalog(_ count: Int) -> [LaunchableApp] {
        let names = ["Mail Composer", "Xcode Studio", "项目笔记", "设计工具", "Calendar Pro", "Text Editor"]
        return (0..<count).map { id in
            let title = names[id % names.count]
            return LaunchableApp(name: "\(title) \(id)", bundleName: "Bundle \(id)",
                path: "/Synthetic/Utility \(id).app", bundleIdentifier: "fixture.\(id)")
        }
    }

    private func aliases(for apps: [LaunchableApp]) -> [String: Set<String>] {
        Dictionary(uniqueKeysWithValues: apps.map { app in
            var names = Set(app.pinyinNames + [app.fileName])
            if let bundle = app.bundleName { names.insert(bundle) }
            names.remove(app.name)
            return (app.path, names)
        })
    }

    private func reference(_ apps: [LaunchableApp], _ query: String,
                           aliases: [String: Set<String>]? = nil) -> [RankedApp] {
        let names = aliases ?? self.aliases(for: apps)
        let prepared = FuzzyMatcher.PreparedQuery(query)
        let results: [RankedApp] = apps.compactMap { app in
            let name = FuzzyMatcher.match(query: prepared, candidate: app.name)
            let scores = names[app.path]?.compactMap { FuzzyMatcher.match(query: prepared, candidate: $0)?.score } ?? []
            guard let best = (scores + [name?.score].compactMap { $0 }).max() else { return nil }
            return RankedApp(app: app, match: FuzzyMatch(score: best, indices: name?.indices ?? []))
        }
        return results.sorted {
            if $0.match.score != $1.match.score { return $0.match.score > $1.match.score }
            return $0.app.name.localizedStandardCompare($1.app.name) == .orderedAscending
        }
    }

    func testQueriesMatchReferenceAndCacheFollowsCatalog() async {
        let index = AppIndex()
        let apps = catalog(100)
        await index.installCatalog(apps)
        for query in ["x", "xc", "xco", "xcod", "xcode", "xc", "xoc", "Xocde", "项", "项目", "x", "xi", "xia", "xiangmu", "Bundle", "Bundlex1", "Utility 3", "xyz", "项目"] {
            index.search(query)
            await index.waitForResults()
            let expected = reference(apps, query)
            XCTAssertEqual(index.visibleRows.map(\.id), expected.map(\.id), query)
            XCTAssertEqual(index.visibleRows.map(\.match), expected.map(\.match), query)
        }
        let remaining = Array(apps.prefix(1))
        await index.installCatalog(remaining)
        await index.waitForResults()
        XCTAssertTrue(index.visibleRows.isEmpty)
        index.search("")
        XCTAssertEqual(index.visibleRows.map(\.app), remaining)
    }

    func testThirdCharacterAddsCandidatesExcludedByThePrefix() async {
        let exact = LaunchableApp(name: "Xcode", bundleName: nil,
                                  path: "/Fixture/Xcode.app", bundleIdentifier: nil)
        let typo = LaunchableApp(name: "XO Notes", bundleName: nil,
                                 path: "/Fixture/XO Notes.app", bundleIdentifier: nil)
        let index = AppIndex()
        await index.installCatalog([exact, typo])

        index.search("x")
        await index.waitForResults()
        XCTAssertEqual(Set(index.visibleRows.map(\.id)), [exact.id, typo.id])
        index.search("xc")
        await index.waitForResults()
        XCTAssertEqual(index.visibleRows.map(\.id), [exact.id])
        index.search("xco")
        await index.waitForResults()
        XCTAssertEqual(index.visibleRows.map(\.id), [exact.id, typo.id])
        XCTAssertEqual(index.visibleRows.map(\.match.indices), [[0, 1, 2], []])
    }

    func testPrefixPruningKeepsRecoverableNamesAndReopensAtTwoEdits() async {
        let apps = ["abc", "abcdefgh", "Unrelated"].map {
            LaunchableApp(name: $0, bundleName: nil, path: "/Fixture/\($0).app", bundleIdentifier: nil)
        }
        let index = AppIndex()
        await index.installCatalog(apps)
        for query in ["zab", "zabc", "xycdefg", "xycdefgh"] {
            index.search(query)
            await index.waitForResults()
            let expected = reference(apps, query)
            XCTAssertEqual(index.visibleRows.map(\.id), expected.map(\.id), query)
            XCTAssertEqual(index.visibleRows.map(\.match), expected.map(\.match), query)
        }
    }

    func testSavedAliasesRoundTripAndLegacySnapshotFallback() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let apps = catalog(5)
        let aliases = [apps[0].path: ["persisted-alias"]]
        AppIndexStore.save(apps, aliases: aliases, to: directory)
        let snapshot = try XCTUnwrap(AppIndexStore.loadSnapshot(from: directory))
        XCTAssertEqual(snapshot.aliasesByPath, aliases)
        let index = AppIndex()
        await index.installCatalog(snapshot.apps, savedAliases: snapshot.aliasesByPath)
        index.search("persisted-alias")
        await index.waitForResults()
        XCTAssertEqual(index.visibleRows.map(\.app), [apps[0]])
        AppIndexStore.save(apps, to: directory)
        let legacy = try XCTUnwrap(AppIndexStore.loadSnapshot(from: directory))
        XCTAssertNil(legacy.aliasesByPath)
        let restored = AppIndex()
        await restored.installCatalog(legacy.apps, savedAliases: legacy.aliasesByPath)
        restored.search("xiangmu")
        await restored.waitForResults()
        XCTAssertEqual(restored.visibleRows.first?.app, apps[2])
    }

    func testKeyboardInputWaitsForLatestQueryAndDismissCancelsLaunch() async {
        let index = AppIndex()
        await index.installCatalog(catalog(500))
        var opened: [LaunchableApp] = []
        let launched = expectation(description: "Return launches second row of newest query")
        let palette = PaletteController(launcher: index) { app in opened.append(app); launched.fulfill() }
        palette.query = "Calendar"
        palette.commitSelection()
        palette.query = "项目"
        palette.moveSelection(1)
        palette.commitSelection()
        let expected = reference(index.apps, "项目")[1].app
        await fulfillment(of: [launched], timeout: 5)
        XCTAssertEqual(opened, [expected])
        palette.query = "Studio"
        palette.commitSelection()
        palette.hide()
        await index.waitForResults()
        await Task.yield()
        XCTAssertEqual(opened, [expected])
    }

    func testRapidTypingReleaseTimings() async {
        for count in [100, 500, 1000] {
            let index = AppIndex()
            let apps = catalog(count)
            let names = aliases(for: apps)
            let start = ProcessInfo.processInfo.systemUptime
            await index.installCatalog(apps, savedAliases: names.mapValues(Array.init))
            let available = (ProcessInfo.processInfo.systemUptime - start) * 1000
            XCTAssertEqual(index.visibleRows.count, count)
            var baseline = [Double]()
            var dispatch = [Double](), finalResult = [Double]()
            for suffix in 0..<20 {
                let word = ["Xocde", "xiangmu", "项目"][suffix % 3] + String(suffix)
                for length in 1...word.count {
                    let query = String(word.prefix(length))
                    let start = ProcessInfo.processInfo.systemUptime
                    index.search(query)
                    dispatch.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
                    if length == word.count {
                        await index.waitForResults()
                        finalResult.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
                    }
                }
                let baselineStart = ProcessInfo.processInfo.systemUptime
                let expected = reference(apps, word, aliases: names)
                baseline.append((ProcessInfo.processInfo.systemUptime - baselineStart) * 1000)
                XCTAssertEqual(index.visibleRows.map(\.id), expected.map(\.id))
            }
            baseline.sort()
            dispatch.sort()
            finalResult.sort()
            print("Launcher \(count) apps (ms): catalog list \(available), reference final query P95 \(baseline[18]), dispatch P95 \(dispatch[(dispatch.count * 95 - 1) / 100]), final results P95 \(finalResult[18])")
        }
    }
}
