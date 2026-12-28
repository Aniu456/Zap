import AppKit
import CryptoKit
import ImageIO
import Vision
import CoreImage

struct RankedClip: Identifiable {
    var id: UUID { item.id }
    let item: ClipboardItem
    let match: FuzzyMatch
}

private final class ClipboardSearchText {
    let text: String
    let originalText: String?
    let kind: ClipboardItem.Kind
    let longCandidate: FuzzyMatcher.LongCandidate?

    init(_ item: ClipboardItem) {
        originalText = item.text
        kind = item.kind
        text = item.searchableText
        // Short titles are cheaper to scan directly.
        longCandidate = text.utf8.count >= 256 ? FuzzyMatcher.LongCandidate(text) : nil
    }

    func match(_ query: FuzzyMatcher.PreparedQuery) -> FuzzyMatch? {
        if let longCandidate { return longCandidate.match(query) }
        return FuzzyMatcher.match(query: query, candidate: text)
    }
}

@MainActor
final class ClipboardStore: ObservableObject {
    static let shared = ClipboardStore()

    @Published private(set) var items: [ClipboardItem] = [] {
        didSet {
            cachedRanking = nil
            recentSearches.removeAll()
            if !searchQuery.isEmpty { updateSearch(from: oldValue) }
        }
    }

