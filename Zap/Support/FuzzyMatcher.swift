import Foundation

struct FuzzyMatch: Equatable, Sendable {
    var score: Int
    var indices: [Int]
}

/// Subsequence match, plus a short edit-distance fallback so a nearby typo
/// ("Xocode") still finds the intended name. Case and extra spaces are ignored.
enum FuzzyMatcher {
    static func match(query: String, candidate: String) -> FuzzyMatch? {
        match(query: PreparedQuery(query), candidate: candidate)
    }

    struct PreparedQuery: Sendable {
        let characters: [Character]
        let editLimit: Int
        fileprivate let asciiBits: [UInt8]?

        init(_ text: String) {
            characters = FuzzyMatcher.fold(text, dropWhitespace: true)
            editLimit = FuzzyMatcher.allowedEdits(characters.count)
            let bits = characters.compactMap(\.asciiValue)
            asciiBits = bits.count == characters.count ? bits : nil
        }
    }

    /// An insertion, substitution or deletion can account for at most one
    /// missing query character. Transpositions cannot introduce a character.
    struct Alphabet: Sendable {
        private let letters: Set<Character>
        private let ascii: (low: UInt64, high: UInt64)

        init(_ text: String) {
            letters = Set(Set(text).map { FuzzyMatcher.foldCharacter($0) })
            var low: UInt64 = 0
            var high: UInt64 = 0
            for byte in letters.compactMap(\.asciiValue) {
                if byte < 64 { low |= 1 << byte }
                else { high |= 1 << (byte - 64) }
            }
            ascii = (low, high)
        }

        func mayMatch(_ query: PreparedQuery) -> Bool {
            let budget = query.editLimit
            var missing = 0
            if let bytes = query.asciiBits {
                for byte in bytes {
                    let word = byte < 64 ? ascii.low : ascii.high
                    if word & (1 << (byte & 63)) == 0 {
                        missing += 1
                        if missing > budget { return false }
                    }
                }
                return true
            }
            for letter in query.characters where !letters.contains(letter) {
                missing += 1
                if missing > budget { return false }
            }
            return true
        }
    }

    struct PrefixState: Sendable {
        fileprivate var exact: SubsequenceState?
        fileprivate var typo: TypoState?
    }

    fileprivate struct SubsequenceState: Sendable {
        var indices: [Int] = []
        var score = 0
        var run = 0
    }

    fileprivate struct TypoState: Sendable {
        var row: [Int]
        var prior: [Int]
        var length = 0
    }

    /// Short, stable launcher names are reused on every keystroke.
    struct PreparedCandidate: Sendable {
        let text: String
        private let folded: [Character]
        private let starts: [Int]
        private let alphabet: Alphabet
        private let compact: [Character]

        init(_ text: String) {
            self.text = text
            let characters = Array(text)
            folded = characters.map(FuzzyMatcher.foldCharacter)
            starts = characters.indices.map { index in
                if index == 0 { return 18 }
                return FuzzyMatcher.isBoundary(after: characters[index - 1], next: characters[index]) ? 12 : 0
            }
            alphabet = Alphabet(text)
            compact = folded.filter { !$0.isWhitespace }
        }

        /// At or beyond the name length we only score whole-name edits. A
        /// missing suffix can still arrive, e.g. "zab" → "zabc" for "abc".
        func needsWholeNameRetry(after query: PreparedQuery) -> Bool {
            let length = query.characters.count
            return compact.count <= length && length < compact.count + query.editLimit
        }

        func match(_ query: PreparedQuery, extending prefix: PrefixState?) -> (FuzzyMatch?, PrefixState) {
            var state = prefix ?? PrefixState(exact: SubsequenceState())
            let letters = query.characters
            let budget = query.editLimit
            guard budget > 0 || state.exact != nil else { return (nil, state) }
            guard letters.count <= folded.count + budget, alphabet.mayMatch(query) else {
                state.exact = nil
                return (nil, state)
            }
            if let exact = extend(state.exact, with: letters) {
                state.exact = exact
                let bonus: Int
                if letters.count == folded.count { bonus = 48 }
                else if let first = exact.indices.first, let last = exact.indices.last, last - first + 1 == letters.count {
                    bonus = 16
                } else { bonus = 0 }
                let score = letters.isEmpty ? 0 : exact.score + bonus + max(0, 28 - folded.count)
                return (FuzzyMatch(score: score, indices: exact.indices), state)
            }
            state.exact = nil
            guard budget > 0, !compact.isEmpty, letters.count <= compact.count + budget else { return (nil, state) }
            // A whole-name match keeps its original scoring. Its band is
            // narrow, so only the substring rows need to live in the cache.
            let direct = FuzzyMatcher.editDistance(letters, compact, limit: budget)
            let distance: Int
            if compact.count <= letters.count || direct <= budget {
                distance = direct
            } else {
                let typo = extend(state.typo, with: letters)
                state.typo = typo
                distance = typo.row.min() ?? budget + 1
            }
            return (FuzzyMatcher.typoScore(distance: distance, limit: budget,
                                           queryCount: letters.count, candidateCount: compact.count), state)
        }

