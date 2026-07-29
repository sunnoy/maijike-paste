import Foundation
import Observation
import SwiftData

@MainActor
@Observable
final class HUDViewModel {
    var items: [ClipboardItem] = []
    var pinboards: [Pinboard] = []
    var sourceApps: [SearchSourceApp] = []
    var query: SearchQuery = .init()
    var selectedIndex: Int = 0
    var selectionAnchorIndex: Int = 0
    var multiSelection: Set<UUID> = []
    var isSearching: Bool = false
    var isPreviewing: Bool = false
    var isFilterPanelPresented: Bool = false
    var canLoadMore: Bool = false

    /// items 的 id → index 查表,O(1) 替换 firstIndex(where:) 线性扫。
    /// 每次 items 重新赋值后同步重建。
    private var itemIndex: [UUID: Int] = [:]
    private var fetchLimit: Int = SearchService.defaultPageSize

    func indexOfItem(id: UUID) -> Int? { itemIndex[id] }

    let search: SearchService
    private let context: ModelContext

    init(context: ModelContext) {
        self.context = context
        self.search = SearchService(context: context)
        reloadPinboards()
        reload()
    }

    /// HUD 弹出前的轻量复位。返回是否还需要在出窗前同步 reload
    ///（搜索/筛选态下内存里的 items 与默认列表不一致，不能拿来当首帧热缓存）。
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
        multiSelection.removeAll()
        selectedIndex = 0
        selectionAnchorIndex = 0
        fetchLimit = SearchService.defaultPageSize
        return hadActiveFilter
    }

    func reload() {
        let signpost = HUDSignpost.begin(.hudReload)
        defer { HUDSignpost.end(.hudReload, signpost) }
        // sourceApps 只在过滤面板打开时算，避免每次 HUD 弹出扫全表。
        if isFilterPanelPresented {
            sourceApps = search.sourceApps()
        }
        items = search.search(query, limit: fetchLimit)
        canLoadMore = items.count >= fetchLimit
        rebuildIndex()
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

    /// 滚近末尾时再拉一页。
    func loadMoreIfNeeded(currentIndex: Int) {
        guard canLoadMore, currentIndex >= items.count - 8 else { return }
        fetchLimit += SearchService.pageIncrement
        let keepSelection = selectedIndex
        items = search.search(query, limit: fetchLimit)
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
        var descriptor = FetchDescriptor<Pinboard>(sortBy: [SortDescriptor(\.sortOrder)])
        descriptor.fetchLimit = 100
        pinboards = (try? context.fetch(descriptor)) ?? []
    }

    func selectPinboard(_ id: UUID?) {
        query.pinboardID = id
        reload()
    }

    func cyclePinboard(forward: Bool) {
        let ids: [UUID?] = [nil] + pinboards.map { Optional($0.id) }
        guard !ids.isEmpty else { return }
        let current = ids.firstIndex(of: query.pinboardID) ?? 0
        let next = forward ? (current + 1) % ids.count : (current - 1 + ids.count) % ids.count
        selectPinboard(ids[next])
    }

    func setSearchText(_ text: String) {
        query.text = text
        scheduleDebouncedReload()
    }

    /// 搜索框输入的高频路径走 debounce —— 用户连打 5 个字符不应该触发 5 次全表 reload,
    /// 等 80ms 没新输入再统一 reload 一次。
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
        query = SearchQuery(pinboardID: item.pinboard?.id)
        isSearching = false
        isFilterPanelPresented = false
        reload()
        if let index = items.firstIndex(where: { $0.id == targetID }) {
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
        item.isFavorite.toggle()
        try? context.save()
    }

    func delete(_ item: ClipboardItem) {
        let id = item.id
        context.delete(item)
        try? context.save()
        SearchIndex.shared.delete(id: id)
        reload()
    }

    func deleteSelected() {
        let selectedItems = orderedMultiSelection()
        let targets = selectedItems.isEmpty ? [selectedItem].compactMap { $0 } : selectedItems
        for item in targets {
            let id = item.id
            context.delete(item)
            SearchIndex.shared.delete(id: id)
        }
        try? context.save()
        clearMultiSelection()
        reload()
    }

    func pin(_ item: ClipboardItem, to pinboard: Pinboard?) {
        item.pinboard = pinboard
        try? context.save()
        // Re-index so pinboard membership changes are searchable.
        SearchIndex.shared.upsert(item: item)
        // If the destination pinboard is shared, push the item up to its CKShare zone.
        if let pinboard, pinboard.isShared {
            let sharing = PinboardSharingCoordinator()
            Task { try? await sharing.uploadNewItem(item, to: pinboard) }
        }
        reload()
    }

    // MARK: - Editing

    var renamingItemID: UUID?
    var editingItemID: UUID?

    func beginRenameSelected() {
        guard let item = selectedItem else { return }
        renamingItemID = item.id
    }

    func endRename(with newTitle: String?) {
        guard let id = renamingItemID,
              let item = items.first(where: { $0.id == id }) else {
            renamingItemID = nil
            return
        }
        if let newTitle, !newTitle.isEmpty {
            item.preview = newTitle
            try? context.save()
            SearchIndex.shared.upsert(item: item)
        }
        renamingItemID = nil
    }

    func beginEditSelected() {
        guard let item = selectedItem else { return }
        editingItemID = item.id
    }

    func endEdit(with newText: String?) {
        guard let id = editingItemID,
              let item = items.first(where: { $0.id == id }) else {
            editingItemID = nil
            return
        }
        if let newText {
            item.plainText = newText
            item.preview = String(newText.prefix(400))
            try? context.save()
            SearchIndex.shared.upsert(item: item)
        }
        editingItemID = nil
    }

    func createNewTextItem(_ text: String = "") {
        let item = ClipboardItem(
            kinds: [.text],
            preview: text.isEmpty ? "New Text Item" : String(text.prefix(400)),
            plainText: text,
            contentHash: "new-\(UUID().uuidString)"
        )
        context.insert(item)
        try? context.save()
        SearchIndex.shared.upsert(item: item)
        reload()
    }

    func createNewPinboard(name: String = "New Pinboard") {
        let board = Pinboard(name: name, sortOrder: pinboards.count, symbolName: "pin")
        context.insert(board)
        try? context.save()
        reloadPinboards()
    }

    // MARK: - Undo

    private var deletedHistory: [(id: UUID, snapshot: PortableItemSnapshot)] = []

    struct PortableItemSnapshot {
        let createdAt: Date
        let sourceBundleID: String?
        let sourceAppName: String?
        let kinds: Set<ClipboardKind>
        let preview: String
        let plainText: String?
        let contentHash: String
    }

    func undoLastAction() {
        guard let last = deletedHistory.popLast() else { return }
        let snap = last.snapshot
        let item = ClipboardItem(
            id: last.id,
            createdAt: snap.createdAt,
            sourceBundleID: snap.sourceBundleID,
            sourceAppName: snap.sourceAppName,
            kinds: snap.kinds,
            preview: snap.preview,
            plainText: snap.plainText,
            contentHash: snap.contentHash
        )
        context.insert(item)
        try? context.save()
        SearchIndex.shared.upsert(item: item)
        reload()
    }

    func deleteAndRemember(_ item: ClipboardItem) {
        let snap = PortableItemSnapshot(
            createdAt: item.createdAt,
            sourceBundleID: item.sourceBundleID,
            sourceAppName: item.sourceAppName,
            kinds: item.kinds,
            preview: item.preview,
            plainText: item.plainText,
            contentHash: item.contentHash
        )
        deletedHistory.append((item.id, snap))
        delete(item)
    }
}
