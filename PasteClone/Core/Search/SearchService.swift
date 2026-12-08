import Foundation

@MainActor
final class SearchService {
    static let defaultPageSize = 120
    static let pageIncrement = 80

    private let store: LocalStore
    private let suggester: VocabularySuggester
    /// sourceApps 结果缓存；clipboard / store 变化时失效。
    private var sourceAppsCache: [SearchSourceApp]?
    nonisolated(unsafe) private var observers: [any NSObjectProtocol] = []

    init(store: LocalStore = .shared, suggester: VocabularySuggester = .shared) {
        self.store = store
        self.suggester = suggester
        let nc = NotificationCenter.default
        for name in [Notification.Name.clipboardItemCaptured, .localStoreDidChange, .localStoreDidReset] {
            let token = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.sourceAppsCache = nil }
            }
            observers.append(token)
        }
    }

    deinit {
        for token in observers {
            NotificationCenter.default.removeObserver(token)
        }
    }

    func search(_ query: SearchQuery, limit: Int = SearchService.defaultPageSize) -> [SearchResultItem] {
        let signpost = HUDSignpost.begin(.searchQuery)
        defer { HUDSignpost.end(.searchQuery, signpost) }

        let pinboards = store.fetchPinboards()
        let parsed = SearchQueryParser.parse(query.text, pinboards: pinboards)

        var merged = query
        merged.text = parsed.freeText
        merged.kinds = query.kinds.union(parsed.kinds)
        merged.pinboardIDs = query.pinboardIDs.union(parsed.pinboardIDs)
        merged.favoritesOnly = query.favoritesOnly || parsed.favoritesOnly
        merged.dateFilter = query.dateFilter ?? parsed.dateFilter

        var extraAppFilter: String?
        if merged.sourceBundleID == nil, let appQuery = parsed.sourceAppQuery, !appQuery.isEmpty {
            let apps = sourceApps()
            let lower = appQuery.lowercased()
            let matches = apps.filter {
                $0.bundleID.lowercased() == lower
                    || $0.name.lowercased() == lower
                    || $0.bundleID.lowercased().contains(lower)
                    || $0.name.lowercased().contains(lower)
            }
            if matches.isEmpty {
                return []
            } else if matches.count == 1 {
                merged.sourceBundleID = matches[0].bundleID
            } else {
                extraAppFilter = lower
            }
        }

        if let extraAppFilter {
            let results = store.search(merged, limit: max(limit * 4, 400))
            let filtered = results.filter { res in
                let bundle = res.item.sourceBundleID?.lowercased() ?? ""
                let name = res.item.sourceAppName?.lowercased() ?? ""
                return bundle.contains(extraAppFilter) || name.contains(extraAppFilter)
            }
            return Array(filtered.prefix(limit))
        }

        return store.search(merged, limit: limit)
    }

    func suggestions(for query: String) -> [String] {
        let parsed = SearchQueryParser.parse(query, pinboards: store.fetchPinboards())
        guard !parsed.freeText.isEmpty else { return [] }
        return suggester.suggestions(for: parsed.freeText)
    }

    func sourceApps(limit: Int = 500) -> [SearchSourceApp] {
        if let sourceAppsCache { return sourceAppsCache }
        let apps = store.sourceApps(limit: limit)
        sourceAppsCache = apps
        return apps
    }
}