        private func extend(_ prefix: SubsequenceState?, with query: [Character]) -> SubsequenceState? {
            guard var state = prefix else { return nil }
            var last = state.indices.last ?? -2
            for letter in query.dropFirst(state.indices.count) {
                guard let index = folded.dropFirst(max(0, last + 1)).firstIndex(of: letter) else { return nil }
                var gain = 2 + starts[index]
                if last == index - 1 {
                    state.run += 1
                    gain += 8 + state.run * 2
                } else {
                    state.run = 0
                    if last >= 0 { gain -= min(6, index - last - 1) }
                }
                state.score += gain
                state.indices.append(index)
                last = index
            }
            return state
        }

        private func extend(_ prefix: TypoState?, with query: [Character]) -> TypoState {
            var state = prefix ?? TypoState(row: Array(repeating: 0, count: compact.count + 1), prior: [])
            for i in state.length..<query.count {
                let next = distanceRow(query, i: i, previous: state.row, prior: state.prior)
                state.prior = state.row
                state.row = next
            }
            state.length = query.count
            return state
        }

        private func distanceRow(_ query: [Character], i: Int, previous: [Int], prior: [Int]) -> [Int] {
            var row = [i + 1]
            row.reserveCapacity(compact.count + 1)
            for j in compact.indices {
                let cost = query[i] == compact[j] ? 0 : 1
                var distance = min(previous[j + 1] + 1, row[j] + 1, previous[j] + cost)
                if i > 0, j > 0, query[i] == compact[j - 1], query[i - 1] == compact[j] {
                    distance = min(distance, prior[j - 1] + 1)
                }
                row.append(distance)
            }
            return row
        }
    }

    static func match(query: PreparedQuery, candidate: String, characterCount: Int? = nil) -> FuzzyMatch? {
        let queryChars = query.characters
        if queryChars.isEmpty {
            return FuzzyMatch(score: 0, indices: [])
        }

        let count = characterCount ?? candidate.count
        guard queryChars.count <= count + allowedEdits(queryChars.count) else { return nil }
        if let match = subsequenceMatch(query: queryChars, candidate: candidate[...], count: count) {
            return match
        }
        guard allowedEdits(queryChars.count) > 0 else { return nil }
        return typoMatch(query: queryChars, compact: candidate.map(foldCharacter).filter { !$0.isWhitespace })
    }

    /// First and last occurrences bound the part of a long clip worth scanning.
    /// Positions are grapheme offsets in the original title, as used by the UI.
    struct LongCandidate {
        private struct Position {
            let index: String.Index
            let offset: Int
        }
        private struct Span {
            let first: Position
            var last: Position
        }
        private let text: String
        private let spans: [Character: Span]
        private let count: Int
        private let compactCount: Int

        init(_ text: String) {
            self.text = text
            var spans: [Character: Span] = [:]
            var ascii = [Span?](repeating: nil, count: 128)
            var count = 0, compactCount = 0
            var index = text.startIndex
            for character in text {
                let position = Position(index: index, offset: count)
                let asciiLetter: UInt8?
                if let byte = character.asciiValue, character.utf8.count == 1 {
                    asciiLetter = (65...90).contains(byte) ? byte + 32 : byte
                    if byte != 32 && !(9...13).contains(byte) { compactCount += 1 }
                } else {
                    let letter = foldCharacter(character)
                    asciiLetter = letter.utf8.count == 1 ? letter.asciiValue : nil
                    if asciiLetter == nil {
                        spans[letter, default: Span(first: position, last: position)].last = position
                    }
                    if !letter.isWhitespace { compactCount += 1 }
                }
                if let asciiLetter {
                    let slot = Int(asciiLetter)
                    if ascii[slot] == nil {
                        ascii[slot] = Span(first: position, last: position)
                    } else {
                        ascii[slot]?.last = position
                    }
                }
                text.utf8.formIndex(&index, offsetBy: character.utf8.count)
                count += 1
            }
            for (slot, span) in ascii.enumerated() {
                guard let span else { continue }
                spans[Character(UnicodeScalar(UInt8(slot)))] = span
            }
            self.count = count
            self.compactCount = compactCount
            self.spans = spans
        }

