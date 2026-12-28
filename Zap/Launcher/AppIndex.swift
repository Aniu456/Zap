import AppKit

struct LaunchableApp: Identifiable, Hashable, Codable, Sendable {
    var id: String { path }
    let name: String
    let bundleName: String?
    let path: String
    let bundleIdentifier: String?

    var url: URL { URL(fileURLWithPath: path) }

    var pinyinNames: [String] {
        let names = Set([name, fileName, bundleName].compactMap { $0 })
        return names.compactMap { name in
            guard name.unicodeScalars.contains(where: { $0.properties.isIdeographic }),
                  let latin = name.applyingTransform(.mandarinToLatin, reverse: false) else { return nil }
            return latin.folding(options: .diacriticInsensitive, locale: nil)
                .filter { !$0.isWhitespace }
        }
    }

    var fileName: String {
        url.deletingPathExtension().lastPathComponent
    }
}

struct RankedApp: Identifiable, Sendable {
    var id: String { app.id }
    let app: LaunchableApp
    let match: FuzzyMatch
}

private struct LauncherSearchIndex: Sendable {
    struct Entry: Sendable {
        let app: LaunchableApp
        let name: FuzzyMatcher.PreparedCandidate
        let aliases: [FuzzyMatcher.PreparedCandidate]
    }

    let entries: [Entry]

    init(apps: [LaunchableApp], savedAliases: [String: [String]]?, previous: LauncherSearchIndex?) {
        let reusable = Dictionary((previous?.entries ?? []).map { ($0.app, $0) }, uniquingKeysWith: { first, _ in first })
        entries = apps.map { app in
            if let entry = reusable[app] { return entry }
            let aliases: [String]
            if let saved = savedAliases?[app.path] {
                aliases = saved
            } else {
                var names = Set(app.pinyinNames)
                names.insert(app.fileName)
                if let bundle = app.bundleName { names.insert(bundle) }
                names.remove(app.name)
                aliases = Array(names)
            }
            return Entry(app: app, name: .init(app.name), aliases: aliases.map(FuzzyMatcher.PreparedCandidate.init))
        }
    }

    var aliasesByPath: [String: [String]] {
        Dictionary(entries.map { ($0.app.path, $0.aliases.map(\.text)) }, uniquingKeysWith: { first, _ in first })
    }

    struct Search: Sendable {
        let query: FuzzyMatcher.PreparedQuery
        let rows: [RankedApp]
        // Catalog order, independent of the score-sorted display rows.
        let candidates: [Int]
        let states: [FuzzyMatcher.PrefixState] // name followed by aliases for each candidate
    }

    func ranked(_ query: FuzzyMatcher.PreparedQuery, extending prefix: Search?) -> Search {
        // A subsequence or substring within the same edit limit must also
        // match its prefix. Reopen the catalog when more typos become legal.
        let prior = prefix?.query.editLimit == query.editLimit ? prefix : nil
        var rows: [RankedApp] = []
        var candidates: [Int] = []
        var states: [FuzzyMatcher.PrefixState] = []
        var offset = 0
        for slot in 0..<(prior?.candidates.count ?? entries.count) {
            guard !Task.isCancelled else { break }
            let index = prior?.candidates[slot] ?? slot
            let entry = entries[index]
            let start = states.count
            let (name, nameState) = entry.name.match(query, extending: prior?.states[offset])
            offset += 1
            states.append(nameState)
            var best = name?.score
            var retry = entry.name.needsWholeNameRetry(after: query)
            for alias in entry.aliases {
                let (match, state) = alias.match(query, extending: prior?.states[offset])
                offset += 1
                states.append(state)
                if let score = match?.score { best = max(best ?? score, score) }
                if alias.needsWholeNameRetry(after: query) { retry = true }
            }
            if let best {
                rows.append(RankedApp(app: entry.app, match: FuzzyMatch(score: best, indices: name?.indices ?? [])))
            } else if !retry {
                states.removeSubrange(start...)
                continue
            }
            candidates.append(index)
        }
        // Stable sorting keeps the catalog's localized alphabetical order for ties.
        rows.sort { $0.match.score > $1.match.score }
        return Search(query: query, rows: rows, candidates: candidates, states: states)
    }

}

@MainActor
final class AppIndex: ObservableObject {
    static let shared = AppIndex()

