import Foundation
import SwiftData

struct SearchSourceApp: Identifiable, Hashable {
    let bundleID: String
    let name: String

    var id: String { bundleID }
}

@MainActor
final class SearchService {
    private let context: ModelContext

    init(context: ModelContext) {
        self.context = context
    }

    func search(_ query: SearchQuery, limit: Int = 500) -> [ClipboardItem] {
        let pinboardID = query.pinboardID
        let favoritesOnly = query.favoritesOnly

        var descriptor = FetchDescriptor<ClipboardItem>(
            predicate: #Predicate { item in
                (pinboardID == nil || item.pinboard?.id == pinboardID)
                && (!favoritesOnly || item.isFavorite)
            },
            sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
        )
        descriptor.fetchLimit = limit
        var items = (try? context.fetch(descriptor)) ?? []

        let text = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            // Take the union of FTS5 hits and the in-memory corpus fallback,
            // then preserve the original recency ordering.
            let indexed = Set(SearchIndex.shared.search(text))
            items = items.filter { item in
                indexed.contains(item.id) ||
                    searchCorpus(for: item).localizedStandardContains(text)
            }
        }

        if !query.kinds.isEmpty {
            items = items.filter { !$0.kinds.isDisjoint(with: query.kinds) }
        }

        if let bundleID = query.sourceBundleID {
            items = items.filter { $0.sourceBundleID == bundleID }
        }

        if let dateFilter = query.dateFilter {
            items = items.filter { dateFilter.contains($0.createdAt) }
        }

        return items
    }

    func suggestions(for query: String) -> [String] {
        VocabularySuggester.shared.suggestions(for: query)
    }

    func sourceApps(limit: Int = 500) -> [SearchSourceApp] {
        var descriptor = FetchDescriptor<ClipboardItem>(
            sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
        )
        descriptor.fetchLimit = limit
        let items = (try? context.fetch(descriptor)) ?? []
        var seen = Set<String>()
        var apps: [SearchSourceApp] = []

        for item in items {
            guard let bundleID = item.sourceBundleID, !bundleID.isEmpty, !seen.contains(bundleID) else {
                continue
            }
            seen.insert(bundleID)
            apps.append(SearchSourceApp(
                bundleID: bundleID,
                name: item.sourceAppName?.isEmpty == false ? item.sourceAppName! : bundleID
            ))
        }
        return apps
    }

    private func searchCorpus(for item: ClipboardItem) -> String {
        [
            item.preview,
            item.plainText,
            item.imageText,
            item.webURLString,
            item.colorHex,
            item.sourceAppName,
            item.sourceBundleID,
            item.primaryKind.displayName,
            item.pinboard?.name
        ]
        .compactMap { $0 }
        .joined(separator: "\n")
    }
}