        var estimatedCost: Int {
            text.utf8.count + spans.capacity * (MemoryLayout<Character>.stride + MemoryLayout<Span>.stride)
        }

        func match(_ query: PreparedQuery) -> FuzzyMatch? {
            let letters = query.characters
            let budget = allowedEdits(letters.count)
            guard let first = letters.first, let last = letters.last else { return FuzzyMatch(score: 0, indices: []) }
            guard letters.count <= count + budget else { return nil }
            var missing = 0
            for letter in letters where spans[letter] == nil {
                missing += 1
                if missing > budget { return nil }
            }
            if missing == 0, let start = spans[first]?.first, let end = spans[last]?.last, start.offset <= end.offset {
                let previous = start.offset == 0 ? nil : text[text.index(before: start.index)]
                if let exact = subsequenceMatch(query: letters, candidate: text[start.index...end.index],
                                                count: count, offset: start.offset, previous: previous) {
                    return exact
                }
            }
            guard budget > 0, compactCount > 0, letters.count <= compactCount + budget else { return nil }
            // Whole-name distance has precedence when it can qualify.
            if compactCount <= letters.count + budget {
                return typoMatch(query: letters, compact: text.map(foldCharacter).filter { !$0.isWhitespace })
            }

            guard let range = typoWindow(for: letters, budget: budget, missing: missing) else { return nil }
            let window = text[range].map(foldCharacter).filter { !$0.isWhitespace }
            let distance = substringDistance(query: letters, candidate: window, limit: budget)
            return typoScore(distance: distance, limit: budget, queryCount: letters.count, candidateCount: compactCount)
        }

        private func typoWindow(for letters: [Character], budget: Int, missing: Int) -> Range<String.Index>? {
            // After accounting for missing letters, at most 'remaining' more
            // query positions may disappear. Among any remaining + 1 positions,
            // at least one survives, even if it was transposed. This bounds both
            // ends of the scan once we allow for the longest matching substring.
            let present = letters.compactMap { spans[$0] }
            let remaining = budget - missing
            var start = present.map(\.first.index).sorted(by: >)[remaining]
            var end = text.index(after: present.map(\.last.index).sorted()[remaining])
            let reach = letters.count + budget - 1
            var steps = 0
            while start > text.startIndex && steps < reach {
                text.formIndex(before: &start)
                if !foldCharacter(text[start]).isWhitespace { steps += 1 }
            }
            steps = 0
            while end < text.endIndex && steps < reach {
                if !foldCharacter(text[end]).isWhitespace { steps += 1 }
                text.formIndex(after: &end)
            }
            return start < end ? start..<end : nil
        }
    }

    private static func subsequenceMatch(query: [Character], candidate: Substring, count: Int,
                                         offset: Int = 0, previous: Character? = nil) -> FuzzyMatch? {
        var queryIndex = 0
        var indices: [Int] = []
        indices.reserveCapacity(query.count)
        var score = 0
        var run = 0
        var last = -2

        var previous = previous
        for (localIndex, character) in candidate.enumerated() {
            if queryIndex == query.count { break }
            let index = offset + localIndex
            defer { previous = character }
            guard foldCharacter(character) == query[queryIndex] else { continue }

            var gain = 2
            if index == 0 {
                gain += 18
            } else if let previous, isBoundary(after: previous, next: character) {
                gain += 12
            }
            if last == index - 1 {
                run += 1
                gain += 8 + run * 2
            } else {
                run = 0
                if last >= 0 {
                    gain -= min(6, index - last - 1)
                }
            }
            score += gain
            indices.append(index)
            last = index
            queryIndex += 1
        }

        guard queryIndex == query.count else { return nil }
        if indices.count == count {
            score += 48
        } else if let first = indices.first, let end = indices.last, end - first + 1 == indices.count {
            score += 16
        }
        score += max(0, 28 - count)
        return FuzzyMatch(score: score, indices: indices)
    }

    /// Used only when the query is not a subsequence. One edit for short names,
    /// two once the query is long enough that a second slip is still "nearby".
    private static func typoMatch(query: [Character], compact: [Character]) -> FuzzyMatch? {
        let limit = allowedEdits(query.count)
        guard limit > 0 else { return nil }
        guard !compact.isEmpty, query.count <= compact.count + limit else { return nil }
        let distance = bestDistance(query: query, candidate: compact, limit: limit)
        return typoScore(distance: distance, limit: limit, queryCount: query.count, candidateCount: compact.count)
    }

