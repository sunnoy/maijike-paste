import AppKit
import ImageIO
import Observation
import SwiftUI

// MARK: - Horizontal Scroll Mapper

enum HorizontalScrollMapper {
    static func horizontalDelta(
        scrollingDeltaX: CGFloat,
        scrollingDeltaY: CGFloat,
        hasPreciseDeltas: Bool,
        sensitivity: CGFloat = 36.0
    ) -> CGFloat {
        if hasPreciseDeltas && abs(scrollingDeltaX) >= abs(scrollingDeltaY) {
            return 0
        }
        guard scrollingDeltaY != 0 else { return 0 }
        if hasPreciseDeltas {
            return -scrollingDeltaY
        }
        return -scrollingDeltaY * sensitivity
    }
}

// MARK: - SwiftUI Bridge

struct HUDCollectionRepresentable: NSViewControllerRepresentable {
    @Bindable var viewModel: HUDViewModel
    let onCommit: () -> Void
    let onPasteItem: (ClipboardItem) -> Void
    let onItemAction: (ItemAction, ClipboardItem) -> Void

    func makeNSViewController(context: Context) -> HUDCollectionController {
        HUDCollectionController(
            viewModel: viewModel,
            onCommit: onCommit,
            onPasteItem: onPasteItem,
            onItemAction: onItemAction
        )
    }

    func updateNSViewController(_ controller: HUDCollectionController, context: Context) {
        controller.update(
            viewModel: viewModel,
            onCommit: onCommit,
            onPasteItem: onPasteItem,
            onItemAction: onItemAction
        )
    }
}

// MARK: - Smooth Horizontal ScrollView

final class HUDHorizontalScrollView: NSScrollView {
    var onWheelEvent: ((NSEvent) -> Bool)?

    override func scrollWheel(with event: NSEvent) {
        if let onWheelEvent, onWheelEvent(event) {
            return
        }
        super.scrollWheel(with: event)
    }
}

// MARK: - Collection Controller

@MainActor
final class HUDCollectionController: NSViewController, NSCollectionViewDelegate, NSCollectionViewDelegateFlowLayout {
    private var viewModel: HUDViewModel
    private var onCommit: () -> Void
    private var onPasteItem: (ClipboardItem) -> Void
    private var onItemAction: (ItemAction, ClipboardItem) -> Void

    private let scrollView = HUDHorizontalScrollView()
    private let collectionView = NSCollectionView()
    private var dataSource: NSCollectionViewDiffableDataSource<Section, UUID>!

    private var lastAppliedIDs: [UUID] = []
    private var lastItemRevisions: [UUID: Int] = [:]
    private var lastSearchKey: String = ""
    private var lastMaskedIDs: Set<UUID> = []
    private var lastSelectedIndex: Int = -1
    private var lastMultiSelection: Set<UUID> = []
    private var lastRenamingItemID: UUID?

    private var colorFormatIndices: [UUID: Int] = [:]
    private var targetScrollX: CGFloat?

    enum Section { case main }

    nonisolated(unsafe) private var windowObservers: [any NSObjectProtocol] = []
    private var scrollObserversAttached = false
    private var isLiveScrolling = false
    private var observationActive = false