    @Published private(set) var apps: [LaunchableApp] = []
    private(set) var duplicateNames = Set<String>()
    @Published private(set) var visibleRows: [RankedApp] = []
    private var emptyRows: [RankedApp] = []
    private var preparedIndex: Task<LauncherSearchIndex, Never>?
    private var initialLoad: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private var query = ""
    private var generation = 0
    private var recentResults: [LauncherSearchIndex.Search] = []

    var hasPendingResults: Bool { searchTask != nil || (apps.isEmpty && initialLoad != nil) }

    func waitForResults() async {
        if apps.isEmpty { await initialLoad?.value }
        while let searchTask, !Task.isCancelled { await searchTask.value }
    }
    @Published private(set) var isScanning = false

    private var loadingIcons: [LaunchableApp: Task<NSImage, Never>] = [:]
    private let icons = NSCache<NSString, NSImage>()
    private var needsAliasBackfill = false
    private var lastScan = Date.distantPast
    private let recentKey = "zap.recentApps"
    private var watchers: [DispatchSourceFileSystemObject] = []
    private var rescanWork: DispatchWorkItem?
    private var scanInFlight = false
    private var rescanRequested = false

    init() { icons.countLimit = 128 }

    func start() {
        scanInFlight = true
        isScanning = true
        initialLoad = Task {
            let watch = Task.detached(priority: .utility) { Self.watchInstallLocations() }
            Task { watchers = await watch.value }
            let cached = await Task.detached(priority: .userInitiated) {
                AppIndexStore.supportDirectory().flatMap(AppIndexStore.loadSnapshot)
            }.value
            if let cached {
                needsAliasBackfill = cached.aliasesByPath == nil
                await installCatalog(cached.apps, savedAliases: cached.aliasesByPath)
                isScanning = false
                initialLoad = nil
                scanInFlight = false
                rescan()
            } else {
                await apply(Task.detached(priority: .utility) { await AppScanner.scan(whenIdle: false) }.value)
                initialLoad = nil
                isScanning = false
            }
        }
    }

    /// Opening the launcher must not wait on a directory walk. A quiet rescan
    /// runs only when the cache is missing or old; unchanged results are not published.
    func refreshIfStale() {
        guard !scanInFlight else { return }
        if apps.isEmpty || Date().timeIntervalSince(lastScan) > 120 {
            rescan()
        }
    }

    func search(_ text: String) {
        let next = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard next != query else { return }
        query = next
        refreshResults()
    }

    private func refreshResults() {
        generation &+= 1
        searchTask?.cancel()
        searchTask = nil
        guard !query.isEmpty, let preparedIndex else {
            visibleRows = query.isEmpty ? emptyRows : []
            return
        }
        let prepared = FuzzyMatcher.PreparedQuery(query)
        if let cached = recentResults.first(where: { $0.query.characters == prepared.characters }) {
            visibleRows = cached.rows
            return
        }
        let prefix = recentResults.filter { prepared.characters.starts(with: $0.query.characters) }
            .max { $0.query.characters.count < $1.query.characters.count }
        let version = generation
        searchTask = Task.detached(priority: .userInitiated) { [weak self] in
            let index = await preparedIndex.value
            guard !Task.isCancelled else { return }
            let match = index.ranked(prepared, extending: prefix)
            guard !Task.isCancelled else { return }
            await self?.publish(match, version: version)
        }
    }

    private func publish(_ result: LauncherSearchIndex.Search, version: Int) {
        guard generation == version else { return }
        recentResults.append(result)
        if recentResults.count > 6 { recentResults.removeFirst() }
        searchTask = nil
        visibleRows = result.rows
    }

    func cachedIcon(for app: LaunchableApp) -> NSImage? {
        icons.object(forKey: app.path as NSString)
    }

    func loadIcon(for app: LaunchableApp) async -> NSImage {
        let key = app.path as NSString
        if let cached = icons.object(forKey: key) { return cached }
        if let task = loadingIcons[app] { return await task.value }
        let task = Task.detached(priority: .userInitiated) { NSWorkspace.shared.icon(forFile: app.path) }
        loadingIcons[app] = task
        let image = await task.value
        if !task.isCancelled {
            icons.setObject(image, forKey: key)
            loadingIcons[app] = nil
        }
        return image
    }

