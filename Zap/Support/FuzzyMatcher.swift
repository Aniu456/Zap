import Foundation

struct FuzzyMatch: Equatable {
    var score: Int
    var indices: [Int]
}

/// Subsequence match, plus a short edit-distance fallback so a nearby typo
/// ("Xocode") still finds the intended name. Case and extra spaces are ignored.
enum FuzzyMatcher {
    static func match(query: String, candidate: String) -> FuzzyMatch? {
        match(query: PreparedQuery(query), candidate: candidate)
    }

    struct PreparedQuery {
        fileprivate let characters: [Character]

        init(_ text: String) {
            characters = FuzzyMatcher.fold(text, dropWhitespace: true)
        }
    }

    /// An insertion, substitution or deletion can account for at most one
    /// missing query character. Transpositions cannot introduce a character.
    struct Alphabet: Sendable {
        private let letters: Set<Character>

        init(_ text: String) {
            letters = Set(Set(text).map { FuzzyMatcher.foldCharacter($0) })
        }

        func mayMatch(_ query: PreparedQuery) -> Bool {
            let budget = FuzzyMatcher.allowedEdits(query.characters.count)
            var missing = 0
            for letter in query.characters where !letters.contains(letter) {
                missing += 1
                if missing > budget { return false }
            }
            return true
        }
    }

    /// Short, stable launcher names are reused on every keystroke.
    struct PreparedCandidate: Sendable {
        let text: String
        private let count: Int
        private let alphabet: Alphabet
        private let compact: [Character]

        init(_ text: String) {
            self.text = text
            count = text.count
            alphabet = Alphabet(text)
            compact = text.map(FuzzyMatcher.foldCharacter).filter { !$0.isWhitespace }
        }

        func match(_ query: PreparedQuery) -> FuzzyMatch? {
            guard !query.characters.isEmpty else { return FuzzyMatch(score: 0, indices: []) }
            guard query.characters.count <= count + FuzzyMatcher.allowedEdits(query.characters.count),
                  alphabet.mayMatch(query) else { return nil }
            return FuzzyMatcher.subsequenceMatch(query: query.characters, candidate: text, count: count)
                ?? FuzzyMatcher.typoMatch(query: query.characters, compact: compact)
        }
    }

    static func match(query: PreparedQuery, candidate: String, characterCount: Int? = nil) -> FuzzyMatch? {
        let queryChars = query.characters
        if queryChars.isEmpty {
            return FuzzyMatch(score: 0, indices: [])
        }

        let count = characterCount ?? candidate.count
        guard queryChars.count <= count + allowedEdits(queryChars.count) else { return nil }
        if let match = subsequenceMatch(query: queryChars, candidate: candidate, count: count) {
            return match
        }
        guard allowedEdits(queryChars.count) > 0 else { return nil }
        return typoMatch(query: queryChars, compact: candidate.map(foldCharacter).filter { !$0.isWhitespace })
    }

    private static func subsequenceMatch(query: [Character], candidate: String, count: Int) -> FuzzyMatch? {
        var queryIndex = 0
        var indices: [Int] = []
        indices.reserveCapacity(query.count)
        var score = 0
        var run = 0
        var last = -2

        var previous: Character?
        for (index, character) in candidate.enumerated() {
            if queryIndex == query.count { break }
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
        guard distance <= limit else { return nil }
        var score = 70 - distance * 22
        if abs(compact.count - query.count) <= distance {
            score += 28
        }
        score += max(0, 16 - compact.count)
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
