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
    nonisolated(unsafe) private var sourceAppsObserver: (any NSObjectProtocol)?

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

    deinit {
        if let sourceAppsObserver {
            NotificationCenter.default.removeObserver(sourceAppsObserver)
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
        let sourceBundleID = query.sourceBundleID
        let text = query.text.trimmingCharacters(in: .whitespacesAndNewlines)

        var items: [ClipboardItem]
        if !text.isEmpty {
            // 先查 FTS5 全量索引，避免只在前 120 条里做交集导致更早的历史记录搜不到。
            let ftsLimit = max(limit * 4, 500)
            let ftsIDs = SearchIndex.shared.search(text, limit: ftsLimit)
            var matchedByID: [UUID: ClipboardItem] = [:]

            if !ftsIDs.isEmpty {
                let idSet = Set(ftsIDs)
                let ftsDescriptor = FetchDescriptor<ClipboardItem>(
                    predicate: #Predicate { item in
                        idSet.contains(item.id)
                        && (pinboardID == nil || item.pinboard?.id == pinboardID)
                        && (!favoritesOnly || item.isFavorite)
                        && (sourceBundleID == nil || item.sourceBundleID == sourceBundleID)
                    },
                    sortBy: [SortDescriptor(\.lastUsedAt, order: .reverse)]
                )
                let ftsItems = (try? context.fetch(ftsDescriptor)) ?? []
                for item in ftsItems {
                    matchedByID[item.id] = item
                }
            }

            // 补充子串匹配（覆盖词中子串或尚未写入 FTS 的近期条目）
            var fallbackDescriptor = FetchDescriptor<ClipboardItem>(
                predicate: #Predicate { item in
                    (pinboardID == nil || item.pinboard?.id == pinboardID)
                    && (!favoritesOnly || item.isFavorite)
                    && (sourceBundleID == nil || item.sourceBundleID == sourceBundleID)
                },
                sortBy: [SortDescriptor(\.lastUsedAt, order: .reverse)]
            )
            fallbackDescriptor.fetchLimit = max(limit, 200)
            let recentItems = (try? context.fetch(fallbackDescriptor)) ?? []
            for item in recentItems where matchedByID[item.id] == nil {
                if searchCorpus(for: item).localizedStandardContains(text) {
                    matchedByID[item.id] = item
                }
            }

            items = matchedByID.values.sorted { $0.lastUsedAt > $1.lastUsedAt }
        } else {
            // 按 lastUsedAt 倒序：粘贴/再次复制过的条目会顶到最前
            var descriptor = FetchDescriptor<ClipboardItem>(
                predicate: #Predicate { item in
                    (pinboardID == nil || item.pinboard?.id == pinboardID)
                    && (!favoritesOnly || item.isFavorite)
                    && (sourceBundleID == nil || item.sourceBundleID == sourceBundleID)
                },
                sortBy: [SortDescriptor(\.lastUsedAt, order: .reverse)]
            )
            // 只有在没有额外内存过滤条件时才直接施加 fetchLimit，避免过滤后条数不足
            if query.kinds.isEmpty && query.dateFilter == nil {
                descriptor.fetchLimit = limit
            }
            items = (try? context.fetch(descriptor)) ?? []
        }

        if !query.kinds.isEmpty {
            items = items.filter { !$0.kinds.isDisjoint(with: query.kinds) }
        }

        if let dateFilter = query.dateFilter {
            items = items.filter { dateFilter.contains($0.createdAt) }
        }

        if items.count > limit {
            items = Array(items.prefix(limit))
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
