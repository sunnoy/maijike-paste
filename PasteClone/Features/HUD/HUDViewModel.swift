import CryptoKit
import Foundation
import Observation

@MainActor
@Observable
final class HUDViewModel {
    var items: [ClipboardItem] = []
    private(set) var searchResultsByID: [UUID: SearchResultItem] = [:]
    var pinboards: [Pinboard] = []
    var sourceApps: [SearchSourceApp] = []
    var query: SearchQuery = .init()
    var selectedIndex: Int = 0
    var selectionAnchorIndex: Int = 0
    var multiSelection: Set<UUID> = []
    var revealedItemIDs: Set<UUID> = []
    var isSearching: Bool = false
    var isPreviewing: Bool = false
    var isFilterPanelPresented: Bool = false
    var canLoadMore: Bool = false

    // Editing / creation state
    var renamingItemID: UUID?
    var editingItemID: UUID?
    var isCreatingSnippet: Bool = false
    var isCreatingPinboard: Bool = false

    /// O(1) id -> index lookup table rebuilt whenever `items` changes.
    private var itemIndex: [UUID: Int] = [:]
    private var fetchLimit: Int = SearchService.defaultPageSize

    func indexOfItem(id: UUID) -> Int? { itemIndex[id] }

    let search: SearchService
    let store: LocalStore

    init(store: LocalStore = .shared) {
        self.store = store
        self.search = SearchService(store: store)
        reloadPinboards()
        reload()
    }

    var searchQueryKey: String {
        guard isSearching || !query.text.isEmpty else { return "" }
        return query.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    func matchedTerms(for itemID: UUID) -> [String] {
        searchResultsByID[itemID]?.matchedTerms ?? []
    }

    func isItemPrivate(_ item: ClipboardItem) -> Bool {
        guard let pinboardID = item.pinboardID else { return false }
        return pinboards.first(where: { $0.id == pinboardID })?.isPrivate == true
    }

    func isPrivacyMasked(_ item: ClipboardItem) -> Bool {
        isItemPrivate(item) && !revealedItemIDs.contains(item.id)
    }

    func togglePrivacyReveal(for itemID: UUID) {
        if revealedItemIDs.contains(itemID) {
            revealedItemIDs.remove(itemID)
        } else {
            revealedItemIDs.insert(itemID)
        }
    }

    func revealPrivacy(for itemID: UUID) {
        revealedItemIDs.insert(itemID)
    }

    var smartSearchHints: [SearchHint] {
        let allHints = SearchQueryParser.hints(for: pinboards)
        let existingLower = query.text.lowercased()
        let filtered = allHints.filter { !existingLower.contains($0.token.lowercased()) }
        let lastToken = query.text.split(whereSeparator: \.isWhitespace).last.map(String.init)?.lowercased() ?? ""
        if !lastToken.isEmpty && (lastToken.contains(":") || "type:date:pin:app:is:".contains(lastToken)) {
            let prefixMatched = filtered.filter {
                $0.token.lowercased().hasPrefix(lastToken) || $0.label.lowercased().hasPrefix(lastToken)
            }
            if !prefixMatched.isEmpty {
                return Array(prefixMatched.prefix(8))
            }
        }
        return Array(filtered.prefix(8))
    }

    func applySearchHint(_ hint: SearchHint) {
        let trimmed = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            query.text = hint.token + " "
        } else if let lastRange = query.text.rangeOfCharacter(from: .whitespacesAndNewlines, options: .backwards) {
            let suffix = String(query.text[lastRange.upperBound...]).lowercased()
            if !suffix.isEmpty, hint.token.lowercased().hasPrefix(suffix) {
                query.text = String(query.text[..<lastRange.upperBound]) + hint.token + " "
            } else {
                query.text = trimmed + " " + hint.token + " "
            }
        } else if hint.token.lowercased().hasPrefix(trimmed.lowercased()) && trimmed.contains(":") {
            query.text = hint.token + " "
        } else {
            query.text = trimmed + " " + hint.token + " "
        }
        isSearching = true
        reload()
    }

    var searchSuggestions: [String] {
        guard isSearching else { return [] }
        let trimmed = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, items.isEmpty else { return [] }
        return search.suggestions(for: trimmed)
    }

