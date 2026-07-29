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
    /// sourceApps 结果缓存；clipboard 变化时失效。
    private var sourceAppsCache: [SearchSourceApp]?
    private var sourceAppsObserver: (any NSObjectProtocol)?

    init(context: ModelContext) {
        self.context = context
        sourceAppsObserver = NotificationCenter.default.addObserver(
            forName: .clipboardItemCaptured,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.sourceAppsCache = nil }
        }
    }

    /// 首屏默认少取一些；滚动到底再 `loadMore`。
    static let defaultPageSize = 120
    static let pageIncrement = 80

    func search(_ query: SearchQuery, limit: Int = SearchService.defaultPageSize) -> [ClipboardItem] {
        let signpost = HUDSignpost.begin(.searchQuery)
        defer { HUDSignpost.end(.searchQuery, signpost) }

        let pinboardID = query.pinboardID
        let favoritesOnly = query.favoritesOnly

        // 按 lastUsedAt 倒序：粘贴/再次复制过的条目会顶到最前
        var descriptor = FetchDescriptor<ClipboardItem>(
            predicate: #Predicate { item in
                (pinboardID == nil || item.pinboard?.id == pinboardID)
                && (!favoritesOnly || item.isFavorite)
            },
            sortBy: [SortDescriptor(\.lastUsedAt, order: .reverse)]
        )
        descriptor.fetchLimit = limit
        var items = (try? context.fetch(descriptor)) ?? []

        let text = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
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

    /// 过滤面板打开时才算；结果缓存到下一次剪贴板捕获。
    func sourceApps(limit: Int = 500) -> [SearchSourceApp] {
        if let sourceAppsCache { return sourceAppsCache }
        var descriptor = FetchDescriptor<ClipboardItem>(
            sortBy: [SortDescriptor(\.lastUsedAt, order: .reverse)]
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
        sourceAppsCache = apps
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