    private static func typoScore(distance: Int, limit: Int, queryCount: Int, candidateCount: Int) -> FuzzyMatch? {
        guard distance <= limit else { return nil }
        var score = 70 - distance * 22
        if abs(candidateCount - queryCount) <= distance {
            score += 28
        }
        score += max(0, 16 - candidateCount)
        return FuzzyMatch(score: max(1, score), indices: [])
    }

    private static func allowedEdits(_ count: Int) -> Int {
        switch count {
        case ..<3: return 0
        case 3...7: return 1
        default: return 2
        }
    }

    private static func bestDistance(query: [Character], candidate: [Character], limit: Int) -> Int {
        // Preserve whole-name scoring when its distance is already acceptable.
        if candidate.count <= query.count + limit {
            let direct = editDistance(query, candidate, limit: limit)
            if direct <= limit || candidate.count <= query.count { return direct }
        }

        return substringDistance(query: query, candidate: candidate, limit: limit)
    }

    private static func substringDistance(query: [Character], candidate: [Character], limit: Int) -> Int {
        // A zero-cost candidate prefix lets each column start a new substring.
        // Distances within the limit imply the same window lengths as the old
        // sliding-window search. Keep three columns for adjacent transpositions.
        var previous = Array(0...query.count)
        var current = previous
        var beforePrevious = previous
        var best = limit + 1
        for column in candidate.indices {
            if column.isMultiple(of: 64), Task.isCancelled { return limit + 1 }
            current[0] = 0
            for row in 1...query.count {
                let cost = candidate[column] == query[row - 1] ? 0 : 1
                var distance = min(
                    previous[row] + 1,
                    current[row - 1] + 1,
                    previous[row - 1] + cost
                )
                if column > 0, row > 1,
                   candidate[column] == query[row - 2],
                   candidate[column - 1] == query[row - 1] {
                    distance = min(distance, beforePrevious[row - 2] + 1)
                }
                current[row] = distance
            }
            best = min(best, current[query.count])
            if best == 0 { return 0 }
            swap(&beforePrevious, &previous)
            swap(&current, &previous)
        }
        return best
    }

    /// Optimal string alignment: insert, delete, substitute, and adjacent transpose.
    private static func editDistance(_ a: [Character], _ b: [Character], limit: Int) -> Int {
        let n = a.count
        let m = b.count
        guard abs(n - m) <= limit else { return limit + 1 }
        if n == 0 { return m }
        if m == 0 { return n }
        var previous = Array(0...m)
        var current = Array(repeating: 0, count: m + 1)
        var beforePrevious = Array(repeating: 0, count: m + 1)
        for i in 1...n {
            if i.isMultiple(of: 64), Task.isCancelled { return Int.max }
            current[0] = i
            let aIndex = i - 1
            // Every path within the edit budget stays this close to the diagonal.
            let first = max(1, i - limit)
            let last = min(m, i + limit)
            if first > 1 { current[first - 1] = limit + 1 }
            if last < m { current[last + 1] = limit + 1 }
            for j in first...last {
                let cost = a[aIndex] == b[j - 1] ? 0 : 1
                var value = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
                if i > 1, j > 1, a[aIndex] == b[j - 2], a[aIndex - 1] == b[j - 1] {
                    value = min(value, beforePrevious[j - 2] + 1)
                }
                current[j] = value
            }
            swap(&beforePrevious, &previous)
            swap(&previous, &current)
        }
        return previous[m]
    }

    private static func fold(_ text: String, dropWhitespace: Bool) -> [Character] {
        var result: [Character] = []
        result.reserveCapacity(text.count)
        for character in text {
            if dropWhitespace && character.isWhitespace { continue }
            result.append(foldCharacter(character))
        }
        return result
    }

    private static func foldCharacter(_ character: Character) -> Character {
        if let byte = character.asciiValue {
            return (65...90).contains(byte) ? Character(UnicodeScalar(byte + 32)) : character
        }
        let lowered = String(character).lowercased()
        return lowered.first ?? character
    }

    private static func isBoundary(after previous: Character, next: Character) -> Bool {
        if previous.isWhitespace || previous == "-" || previous == "_" || previous == "." || previous == "/" || previous == "(" {
            return true
        }
        return previous.isLowercase && next.isUppercase
    }
}