    /// Lightweight reset before presenting the HUD. Returns whether a synchronous reload is required.
    @discardableResult
    func prepareForShow() -> Bool {
        debounceTask?.cancel()
        let hadActiveFilter =
            !query.text.isEmpty
            || !query.kinds.isEmpty
            || query.sourceBundleID != nil
            || query.dateFilter != nil
            || query.favoritesOnly

        query.text = ""
        query.kinds.removeAll()
        query.sourceBundleID = nil
        query.dateFilter = nil
        query.favoritesOnly = false
        isFilterPanelPresented = false
        isSearching = false
        isPreviewing = false
        isCreatingSnippet = false
        isCreatingPinboard = false
        renamingItemID = nil
        editingItemID = nil
        multiSelection.removeAll()
        revealedItemIDs.removeAll()
        selectedIndex = 0
        selectionAnchorIndex = 0
        fetchLimit = SearchService.defaultPageSize
        return hadActiveFilter
    }

    func reload() {
        let signpost = HUDSignpost.begin(.hudReload)
        defer { HUDSignpost.end(.hudReload, signpost) }
        if isFilterPanelPresented {
            sourceApps = search.sourceApps()
        }
        let results = search.search(query, limit: fetchLimit)
        items = results.map(\.item)
        searchResultsByID = Dictionary(uniqueKeysWithValues: results.map { ($0.id, $0) })
        canLoadMore = items.count >= fetchLimit
        rebuildIndex()
        multiSelection = multiSelection.filter { itemIndex[$0] != nil }
        if items.isEmpty {
            selectedIndex = 0
            selectionAnchorIndex = 0
        } else {
            selectedIndex = min(selectedIndex, items.count - 1)
            selectionAnchorIndex = min(selectionAnchorIndex, items.count - 1)
        }
    }

    func ensureSourceApps() {
        if sourceApps.isEmpty {
            sourceApps = search.sourceApps()
        }
    }

    func loadMoreIfNeeded(currentIndex: Int) {
        guard canLoadMore, currentIndex >= items.count - 8 else { return }
        fetchLimit += SearchService.pageIncrement
        let keepSelection = selectedIndex
        let results = search.search(query, limit: fetchLimit)
        items = results.map(\.item)
        searchResultsByID = Dictionary(uniqueKeysWithValues: results.map { ($0.id, $0) })
        canLoadMore = items.count >= fetchLimit
        rebuildIndex()
        selectedIndex = min(keepSelection, max(0, items.count - 1))
    }

    private func rebuildIndex() {
        var idx: [UUID: Int] = [:]
        idx.reserveCapacity(items.count)
        for (i, item) in items.enumerated() { idx[item.id] = i }
        itemIndex = idx
    }

    func reloadPinboards() {
        pinboards = store.fetchPinboards()
        let validIDs = Set(pinboards.map(\.id))
        query.pinboardIDs = query.pinboardIDs.intersection(validIDs)
    }

    func selectPinboard(_ id: UUID?, additive: Bool = false) {
        guard let id else {
            query.pinboardIDs.removeAll()
            reload()
            return
        }
        if additive {
            if query.pinboardIDs.contains(id) {
                query.pinboardIDs.remove(id)
            } else {
                query.pinboardIDs.insert(id)
            }
        } else if query.pinboardIDs == [id] {
            query.pinboardIDs.removeAll()
        } else {
            query.pinboardIDs = [id]
        }
        reload()
    }

    func cyclePinboard(forward: Bool) {
        let ids: [UUID?] = [nil] + pinboards.map { Optional($0.id) }
        guard !ids.isEmpty else { return }
        let currentID: UUID? = query.pinboardIDs.count == 1 ? query.pinboardIDs.first : nil
        let current = ids.firstIndex(of: currentID) ?? 0
        let next = forward ? (current + 1) % ids.count : (current - 1 + ids.count) % ids.count
        if let nextID = ids[next] {
            query.pinboardIDs = [nextID]
        } else {
            query.pinboardIDs.removeAll()
        }
        reload()
    }

    func setSearchText(_ text: String) {
        query.text = text
        scheduleDebouncedReload()
    }