    func launch(_ app: LaunchableApp) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        let launched = app
        NSWorkspace.shared.openApplication(at: app.url, configuration: configuration) { _, error in
            let failed = error != nil
            Task { @MainActor in
                if !failed { AppIndex.shared.remember(launched) }
            }
        }
    }

    private func scheduleRescan() {
        rescanWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.scanInFlight { self.rescanRequested = true }
            else { self.rescan() }
        }
        rescanWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    private func rescan() {
        guard !scanInFlight else { return }
        rescanRequested = false
        scanInFlight = true
        let hasCatalog = !apps.isEmpty
        if !hasCatalog { isScanning = true }
        Task {
            let found = await Task.detached(priority: hasCatalog ? .background : .utility) {
                await AppScanner.scan(whenIdle: hasCatalog)
            }.value
            await apply(found)
        }
    }

    private func apply(_ found: [LaunchableApp]) async {
        defer {
            scanInFlight = false
            if rescanRequested { rescan() }
        }
        if isScanning {
            isScanning = false
        }
        lastScan = Date()
        // A failed or empty walk must not replace a list the window is already showing.
        if found.isEmpty && !apps.isEmpty { return }
        if found != apps {
            let retained = Set(found)
            for old in apps where !retained.contains(old) {
                icons.removeObject(forKey: old.path as NSString)
                loadingIcons[old]?.cancel()
                loadingIcons[old] = nil
            }
            await installCatalog(found)
        } else if !needsAliasBackfill { return }
        needsAliasBackfill = false
        guard let preparedIndex else { return }
        await Task.detached(priority: .utility) {
            let index = await preparedIndex.value
            if let directory = AppIndexStore.supportDirectory() {
                AppIndexStore.save(found, aliases: index.aliasesByPath, to: directory)
            }
        }.value
    }

    func installCatalog(_ catalog: [LaunchableApp], savedAliases: [String: [String]]? = nil) async {
        let (sorted, duplicates) = await Task.detached(priority: .userInitiated) {
            let sorted = catalog.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            var seen = Set<String>(), duplicates = Set<String>()
            for app in sorted where !seen.insert(app.name).inserted { duplicates.insert(app.name) }
            return (sorted, duplicates)
        }.value
        let previous = preparedIndex
        preparedIndex = Task.detached(priority: .utility) {
            LauncherSearchIndex(apps: sorted, savedAliases: savedAliases, previous: await previous?.value)
        }
        duplicateNames = duplicates
        recentResults.removeAll()
        apps = sorted
        updateEmptyRows()
        refreshResults()
    }

    private nonisolated static func watchInstallLocations() -> [DispatchSourceFileSystemObject] {
        var watchers: [DispatchSourceFileSystemObject] = []
        for root in AppScanner.rootURLs() {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                continue
            }
            let fd = Darwin.open(root.path, O_EVTONLY)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .rename, .delete, .link],
                queue: DispatchQueue.global(qos: .utility)
            )
            source.setEventHandler {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        AppIndex.shared.scheduleRescan()
                    }
                }
            }
            source.setCancelHandler {
                Darwin.close(fd)
            }
            source.resume()
            watchers.append(source)
        }
        return watchers
    }

    private func updateEmptyRows() {
        let recent = UserDefaults.standard.stringArray(forKey: recentKey) ?? []
        let paths = Set(recent)
        let byPath = Dictionary(apps.filter { paths.contains($0.path) }.map { ($0.path, $0) },
                                uniquingKeysWith: { first, _ in first })
        let ordered = recent.compactMap { byPath[$0] } + apps.filter { !paths.contains($0.path) }
        emptyRows = ordered.map { RankedApp(app: $0, match: FuzzyMatch(score: 0, indices: [])) }
    }

    private func remember(_ app: LaunchableApp) {
        var recent = UserDefaults.standard.stringArray(forKey: recentKey) ?? []
        if recent.first == app.path { return }
        recent.removeAll { $0 == app.path }
        recent.insert(app.path, at: 0)
        if recent.count > 12 {
            recent = Array(recent.prefix(12))
        }
        UserDefaults.standard.set(recent, forKey: recentKey)
        updateEmptyRows()
        if query.isEmpty { visibleRows = emptyRows }
    }
}

enum AppScanner {
    /// Directories that receive app installs. The index watches these so the
    /// launcher can refresh without scanning on every open.
    static func rootURLs() -> [URL] {
        let fileManager = FileManager.default
        var roots: [URL] = []
        roots.append(contentsOf: fileManager.urls(for: .applicationDirectory, in: .localDomainMask))
        roots.append(contentsOf: fileManager.urls(for: .applicationDirectory, in: .userDomainMask))
        roots.append(contentsOf: fileManager.urls(for: .applicationDirectory, in: .systemDomainMask))
        roots.append(URL(fileURLWithPath: "/Applications", isDirectory: true))
        roots.append(URL(fileURLWithPath: "/Applications/Utilities", isDirectory: true))
        roots.append(URL(fileURLWithPath: "/System/Applications", isDirectory: true))
        roots.append(URL(fileURLWithPath: "/System/Applications/Utilities", isDirectory: true))
        var seen = Set<String>()
        return roots.filter { seen.insert($0.resolvingSymlinksInPath().path).inserted }
    }

