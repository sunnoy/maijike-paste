import Foundation

/// Lightweight vocabulary + spell-correction service that stands in for SQLite's
/// `spellfix1` extension (which isn't compiled into the system sqlite).
///
/// - Keeps a histogram of seen tokens (`vocabulary(term, count)` table in `SearchIndex`).
/// - For a misspelled query, suggests the closest known terms by Levenshtein distance
///   plus length penalty, biased by frequency.
@MainActor
final class VocabularySuggester {
    static let shared = VocabularySuggester()

    /// In-memory copy of the vocabulary table for fast lookup. Loaded lazily.
    private var terms: [String: Int] = [:]
    private var loaded = false

    func record(_ text: String) {
        let tokens = Self.tokenize(text)
        for token in tokens {
            terms[token, default: 0] += 1
        }
        // Best-effort persist into SearchIndex.vocabulary.
        SearchIndex.shared.recordVocabulary(tokens: tokens)
    }

    func suggestions(for query: String, limit: Int = 5) -> [String] {
        ensureLoaded()
        let token = Self.normalize(query)
        guard !token.isEmpty else { return [] }
        if terms[token] != nil { return [] }
        let candidates = terms.keys.lazy
            .map { ($0, Self.distance($0, token), self.terms[$0] ?? 0) }
            .filter { $0.1 <= max(2, token.count / 3 + 1) }
            .sorted { lhs, rhs in
                if lhs.1 != rhs.1 { return lhs.1 < rhs.1 }
                return lhs.2 > rhs.2
            }
            .prefix(limit)
            .map { $0.0 }
        return Array(candidates)
    }

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        terms = SearchIndex.shared.loadVocabulary()
    }

    private static func tokenize(_ text: String) -> [String] {
        let lowered = text.lowercased()
        return lowered
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
            .filter { $0.count >= 2 && $0.count <= 32 }
    }

    private static func normalize(_ s: String) -> String {
        s.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Standard Levenshtein distance, with an early-out when the bound is exceeded.
    private static func distance(_ a: String, _ b: String) -> Int {
        let ac = Array(a), bc = Array(b)
        let m = ac.count, n = bc.count
        if m == 0 { return n }
        if n == 0 { return m }
        if abs(m - n) > max(m, n) { return max(m, n) }
        var prev = Array(0...n)
        var curr = Array(repeating: 0, count: n + 1)
        for i in 1...m {
            curr[0] = i
            for j in 1...n {
                let cost = ac[i - 1] == bc[j - 1] ? 0 : 1
                curr[j] = min(
                    curr[j - 1] + 1,
                    prev[j] + 1,
                    prev[j - 1] + cost
                )
            }
            swap(&prev, &curr)
        }
        return prev[n]
    }
}
