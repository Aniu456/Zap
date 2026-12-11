import Foundation

struct ClipboardItem: Identifiable, Codable, Equatable, Sendable {
    enum Kind: String, Codable {
        case text
        case image
    }

    var id: UUID
    var kind: Kind
    var text: String?
    var imageFilename: String?
    var contentHash: String
    var createdAt: Date
    var byteCount: Int
    /// Set while the item is pinned. Pinned rows stay at the top and are never auto-deleted.
    var pinnedAt: Date? = nil
    var sourceBundleID: String?
    var recognizedText: String?

    enum PasteSegment: Equatable {
        case text(String)
        case image(ClipboardItem)
    }

    /// Selection order is kept: consecutive text runs join with newlines, each image is its own step.
    static func pasteSegments(_ selection: [ClipboardItem]) -> [PasteSegment] {
        var segments: [PasteSegment] = []
        var textRun: [String] = []
        func finishTextRun() {
            guard !textRun.isEmpty else { return }
            segments.append(.text(textRun.joined(separator: "\n")))
            textRun.removeAll(keepingCapacity: true)
        }
        for item in selection {
            switch item.kind {
            case .text:
                if let text = item.text { textRun.append(text) }
            case .image:
                finishTextRun()
                segments.append(.image(item))
            }
        }
        finishTextRun()
        return segments
    }

    /// Automatic paste gives every image its own ⌘V, including for first-item-only readers.
    enum PasteStep: Equatable {
        case text(String)
        case images([ClipboardItem])
    }

    static func pasteSteps(_ selection: [ClipboardItem], groupAdjacentImages: Bool = false) -> [PasteStep] {
        var steps: [PasteStep] = []
        var imageRun: [ClipboardItem] = []
        for segment in pasteSegments(selection) {
            switch segment {
            case .text(let text):
                if !imageRun.isEmpty {
                    steps.append(.images(imageRun))
                    imageRun.removeAll()
                }
                steps.append(.text(text))
            case .image(let item):
                if groupAdjacentImages { imageRun.append(item) }
                else { steps.append(.images([item])) }
            }
        }
        if !imageRun.isEmpty { steps.append(.images(imageRun)) }
        return steps
    }

    static func joinedText(_ selection: [ClipboardItem]) -> String? {
        guard !selection.isEmpty, selection.allSatisfy({ $0.kind == .text && $0.text != nil }) else { return nil }
        return selection.compactMap(\.text).joined(separator: "\n")
    }

    /// Single-line text used both for search and for the row title.
    var searchableText: String {
        switch kind {
        case .text:
            return Self.collapse(text ?? "")
        case .image:
            let caption = Self.collapse(text ?? "")
            return caption.isEmpty ? L10n.imageLabel : "\(L10n.imageLabel) \(caption)"
        }
    }

    var displayText: String {
        let caption = Self.collapse(text ?? "", limit: 180)
        if kind == .text { return caption }
        return String((caption.isEmpty ? L10n.imageLabel : "\(L10n.imageLabel) \(caption)").prefix(180))
    }

    // OCR can misread one glyph even in otherwise legible screenshots.
    func matchesRecognizedText(_ query: String) -> Bool {
        guard let recognizedText, !recognizedText.isEmpty else { return false }
        if recognizedText.localizedCaseInsensitiveContains(query) { return true }
        let terms = query.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        guard terms.contains(where: { $0.count >= 5 }) else { return false }
        let words = recognizedText.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        guard words.count >= terms.count else { return false }
        return (0...(words.count - terms.count)).contains { start in
            terms.enumerated().allSatisfy { offset, term in
                let word = words[start + offset]
                if word == term { return true }
                guard term.count >= 5, term.count <= 48, abs(word.count - term.count) <= 1 else { return false }
                if word.count == term.count {
                    return zip(word, term).filter { $0 != $1 }.count <= 1
                }
                return word.difference(from: term).count == 1
            }
        }
    }