    private var debounceTask: Task<Void, Never>?
    private func scheduleDebouncedReload() {
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled, let self else { return }
            self.reload()
        }
    }

    func beginSearch(with text: String = "") {
        isSearching = true
        if !text.isEmpty {
            query.text += text
            reload()
        }
    }

    func clearSearch() {
        query.text = ""
        query.kinds.removeAll()
        query.sourceBundleID = nil
        query.dateFilter = nil
        query.favoritesOnly = false
        isFilterPanelPresented = false
        reload()
    }

    func toggleKind(_ kind: ClipboardKind) {
        if query.kinds.contains(kind) {
            query.kinds.remove(kind)
        } else {
            query.kinds.insert(kind)
        }
        reload()
    }

    func selectSourceApp(_ bundleID: String?) {
        query.sourceBundleID = bundleID
        reload()
    }

    func selectDateFilter(_ dateFilter: SearchDateFilter?) {
        query.dateFilter = dateFilter
        reload()
    }

    func setFavoritesOnly(_ isOn: Bool) {
        query.favoritesOnly = isOn
        reload()
    }

    func moveSelection(by delta: Int) {
        guard !items.isEmpty else { return }
        selectedIndex = max(0, min(items.count - 1, selectedIndex + delta))
        selectionAnchorIndex = selectedIndex
        loadMoreIfNeeded(currentIndex: selectedIndex)
    }

    func extendSelection(by delta: Int) {
        guard !items.isEmpty else { return }
        selectedIndex = max(0, min(items.count - 1, selectedIndex + delta))
        let bounds = min(selectionAnchorIndex, selectedIndex)...max(selectionAnchorIndex, selectedIndex)
        multiSelection = Set(bounds.compactMap { items.indices.contains($0) ? items[$0].id : nil })
    }

    func selectRange(to index: Int) {
        guard items.indices.contains(index) else { return }
        let anchor = items.indices.contains(selectionAnchorIndex) ? selectionAnchorIndex : index
        selectedIndex = index
        let bounds = min(anchor, index)...max(anchor, index)
        multiSelection = Set(bounds.map { items[$0].id })
    }

    func selectAll() {
        multiSelection = Set(items.map(\.id))
    }

    func jumpToFirst() {
        guard !items.isEmpty else { return }
        selectedIndex = 0
        selectionAnchorIndex = 0
    }

    func jumpToLast() {
        guard !items.isEmpty else { return }
        selectedIndex = items.count - 1
        selectionAnchorIndex = selectedIndex
    }

    func showSelectedInOrigin() {
        guard let item = selectedItem else { return }
        let targetID = item.id
        query = SearchQuery(pinboardIDs: item.pinboardID.map { [$0] } ?? [])
        isSearching = false
        isFilterPanelPresented = false
        reload()
        if let index = indexOfItem(id: targetID) {
            jumpToIndex(index)
        }
    }

    func jumpToIndex(_ index: Int) {
        guard items.indices.contains(index) else { return }
        selectedIndex = index
        selectionAnchorIndex = index
    }

    var selectedItem: ClipboardItem? {
        items.indices.contains(selectedIndex) ? items[selectedIndex] : nil
    }

    func toggleMultiSelect(at index: Int) {
        guard items.indices.contains(index) else { return }
        let id = items[index].id
        if multiSelection.contains(id) {
            multiSelection.remove(id)
        } else {
            multiSelection.insert(id)
        }
        selectedIndex = index
        selectionAnchorIndex = index
    }

    func orderedMultiSelection() -> [ClipboardItem] {
        items.filter { multiSelection.contains($0.id) }
    }

    func clearMultiSelection() {
        multiSelection.removeAll()
        selectionAnchorIndex = selectedIndex
    }

    func toggleFavorite(_ item: ClipboardItem) {
        try? store.setFavorite(id: item.id, isFavorite: !item.isFavorite)
        reload()
    }

    func delete(_ item: ClipboardItem) {
        try? store.deleteItems(ids: [item.id])
        multiSelection.remove(item.id)
        reload()
    }

    func deleteSelected() {
        let selectedItems = orderedMultiSelection()
        let targets = selectedItems.isEmpty ? [selectedItem].compactMap { $0 } : selectedItems
        guard !targets.isEmpty else { return }
        try? store.deleteItems(ids: targets.map(\.id))
        clearMultiSelection()
        reload()
    }

    func pin(_ item: ClipboardItem, to pinboard: Pinboard?) {
        pin(itemIDs: [item.id], to: pinboard?.id)
    }

    func pin(itemIDs: [UUID], to pinboardID: UUID?) {
        guard !itemIDs.isEmpty else { return }
        try? store.pin(itemIDs: itemIDs, to: pinboardID)
        reload()
    }

    func reorderPinboards(orderedIDs: [UUID]) {
        guard !orderedIDs.isEmpty else { return }
        try? store.reorderPinboards(orderedIDs: orderedIDs)
        reloadPinboards()
    }

    // MARK: - Inline Rename (⌘R) & Edit (⌘E)

    func beginRenameSelected() {
        guard let item = selectedItem else { return }
        renamingItemID = item.id
    }

    func beginRename(id: UUID) {
        renamingItemID = id
    }

    func renameItem(id: UUID, to newTitle: String?) {
        let trimmed = newTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = (trimmed?.isEmpty == false) ? trimmed : nil
        try? store.updateTitle(id: id, title: normalized)
        if renamingItemID == id {
            renamingItemID = nil
        }
        reload()
    }

    func endRename(with newTitle: String?) {
        guard let id = renamingItemID else { return }
        renameItem(id: id, to: newTitle)
    }

    func cancelRename() {
        renamingItemID = nil
    }

    func beginEditSelected() {
        guard let item = selectedItem else { return }
        let kind = item.primaryKind
        guard kind == .text || kind == .richText || kind == .html || kind == .link else { return }
        editingItemID = item.id
    }

    func endEdit(plainText: String, webURLString: String? = nil) {
        guard let id = editingItemID else { return }
        try? store.updateContent(id: id, plainText: plainText, webURLString: webURLString)
        editingItemID = nil
        reload()
    }

    func cancelEdit() {
        editingItemID = nil
    }

    // MARK: - Quick Create

    func createNewTextItem(_ text: String = "", title: String? = nil) {
        let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedTitle = (trimmedTitle?.isEmpty == false) ? trimmedTitle : nil
        let targetPinboardID = query.pinboardIDs.count == 1 ? query.pinboardIDs.first : nil
        let preview = text.isEmpty ? (normalizedTitle ?? "New Text Item") : String(text.prefix(400))
        let uniqueHash = "snippet-\(UUID().uuidString)"
        let item = ClipboardItem(
            kinds: [.text],
            title: normalizedTitle,
            preview: preview,
            plainText: text,
            contentHash: uniqueHash,
            pinboardID: targetPinboardID
        )
        _ = try? store.insertItem(item)
        reload()
    }

    func createNewPinboard(
        name: String = "New Pinboard",
        symbolName: String = "pin",
        colorToken: String? = nil,
        isPrivate: Bool = false
    ) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? "New Pinboard" : trimmed
        _ = try? store.createPinboard(
            name: finalName,
            symbolName: symbolName,
            colorToken: colorToken,
            isPrivate: isPrivate
        )
        reloadPinboards()
    }

    // MARK: - Undo

    private var deletedHistory: [DeletedSnapshot] = []

    private struct DeletedSnapshot {
        let item: ClipboardItem
        let thumbnailData: Data?
        let imageFullData: Data?
        let rtfData: Data?
        let htmlData: Data?
        let rawPasteboardItems: Data?
    }

    func undoLastAction() {
        guard let last = deletedHistory.popLast() else { return }
        _ = try? store.insertItem(
            last.item,
            thumbnailData: last.thumbnailData,
            imageFullData: last.imageFullData,
            rtfData: last.rtfData,
            htmlData: last.htmlData,
            rawPasteboardItems: last.rawPasteboardItems
        )
        reload()
    }

    func deleteAndRemember(_ item: ClipboardItem) {
        let snap = DeletedSnapshot(
            item: item,
            thumbnailData: store.blobData(for: item.thumbnailHash),
            imageFullData: store.blobData(for: item.imageFullHash),
            rtfData: store.blobData(for: item.rtfHash),
            htmlData: store.blobData(for: item.htmlHash),
            rawPasteboardItems: store.blobData(for: item.rawItemsHash)
        )
        deletedHistory.append(snap)
        if deletedHistory.count > 50 {
            deletedHistory.removeFirst(deletedHistory.count - 50)
        }
        delete(item)
    }
}
