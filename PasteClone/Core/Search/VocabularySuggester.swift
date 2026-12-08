import Foundation

/// Lightweight vocabulary + spell-correction service that stands in for SQLite's
/// `spellfix1` extension (which isn't compiled into the system sqlite).
///
/// - Keeps a histogram of seen tokens (`vocabulary(term, count)` table in `LocalStore`).
/// - For a misspelled query, suggests the closest known terms by Levenshtein distance
///   plus length penalty, biased by frequency.
@MainActor
final class VocabularySuggester {
    static let shared = VocabularySuggester()

    /// Maximum number of terms kept in memory so Levenshtein scans stay fast.
    private static let maxVocabularySize = 5_000

    private let store: LocalStore
    /// In-memory copy of the vocabulary table for fast lookup. Loaded lazily.
    private var terms: [String: Int] = [:]
    private var loaded = false
    nonisolated(unsafe) private var resetObserver: (any NSObjectProtocol)?

    init(store: LocalStore = .shared) {
        self.store = store
        self.resetObserver = NotificationCenter.default.addObserver(
            forName: .localStoreDidReset,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.clearCache() }
        }
    }

    deinit {
        if let resetObserver {
            NotificationCenter.default.removeObserver(resetObserver)
        }
    }

    func clearCache() {
        terms.removeAll()
        loaded = false
    }

    func record(_ text: String) {
        let tokens = Self.tokenize(text)
        guard !tokens.isEmpty else { return }
        for token in tokens {
            terms[token, default: 0] += 1
        }
        trimVocabularyIfNeeded()
        store.recordVocabulary(tokens: tokens)
    }

    func suggestions(for query: String, limit: Int = 5) -> [String] {
        ensureLoaded()
        let token = Self.normalize(query)
        guard !token.isEmpty else { return [] }
        if terms[token] != nil { return [] }
        let maxDistance = max(2, token.count / 3 + 1)
        var candidates: [(String, Int, Int)] = []
        candidates.reserveCapacity(min(limit * 4, 32))
        for (term, freq) in terms {
            let dist = Self.distance(term, token, maxDistance: maxDistance)
            if dist <= maxDistance {
                candidates.append((term, dist, freq))
            }
        }
        candidates.sort { lhs, rhs in
            if lhs.1 != rhs.1 { return lhs.1 < rhs.1 }
            return lhs.2 > rhs.2
        }
        return Array(candidates.prefix(limit).map(\.0))
    }

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        terms = store.loadVocabulary(limit: Self.maxVocabularySize)
        trimVocabularyIfNeeded()
    }

    private func trimVocabularyIfNeeded() {
        guard terms.count > Self.maxVocabularySize + 500 else { return }
        let kept = terms.sorted { $0.value > $1.value }.prefix(Self.maxVocabularySize)
        terms = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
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

    /// Standard Levenshtein distance, with an early-out when `maxDistance` is exceeded.
    private static func distance(_ a: String, _ b: String, maxDistance: Int) -> Int {
        let ac = Array(a), bc = Array(b)
        let m = ac.count, n = bc.count
        if m == 0 { return n }
        if n == 0 { return m }
        if abs(m - n) > maxDistance { return maxDistance + 1 }
        var prev = Array(0...n)
        var curr = Array(repeating: 0, count: n + 1)
        for i in 1...m {
            curr[0] = i
            var rowMin = i
            for j in 1...n {
                let cost = ac[i - 1] == bc[j - 1] ? 0 : 1
                let val = min(
                    curr[j - 1] + 1,
                    prev[j] + 1,
                    prev[j - 1] + cost
                )
                curr[j] = val
                if val < rowMin { rowMin = val }
            }
            if rowMin > maxDistance { return maxDistance + 1 }
            swap(&prev, &curr)
        }
        return prev[n]
    }
}