    private static func collapse(_ text: String, limit: Int = 8_000) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(min(limit, text.utf8.count))
        var count = 0
        var pendingSpace = false
        let utf8 = text.utf8
        var index = utf8.startIndex
        while index < utf8.endIndex {
            let start = index
            let byte = utf8[start]
            utf8.formIndex(after: &index)
            // ASCII followed by ASCII forms one grapheme, except for CRLF.
            // At a Unicode boundary let Swift consume the entire grapheme.
            let ascii = byte < 128 && (index == utf8.endIndex || utf8[index] < 128)
            let whitespace: Bool
            if ascii {
                whitespace = byte == 32 || (9...13).contains(byte)
                if byte == 13, index < utf8.endIndex, utf8[index] == 10 { utf8.formIndex(after: &index) }
            } else {
                whitespace = text[start].isWhitespace
                index = text.index(after: start)
            }
            if whitespace {
                pendingSpace = !bytes.isEmpty
                continue
            }
            if pendingSpace {
                bytes.append(32)
                count += 1
                if count == limit { break }
                pendingSpace = false
            }
            if ascii { bytes.append(byte) }
            else { bytes.append(contentsOf: utf8[start..<index]) }
            count += 1
            if count == limit { break }
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

struct HistoryUpdate {
    var items: [ClipboardItem]
    var removed: [ClipboardItem]
}

enum ClipboardLimitWarning: Equatable {
    case pinnedOverDisk
    case pinnedOverCount
    case pinnedOverDiskAndCount
}

enum ClipboardHistory {
    /// Newest item stays at index 0. An identical hash moves to the front instead of duplicating.
    /// Both the item-count cap and the disk budget apply. Oldest unpinned rows go first.
    /// Pinned rows are never removed; if they alone still exceed a cap, they stay.
    static func inserting(
        _ item: ClipboardItem,
        into items: [ClipboardItem],
        limit: Int,
        diskBudget: Int = ClipboardPolicy.maxDiskBytes
    ) -> HistoryUpdate {
        var next = items
        if let index = next.firstIndex(where: { $0.kind == item.kind && $0.contentHash == item.contentHash }) {
            var existing = next.remove(at: index)
            existing.createdAt = item.createdAt
            existing.sourceBundleID = item.sourceBundleID
            next.insert(existing, at: 0)
        } else {
            next.insert(item, at: 0)
        }
        return applyingLimits(next, limit: limit, diskBudget: diskBudget)
    }

    /// Drops the oldest unpinned items until both caps hold. Storage order is newest-first,
    /// so the oldest unpinned row is the last one in the array.
    static func applyingLimits(
        _ items: [ClipboardItem],
        limit: Int = ClipboardPolicy.maxItems,
        diskBudget: Int = ClipboardPolicy.maxDiskBytes
    ) -> HistoryUpdate {
        var next = items
        var removed: [ClipboardItem] = []
        var bytes = totalBytes(next)
        while next.count > limit || bytes > diskBudget {
            guard let index = next.lastIndex(where: { $0.pinnedAt == nil }) else { break }
            let item = next.remove(at: index)
            bytes -= max(0, item.byteCount)
            removed.append(item)
        }
        return HistoryUpdate(items: next, removed: removed)
    }

    static func totalBytes(_ items: [ClipboardItem]) -> Int {
        items.reduce(0) { $0 + max(0, $1.byteCount) }
    }

    /// Non-nil only when every remaining row is pinned and a cap is still exceeded.
    static func limitWarning(
        for items: [ClipboardItem],
        limit: Int = ClipboardPolicy.maxItems,
        diskBudget: Int = ClipboardPolicy.maxDiskBytes
    ) -> ClipboardLimitWarning? {
        let overDisk = totalBytes(items) > diskBudget
        let overCount = items.count > limit
        guard overDisk || overCount else { return nil }
        guard !items.contains(where: { $0.pinnedAt == nil }) else { return nil }
        if overDisk && overCount { return .pinnedOverDiskAndCount }
        if overDisk { return .pinnedOverDisk }
        return .pinnedOverCount
    }

    /// Pinned items first (most recently pinned), then everything else newest first.
    static func sortedForDisplay(_ items: [ClipboardItem]) -> [ClipboardItem] {
        items.sorted { lhs, rhs in
            switch (lhs.pinnedAt, rhs.pinnedAt) {
            case let (left?, right?):
                return left > right
            case (.some, .none):
                return true
            case (.none, .some):
                return false
            case (.none, .none):
                return lhs.createdAt > rhs.createdAt
            }
        }
    }
}