    deinit {
        NotificationCenter.default.removeObserver(self)
        for obs in windowObservers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    init(
        viewModel: HUDViewModel,
        onCommit: @escaping () -> Void,
        onPasteItem: @escaping (ClipboardItem) -> Void,
        onItemAction: @escaping (ItemAction, ClipboardItem) -> Void
    ) {
        self.viewModel = viewModel
        self.onCommit = onCommit
        self.onPasteItem = onPasteItem
        self.onItemAction = onItemAction
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        self.view = NSView()
        view.wantsLayer = true

        setupCollectionView()
        setupScrollView()

        view.addSubview(scrollView)
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        configureDataSource()
        startObservation()
    }

    private func setupCollectionView() {
        let layout = NSCollectionViewFlowLayout()
        layout.scrollDirection = .horizontal
        layout.minimumLineSpacing = 24
        layout.minimumInteritemSpacing = 24
        layout.sectionInset = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        layout.itemSize = NSSize(width: 120, height: 100)
        collectionView.collectionViewLayout = layout
        collectionView.isSelectable = false
        collectionView.allowsMultipleSelection = false
        collectionView.allowsEmptySelection = true
        collectionView.backgroundColors = [.clear]
        collectionView.delegate = self
        collectionView.setDraggingSourceOperationMask([.copy, .move], forLocal: false)
        collectionView.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        collectionView.register(HUDCardCell.self, forItemWithIdentifier: HUDCardCell.identifier)
    }

    func collectionView(
        _ collectionView: NSCollectionView,
        layout collectionViewLayout: NSCollectionViewLayout,
        sizeForItemAt indexPath: IndexPath
    ) -> NSSize {
        currentItemSize()
    }

    func collectionView(
        _ collectionView: NSCollectionView,
        canDragItemsAt indexPaths: Set<IndexPath>,
        with event: NSEvent
    ) -> Bool {
        !indexPaths.isEmpty
    }

    func collectionView(
        _ collectionView: NSCollectionView,
        pasteboardWriterForItemAt indexPath: IndexPath
    ) -> (any NSPasteboardWriting)? {
        guard viewModel.items.indices.contains(indexPath.item) else { return nil }
        let item = viewModel.items[indexPath.item]
        return HUDCardPasteboardWriter.writer(for: item, blobs: viewModel.store.blobs)
    }

    private func currentItemSize() -> NSSize {
        var hostH = view.bounds.height
        if collectionView.bounds.height > 1 {
            hostH = min(hostH, collectionView.bounds.height)
        }
        if scrollView.contentView.bounds.height > 1 {
            hostH = min(hostH, scrollView.contentView.bounds.height)
        }
        let maxAllowed = floor(hostH * 0.88)
        let h: CGFloat
        if maxAllowed >= 80 {
            h = min(480, maxAllowed)
        } else if maxAllowed >= 20 {
            h = maxAllowed
        } else {
            h = 16
        }
        let compact = UserDefaults.standard.bool(forKey: "compactMode")
        let aspect: CGFloat = compact ? (140.0 / 130.0) : (200.0 / 195.0)
        return NSSize(width: max(40, h * aspect), height: max(16, h))
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        guard let flow = collectionView.collectionViewLayout as? NSCollectionViewFlowLayout else { return }
        guard view.bounds.height >= 80 else { return }
        let newSize = currentItemSize()
        if abs(flow.itemSize.height - newSize.height) > 0.5
            || abs(flow.itemSize.width - newSize.width) > 0.5 {
            flow.itemSize = newSize
            flow.invalidateLayout()
        }
    }

    private func setupScrollView() {
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.drawsBackground = false
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets()
        scrollView.documentView = collectionView
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.onWheelEvent = { [weak self] event in
            self?.handleWheelEvent(event) ?? false
        }
    }

    @discardableResult
    func handleWheelEvent(_ event: NSEvent) -> Bool {
        if event.phase == .began || event.phase == .ended || event.phase == .cancelled
            || event.momentumPhase == .ended || event.momentumPhase == .cancelled {
            targetScrollX = nil
        }

        let delta = HorizontalScrollMapper.horizontalDelta(
            scrollingDeltaX: event.scrollingDeltaX,
            scrollingDeltaY: event.scrollingDeltaY,
            hasPreciseDeltas: event.hasPreciseScrollingDeltas
        )
        guard delta != 0 else { return false }

        let visible = scrollView.contentView.bounds
        let maxX = max(0, collectionView.bounds.width - visible.width)
        guard maxX > 0 else { return true }

        let baseX = targetScrollX ?? visible.origin.x
        let nextX = max(0, min(maxX, baseX + delta))
        targetScrollX = nextX

        if event.hasPreciseScrollingDeltas {
            scrollView.contentView.setBoundsOrigin(NSPoint(x: nextX, y: visible.origin.y))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            maybeLoadMoreFromScroll()
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.10
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                scrollView.contentView.animator().setBoundsOrigin(NSPoint(x: nextX, y: visible.origin.y))
            } completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.scrollView.reflectScrolledClipView(self.scrollView.contentView)
                    self.maybeLoadMoreFromScroll()
                }
            }
        }
        return true
    }

    private func configureDataSource() {
        dataSource = NSCollectionViewDiffableDataSource<Section, UUID>(
            collectionView: collectionView
        ) { [weak self] cv, indexPath, id in
            let cell = cv.makeItem(withIdentifier: HUDCardCell.identifier, for: indexPath) as! HUDCardCell
            guard let self else { return cell }
            let lookup: ClipboardItem? = {
                if let i = self.viewModel.indexOfItem(id: id),
                   self.viewModel.items.indices.contains(i) {
                    return self.viewModel.items[i]
                }
                return self.viewModel.items.first(where: { $0.id == id })
            }()
            if let clip = lookup {
                let idx = self.viewModel.indexOfItem(id: id) ?? indexPath.item
                self.configureCell(cell, item: clip, index: idx)
            }
            return cell
        }
    }

    private func configureCell(_ cell: HUDCardCell, item: ClipboardItem, index idx: Int) {
        let isSelected = idx == viewModel.selectedIndex
        let isMultiSelected = viewModel.multiSelection.contains(item.id)
        let isMultiActive = !viewModel.multiSelection.isEmpty
        let matchedTerms = viewModel.matchedTerms(for: item.id)
        let isMasked = viewModel.isPrivacyMasked(item)
        cell.configure(
            item: item,
            index: idx,
            isSelected: isSelected,
            isMultiSelected: isMultiSelected,
            isMultiSelectActive: isMultiActive,
            cardSize: currentItemSize(),
            colorFormatIndex: colorFormatIndices[item.id] ?? 0,
            searchMatchedTerms: matchedTerms,
            searchQueryKey: viewModel.searchQueryKey,
            isPrivacyMasked: isMasked,
            pinboards: viewModel.pinboards,
            store: viewModel.store,
            onCardClick: { [weak self] clicked, modifiers, clickCount, inHeaderTitle in
                self?.handleCardInteraction(
                    clicked,
                    modifiers: modifiers,
                    clickCount: clickCount,
                    inHeaderTitle: inHeaderTitle
                )
            },
            onBeginDrag: { [weak self] draggedItem, containerView, downEvent in
                self?.beginDrag(for: draggedItem, from: containerView, with: downEvent)
            },
            onRenameCommit: { [weak self] itemID, newTitle in
                self?.viewModel.renameItem(id: itemID, to: newTitle)
            },
            onRenameCancel: { [weak self] in
                self?.viewModel.cancelRename()
            },
            onTogglePrivacyReveal: { [weak self] itemID in
                self?.viewModel.togglePrivacyReveal(for: itemID)
            },
            onContextAction: { [weak self] action in
                self?.onItemAction(action, item)
            }
        )
    }

    private func handleCardInteraction(
        _ item: ClipboardItem,
        modifiers: NSEvent.ModifierFlags,
        clickCount: Int,
        inHeaderTitle: Bool
    ) {
        guard let idx = viewModel.indexOfItem(id: item.id) else { return }

        if modifiers.contains(.command) {
            viewModel.toggleMultiSelect(at: idx)
            return
        }
        if modifiers.contains(.shift) {
            viewModel.selectRange(to: idx)
            return
        }

        if !viewModel.multiSelection.isEmpty {
            viewModel.clearMultiSelection()
        }
        viewModel.jumpToIndex(idx)

        if clickCount >= 2 {
            if inHeaderTitle {
                viewModel.beginRename(id: item.id)
                return
            }
            onPasteItem(item)
            return
        }

        if item.primaryKind == .color {
            let nextFormat = ((colorFormatIndices[item.id] ?? 0) + 1) % 3
            colorFormatIndices[item.id] = nextFormat
            if let cell = collectionView.item(at: IndexPath(item: idx, section: 0)) as? HUDCardCell {
                cell.updateColorFormatIndex(nextFormat)
            }
        }
    }

    private func beginDrag(for item: ClipboardItem, from sourceView: NSView, with event: NSEvent) {
        let dragItems: [ClipboardItem]
        if viewModel.multiSelection.contains(item.id) && !viewModel.multiSelection.isEmpty {
            let ordered = viewModel.orderedMultiSelection()
            dragItems = ordered.isEmpty ? [item] : ordered
        } else {
            dragItems = [item]
        }

        var draggingItems: [NSDraggingItem] = []
        draggingItems.reserveCapacity(dragItems.count)

        for (offset, dragItem) in dragItems.enumerated() {
            let writer = HUDCardPasteboardWriter.writer(for: dragItem, blobs: viewModel.store.blobs)
            let sessionItem = NSDraggingItem(pasteboardWriter: writer)
            let snapshotImage = renderDragImage(for: dragItem, fallbackView: sourceView)
            var frame = sourceView.bounds
            frame.origin.x += CGFloat(offset) * 8
            frame.origin.y -= CGFloat(offset) * 8
            sessionItem.setDraggingFrame(frame, contents: snapshotImage)
            draggingItems.append(sessionItem)
        }

        guard !draggingItems.isEmpty else { return }
        if let container = sourceView as? HUDCardContainerView {
            container.beginDraggingSession(with: draggingItems, event: event, source: container)
        } else {
            sourceView.beginDraggingSession(with: draggingItems, event: event, source: self as? (any NSDraggingSource) ?? DragSourceFallback.shared)
        }
    }

    private func renderDragImage(for item: ClipboardItem, fallbackView: NSView) -> NSImage {
        if let idx = viewModel.indexOfItem(id: item.id),
           let cell = collectionView.item(at: IndexPath(item: idx, section: 0)) as? HUDCardCell,
           let rep = cell.view.bitmapImageRepForCachingDisplay(in: cell.view.bounds) {
            cell.view.cacheDisplay(in: cell.view.bounds, to: rep)
            let img = NSImage(size: cell.view.bounds.size)
            img.addRepresentation(rep)
            return img
        }
        let img = NSImage(size: fallbackView.bounds.size)
        if let rep = fallbackView.bitmapImageRepForCachingDisplay(in: fallbackView.bounds) {
            fallbackView.cacheDisplay(in: fallbackView.bounds, to: rep)
            img.addRepresentation(rep)
        }
        return img
    }

    // MARK: - Observation

    private func startObservation() {
        guard !observationActive else { return }
        observationActive = true
        scheduleObservation()
    }

    private func stopObservation() {
        observationActive = false
    }

    private func scheduleObservation() {
        guard observationActive else { return }
        withObservationTracking {
            _ = viewModel.items
            _ = viewModel.pinboards
            _ = viewModel.selectedIndex
            _ = viewModel.multiSelection
            _ = viewModel.revealedItemIDs
            _ = viewModel.renamingItemID
            _ = viewModel.searchQueryKey
            _ = viewModel.canLoadMore
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.observationActive else { return }
                self.tick()
                self.scheduleObservation()
            }
        }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        stopObservation()
        if let panel = view.window as? HUDPanel {
            panel.scrollHandler = nil
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        startObservation()
        attachWindowObserversIfNeeded()
        attachScrollObservers()
        if let panel = view.window as? HUDPanel {
            panel.scrollHandler = { [weak self] event in
                self?.handleWheelEvent(event) ?? false
            }
        }
        view.layoutSubtreeIfNeeded()
        if let flow = collectionView.collectionViewLayout as? NSCollectionViewFlowLayout {
            flow.itemSize = currentItemSize()
            flow.invalidateLayout()
        }
        applySnapshot(animated: false)
    }

    private func attachWindowObserversIfNeeded() {
        guard windowObservers.isEmpty, let window = view.window else { return }
        let nc = NotificationCenter.default
        let becomeKey = nc.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.onWindowDidBecomeKey() }
        }
        windowObservers = [becomeKey]
    }

    private func attachScrollObservers() {
        guard !scrollObserversAttached else { return }
        scrollObserversAttached = true
        let nc = NotificationCenter.default
        nc.addObserver(
            self,
            selector: #selector(scrollWillStartLive),
            name: NSScrollView.willStartLiveScrollNotification,
            object: scrollView
        )
        nc.addObserver(
            self,
            selector: #selector(scrollDidEndLive),
            name: NSScrollView.didEndLiveScrollNotification,
            object: scrollView
        )
        nc.addObserver(
            self,
            selector: #selector(scrollBoundsChanged),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
    }

    @objc private func scrollWillStartLive() {
        isLiveScrolling = true
        targetScrollX = nil
    }

    @objc private func scrollDidEndLive() {
        isLiveScrolling = false
        targetScrollX = nil
        tick()
        maybeLoadMoreFromScroll()
    }

    @objc private func scrollBoundsChanged() {
        maybeLoadMoreFromScroll()
    }

    private func maybeLoadMoreFromScroll() {
        let visible = scrollView.contentView.bounds
        let contentWidth = collectionView.bounds.width
        guard contentWidth > visible.width else { return }
        if visible.maxX >= contentWidth - visible.width * 2 {
            let lastVisible = collectionView.indexPathsForVisibleItems().map(\.item).max() ?? 0
            viewModel.loadMoreIfNeeded(currentIndex: lastVisible)
        }
    }

    private func onWindowDidBecomeKey() {
        startObservation()
        if let panel = view.window as? HUDPanel {
            panel.scrollHandler = { [weak self] event in
                self?.handleWheelEvent(event) ?? false
            }
        }
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        if let flow = collectionView.collectionViewLayout as? NSCollectionViewFlowLayout {
            flow.itemSize = currentItemSize()
            flow.invalidateLayout()
        }
        applySnapshot(animated: false)
    }

    private func currentMaskedIDs(for items: [ClipboardItem]) -> Set<UUID> {
        var result = Set<UUID>()
        for item in items where viewModel.isPrivacyMasked(item) {
            result.insert(item.id)
        }
        return result
    }

    private func tick() {
        if isLiveScrolling { return }
        let items = viewModel.items
        let ids = items.map(\.id)
        let revisions = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.revision) })
        let searchKey = viewModel.searchQueryKey
        let maskedIDs = currentMaskedIDs(for: items)

        if ids != lastAppliedIDs
            || revisions != lastItemRevisions
            || searchKey != lastSearchKey
            || maskedIDs != lastMaskedIDs {
            applySnapshot(animated: true)
        } else {
            let curSelected = viewModel.selectedIndex
            let curMulti = viewModel.multiSelection
            if curSelected != lastSelectedIndex || curMulti != lastMultiSelection {
                updateSelectionVisuals(
                    previousIndex: lastSelectedIndex,
                    currentIndex: curSelected,
                    previousMulti: lastMultiSelection,
                    currentMulti: curMulti
                )
                lastSelectedIndex = curSelected
                lastMultiSelection = curMulti
                scrollToSelectedIfNeeded()
            }
        }

        let renamingID = viewModel.renamingItemID
        if renamingID != lastRenamingItemID {
            let previousID = lastRenamingItemID
            lastRenamingItemID = renamingID
            if let previousID, previousID != renamingID,
               let prevIdx = viewModel.indexOfItem(id: previousID),
               let prevCell = collectionView.item(at: IndexPath(item: prevIdx, section: 0)) as? HUDCardCell {
                prevCell.cancelInlineRenameIfNeeded()
            }
            if let renamingID, let idx = viewModel.indexOfItem(id: renamingID) {
                viewModel.jumpToIndex(idx)
                scrollToSelectedIfNeeded()
                if let cell = collectionView.item(at: IndexPath(item: idx, section: 0)) as? HUDCardCell {
                    cell.beginInlineRename()
                }
            }
        }
    }

    private func applySnapshot(animated: Bool) {
        let items = viewModel.items
        let ids = items.map(\.id)
        let revisions = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.revision) })
        let searchKey = viewModel.searchQueryKey
        let maskedIDs = currentMaskedIDs(for: items)

        let existingIDSet = Set(lastAppliedIDs)
        var reconfigureSet = Set<UUID>()
        if searchKey != lastSearchKey {
            reconfigureSet = Set(ids.filter { existingIDSet.contains($0) })
        } else {
            for item in items where existingIDSet.contains(item.id) {
                let revChanged = lastItemRevisions[item.id] != item.revision
                let maskChanged = lastMaskedIDs.contains(item.id) != maskedIDs.contains(item.id)
                if revChanged || maskChanged {
                    reconfigureSet.insert(item.id)
                }
            }
        }

        let structuralChanged = (ids != lastAppliedIDs)
        lastAppliedIDs = ids
        lastItemRevisions = revisions
        lastSearchKey = searchKey
        lastMaskedIDs = maskedIDs

        if structuralChanged {
            var snapshot = NSDiffableDataSourceSnapshot<Section, UUID>()
            snapshot.appendSections([.main])
            snapshot.appendItems(ids, toSection: .main)
            dataSource.apply(snapshot, animatingDifferences: animated) { [weak self] in
                guard let self else { return }
                self.lastSelectedIndex = self.viewModel.selectedIndex
                self.lastMultiSelection = self.viewModel.multiSelection
                if !reconfigureSet.isEmpty {
                    self.reconfigureVisibleCells(matching: reconfigureSet)
                }
                self.refreshAllVisibleSelectionStates()
                self.scrollToSelectedIfNeeded()
            }
        } else {
            if !reconfigureSet.isEmpty {
                reconfigureVisibleCells(matching: reconfigureSet)
            }
            lastSelectedIndex = viewModel.selectedIndex
            lastMultiSelection = viewModel.multiSelection
            refreshAllVisibleSelectionStates()
            scrollToSelectedIfNeeded()
        }
    }

    private func reconfigureVisibleCells(matching changedIDs: Set<UUID>) {
        guard !changedIDs.isEmpty else { return }
        for indexPath in collectionView.indexPathsForVisibleItems() {
            let i = indexPath.item
            guard viewModel.items.indices.contains(i) else { continue }
            let item = viewModel.items[i]
            guard changedIDs.contains(item.id),
                  let cell = collectionView.item(at: indexPath) as? HUDCardCell else { continue }
            configureCell(cell, item: item, index: i)
        }
    }

    private func updateSelectionVisuals(
        previousIndex: Int,
        currentIndex: Int,
        previousMulti: Set<UUID>,
        currentMulti: Set<UUID>
    ) {
        let changedMulti = previousMulti.symmetricDifference(currentMulti)
        let isMultiActive = !currentMulti.isEmpty
        let multiActiveChanged = previousMulti.isEmpty != currentMulti.isEmpty
        let visibleIndexPaths = collectionView.indexPathsForVisibleItems()

        for indexPath in visibleIndexPaths {
            let i = indexPath.item
            guard viewModel.items.indices.contains(i) else { continue }
            let item = viewModel.items[i]
            guard let cell = collectionView.item(at: indexPath) as? HUDCardCell else { continue }
            cell.setSelected(i == currentIndex)
            if changedMulti.contains(item.id) {
                cell.setMultiSelected(currentMulti.contains(item.id))
            }
            if multiActiveChanged || i < 9 {
                cell.updateShortcutBadge(index: i, isMultiSelectActive: isMultiActive)
            }
        }
    }

    private func refreshAllVisibleSelectionStates() {
        let isMultiActive = !viewModel.multiSelection.isEmpty
        for indexPath in collectionView.indexPathsForVisibleItems() {
            let i = indexPath.item
            guard viewModel.items.indices.contains(i) else { continue }
            guard let cell = collectionView.item(at: indexPath) as? HUDCardCell else { continue }
            let item = viewModel.items[i]
            cell.setSelected(i == viewModel.selectedIndex)
            cell.setMultiSelected(viewModel.multiSelection.contains(item.id))
            cell.updateShortcutBadge(index: i, isMultiSelectActive: isMultiActive)
        }
    }

    private func scrollToSelectedIfNeeded() {
        let idx = viewModel.selectedIndex
        guard viewModel.items.indices.contains(idx) else { return }
        let path = IndexPath(item: idx, section: 0)
        guard let layoutAttrs = collectionView.layoutAttributesForItem(at: path) else { return }
        let target = layoutAttrs.frame
        let visible = scrollView.contentView.bounds

        if target.minX >= visible.minX && target.maxX <= visible.maxX {
            return
        }

        let newOriginX: CGFloat
        if target.minX < visible.minX {
            newOriginX = target.minX - 12
        } else {
            newOriginX = target.maxX - visible.width + 12
        }
        let maxX = max(0, collectionView.bounds.width - visible.width)
        let clampedX = max(0, min(newOriginX, maxX))
        targetScrollX = nil
        let newOrigin = NSPoint(x: clampedX, y: visible.origin.y)
        scrollView.contentView.scroll(to: newOrigin)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    func update(
        viewModel: HUDViewModel,
        onCommit: @escaping () -> Void,
        onPasteItem: @escaping (ClipboardItem) -> Void,
        onItemAction: @escaping (ItemAction, ClipboardItem) -> Void
    ) {
        self.viewModel = viewModel
        self.onCommit = onCommit
        self.onPasteItem = onPasteItem
        self.onItemAction = onItemAction
        if !observationActive { startObservation() }
        attachWindowObserversIfNeeded()
        tick()
    }
}