    private(set) var pasteboardItemID: UUID?
    private var indexingImages = false
    private var failedOCRFiles = Set<String>()
    private let recognizedImages: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 64
        cache.totalCostLimit = 1024 * 1024
        return cache
    }()
    private let pasteboard: NSPasteboard
    private let recognizeImage: @Sendable (URL) async -> String?
    private var selectedChangeCount: Int?
    private var sources: [String: (name: String, icon: NSImage)] = [:]

    private var loadingSources: [String: Task<(String, NSImage)?, Never>] = [:]

    func cachedSourceApp(_ bundleID: String) -> (name: String, icon: NSImage)? {
        sources[bundleID]
    }

    func sourceApp(_ bundleID: String) async -> (name: String, icon: NSImage)? {
        if let source = sources[bundleID] { return source }
        if let pending = loadingSources[bundleID] { return await pending.value }
        let task = Task.detached(priority: .utility) { () -> (String, NSImage)? in
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
            return (url.deletingPathExtension().lastPathComponent, NSWorkspace.shared.icon(forFile: url.path))
        }
        loadingSources[bundleID] = task
        let source = await task.value
        sources[bundleID] = source
        loadingSources[bundleID] = nil
        return source
    }

    func clearPasteboardSelection() { pasteboardItemID = nil }

    private var cachedRanking: (query: String, rows: [RankedClip])?
    private let persistence = ClipboardPersistence()

    private var directory: URL?
    private var ignoredChangeCounts: Set<Int> = []
    private let thumbnails = NSCache<NSString, NSImage>()
    private(set) var isApplyingPasteboard = false
    /// Kept alive while their items are on the pasteboard.
    private var pasteProviders: [PasteDataProvider] = []

    init(directory: URL? = nil, pasteboard: NSPasteboard = .general,
         recognizeImage: @escaping @Sendable (URL) async -> String? = { await ClipboardStore.recognizeText(at: $0) }) {
        self.pasteboard = pasteboard
        self.directory = directory
        self.recognizeImage = recognizeImage
        thumbnails.countLimit = 200
        thumbnails.totalCostLimit = 8 * 1024 * 1024
    }

    /// Store rooted at `directory`, for tests. The app uses `shared`.
    convenience init(testingDirectory directory: URL) {
        self.init(directory: directory)
    }

    /// Sum of each item's `byteCount`. Not a directory walk, and not the thumbnail cache.
    var totalByteCount: Int {
        ClipboardHistory.totalBytes(items)
    }

    var limitWarning: ClipboardLimitWarning? {
        ClipboardHistory.limitWarning(for: items)
    }

    var usageLine: String {
        DiskUsageFormat.historyLine(bytes: totalByteCount, count: items.count)
    }

    func load() {
        discardPasteFiles(includingStale: true)
        do {
            let directory = try directory ?? Self.prepareDirectories()
            load(from: directory)
        } catch {
            items = []
        }
    }

    /// Reads persisted history and saves any changes needed to enforce its limits.
    func load(from directory: URL) {
        guard persistence.flush() else { return }
        self.directory = directory
        installHistory(Self.readHistory(in: directory))
    }

    private var pendingInput: Task<Void, Never>?
    private var inputVersion = 0

    func enqueueInput(_ operation: @escaping @MainActor () async -> Void) {
        inputVersion &+= 1
        let version = inputVersion
        let previous = pendingInput
        pendingInput = Task {
            await previous?.value
            await operation()
            if version == inputVersion { pendingInput = nil }
        }
    }

    var pendingWork: Task<Void, Never>? { pendingInput }

    func startLoading() {
        let staleBefore = Date()
        enqueueInput {
            let root = self.directory
            let loaded = await Task.detached(priority: .utility) {
                guard let directory = try? root ?? Self.prepareDirectories() else { return nil as (URL, HistoryUpdate)? }
                return (directory, Self.readHistory(in: directory))
            }.value
            guard let (directory, history) = loaded else { return }
            self.directory = directory
            self.installHistory(history, flushEvictions: false)
            Task {
                await InteractionActivity.waitForQuiet()
                await Task.detached(priority: .background) { Self.removeStalePasteFiles(before: staleBefore) }.value
            }
        }
    }

    private nonisolated static func readHistory(in directory: URL) -> HistoryUpdate {
        do {
            let decoded = try ClipboardHistoryDatabase.read(in: directory)
            removeOrphanedImages(in: directory, referencedBy: decoded)
            return ClipboardHistory.applyingLimits(decoded)
        } catch {
            return HistoryUpdate(items: [], removed: [])
        }
    }

    private func installHistory(_ update: HistoryUpdate, flushEvictions: Bool = true) {
        items = update.items
        indexImages()
        guard !update.removed.isEmpty else { return }
        deleteFiles(for: update.removed)
        save()
        if flushEvictions { _ = flush() }
    }

    private nonisolated static func removeOrphanedImages(in directory: URL, referencedBy history: [ClipboardItem]) {
        let images = directory.appendingPathComponent("images", isDirectory: true)
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        guard (try? images.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
              let files = try? FileManager.default.contentsOfDirectory(
                at: images, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles
              ) else { return }
        let retained = Set(history.compactMap { $0.imageFilename?.lowercased() })
        for file in files {
            let name = file.lastPathComponent
            guard file.pathExtension == "png",
                  UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil,
                  !retained.contains(name.lowercased()),
                  let values = try? file.resourceValues(forKeys: keys),
                  values.isRegularFile == true, values.isSymbolicLink == false else { continue }
            do {
                try FileManager.default.removeItem(at: file)
            } catch {
                NSLog("Zap orphan image cleanup failed: %@", error.localizedDescription)
            }
        }
    }

    func save() {
        guard let directory = directory ?? (try? Self.prepareDirectories()) else { return }
        self.directory = directory
        persistence.schedule(items: items, directory: directory)
    }

    /// Drain queued writes before the process exits.
    @discardableResult
    func flush() -> Bool {
        persistence.flush()
    }

    func recordText(_ text: String, source: String? = nil, changeCount: Int? = nil) {
        guard ClipboardPolicy.acceptsText(text) else { return }
        let item = ClipboardItem(
            id: UUID(),
            kind: .text,
            text: text,
            imageFilename: nil,
            contentHash: Self.fingerprint(Data(text.utf8)),
            createdAt: Date(),
            byteCount: text.utf8.count, sourceBundleID: source
        )
        apply(item, changeCount: changeCount)
    }

    private var pinCopy: Task<Void, Never>?

    func copyPin(_ image: CGImage) {
        let originalCount = pasteboard.changeCount
        pinCopy?.cancel()
        pinCopy = PendingFileOperations.shared.start { [self] in
            guard let data = try? await CaptureRenderer.exportPNG(image), !Task.isCancelled,
                  pasteboard.changeCount == originalCount else { return }
            publishCapturedPNG(data, caption: L10n.captureCaption)
        }
    }

    /// Puts a capture on the system pasteboard and into history.
    /// Returns false when the PNG is outside the history size limit; the pasteboard write still happens.
    @discardableResult
    func publishCapturedPNG(_ data: Data, caption: String) -> Bool {
        guard writePNG(data, id: nil) else { return false }
        guard ClipboardPolicy.acceptsImageByteCount(data.count) else { return false }
        let count = pasteboard.changeCount
        enqueueInput {
            await self.ingestPNG(data, caption: caption, source: Bundle.main.bundleIdentifier, changeCount: count)
        }
        return true
    }

    func ingestPNG(_ data: Data, caption: String?, source: String? = nil, changeCount: Int? = nil) async {
        guard ClipboardPolicy.acceptsImageByteCount(data.count),
              let directory = directory ?? (try? Self.prepareDirectories()) else { return }
        self.directory = directory
        let hash = await Task.detached(priority: .utility) { Self.fingerprint(data) }.value
        var filename: String?
        if !items.contains(where: { $0.kind == .image && $0.contentHash == hash }) {
            let name = UUID().uuidString + ".png"
            let url = directory.appendingPathComponent("images").appendingPathComponent(name)
            do {
                try await Task.detached(priority: .utility) { try data.write(to: url, options: .atomic) }.value
            } catch { return }
            filename = name
        }
        let item = ClipboardItem(id: UUID(), kind: .image, text: caption, imageFilename: filename,
                                 contentHash: hash, createdAt: Date(), byteCount: data.count, sourceBundleID: source)
        apply(item, changeCount: changeCount)
    }

    func removeAll() {
        if pendingInput != nil {
            enqueueInput { self.clearHistory() }
        } else {
            clearHistory()
        }
    }

    private func clearHistory() {
        let removed = items
        clearPasteboardSelection()
        items = []
        deleteFiles(for: removed)
        save()
    }

    func delete(_ ids: Set<UUID>) {
        let removed = items.filter { ids.contains($0.id) }
        guard !removed.isEmpty else { return }
        if let pasteboardItemID, ids.contains(pasteboardItemID) { clearPasteboardSelection() }
        items.removeAll { ids.contains($0.id) }
        deleteFiles(for: removed)
        save()
    }

    func togglePin(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        if items[index].pinnedAt == nil {
            items[index].pinnedAt = Date()
        } else {
            items[index].pinnedAt = nil
        }
        save()
    }

    private static func makeSearchCache() -> NSCache<NSUUID, ClipboardSearchText> {
        let cache = NSCache<NSUUID, ClipboardSearchText>()
        cache.countLimit = 256
        cache.totalCostLimit = 12 * 1024 * 1024
        return cache
    }

    private var searchTexts: NSCache<NSUUID, ClipboardSearchText>?

    private func searchCache() -> NSCache<NSUUID, ClipboardSearchText> {
        if let searchTexts { return searchTexts }
        let cache = Self.makeSearchCache()
        searchTexts = cache
        return cache
    }

    private var searchQuery = ""
    private var recentSearches: [(query: String, rows: [RankedClip])] = []
    private(set) var searchTask: Task<Void, Never>?
    private var searchWorker: Task<[RankedClip], Never>?
    private var searchVersion = 0
    private var historyVersion = 0
    @Published private var searchRows: [RankedClip]?
    @Published private(set) var isReplacingResults = false

    /// Keep the mounted list and preview until the next result is ready. Only
    /// visibleRows may be used for selection, deletion or paste.
    var displayRows: [RankedClip] {
        searchRows ?? ranked(matching: "")
    }

    var visibleRows: [RankedClip] {
        isReplacingResults ? [] : displayRows
    }

    func search(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != searchQuery else { return }
        searchWorker?.cancel()
        searchWorker = nil
        searchTask?.cancel()
        searchTask = nil
        searchQuery = trimmed
        let cached = recentSearches.first(where: { $0.query == trimmed })
        if !trimmed.isEmpty, cached == nil {
            if !isReplacingResults { isReplacingResults = true }
            startSearch(changed: items)
        } else {
            searchRows = cached?.rows
            if isReplacingResults { isReplacingResults = false }
        }
    }

    private func updateSearch(from oldItems: [ClipboardItem]) {
        historyVersion &+= 1
        let previous = Dictionary(oldItems.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let changed = items.filter { item in
            guard let old = previous[item.id] else { return true }
            return old.kind != item.kind || old.text != item.text || old.recognizedText != item.recognizedText
        }
        if !isReplacingResults, let rows = searchRows {
            let invalidated = Set(changed.map(\.id))
            searchRows = currentRows(from: rows.filter { !invalidated.contains($0.id) })
        }
        if !changed.isEmpty { startSearch(changed: changed) }
    }

    private func startSearch(changed: [ClipboardItem]) {
        searchVersion &+= 1
        let version = searchVersion
        let previous = searchWorker
        let fullSearch = isReplacingResults && previous == nil
        let history = historyVersion
        let baseline = isReplacingResults ? [] : (searchRows ?? [])
        let worker = Task.detached(priority: .userInitiated) { [query = searchQuery, cache = searchCache()] in
            let prior = await previous?.value ?? baseline
            guard !Task.isCancelled else { return [] as [RankedClip] }
            let matches = Self.matchingRows(changed, matching: query, cache: cache)
            if fullSearch { return matches.sorted(by: Self.precedes) }
            if prior.isEmpty { return matches }
            let changedIDs = Set(changed.map(\.id))
            return prior.filter { !changedIDs.contains($0.id) } + matches
        }
        searchWorker = worker
        searchTask = Task { [weak self] in
            let rows = await worker.value
            guard let self, !Task.isCancelled, version == searchVersion else { return }
            // Only incremental updates or a concurrent history change need a
            // second pass to merge the latest contents, pin order and deletions.
            let current = fullSearch && history == historyVersion ? rows : currentRows(from: rows)
            searchRows = current
            if isReplacingResults { isReplacingResults = false }
            if searchQuery.utf8.count <= 128 {
                recentSearches.append((searchQuery, current))
                if recentSearches.count > 6 { recentSearches.removeFirst() }
            }
            searchWorker = nil
            searchTask = nil
        }
    }

    private func currentRows(from rows: [RankedClip]) -> [RankedClip] {
        let matches = Dictionary(rows.map { ($0.id, $0.match) }, uniquingKeysWith: { first, _ in first })
        return items.compactMap { item in
            matches[item.id].map { RankedClip(item: item, match: $0) }
        }.sorted(by: Self.precedes)
    }

    func ranked(matching query: String) -> [RankedClip] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cachedRanking, cachedRanking.query == trimmed { return cachedRanking.rows }
        let rows: [RankedClip]
        if trimmed.isEmpty {
            rows = ClipboardHistory.sortedForDisplay(items).map {
                RankedClip(item: $0, match: FuzzyMatch(score: 0, indices: []))
            }
        } else {
            rows = Self.matchingRows(items, matching: trimmed, cache: searchCache()).sorted(by: Self.precedes)
        }
        cachedRanking = (trimmed, rows)
        return rows
    }

    private nonisolated static func matchingRows(_ items: [ClipboardItem], matching trimmed: String,
                                                 cache: NSCache<NSUUID, ClipboardSearchText>) -> [RankedClip] {
        let query = FuzzyMatcher.PreparedQuery(trimmed)
        return items.compactMap { item in
            guard !Task.isCancelled else { return nil }
            let key = item.id as NSUUID
            let candidate: ClipboardSearchText
            if let cached = cache.object(forKey: key), cached.kind == item.kind, cached.originalText == item.text {
                candidate = cached
            } else {
                candidate = ClipboardSearchText(item)
                cache.setObject(candidate, forKey: key, cost: candidate.longCandidate?.estimatedCost ?? candidate.text.utf8.count)
            }
            let match = candidate.match(query)
            let ocrHit = match == nil && item.matchesRecognizedText(trimmed)
            guard let match = match ?? (ocrHit ? FuzzyMatch(score: 1, indices: []) : nil) else { return nil }
            return RankedClip(item: item, match: match)
        }
    }

    private nonisolated static func precedes(_ lhs: RankedClip, _ rhs: RankedClip) -> Bool {
        if lhs.match.score != rhs.match.score { return lhs.match.score > rhs.match.score }
        if (lhs.item.pinnedAt != nil) != (rhs.item.pinnedAt != nil) { return lhs.item.pinnedAt != nil }
        return lhs.item.createdAt > rhs.item.createdAt
    }

    nonisolated static func decodePreview(url: URL, pixels: Int) async -> CGImage? {
        guard !Task.isCancelled, pixels > 0 else { return nil }
        return await ClipboardPreviewCache.shared.image(url: url, pixels: pixels)
    }

    /// List rows decode on a worker; completing one icon only refreshes that row's icon.
    func loadThumbnail(for item: ClipboardItem, pointSize: CGFloat = 32, scale: CGFloat) async -> NSImage? {
        guard item.kind == .image, let name = item.imageFilename, let directory,
              pointSize.isFinite, pointSize > 0, scale.isFinite, scale > 0 else { return nil }
        let pixels = Int(min(1280, ceil(pointSize * scale)))
        let key = "\(name):\(pixels)" as NSString
        if let cached = thumbnails.object(forKey: key) { return cached }
        let url = directory.appendingPathComponent("images").appendingPathComponent(name)
        let bitmap = await Self.decodePreview(url: url, pixels: pixels)
        guard !Task.isCancelled, let bitmap else { return nil }
        let image = NSImage(size: NSSize(width: bitmap.width, height: bitmap.height))
        image.addRepresentation(NSBitmapImageRep(cgImage: bitmap))
        thumbnails.setObject(image, forKey: key, cost: bitmap.bytesPerRow * bitmap.height)
        return image
    }

    private func writePNG(_ data: Data, id: UUID?) -> Bool {
        discardPasteFiles()
        let item = NSPasteboardItem()
        item.setData(data, forType: .png)
        let provider = PasteDataProvider(payload: [.png: data], onRead: {})
        item.setDataProvider(provider, forTypes: [.tiff])
        pasteProviders = [provider]
        return writePasteboard(id: id) { $0.writeObjects([item]) }
    }

    @discardableResult
    func placeOnPasteboard(_ item: ClipboardItem) async -> Bool {
        guard !Task.isCancelled else { return false }
        switch item.kind {
        case .text:
            guard let text = item.text else { return false }
            discardPasteFiles()
            return writePasteboard(id: item.id) { $0.setString(text, forType: .string) }
        case .image:
            let count = pasteboard.changeCount
            guard let url = imageURL(for: item) else { return false }
            let data = await Task.detached(priority: .userInitiated) { try? Data(contentsOf: url) }.value
            guard !Task.isCancelled, pasteboard.changeCount == count, let data,
                  items.contains(where: { $0.id == item.id && $0.imageFilename == item.imageFilename }) else { return false }
            return writePNG(data, id: item.id)
        }
    }

    /// Writes one paste step. Data is handed out lazily so `onRead` fires the moment the target app
    /// actually reads it, which lets a multi-step paste move on without a fixed pause.
    @discardableResult
    func placeStepOnPasteboard(_ step: ClipboardItem.PasteStep, canPublish: () -> Bool = { true },
                              onRead: @escaping () -> Void = {}) async -> Bool {
        var payloads: [[NSPasteboard.PasteboardType: Data]] = []
        switch step {
        case .text(let text):
            payloads = [[.string: Data(text.utf8)]]
        case .images(let items):
            if pasteFolder == nil { beginPasteBatch() }
            let folder = pasteFolder
            let count = pasteboard.changeCount
            let inputs = items.compactMap(imageURL(for:))
            let firstNumber = pasteImageCount + 1
            pasteImageCount += inputs.count
            payloads = await Task.detached(priority: .userInitiated) {
                inputs.enumerated().compactMap { index, source in
                    guard let png = try? Data(contentsOf: source) else { return nil }
                    var payload: [NSPasteboard.PasteboardType: Data] = [.png: png]
                    if let folder {
                        let name = String(format: "image-%04d.png", firstNumber + index)
                        let url = folder.appendingPathComponent(name)
                        if (try? png.write(to: url)) != nil { payload[.fileURL] = Data(url.absoluteString.utf8) }
                    }
                    return payload
                }
            }.value
            guard count == pasteboard.changeCount, pasteFolder == folder else { return false }
        }
        guard !Task.isCancelled, canPublish() else { return false }
        guard !payloads.isEmpty else { return false }
        // Report once, after the target has read every item, so the next step never clears data still being pasted.
        var unread = payloads.count
        let providers = payloads.map { PasteDataProvider(payload: $0) {
            unread -= 1
            if unread == 0 { onRead() }
        } }
        pasteProviders = providers
        return writePasteboard(id: nil) { board in
            let items = providers.map { provider -> NSPasteboardItem in
                let item = NSPasteboardItem()
                item.setDataProvider(provider, forTypes: provider.types)
                return item
            }
            return board.writeObjects(items)
        }
    }

    private var pasteFolder: URL?
    private var pasteImageCount = 0

    /// Starts one batch of pasted image files. Names keep counting across the batch's steps,
    /// so inputs that dedupe attachments by file name never see the same name twice.
    func beginPasteBatch() {
        discardPasteFiles()
        let folder = Self.pasteRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        pasteFolder = (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil ? folder : nil
        pasteImageCount = 0
    }

    /// Pasted image files are only needed while their batch is on the clipboard. Called when the clipboard
    /// moves on (another paste from here, or a new copy anywhere), at launch, and at quit.
    func discardPasteFiles(includingStale: Bool = false) {
        pasteProviders.removeAll()
        if includingStale {
            try? FileManager.default.removeItem(at: Self.pasteRoot)
        } else if let folder = pasteFolder {
            let retired = Self.pasteRoot.deletingLastPathComponent()
                .appendingPathComponent(Self.retiredPastePrefix + folder.lastPathComponent)
            do {
                // Retire the old paths immediately. Directory traversal and unlinking
                // can run later, independent of a new clipboard batch.
                try FileManager.default.moveItem(at: Self.pasteRoot, to: retired)
                Task.detached(priority: .background) { try? FileManager.default.removeItem(at: retired) }
            } catch CocoaError.fileNoSuchFile {
            } catch {
                try? FileManager.default.removeItem(at: Self.pasteRoot)
            }
        }
        pasteFolder = nil
        pasteImageCount = 0
    }

    nonisolated static var pasteRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ZapPaste", isDirectory: true)
    }

    private nonisolated static let retiredPastePrefix = "ZapPaste-retired-"

    private nonisolated static func removeStalePasteFiles(before cutoff: Date) {
        let keys: [URLResourceKey] = [.creationDateKey]
        let batches = (try? FileManager.default.contentsOfDirectory(at: pasteRoot, includingPropertiesForKeys: keys)) ?? []
        let temporary = pasteRoot.deletingLastPathComponent()
        let retired = (try? FileManager.default.contentsOfDirectory(at: temporary, includingPropertiesForKeys: keys)) ?? []
        for file in batches + retired.filter({ $0.lastPathComponent.hasPrefix(retiredPastePrefix) }) {
            if let created = try? file.resourceValues(forKeys: Set(keys)).creationDate, created < cutoff {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    func placeTextOnPasteboard(_ text: String) -> Bool {
        discardPasteFiles()
        return writePasteboard(id: nil) { $0.setString(text, forType: .string) }
    }

    private func writePasteboard(id: UUID?, write: (NSPasteboard) -> Bool) -> Bool {
        let board = pasteboard
        isApplyingPasteboard = true
        defer { isApplyingPasteboard = false }
        board.clearContents()
        let wrote = write(board)
        ignoredChangeCounts = [board.changeCount]
        selectedChangeCount = board.changeCount
        pasteboardItemID = wrote ? id : nil
        return wrote
    }

    func imageURL(for item: ClipboardItem) -> URL? {
        guard let name = item.imageFilename else { return nil }
        return directory?.appendingPathComponent("images").appendingPathComponent(name)
    }

    // Index one image at a time. The file identity also guards edits or deletion during OCR.
    private func indexImages() {
        guard !indexingImages else { return }
        indexingImages = true
        Task {
            defer { indexingImages = false }
            while true {
                await InteractionActivity.waitForQuiet()
                guard let item = items.first(where: {
                    guard let name = $0.imageFilename else { return false }
                    return $0.kind == .image && $0.recognizedText == nil && !failedOCRFiles.contains(name)
                }), let url = imageURL(for: item) else { return }

                let key = item.contentHash as NSString
                let words: String?
                if let cached = recognizedImages.object(forKey: key) {
                    words = cached as String
                } else {
                    words = await recognizeImage(url)
                }
                guard let words else { failedOCRFiles.insert(url.lastPathComponent); continue }
                // A duplicate content hash can arrive while Vision is running.
                recognizedImages.setObject(words as NSString, forKey: key, cost: words.utf8.count)
                await InteractionActivity.waitForQuiet()
                var next = items
                for index in next.indices where next[index].kind == .image
                    && next[index].contentHash == item.contentHash && next[index].recognizedText == nil {
                    next[index].recognizedText = words
                }
                if next != items {
                    items = next
                    save()
                }
            }
        }
    }

    nonisolated private static func recognizeText(at url: URL) async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let request = VNRecognizeTextRequest()
                request.revision = VNRecognizeTextRequestRevision3
                request.recognitionLevel = .accurate
                request.recognitionLanguages = ["zh-Hans", "en-US"]
                do {
                    try VNImageRequestHandler(url: url).perform([request])
                    let text = String((request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
                        .joined(separator: "\n").prefix(16_000))
                    continuation.resume(returning: text)
                } catch {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    func edit(_ original: ClipboardItem, text: String?) -> Bool {
        guard original.kind == .text, let text, ClipboardPolicy.acceptsText(text),
              var item = items.first(where: { $0.id == original.id && $0.contentHash == original.contentHash }) else { return false }
        let data = Data(text.utf8)
        item.text = text
        item.byteCount = data.count
        item.contentHash = Self.fingerprint(data)
        return installEdit(item, replacing: original)
    }

    private nonisolated static let rotationContext = CIContext()

    func rotate(_ original: ClipboardItem, quarterTurns: Int) async -> Bool {
        let turns = (quarterTurns % 4 + 4) % 4
        guard turns != 0 else { return true }
        guard let url = imageURL(for: original) else { return false }
        let name = UUID().uuidString + ".png"
        let destination = url.deletingLastPathComponent().appendingPathComponent(name)
        let prepared = await Task.detached(priority: .userInitiated) { () -> (String, Data)? in
            guard let image = CIImage(contentsOf: url) else { return nil }
            let orientations: [CGImagePropertyOrientation] = [.up, .right, .down, .left]
            let rotated = image.oriented(orientations[turns])
            guard let data = Self.rotationContext.pngRepresentation(of: rotated, format: .RGBA8,
                      colorSpace: CGColorSpaceCreateDeviceRGB()), ClipboardPolicy.acceptsImageByteCount(data.count),
                  (try? data.write(to: destination, options: .atomic)) != nil else { return nil }
            return (Self.fingerprint(data), data)
        }.value
        guard let (hash, data) = prepared else { return false }
        guard var item = items.first(where: { $0.id == original.id && $0.contentHash == original.contentHash }) else {
            try? FileManager.default.removeItem(at: destination)
            return false
        }
        item.contentHash = hash
        item.byteCount = data.count
        item.imageFilename = name
        item.recognizedText = nil
        guard installEdit(item, replacing: original, png: data) else {
            try? FileManager.default.removeItem(at: destination)
            return false
        }
        return true
    }

    private func installEdit(_ item: ClipboardItem, replacing original: ClipboardItem, png: Data? = nil) -> Bool {
        guard !items.contains(where: { $0.id != item.id && $0.kind == item.kind && $0.contentHash == item.contentHash }) else { return false }
        if item.imageFilename != original.imageFilename { deleteFiles(for: [original]) }
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return false }
        var edited = items
        edited[index] = item
        let update = ClipboardHistory.applyingLimits(edited)
        items = update.items
        deleteFiles(for: update.removed)
        save()
        if pasteboardItemID == item.id && selectedChangeCount == pasteboard.changeCount {
            if let png { _ = writePNG(png, id: item.id) }
            else if let text = item.text {
                _ = writePasteboard(id: item.id) { $0.setString(text, forType: .string) }
            }
        }
        indexImages()
        return true
    }

    func consumeIgnored(_ changeCount: Int) -> Bool {
        ignoredChangeCounts.remove(changeCount) != nil
    }

    private func apply(_ item: ClipboardItem, changeCount: Int? = nil) {
        let update = ClipboardHistory.inserting(
            item,
            into: items,
            limit: ClipboardPolicy.maxItems,
            diskBudget: ClipboardPolicy.maxDiskBytes
        )
        items = update.items
        if changeCount == nil || changeCount == pasteboard.changeCount {
            selectedChangeCount = pasteboard.changeCount
            pasteboardItemID = items.first(where: { $0.contentHash == item.contentHash && $0.kind == item.kind })?.id
        }
        deleteFiles(for: update.removed)
        save()
        if item.kind == .image { indexImages() }
    }

    private func deleteFiles(for removed: [ClipboardItem]) {
        let names = removed.compactMap(\.imageFilename)
        guard let directory, !names.isEmpty else { return }
        thumbnails.removeAllObjects()
        persistence.removeAfterSave(names, directory: directory)
    }

    private nonisolated static func prepareDirectories() throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let directory = base.appendingPathComponent("Zap", isDirectory: true)
        let images = directory.appendingPathComponent("images", isDirectory: true)
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
        return directory
    }

    private nonisolated static func fingerprint(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// History image filenames are immutable. Edits create a fresh URL.
private actor ClipboardPreviewCache {
    static let shared = ClipboardPreviewCache()

    private let results: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.countLimit = 100
        cache.totalCostLimit = 24 * 1024 * 1024
        return cache
    }()
    private var pending: [String: Task<CGImage?, Never>] = [:]

    func image(url: URL, pixels: Int) async -> CGImage? {
        let key = "\(pixels):\(url.absoluteString)"
        if let image = results.object(forKey: key as NSString) { return image }
        if let task = pending[key] { return await task.value }
        let task = Task.detached(priority: .userInitiated) { () -> CGImage? in
            guard let source = CGImageSourceCreateWithURL(url as CFURL,
                [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: pixels,
                kCGImageSourceShouldCacheImmediately: true
            ] as CFDictionary)
        }
        pending[key] = task
        let decoded = await task.value
        pending[key] = nil
        if let decoded {
            results.setObject(decoded, forKey: key as NSString, cost: decoded.bytesPerRow * decoded.height)
        }
        return decoded
    }
}

/// All mutable state belongs to the serial queue. Snapshots are immutable values.
final class ClipboardPersistence: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Zap.clipboard.persistence", qos: .utility)
    private var pending: (items: [ClipboardItem], directory: URL)?
    private var committed: (items: [ClipboardItem], directory: URL)?
    private var obsoleteImages = Set<URL>()
    private var scheduled = false

    func schedule(items: [ClipboardItem], directory: URL) {
        queue.async {
            self.pending = (items, directory)
            guard !self.scheduled else { return }
            self.scheduled = true
            self.queue.asyncAfter(deadline: .now() + 0.25) {
                self.scheduled = false
                _ = self.writePending()
            }
        }
    }

    func removeAfterSave(_ names: [String], directory: URL) {
        let urls = names.map {
            directory.appendingPathComponent("images", isDirectory: true).appendingPathComponent($0)
        }
        queue.async {
            self.obsoleteImages.formUnion(urls)
        }
    }

    @discardableResult
    func flush() -> Bool {
        queue.sync { writePending() }
    }

    private func writePending() -> Bool {
        guard let snapshot = pending else { return true }
        do {
            let previous = committed?.directory == snapshot.directory ? committed?.items : nil
            try ClipboardHistoryDatabase.write(snapshot.items, after: previous, in: snapshot.directory)
            committed = snapshot
            pending = nil
        } catch {
            // Keep the latest snapshot for the next mutation or termination flush.
            NSLog("Zap clipboard history save failed: %@", error.localizedDescription)
            return false
        }

        let retained = Set(snapshot.items.compactMap { item -> URL? in
            guard let name = item.imageFilename else { return nil }
            return snapshot.directory.appendingPathComponent("images", isDirectory: true).appendingPathComponent(name)
        })
        for url in obsoleteImages.subtracting(retained) {
            do {
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
                obsoleteImages.remove(url)
            } catch {
                NSLog("Zap clipboard image cleanup failed: %@", error.localizedDescription)
            }
        }
        return true
    }
}

/// Supplies one pasteboard item's data on demand and reports the first read.
final class PasteDataProvider: NSObject, NSPasteboardItemDataProvider {
    private let payload: [NSPasteboard.PasteboardType: Data]
    var types: [NSPasteboard.PasteboardType] {
        var types = Array(payload.keys)
        if payload[.png] != nil { types.append(.tiff) }
        return types
    }
    private var onRead: (() -> Void)?

    init(payload: [NSPasteboard.PasteboardType: Data], onRead: @escaping () -> Void) {
        self.payload = payload
        self.onRead = onRead
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        let data: Data?
        if type == .tiff, let png = payload[.png] {
            data = NSImage(data: png)?.tiffRepresentation
        } else {
            data = payload[type]
        }
        guard let data, item.setData(data, forType: type) else { return }
        if let onRead {
            self.onRead = nil
            DispatchQueue.main.async(execute: onRead)
        }
    }
}