    static func scan(whenIdle: Bool) async -> [LaunchableApp] {
        // Only maintenance can wait for input to stop. Without a catalog the
        // user's query and any queued Return are waiting on this very scan.
        if whenIdle { await InteractionActivity.waitForQuiet() }
        // Read independent bundle metadata in a bounded number of background tasks.
        let urls = applicationCandidates()
        let chunkSize = max(1, (urls.count + 3) / 4)
        var apps = await withTaskGroup(of: [LaunchableApp].self) { group in
            for start in stride(from: 0, to: urls.count, by: chunkSize) {
                let chunk = urls[start..<min(start + chunkSize, urls.count)]
                group.addTask {
                    var found: [LaunchableApp] = []
                    for (offset, url) in chunk.enumerated() {
                        if whenIdle && offset.isMultiple(of: 8) { await InteractionActivity.waitForQuiet() }
                        if let app = makeApp(url: url) { found.append(app) }
                    }
                    return found
                }
            }
            var results: [LaunchableApp] = []
            for await batch in group { results.append(contentsOf: batch) }
            return results
        }
        apps.sort {
            let comparison = $0.name.localizedStandardCompare($1.name)
            return comparison == .orderedSame ? $0.path < $1.path : comparison == .orderedAscending
        }
        return apps
    }

    private static func applicationCandidates() -> [URL] {
        let fileManager = FileManager.default
        var roots = rootURLs()
        roots.append(URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"))

        var seen = Set<String>()
        let rootPaths = Set(roots.map(\.path))
        var candidates: [URL] = []
        for root in roots {
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: root.path, isDirectory: &isDirectory) else { continue }
            if root.pathExtension.lowercased() == "app" {
                if let url = applicationURL(root, seen: &seen) {
                    candidates.append(url)
                }
                continue
            }
            guard isDirectory.boolValue else { continue }
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
            var pending = [(root, 1)]
            while let (directory, depth) = pending.popLast() {
                guard let entries = try? fileManager.contentsOfDirectory(
                    at: directory, includingPropertiesForKeys: [], options: .skipsHiddenFiles
                ) else { continue }
                // Package classification may initialize Launch Services. Only ask for
                // folders with a candidate app or another directory worth visiting.
                let children = entries.filter { url in
                    if url.pathExtension.lowercased() == "app" { return true }
                    guard depth < 5, !rootPaths.contains(url.path),
                          let values = try? url.resourceValues(forKeys: keys) else { return false }
                    return values.isDirectory == true && values.isSymbolicLink != true
                }
                guard !children.isEmpty else { continue }
                if depth > 1,
                   (try? directory.resourceValues(forKeys: [.isPackageKey]))?.isPackage != false {
                    continue
                }
                for url in children {
                    if url.pathExtension.lowercased() == "app" {
                        if let candidate = applicationURL(url, seen: &seen) {
                            candidates.append(candidate)
                        }
                    } else {
                        pending.append((url, depth + 1))
                    }
                }
            }
        }
        return candidates
    }

    private static func applicationURL(_ url: URL, seen: inout Set<String>) -> URL? {
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        let path = resolved.path
        if path.range(of: ".app/", options: .caseInsensitive) != nil { return nil }
        guard seen.insert(path).inserted else { return nil }
        return resolved
    }

    static func makeApp(url resolved: URL) -> LaunchableApp? {
        let fallback = resolved.deletingPathExtension().lastPathComponent
        let bundle = Bundle(url: resolved)
        let localized = bundle?.localizedInfoDictionary
        let info = bundle?.infoDictionary
        let name = string(localized?["CFBundleDisplayName"])
            ?? string(info?["CFBundleDisplayName"])
            ?? string(localized?["CFBundleName"])
            ?? string(info?["CFBundleName"])
            ?? fallback
        guard !name.isEmpty else { return nil }
        return LaunchableApp(
            name: name,
            bundleName: string(info?["CFBundleName"]),
            path: resolved.path,
            bundleIdentifier: bundle?.bundleIdentifier
        )
    }

    private static func string(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