private final class DragSourceFallback: NSObject, NSDraggingSource, @unchecked Sendable {
    static let shared = DragSourceFallback()
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : [.copy, .move]
    }
}

// MARK: - Pure AppKit HUD Card Cell

final class HUDCardCell: NSCollectionViewItem, NSTextFieldDelegate {
    static let identifier = NSUserInterfaceItemIdentifier("HUDCardCell")

    private struct ConfiguredIdentity: Equatable {
        let id: UUID
        let revision: Int
        let size: CGSize
        let colorFormatIndex: Int
        let searchQueryKey: String
        let isPrivacyMasked: Bool
    }

    // Testability seams
    private(set) var contentRebuildCount: Int = 0
    private(set) var badgeUpdateCount: Int = 0
    private(set) var isPrivacyMasked: Bool = false
    var isShortcutBadgeVisible: Bool { !shortcutBadgeLayer.isHidden }
    var shortcutBadgeText: String? { shortcutBadgeTextLayer.string as? String }
    fileprivate var isRenaming: Bool { !renameTextField.isHidden }

    // Outer overlay layers (siblings to cardContentView)
    private let selectionLayer = CAShapeLayer()
    private let shortcutBadgeLayer = CALayer()
    private let shortcutBadgeTextLayer = CATextLayer()
    private let multiSelectIndicator: NSImageView = {
        let v = NSImageView()
        v.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 18, weight: .semibold))
        v.contentTintColor = .controlAccentColor
        v.isHidden = true
        return v
    }()

    // Card inner pure-AppKit views
    private let cardContentView = NSView()
    private let headerView = NSView()
    private let headerTitleLabel = NSTextField(labelWithString: "")
    private let headerSubtitleLabel = NSTextField(labelWithString: "")
    private let appBadgeImageView = NSImageView()
    private let renameTextField = NSTextField()

    private let bodyContainerView = NSView()
    private let checkerboardLayer = CALayer()
    private let innerImageLayer = CALayer()
    private let bodyTextField = NSTextField(wrappingLabelWithString: "")
    private let fileRowsStack = NSStackView()
    private let linkIconView = NSImageView()
    private let linkPreviewLabel = NSTextField(wrappingLabelWithString: "")
    private let colorSwatchView = NSView()

    private let privacyOverlayView = NSVisualEffectView()
    private let privacyLockIcon = NSImageView()
    private let privacyLabel = NSTextField(labelWithString: "Private")
    private let privacyRevealButton = NSButton()

    private let footerView = NSView()
    private let metaLabel = NSTextField(labelWithString: "")

    // State & callbacks
    private var configuredIdentity: ConfiguredIdentity?
    private var configuredItem: ClipboardItem?
    private var configuredIndex: Int = -1
    private var configuredSize: CGSize = .zero
    private var configuredColorFormatIndex: Int = 0
    private var configuredMatchedTerms: [String] = []
    private var configuredQueryKey: String = ""
    private var pinboardsForMenu: [Pinboard] = []
    private var store: LocalStore = .shared

    private var onCardClick: (ClipboardItem, NSEvent.ModifierFlags, Int, Bool) -> Void = { _, _, _, _ in }
    private var onBeginDrag: (ClipboardItem, NSView, NSEvent) -> Void = { _, _, _ in }
    private var onRenameCommit: (UUID, String?) -> Void = { _, _ in }
    private var onRenameCancel: () -> Void = {}
    private var onTogglePrivacyReveal: (UUID) -> Void = { _ in }
    private var onContextAction: (ItemAction) -> Void = { _ in }

    private var lastLayoutBounds: NSRect = .zero
    private var isBeginningInlineRename: Bool = false

    override func loadView() {
        let container = HUDCardContainerView()
        container.wantsLayer = true
        container.layer?.masksToBounds = false
        container.layer?.borderWidth = 0
        container.layer?.shadowColor = NSColor.black.cgColor
        container.layer?.shadowOpacity = 0.08
        container.layer?.shadowRadius = 6
        container.layer?.shadowOffset = CGSize(width: 0, height: -2)
        container.owner = self

        setupCardHierarchy(in: container)
        setupOverlayLayers(in: container)
        self.view = container
    }

    private func setupCardHierarchy(in container: HUDCardContainerView) {
        cardContentView.wantsLayer = true
        cardContentView.layer?.cornerRadius = 14
        cardContentView.layer?.cornerCurve = .continuous
        cardContentView.layer?.masksToBounds = true
        cardContentView.layer?.borderWidth = 0
        cardContentView.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        container.addSubview(cardContentView)

        // Header (58pt)
        headerView.wantsLayer = true
        cardContentView.addSubview(headerView)

        headerTitleLabel.font = .systemFont(ofSize: 17, weight: .bold)
        headerTitleLabel.lineBreakMode = .byTruncatingTail
        headerTitleLabel.maximumNumberOfLines = 1
        headerView.addSubview(headerTitleLabel)

        headerSubtitleLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        headerSubtitleLabel.lineBreakMode = .byTruncatingTail
        headerSubtitleLabel.maximumNumberOfLines = 1
        headerView.addSubview(headerSubtitleLabel)

        appBadgeImageView.wantsLayer = true
        appBadgeImageView.imageScaling = .scaleProportionallyUpOrDown
        appBadgeImageView.layer?.cornerRadius = 14
        appBadgeImageView.layer?.cornerCurve = .continuous
        appBadgeImageView.layer?.masksToBounds = true
        headerView.addSubview(appBadgeImageView)

        renameTextField.isHidden = true
        renameTextField.isEditable = true
        renameTextField.isBordered = true
        renameTextField.isBezeled = true
        renameTextField.bezelStyle = .roundedBezel
        renameTextField.font = .systemFont(ofSize: 15, weight: .semibold)
        renameTextField.focusRingType = .exterior
        renameTextField.delegate = self
        headerView.addSubview(renameTextField)

        // Body
        bodyContainerView.wantsLayer = true
        bodyContainerView.layer?.masksToBounds = true
        cardContentView.addSubview(bodyContainerView)

        checkerboardLayer.isHidden = true
        bodyContainerView.layer?.addSublayer(checkerboardLayer)

        innerImageLayer.isHidden = true
        innerImageLayer.contentsGravity = .resizeAspect
        innerImageLayer.cornerRadius = 8
        innerImageLayer.cornerCurve = .continuous
        innerImageLayer.masksToBounds = true
        bodyContainerView.layer?.addSublayer(innerImageLayer)

        bodyTextField.font = .systemFont(ofSize: 13)
        bodyTextField.textColor = .labelColor
        bodyTextField.isSelectable = false
        bodyTextField.lineBreakMode = .byTruncatingTail
        bodyTextField.cell?.truncatesLastVisibleLine = true
        bodyTextField.isHidden = true
        bodyContainerView.addSubview(bodyTextField)

        fileRowsStack.orientation = .vertical
        fileRowsStack.alignment = .leading
        fileRowsStack.spacing = 4
        fileRowsStack.isHidden = true
        bodyContainerView.addSubview(fileRowsStack)

        linkIconView.image = NSImage(systemSymbolName: "safari", accessibilityDescription: "Link")
        linkIconView.contentTintColor = .secondaryLabelColor
        linkIconView.imageScaling = .scaleProportionallyUpOrDown
        linkIconView.isHidden = true
        bodyContainerView.addSubview(linkIconView)

        linkPreviewLabel.font = .systemFont(ofSize: 12)
        linkPreviewLabel.textColor = .secondaryLabelColor
        linkPreviewLabel.alignment = .center
        linkPreviewLabel.maximumNumberOfLines = 3
        linkPreviewLabel.lineBreakMode = .byTruncatingMiddle
        linkPreviewLabel.isHidden = true
        bodyContainerView.addSubview(linkPreviewLabel)

        colorSwatchView.wantsLayer = true
        colorSwatchView.layer?.cornerRadius = 8
        colorSwatchView.layer?.cornerCurve = .continuous
        colorSwatchView.layer?.masksToBounds = true
        colorSwatchView.isHidden = true
        bodyContainerView.addSubview(colorSwatchView)

        // Privacy mask overlay (covers body only)
        privacyOverlayView.material = .hudWindow
        privacyOverlayView.blendingMode = .withinWindow
        privacyOverlayView.state = .active
        privacyOverlayView.wantsLayer = true
        privacyOverlayView.isHidden = true
        bodyContainerView.addSubview(privacyOverlayView)

        privacyLockIcon.image = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: "Private")?
            .withSymbolConfiguration(.init(pointSize: 22, weight: .semibold))
        privacyLockIcon.contentTintColor = .secondaryLabelColor
        privacyOverlayView.addSubview(privacyLockIcon)

        privacyLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        privacyLabel.textColor = .secondaryLabelColor
        privacyLabel.alignment = .center
        privacyOverlayView.addSubview(privacyLabel)

        privacyRevealButton.bezelStyle = .accessoryBarAction
        privacyRevealButton.isBordered = false
        privacyRevealButton.image = NSImage(systemSymbolName: "eye", accessibilityDescription: "Reveal Private Preview")?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        privacyRevealButton.contentTintColor = .secondaryLabelColor
        privacyRevealButton.target = self
        privacyRevealButton.action = #selector(privacyRevealClicked)
        privacyRevealButton.toolTip = "Temporarily reveal preview"
        privacyOverlayView.addSubview(privacyRevealButton)

        // Footer (28pt)
        footerView.wantsLayer = true
        cardContentView.addSubview(footerView)

        metaLabel.font = .systemFont(ofSize: 12, weight: .medium)
        metaLabel.textColor = .secondaryLabelColor
        metaLabel.lineBreakMode = .byTruncatingTail
        metaLabel.maximumNumberOfLines = 1
        footerView.addSubview(metaLabel)
    }

    private func setupOverlayLayers(in container: HUDCardContainerView) {
        selectionLayer.lineWidth = 0
        selectionLayer.fillColor = NSColor.clear.cgColor
        selectionLayer.strokeColor = NSColor.controlAccentColor.cgColor
        selectionLayer.zPosition = 1000
        container.layer?.addSublayer(selectionLayer)

        container.addSubview(multiSelectIndicator)
        multiSelectIndicator.wantsLayer = true
        multiSelectIndicator.layer?.zPosition = 1002

        shortcutBadgeLayer.backgroundColor = NSColor.black.withAlphaComponent(0.68).cgColor
        shortcutBadgeLayer.cornerRadius = 6
        shortcutBadgeLayer.cornerCurve = .continuous
        shortcutBadgeLayer.zPosition = 1001
        shortcutBadgeLayer.isHidden = true

        shortcutBadgeTextLayer.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold)
        shortcutBadgeTextLayer.fontSize = 11
        shortcutBadgeTextLayer.foregroundColor = NSColor.white.cgColor
        shortcutBadgeTextLayer.alignmentMode = .center
        shortcutBadgeTextLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        shortcutBadgeLayer.addSublayer(shortcutBadgeTextLayer)
        container.layer?.addSublayer(shortcutBadgeLayer)
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let b = view.bounds
        guard b.width > 1, b.height > 1 else { return }
        if b != lastLayoutBounds {
            lastLayoutBounds = b
            layoutCardSubviews(in: b)
        }
    }

    private func layoutCardSubviews(in b: NSRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        view.layer?.shadowPath = CGPath(roundedRect: b, cornerWidth: 14, cornerHeight: 14, transform: nil)
        selectionLayer.path = CGPath(roundedRect: b.insetBy(dx: 1, dy: 1), cornerWidth: 14, cornerHeight: 14, transform: nil)
        selectionLayer.frame = b

        cardContentView.frame = b

        let headerH: CGFloat = 58
        let footerH: CGFloat = 28
        let bodyH = max(0, b.height - headerH - footerH)

        headerView.frame = NSRect(x: 0, y: b.height - headerH, width: b.width, height: headerH)
        bodyContainerView.frame = NSRect(x: 0, y: footerH, width: b.width, height: bodyH)
        footerView.frame = NSRect(x: 0, y: 0, width: b.width, height: footerH)

        // Header subviews (AppKit default non-flipped coordinates inside headerView)
        let badgeSize: CGFloat = 56
        appBadgeImageView.frame = NSRect(
            x: b.width - badgeSize,
            y: headerH - badgeSize - 1,
            width: badgeSize,
            height: badgeSize
        )
        let textMaxW = max(20, b.width - badgeSize - 20)
        headerTitleLabel.frame = NSRect(x: 14, y: headerH - 31, width: textMaxW, height: 22)
        headerSubtitleLabel.frame = NSRect(x: 14, y: headerH - 48, width: textMaxW, height: 16)
        renameTextField.frame = NSRect(x: 10, y: headerH - 34, width: textMaxW + 2, height: 24)

        // Body subviews
        let bodyBounds = bodyContainerView.bounds
        checkerboardLayer.frame = bodyBounds
        innerImageLayer.frame = bodyBounds.insetBy(dx: 9, dy: 9)
        bodyTextField.frame = NSRect(
            x: 14,
            y: 8,
            width: max(0, bodyBounds.width - 28),
            height: max(0, bodyBounds.height - 20)
        )
        fileRowsStack.frame = bodyBounds.insetBy(dx: 10, dy: 10)
        colorSwatchView.frame = bodyBounds.insetBy(dx: 10, dy: 10)

        let iconDim = max(32, min(56, bodyH * 0.36))
        linkIconView.frame = NSRect(
            x: (bodyBounds.width - iconDim) / 2,
            y: max(12, bodyBounds.midY - iconDim * 0.2),
            width: iconDim,
            height: iconDim
        )
        linkPreviewLabel.frame = NSRect(
            x: 12,
            y: max(8, linkIconView.frame.minY - 46),
            width: max(0, bodyBounds.width - 24),
            height: 40
        )

        // Privacy overlay
        privacyOverlayView.frame = bodyBounds
        privacyLockIcon.frame = NSRect(x: (bodyBounds.width - 28) / 2, y: bodyBounds.midY + 2, width: 28, height: 28)
        privacyLabel.frame = NSRect(x: 12, y: bodyBounds.midY - 22, width: max(0, bodyBounds.width - 24), height: 18)
        privacyRevealButton.frame = NSRect(x: max(8, bodyBounds.width - 34), y: max(6, bodyBounds.height - 32), width: 26, height: 24)

        // Footer
        metaLabel.frame = NSRect(x: 13, y: 5, width: max(20, b.width - 56), height: 18)

        // Multi-select indicator top-right
        let checkSize: CGFloat = 24
        multiSelectIndicator.frame = NSRect(
            x: b.maxX - checkSize - 6,
            y: b.maxY - checkSize - 6,
            width: checkSize,
            height: checkSize
        )

        // External shortcut badge layer at bottom-right
        let badgeW: CGFloat = 34
        let badgeH: CGFloat = 20
        shortcutBadgeLayer.frame = NSRect(
            x: b.maxX - badgeW - 8,
            y: 6,
            width: badgeW,
            height: badgeH
        )
        shortcutBadgeTextLayer.frame = NSRect(x: 0, y: 2, width: badgeW, height: 16)

        CATransaction.commit()
    }

    // MARK: - Configuration & Zero Rebuild

    func configure(
        item: ClipboardItem,
        index: Int,
        isSelected: Bool,
        isMultiSelected: Bool,
        isMultiSelectActive: Bool = false,
        cardSize: CGSize,
        colorFormatIndex: Int = 0,
        searchMatchedTerms: [String] = [],
        searchQueryKey: String = "",
        isPrivacyMasked: Bool = false,
        pinboards: [Pinboard] = [],
        store: LocalStore = .shared,
        onCardClick: @escaping (ClipboardItem, NSEvent.ModifierFlags, Int, Bool) -> Void = { _, _, _, _ in },
        onBeginDrag: @escaping (ClipboardItem, NSView, NSEvent) -> Void = { _, _, _ in },
        onRenameCommit: @escaping (UUID, String?) -> Void = { _, _ in },
        onRenameCancel: @escaping () -> Void = {},
        onTogglePrivacyReveal: @escaping (UUID) -> Void = { _ in },
        onContextAction: @escaping (ItemAction) -> Void = { _ in }
    ) {
        self.configuredItem = item
        self.pinboardsForMenu = pinboards
        self.store = store
        self.configuredMatchedTerms = searchMatchedTerms
        self.configuredQueryKey = searchQueryKey
        self.isPrivacyMasked = isPrivacyMasked
        self.onCardClick = onCardClick
        self.onBeginDrag = onBeginDrag
        self.onRenameCommit = onRenameCommit
        self.onRenameCancel = onRenameCancel
        self.onTogglePrivacyReveal = onTogglePrivacyReveal
        self.onContextAction = onContextAction

        let nextIdentity = ConfiguredIdentity(
            id: item.id,
            revision: item.revision,
            size: cardSize,
            colorFormatIndex: colorFormatIndex,
            searchQueryKey: searchQueryKey,
            isPrivacyMasked: isPrivacyMasked
        )

        if configuredIdentity != nextIdentity {
            rebuildCardContent(
                item: item,
                cardSize: cardSize,
                colorFormatIndex: colorFormatIndex,
                matchedTerms: searchMatchedTerms,
                isPrivacyMasked: isPrivacyMasked
            )
            configuredIdentity = nextIdentity
            contentRebuildCount += 1
        }

        configuredSize = cardSize
        configuredColorFormatIndex = colorFormatIndex
        updateShortcutBadge(index: index, isMultiSelectActive: isMultiSelectActive)
        setSelected(isSelected)
        setMultiSelected(isMultiSelected)
    }

    func updateShortcutBadge(index: Int, isMultiSelectActive: Bool) {
        configuredIndex = index
        badgeUpdateCount += 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if !isMultiSelectActive && index >= 0 && index < 9 {
            shortcutBadgeLayer.isHidden = false
            shortcutBadgeTextLayer.string = "⌘\(index + 1)"
        } else {
            shortcutBadgeLayer.isHidden = true
            shortcutBadgeTextLayer.string = nil
        }
        CATransaction.commit()
    }

    func updateColorFormatIndex(_ formatIndex: Int) {
        guard let item = configuredItem, configuredColorFormatIndex != formatIndex else { return }
        configuredColorFormatIndex = formatIndex
        metaLabel.stringValue = Self.metaText(for: item, colorFormatIndex: formatIndex)
        if let id = configuredIdentity {
            configuredIdentity = ConfiguredIdentity(
                id: id.id,
                revision: id.revision,
                size: id.size,
                colorFormatIndex: formatIndex,
                searchQueryKey: id.searchQueryKey,
                isPrivacyMasked: id.isPrivacyMasked
            )
        }
    }

    func setSelected(_ selected: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        selectionLayer.lineWidth = selected ? 3 : 0
        CATransaction.commit()
    }

    func setMultiSelected(_ on: Bool) {
        multiSelectIndicator.isHidden = !on
    }

    // MARK: - Inline Rename

    func beginInlineRename() {
        guard let item = configuredItem else { return }
        isBeginningInlineRename = true
        defer { isBeginningInlineRename = false }

        renameTextField.stringValue = item.title ?? ""
        renameTextField.placeholderString = item.primaryKind.displayName
        renameTextField.isHidden = false
        headerTitleLabel.isHidden = true

        if let window = view.window {
            if !window.isKeyWindow {
                window.makeKey()
            }
            if window.isKeyWindow {
                window.makeFirstResponder(renameTextField)
                if renameTextField.currentEditor() != nil {
                    renameTextField.selectText(nil)
                }
            }
        }
    }

    func cancelInlineRenameIfNeeded() {
        guard !renameTextField.isHidden else { return }
        renameTextField.isHidden = true
        headerTitleLabel.isHidden = false
    }

    private func finishInlineRename(commit: Bool) {
        guard !renameTextField.isHidden else { return }
        let value = renameTextField.stringValue
        renameTextField.isHidden = true
        headerTitleLabel.isHidden = false
        if commit, let item = configuredItem {
            onRenameCommit(item.id, value)
        } else {
            onRenameCancel()
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            finishInlineRename(commit: true)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            finishInlineRename(commit: false)
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard !isBeginningInlineRename else { return }
        // In non-key/headless windows, ignore synthetic end-editing when no active key window exists.
        if view.window?.isKeyWindow == false {
            return
        }
        finishInlineRename(commit: true)
    }

    // MARK: - Card Content Rendering (Pure AppKit)

    private func rebuildCardContent(
        item: ClipboardItem,
        cardSize: CGSize,
        colorFormatIndex: Int,
        matchedTerms: [String],
        isPrivacyMasked: Bool
    ) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        cardContentView.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor

        let entry = AppColorExtractor.shared.entry(forBundleID: item.sourceBundleID)
        headerView.layer?.backgroundColor = entry.color.cgColor
        headerTitleLabel.stringValue = item.headerTitle
        headerTitleLabel.textColor = entry.onColor
        headerSubtitleLabel.stringValue = Self.timeAgoText(for: item)
        headerSubtitleLabel.textColor = entry.onColor.withAlphaComponent(0.78)

        if let icon = entry.icon {
            appBadgeImageView.image = icon
            appBadgeImageView.contentTintColor = nil
            appBadgeImageView.layer?.backgroundColor = NSColor.clear.cgColor
        } else {
            appBadgeImageView.image = NSImage(systemSymbolName: item.primaryKind.sfSymbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 20, weight: .semibold))
            appBadgeImageView.contentTintColor = entry.onColor
            appBadgeImageView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.20).cgColor
        }

        // Hide all body views first
        checkerboardLayer.isHidden = true
        innerImageLayer.isHidden = true
        innerImageLayer.contents = nil
        bodyTextField.isHidden = true
        fileRowsStack.isHidden = true
        linkIconView.isHidden = true
        linkPreviewLabel.isHidden = true
        colorSwatchView.isHidden = true

        switch item.primaryKind {
        case .image:
            let isDark = view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            checkerboardLayer.backgroundColor = NSColor(patternImage: isDark ? Self.darkCheckerTile : Self.lightCheckerTile).cgColor
            checkerboardLayer.isHidden = false
            if let cg = Self.loadCGImage(for: item, store: store) {
                innerImageLayer.contents = cg
                innerImageLayer.isHidden = false
            }

        case .file:
            fileRowsStack.arrangedSubviews.forEach {
                fileRowsStack.removeArrangedSubview($0)
                $0.removeFromSuperview()
            }
            let contentH = max(0, cardSize.height - 58 - 28)
            let rowLimit = max(2, Int(contentH / 22))
            let urls = BookmarkResolver.resolve(item.fileBookmarks)
            if !urls.isEmpty {
                for url in urls.prefix(rowLimit) {
                    fileRowsStack.addArrangedSubview(makeFileRow(icon: Self.cachedFileIcon(for: url.path), name: url.lastPathComponent))
                }
            } else {
                for name in item.fileNames.prefix(rowLimit) {
                    fileRowsStack.addArrangedSubview(makeFileRow(icon: NSWorkspace.shared.icon(for: .data), name: name))
                }
            }
            fileRowsStack.isHidden = false

        case .link:
            linkIconView.isHidden = false
            linkPreviewLabel.isHidden = false
            let urlText = item.webURLString ?? item.plainText ?? item.preview
            if !matchedTerms.isEmpty {
                linkPreviewLabel.attributedStringValue = SearchHighlight.attributedExcerpt(
                    for: urlText,
                    terms: matchedTerms,
                    maxLines: 3,
                    font: .systemFont(ofSize: 12),
                    textColor: .secondaryLabelColor
                )
            } else {
                linkPreviewLabel.stringValue = urlText
            }

        case .color:
            let nsColor = item.colorHex.flatMap { NSColor(hex: $0) } ?? .systemGray
            colorSwatchView.layer?.backgroundColor = nsColor.cgColor
            colorSwatchView.isHidden = false

        case .text, .richText, .html:
            bodyTextField.isHidden = false
            let source = (item.plainText?.isEmpty == false ? item.plainText! : item.preview)
            let contentH = max(0, cardSize.height - 58 - 28)
            let lineLimit = max(3, Int(contentH / 18))
            bodyTextField.maximumNumberOfLines = lineLimit
            if !matchedTerms.isEmpty {
                bodyTextField.attributedStringValue = SearchHighlight.attributedExcerpt(
                    for: source,
                    terms: matchedTerms,
                    maxLines: lineLimit,
                    font: .systemFont(ofSize: 13),
                    textColor: .labelColor
                )
            } else {
                let capped = source.utf8.count <= 600 ? source : String(source.prefix(600))
                bodyTextField.stringValue = capped
            }
        }

        privacyOverlayView.isHidden = !isPrivacyMasked
        metaLabel.stringValue = Self.metaText(for: item, colorFormatIndex: colorFormatIndex)

        CATransaction.commit()
    }

    private func makeFileRow(icon: NSImage, name: String) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6

        let iv = NSImageView(image: icon)
        iv.imageScaling = .scaleProportionallyUpOrDown
        iv.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iv.widthAnchor.constraint(equalToConstant: 18),
            iv.heightAnchor.constraint(equalToConstant: 18),
        ])

        let label = NSTextField(labelWithString: name)
        label.font = .systemFont(ofSize: 13)
        label.lineBreakMode = .byTruncatingMiddle
        label.maximumNumberOfLines = 1
        label.textColor = .labelColor

        row.addArrangedSubview(iv)
        row.addArrangedSubview(label)
        return row
    }

    // MARK: - Actions & Context Menu

    @objc private func privacyRevealClicked() {
        guard let item = configuredItem else { return }
        onTogglePrivacyReveal(item.id)
    }

    fileprivate func handleContainerMouseDown(_ event: NSEvent, in container: HUDCardContainerView) {
        guard let item = configuredItem else { return }
        let localPoint = container.convert(event.locationInWindow, from: nil)
        let headerPoint = headerView.convert(localPoint, from: container)
        let inHeaderTitle = headerView.bounds.contains(headerPoint)
            && headerTitleLabel.frame.insetBy(dx: -4, dy: -4).contains(headerPoint)

        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if event.clickCount >= 2 {
            onCardClick(item, modifiers, event.clickCount, inHeaderTitle)
            return
        }

        guard let window = container.window else {
            onCardClick(item, modifiers, event.clickCount, inHeaderTitle)
            return
        }

        let startScreen = NSEvent.mouseLocation
        var didStartDrag = false

        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            switch next.type {
            case .leftMouseDragged:
                let curScreen = NSEvent.mouseLocation
                let dist = hypot(curScreen.x - startScreen.x, curScreen.y - startScreen.y)
                if dist >= 4 {
                    didStartDrag = true
                    onBeginDrag(item, container, event)
                    return
                }
            case .leftMouseUp:
                if !didStartDrag {
                    onCardClick(item, modifiers, event.clickCount, inHeaderTitle)
                }
                return
            default:
                break
            }
        }
    }

    fileprivate func interactiveHitView(for containerPoint: NSPoint) -> NSView? {
        if !renameTextField.isHidden {
            let p = headerView.convert(containerPoint, from: view)
            if renameTextField.frame.contains(p) {
                return renameTextField
            }
        }
        if !privacyOverlayView.isHidden {
            let p = privacyOverlayView.convert(containerPoint, from: view)
            if privacyRevealButton.frame.insetBy(dx: -4, dy: -4).contains(p) {
                return privacyRevealButton
            }
        }
        return nil
    }

    fileprivate func buildContextMenu() -> NSMenu? {
        guard let item = configuredItem else { return nil }
        let sections = ItemMenuBuilder(
            item: item,
            pinboards: pinboardsForMenu,
            frontmostAppName: NSWorkspace.shared.frontmostApplication?.localizedName
        ).actions()

        let menu = NSMenu()
        for (idx, section) in sections.enumerated() {
            if idx > 0 { menu.addItem(.separator()) }
            for action in section.items {
                menu.addItem(makeMenuItem(action: action))
            }
        }
        return menu
    }

    private func makeMenuItem(action: ItemAction) -> NSMenuItem {
        let title: String
        switch action {
        case .pin(let board): title = "Pin to \(board.name)"
        case .pasteToFrontmostApp:
            let name = NSWorkspace.shared.frontmostApplication?.localizedName ?? "current app"
            title = "Paste to \(name)"
        default: title = action.title
        }
        let mi = NSMenuItem(title: title, action: #selector(menuActionFired(_:)), keyEquivalent: "")
        mi.target = self
        mi.representedObject = ActionBox(action: action)
        return mi
    }

    @objc private func menuActionFired(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? ActionBox else { return }
        onContextAction(box.action)
    }

    private final class ActionBox: NSObject {
        let action: ItemAction
        init(action: ItemAction) { self.action = action }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        configuredItem = nil
        configuredIdentity = nil
        configuredIndex = -1
        configuredSize = .zero
        configuredColorFormatIndex = 0
        configuredMatchedTerms = []
        configuredQueryKey = ""
        isPrivacyMasked = false
        renameTextField.isHidden = true
        headerTitleLabel.isHidden = false
        privacyOverlayView.isHidden = true
        multiSelectIndicator.isHidden = true
        selectionLayer.lineWidth = 0
        shortcutBadgeLayer.isHidden = true
        shortcutBadgeTextLayer.string = nil
    }

    // MARK: - Formatting & Image Helpers

    private static let sharedRelativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .full
        return f
    }()

    private static var timeAgoCache: [UUID: (bucket: Int, text: String)] = [:]
    private static var charCountCache: [UUID: (utf8Count: Int, label: String)] = [:]

    private static let fileIconCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 256
        return cache
    }()

    private static let lightCheckerTile: NSImage = makeCheckerTile(
        light: NSColor.white.withAlphaComponent(0.96),
        dark: NSColor.black.withAlphaComponent(0.08)
    )

    private static let darkCheckerTile: NSImage = makeCheckerTile(
        light: NSColor(white: 0.22, alpha: 1.0),
        dark: NSColor(white: 0.16, alpha: 1.0)
    )

    private static func makeCheckerTile(light: NSColor, dark: NSColor) -> NSImage {
        let s = 9
        let img = NSImage(size: NSSize(width: s * 2, height: s * 2))
        img.lockFocus()
        light.setFill()
        NSRect(x: 0, y: 0, width: s, height: s).fill()
        NSRect(x: s, y: s, width: s, height: s).fill()
        dark.setFill()
        NSRect(x: s, y: 0, width: s, height: s).fill()
        NSRect(x: 0, y: s, width: s, height: s).fill()
        img.unlockFocus()
        return img
    }

    private static func cachedFileIcon(for path: String) -> NSImage {
        let key = path as NSString
        if let cached = fileIconCache.object(forKey: key) {
            return cached
        }
        let icon = NSWorkspace.shared.icon(forFile: path)
        fileIconCache.setObject(icon, forKey: key)
        return icon
    }

    private static func loadCGImage(for item: ClipboardItem, store: LocalStore) -> CGImage? {
        if let thumbHash = item.thumbnailHash, let data = store.blobs.get(thumbHash) {
            return ThumbnailGenerator.cgImage(from: data)
        }
        if let fullHash = item.imageFullHash, let data = store.blobs.get(fullHash) {
            return ThumbnailGenerator.cgImage(from: data)
        }
        return nil
    }

    private static func timeAgoText(for item: ClipboardItem) -> String {
        let bucket = Int(Date().timeIntervalSince1970 / 60)
        if let cached = timeAgoCache[item.id], cached.bucket == bucket {
            return cached.text
        }
        let flooredNow = Date(timeIntervalSince1970: TimeInterval(bucket * 60))
        let text = sharedRelativeFormatter.localizedString(for: item.createdAt, relativeTo: flooredNow)
        timeAgoCache[item.id] = (bucket, text)
        if timeAgoCache.count > 400 {
            timeAgoCache = Dictionary(uniqueKeysWithValues: timeAgoCache.suffix(200))
        }
        return text
    }

    private static func metaText(for item: ClipboardItem, colorFormatIndex: Int) -> String {
        switch item.primaryKind {
        case .image:
            if item.imagePixelWidth > 0, item.imagePixelHeight > 0 {
                return "\(item.imagePixelWidth) × \(item.imagePixelHeight)"
            }
            return "Image"
        case .file:
            let count = max(item.fileBookmarks.count, item.fileNames.count)
            return "\(count) file\(count == 1 ? "" : "s")"
        case .link:
            if let host = item.webURLString.flatMap(URL.init(string:))?.host {
                return host
            }
            return "Link"
        case .color:
            return colorMetaText(hex: item.colorHex, formatIndex: colorFormatIndex)
        default:
            let source = item.plainText ?? item.preview
            let utf8Count = source.utf8.count
            if let cached = charCountCache[item.id], cached.utf8Count == utf8Count {
                return cached.label
            }
            let label = utf8Count > 20_000
                ? "\(utf8Count) characters"
                : "\(source.count) characters"
            charCountCache[item.id] = (utf8Count, label)
            if charCountCache.count > 400 {
                charCountCache = Dictionary(uniqueKeysWithValues: charCountCache.suffix(200))
            }
            return label
        }
    }

    private static func colorMetaText(hex: String?, formatIndex: Int) -> String {
        guard let hex, let c = NSColor(hex: hex)?.usingColorSpace(.sRGB) else {
            return hex ?? "Color"
        }
        switch formatIndex {
        case 1:
            let r = Int(c.redComponent * 255)
            let g = Int(c.greenComponent * 255)
            let b = Int(c.blueComponent * 255)
            return "rgb(\(r),\(g),\(b))"
        case 2:
            var h: CGFloat = 0, s: CGFloat = 0, br: CGFloat = 0, a: CGFloat = 0
            c.getHue(&h, saturation: &s, brightness: &br, alpha: &a)
            return String(format: "hsb(%d°,%d%%,%d%%)", Int(h * 360), Int(s * 100), Int(br * 100))
        default:
            return hex
        }
    }
}

// MARK: - Container View

final class HUDCardContainerView: NSView, NSDraggingSource {
    weak var owner: HUDCardCell?

    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        if let interactive = owner?.interactiveHitView(for: local) {
            return interactive
        }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        owner?.handleContainerMouseDown(event, in: self)
    }

    override func rightMouseDown(with event: NSEvent) {
        if let menu = owner?.buildContextMenu() {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        } else {
            super.rightMouseDown(with: event)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        owner?.buildContextMenu()
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : [.copy, .move]
    }
}
