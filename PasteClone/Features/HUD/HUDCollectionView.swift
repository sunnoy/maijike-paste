import AppKit
import Observation
import SwiftUI

/// SwiftUI 入口:在 HUDRootView 里把它放在原 cardScroll 的位置。
/// 内部走 NSViewControllerRepresentable → NSCollectionView,绕开 SwiftUI ForEach 的全量重 diff。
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

// MARK: - Controller

/// 持有 NSCollectionView + Diffable Data Source 的主控制器。
/// 选中态、滚动、cell 复用都交给 AppKit,SwiftUI 只负责单个 cell 的内容渲染。
@MainActor
final class HUDCollectionController: NSViewController, NSCollectionViewDelegate, NSCollectionViewDelegateFlowLayout {
    private var viewModel: HUDViewModel
    private var onCommit: () -> Void
    private var onPasteItem: (ClipboardItem) -> Void
    private var onItemAction: (ItemAction, ClipboardItem) -> Void

    private let scrollView = NSScrollView()
    private let collectionView = NSCollectionView()
    private var dataSource: NSCollectionViewDiffableDataSource<Section, UUID>!

    // 观察 viewModel.items / selectedIndex / multiSelection 的变化 —— SwiftUI 的
    // updateNSViewController 不会在 @Observable 属性变化时被精细触发,所以这里手工订阅。
    private var observationTokens: [AnyObject] = []
    private var observedItemsKey = 0  // 用计数+任务触发 reapplySnapshot
    private var lastAppliedIDs: [UUID] = []
    private var lastSelectedIndex: Int = -1
    private var lastMultiSelection: Set<UUID> = []
    /// 双击状态放 controller，避免 cell 复用 / prepareForReuse 清掉第一次点击。
    private var pendingClickItemID: UUID?
    private var pendingClickUptime: TimeInterval = 0
    nonisolated(unsafe) private var pendingClickResetTask: Task<Void, Never>?
    /// Color 卡片的显示格式（0=HEX, 1=RGB, 2=HSB），按 item.id 记录以便点击切换并跨复用保持。
    private var colorFormatIndices: [UUID: Int] = [:]

    enum Section { case main }

    deinit {
        pendingClickResetTask?.cancel()
        NotificationCenter.default.removeObserver(self)
        for obs in windowObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        if let localClickMonitor {
            NSEvent.removeMonitor(localClickMonitor)
        }
    }

    init(viewModel: HUDViewModel,
         onCommit: @escaping () -> Void,
         onPasteItem: @escaping (ClipboardItem) -> Void,
         onItemAction: @escaping (ItemAction, ClipboardItem) -> Void) {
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
        // 不在 loadView 里 applySnapshot —— 此时 SwiftUI 还没给出真实高度，
        // 硬灌 500 条会用非法 itemSize 布局，之后 cell 点不中。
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
        // 选中态我们自己画，关掉系统选择，避免抢第一次点击导致双击失效
        collectionView.isSelectable = false
        collectionView.allowsMultipleSelection = false
        collectionView.allowsEmptySelection = true
        collectionView.backgroundColors = [.clear]
        collectionView.delegate = self
        collectionView.register(HUDCardCell.self, forItemWithIdentifier: HUDCardCell.identifier)
    }

    /// 卡片实际尺寸:高度=ScrollView 可用高度-上下 inset(2+20=22),宽度按 HUDCardView 一致的比例缩放。
    func collectionView(_ collectionView: NSCollectionView,
                        layout collectionViewLayout: NSCollectionViewLayout,
                        sizeForItemAt indexPath: IndexPath) -> NSSize {
        return currentItemSize()
    }

    private func currentItemSize() -> NSSize {
        let flow = collectionView.collectionViewLayout as? NSCollectionViewFlowLayout
        let insetTop = flow?.sectionInset.top ?? 0
        let insetBottom = flow?.sectionInset.bottom ?? 0
        // 取 view / collectionView / clipView 中的最小值，避免偏高估
        var hostH = view.bounds.height
        if collectionView.bounds.height > 1 {
            hostH = min(hostH, collectionView.bounds.height)
        }
        if scrollView.contentView.bounds.height > 1 {
            hostH = min(hostH, scrollView.contentView.bounds.height)
        }
        // 额外留足余量：即便 insets=0，系统仍可能计入 contentInsets / safeArea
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
            NSLog("[PasteClone] itemSize → \(newSize) viewH=\(view.bounds.height) cvH=\(collectionView.bounds.height) clipH=\(scrollView.contentView.bounds.height)")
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
    }

    private func configureDataSource() {
        dataSource = NSCollectionViewDiffableDataSource<Section, UUID>(
            collectionView: collectionView
        ) { [weak self] cv, indexPath, id in
            let item = cv.makeItem(withIdentifier: HUDCardCell.identifier, for: indexPath) as! HUDCardCell
            guard let self else { return item }
            // 优先走 O(1) 的 itemIndex 查表;fallback 才线性扫(理论上不会到这条)
            let lookup: ClipboardItem? = {
                if let i = self.viewModel.indexOfItem(id: id),
                   self.viewModel.items.indices.contains(i) {
                    return self.viewModel.items[i]
                }
                return self.viewModel.items.first(where: { $0.id == id })
            }()
            if let clip = lookup {
                let idx = self.viewModel.indexOfItem(id: id) ?? indexPath.item
                let isSelected = idx == self.viewModel.selectedIndex
                let isMultiSelected = self.viewModel.multiSelection.contains(id)
                item.configure(
                    item: clip,
                    index: idx,
                    isSelected: isSelected,
                    isMultiSelected: isMultiSelected,
                    cardSize: self.currentItemSize(),
                    colorFormatIndex: self.colorFormatIndices[clip.id] ?? 0,
                    pinboards: self.viewModel.pinboards,
                    onCommit: self.onCommit,
                    onPasteItem: self.onPasteItem,
                    onCardClick: { [weak self] clicked in
                        self?.handleCardClick(clicked)
                    },
                    onContextAction: { [weak self] action in self?.onItemAction(action, clip) }
                )
            }
            return item
        }
    }

    /// 单击选中；间隔内再次点击同一条目则粘贴。
    private func handleCardClick(_ item: ClipboardItem) {
        if let i = viewModel.indexOfItem(id: item.id) {
            viewModel.jumpToIndex(i)
        }
        let now = ProcessInfo.processInfo.systemUptime
        let interval = NSEvent.doubleClickInterval
        NSLog("[PasteClone] card click id=\(item.id) pending=\(String(describing: pendingClickItemID)) dt=\(now - pendingClickUptime)")
        if pendingClickItemID == item.id, now - pendingClickUptime <= interval {
            pendingClickItemID = nil
            pendingClickUptime = 0
            pendingClickResetTask?.cancel()
            NSLog("[PasteClone] double-click paste item=\(item.id)")
            onPasteItem(item)
            return
        }
        pendingClickItemID = item.id
        pendingClickUptime = now
        // Color 卡片单击切换显示格式：HEX → RGB → HSB
        if item.primaryKind == .color {
            let nextFormat = ((colorFormatIndices[item.id] ?? 0) + 1) % 3
            colorFormatIndices[item.id] = nextFormat
            if let idx = viewModel.indexOfItem(id: item.id),
               let cell = collectionView.item(at: IndexPath(item: idx, section: 0)) as? HUDCardCell {
                cell.updateColorFormatIndex(nextFormat)
            }
        }
        pendingClickResetTask?.cancel()
        pendingClickResetTask = Task { @MainActor [weak self] in
            let ns = UInt64(max(0.2, NSEvent.doubleClickInterval) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: ns)
            guard let self, !Task.isCancelled else { return }
            if self.pendingClickItemID == item.id {
                self.pendingClickItemID = nil
                self.pendingClickUptime = 0
            }
        }
    }

    private func installLocalClickMonitor() {
        removeLocalClickMonitor()
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            guard let self else { return event }
            if self.handleLocalMouseDown(event) {
                // 已按卡片处理；吞掉，避免再传到 SwiftUI/CollectionView 造成二次触发
                return nil
            }
            return event
        }
    }

    private func removeLocalClickMonitor() {
        if let localClickMonitor {
            NSEvent.removeMonitor(localClickMonitor)
            self.localClickMonitor = nil
        }
    }

    /// 用 layout frame 命中卡片。不依赖 cell.hitTest（SwiftUI hosting 下经常点不中）。
    @discardableResult
    private func handleLocalMouseDown(_ event: NSEvent) -> Bool {
        guard let hudWindow = view.window, hudWindow.isVisible, event.window === hudWindow else {
            return false
        }
        let locInCollection = collectionView.convert(event.locationInWindow, from: nil)
        // 优先系统 API
        if let path = collectionView.indexPathForItem(at: locInCollection),
           viewModel.items.indices.contains(path.item) {
            let item = viewModel.items[path.item]
            NSLog("[PasteClone] localMonitor hit indexPath=\(path.item)")
            handleCardClick(item)
            return true
        }
        // fallback：扫可见 cell 的 frame
        for path in collectionView.indexPathsForVisibleItems() {
            guard let attrs = collectionView.layoutAttributesForItem(at: path) else { continue }
            if attrs.frame.contains(locInCollection),
               viewModel.items.indices.contains(path.item) {
                let item = viewModel.items[path.item]
                NSLog("[PasteClone] localMonitor hit frame index=\(path.item)")
                handleCardClick(item)
                return true
            }
        }
        NSLog("[PasteClone] localMonitor miss loc=\(locInCollection) visible=\(collectionView.indexPathsForVisibleItems().count)")
        return false
    }

    // MARK: - Observation
    //
    // 用 Observation 的 withObservationTracking 替代 30Hz Timer：
    // model 没变时零开销；变了才 tick。HUD 隐藏时不再续订。

    nonisolated(unsafe) private var windowObservers: [any NSObjectProtocol] = []
    private var scrollObserversAttached = false
    /// 滚动期间暂停观察回调合并 —— 监听 NSScrollView 的 live scroll 通知。
    private var isLiveScrolling = false
    private var observationActive = false
    /// 用 local monitor 按布局坐标命中卡片，绕开 NSCollectionView/SwiftUI hitTest 失效。
    nonisolated(unsafe) private var localClickMonitor: Any?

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
            _ = viewModel.items.count
            _ = viewModel.items.first?.id
            _ = viewModel.items.last?.id
            _ = viewModel.selectedIndex
            _ = viewModel.multiSelection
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
        removeLocalClickMonitor()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        startObservation()
        attachWindowObserversIfNeeded()
        attachScrollObservers()
        installLocalClickMonitor()
        // 首次出现时再灌数据 + 按真实高度布局
        view.layoutSubtreeIfNeeded()
        if let flow = collectionView.collectionViewLayout as? NSCollectionViewFlowLayout {
            flow.itemSize = currentItemSize()
            flow.invalidateLayout()
        }
        applySnapshot(animated: false)
    }

    /// 监听 panel 的 key/visible 状态变化,只要每次 HUD 弹起就强制重做 snapshot + restart poll。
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

    /// 滚动期间不做 diff —— 滑动时 viewModel.items 不会变；滚停后补一次 tick。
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
        // 惯性滚动 / 触控板：bounds 变化时检查是否需要 loadMore
        nc.addObserver(
            self,
            selector: #selector(scrollBoundsChanged),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
    }

    @objc private func scrollWillStartLive() { isLiveScrolling = true }
    @objc private func scrollDidEndLive() {
        isLiveScrolling = false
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
        // 距右缘不足 2 屏宽时预取
        if visible.maxX >= contentWidth - visible.width * 2 {
            let lastVisible = collectionView.indexPathsForVisibleItems().map(\.item).max() ?? 0
            viewModel.loadMoreIfNeeded(currentIndex: lastVisible)
        }
    }

    private func onWindowDidBecomeKey() {
        startObservation()
        installLocalClickMonitor()
        lastAppliedIDs = []
        lastItemFingerprint = nil
        // 弹出后强制按真实高度重算 itemSize，避免沿用启动时非法尺寸
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        if let flow = collectionView.collectionViewLayout as? NSCollectionViewFlowLayout {
            let size = currentItemSize()
            flow.itemSize = size
            flow.invalidateLayout()
        }
        applySnapshot(animated: false)
    }

    /// 覆盖全列表顺序的指纹，避免中间项增删或重排被漏掉。
    private var lastItemFingerprint: Int? = nil

    private func computeFingerprint(for items: [ClipboardItem]) -> Int {
        var hasher = Hasher()
        hasher.combine(items.count)
        for item in items {
            hasher.combine(item.id)
        }
        return hasher.finalize()
    }

    private func tick() {
        if isLiveScrolling { return }
        let items = viewModel.items
        let fp = computeFingerprint(for: items)
        if fp != lastItemFingerprint || items.count != lastAppliedIDs.count {
            applySnapshot(animated: true)
            lastItemFingerprint = fp
            return
        }
        // 2) 选中态变了 → 只刷"上一张 + 新一张"的可见 cell
        let curSelected = viewModel.selectedIndex
        let curMulti = viewModel.multiSelection
        if curSelected != lastSelectedIndex || curMulti != lastMultiSelection {
            updateSelectionVisuals(previousIndex: lastSelectedIndex,
                                   currentIndex: curSelected,
                                   previousMulti: lastMultiSelection,
                                   currentMulti: curMulti)
            lastSelectedIndex = curSelected
            lastMultiSelection = curMulti
            scrollToSelectedIfNeeded()
        }
    }

    private func applySnapshot(animated: Bool) {
        var snapshot = NSDiffableDataSourceSnapshot<Section, UUID>()
        snapshot.appendSections([.main])
        let items = viewModel.items
        let ids = items.map(\.id)
        let fp = computeFingerprint(for: items)
        snapshot.appendItems(ids, toSection: .main)
        dataSource.apply(snapshot, animatingDifferences: animated) { [weak self] in
            guard let self else { return }
            self.lastAppliedIDs = ids
            self.lastItemFingerprint = fp
            self.lastSelectedIndex = self.viewModel.selectedIndex
            self.lastMultiSelection = self.viewModel.multiSelection
            self.refreshAllVisibleSelectionStates()
            self.scrollToSelectedIfNeeded()
        }
    }

    private func updateSelectionVisuals(previousIndex: Int,
                                        currentIndex: Int,
                                        previousMulti: Set<UUID>,
                                        currentMulti: Set<UUID>) {
        // 只刷可见 cell 的选中视觉,不重 layout,不重渲染 HUDCardView body。
        let changedMulti = previousMulti.symmetricDifference(currentMulti)
        let visibleIndexPaths = collectionView.indexPathsForVisibleItems()
        for indexPath in visibleIndexPaths {
            let i = indexPath.item
            guard viewModel.items.indices.contains(i) else { continue }
            let item = viewModel.items[i]
            guard let cell = collectionView.item(at: indexPath) as? HUDCardCell else { continue }
            // 选中圈
            let nowSelected = (i == currentIndex)
            cell.setSelected(nowSelected)
            // 多选 ✓
            if changedMulti.contains(item.id) {
                cell.setMultiSelected(currentMulti.contains(item.id))
            }
        }
    }

    private func refreshAllVisibleSelectionStates() {
        for indexPath in collectionView.indexPathsForVisibleItems() {
            let i = indexPath.item
            guard viewModel.items.indices.contains(i) else { continue }
            guard let cell = collectionView.item(at: indexPath) as? HUDCardCell else { continue }
            cell.setSelected(i == viewModel.selectedIndex)
            cell.setMultiSelected(viewModel.multiSelection.contains(viewModel.items[i].id))
        }
    }

    private func scrollToSelectedIfNeeded() {
        let idx = viewModel.selectedIndex
        guard viewModel.items.indices.contains(idx) else { return }
        let path = IndexPath(item: idx, section: 0)
        guard let layoutAttrs = collectionView.layoutAttributesForItem(at: path) else { return }
        let target = layoutAttrs.frame
        let visible = scrollView.contentView.bounds

        // 选中卡片已经完全在可视区 → 不滚。鼠标点击的卡片本来就在屏幕上,
        // 不应该被"自动居中"扯走;只有键盘 ← → 把选中推到边缘外时才需要滚。
        if target.minX >= visible.minX && target.maxX <= visible.maxX {
            return
        }

        // 滚到边缘外了 —— 把选中卡片滚到可视区里。
        // 用"刚好滚进可见区"而不是"强制居中",体感更接近原版。
        let newOriginX: CGFloat
        if target.minX < visible.minX {
            // 在左边外:把它对齐到可视区左边沿
            newOriginX = target.minX - 12   // 留点边距
        } else {
            // 在右边外:把它对齐到可视区右边沿
            newOriginX = target.maxX - visible.width + 12
        }
        let maxX = max(0, collectionView.bounds.width - visible.width)
        let clampedX = max(0, min(newOriginX, maxX))
        let newOrigin = NSPoint(x: clampedX, y: visible.origin.y)
        scrollView.contentView.scroll(to: newOrigin)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    // 让外层 SwiftUI 通过 updateNSViewController 同步过来的引用更新
    func update(viewModel: HUDViewModel,
                onCommit: @escaping () -> Void,
                onPasteItem: @escaping (ClipboardItem) -> Void,
                onItemAction: @escaping (ItemAction, ClipboardItem) -> Void) {
        self.viewModel = viewModel
        self.onCommit = onCommit
        self.onPasteItem = onPasteItem
        self.onItemAction = onItemAction
        // SwiftUI 任何上层 state 变化都会触发这里 —— 用这个时机确保 observation 在跑、
        // 且 cell 显示是和最新 viewModel.items 一致的(用便宜指纹比对,避免每次 alloc 一个 [UUID])。
        if !observationActive { startObservation() }
        attachWindowObserversIfNeeded()
        let items = viewModel.items
        let fp = computeFingerprint(for: items)
        if fp != lastItemFingerprint || items.count != lastAppliedIDs.count {
            applySnapshot(animated: false)
        }
    }
}

// MARK: - Cell

/// NSCollectionViewItem。内部用 NSHostingView 嵌入 HUDCardView(SwiftUI),外层叠选中圈/多选 ✓。
/// 选中态变化只让 outer view 自己 setNeedsDisplay,SwiftUI 子树不重建。
final class HUDCardCell: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("HUDCardCell")

    private var hosting: NSHostingView<HUDCardView>?
    private let selectionLayer = CAShapeLayer()
    private let multiSelectIndicator: NSImageView = {
        let v = NSImageView()
        v.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 18, weight: .semibold))
        v.contentTintColor = .controlAccentColor
        v.isHidden = true
        return v
    }()

    private var onCommit: () -> Void = {}
    private var onPasteItem: (ClipboardItem) -> Void = { _ in }
    private var onCardClick: (ClipboardItem) -> Void = { _ in }
    private var onContextAction: (ItemAction) -> Void = { _ in }
    private var configuredItem: ClipboardItem?
    private var configuredID: UUID?
    private var configuredIndex: Int = -1
    private var configuredSize: CGSize = .zero
    private var configuredColorFormatIndex: Int = 0
    private var pinboardsForMenu: [Pinboard] = []

    override func loadView() {
        // 用自定义 NSView 子类接管 mouseDown / rightMouseDown,这样:
        //  - 单击 / 双击靠 event.clickCount 区分(NSClickGestureRecognizer 在同一 view 上挂两个会互相吃事件)
        //  - 右键 / Control+左键 走 menu(for:),弹出 AppKit 原生 NSMenu(比 SwiftUI contextMenu 响应快)
        let v = HUDCardContainerView()
        v.wantsLayer = true
        v.layer?.masksToBounds = false
        v.owner = self
        // 选中圈层(同层级 z-order 排在 hosting view 上方)
        selectionLayer.lineWidth = 0
        selectionLayer.fillColor = NSColor.clear.cgColor
        selectionLayer.strokeColor = NSColor.controlAccentColor.cgColor
        v.layer?.addSublayer(selectionLayer)
        self.view = v
    }

    /// 容器 view 转发 mouseDown / menu 回 cell。
    /// 主点击路径已改走 collection controller 的 local monitor；这里只作兜底，避免双通道各计一次。
    fileprivate func handleMouseDown(_ event: NSEvent) {
        // no-op：由 HUDCollectionController.localClickMonitor 统一处理单击/双击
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
                menu.addItem(makeMenuItem(action: action, item: item))
            }
        }
        return menu
    }

    private func makeMenuItem(action: ItemAction, item: ClipboardItem) -> NSMenuItem {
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
        // 用 representedObject 把 ItemAction 透传给 menu 回调。
        mi.representedObject = ActionBox(action: action)
        return mi
    }

    @objc private func menuActionFired(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? ActionBox else { return }
        onContextAction(box.action)
    }

    /// NSMenuItem.representedObject 要求 NSObject;ItemAction 是 enum,包一层。
    private final class ActionBox: NSObject {
        let action: ItemAction
        init(action: ItemAction) { self.action = action }
    }

    /// 上次 layout 时的 bounds —— bounds 不变就不重建 CGPath / 不重设子 frame,
    /// scroll 期间 cell 复用会触发 viewDidLayout 但 bounds 通常没变。
    private var lastLayoutBounds: NSRect = .zero

    override func viewDidLayout() {
        super.viewDidLayout()
        let b = view.bounds
        guard b != lastLayoutBounds else { return }
        lastLayoutBounds = b
        let path = CGPath(roundedRect: b.insetBy(dx: 1, dy: 1),
                          cornerWidth: 12, cornerHeight: 12, transform: nil)
        selectionLayer.path = path
        selectionLayer.frame = b
        // 多选 ✓ 角标右上
        let size: CGFloat = 24
        multiSelectIndicator.frame = NSRect(
            x: b.maxX - size - 6,
            y: b.maxY - size - 6,
            width: size, height: size
        )
    }

    func configure(item: ClipboardItem,
                   index: Int,
                   isSelected: Bool,
                   isMultiSelected: Bool,
                   cardSize: CGSize,
                   colorFormatIndex: Int,
                   pinboards: [Pinboard],
                   onCommit: @escaping () -> Void,
                   onPasteItem: @escaping (ClipboardItem) -> Void,
                   onCardClick: @escaping (ClipboardItem) -> Void,
                   onContextAction: @escaping (ItemAction) -> Void) {
        self.configuredItem = item
        self.pinboardsForMenu = pinboards
        self.onCommit = onCommit
        self.onPasteItem = onPasteItem
        self.onCardClick = onCardClick
        self.onContextAction = onContextAction

        // 同 id + 同 index + 同尺寸 + 同颜色格式：只更新选中圈，不重建 SwiftUI 子树（滚动复用热路径）。
        let needsContentRebuild =
            configuredID != item.id
            || configuredIndex != index
            || configuredSize != cardSize
            || configuredColorFormatIndex != colorFormatIndex
            || hosting == nil

        if needsContentRebuild {
            let card = HUDCardView(
                item: item,
                index: index,
                cardSize: cardSize,
                colorFormatIndex: colorFormatIndex
            )
            if let hosting {
                hosting.rootView = card
            } else {
                let h = NSHostingView(rootView: card)
                h.translatesAutoresizingMaskIntoConstraints = false
                view.addSubview(h)
                NSLayoutConstraint.activate([
                    h.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                    h.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                    h.topAnchor.constraint(equalTo: view.topAnchor),
                    h.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                ])
                view.addSubview(multiSelectIndicator)
                selectionLayer.zPosition = 1000
                hosting = h
            }
            configuredID = item.id
            configuredIndex = index
            configuredSize = cardSize
            configuredColorFormatIndex = colorFormatIndex
        }
        setSelected(isSelected)
        setMultiSelected(isMultiSelected)
    }

    func updateColorFormatIndex(_ formatIndex: Int) {
        guard let item = configuredItem, configuredColorFormatIndex != formatIndex else { return }
        configuredColorFormatIndex = formatIndex
        hosting?.rootView = HUDCardView(
            item: item,
            index: configuredIndex,
            cardSize: configuredSize,
            colorFormatIndex: formatIndex
        )
    }

    /// 只改 layer 属性,不重 layout、不重渲染 SwiftUI body。
    func setSelected(_ selected: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        selectionLayer.lineWidth = selected ? 3 : 0
        CATransaction.commit()
    }

    func setMultiSelected(_ on: Bool) {
        multiSelectIndicator.isHidden = !on
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        configuredItem = nil
        configuredID = nil
        configuredIndex = -1
        configuredSize = .zero
        configuredColorFormatIndex = 0
        multiSelectIndicator.isHidden = true
        selectionLayer.lineWidth = 0
    }
}

/// HUDCardCell 的 contentView 子类。承担:
///   - 鼠标事件转发(单击 / 双击 / 右键 menu)
///   - hitTest 重写:让卡片内的 NSHostingView 不吃事件,所有鼠标行为统一交给 container,
///     避免出现"hosting view 接住 mouseDown 但 SwiftUI 没视图响应 → 事件石沉大海"。
fileprivate final class HUDCardContainerView: NSView {
    weak var owner: HUDCardCell?

    override var acceptsFirstResponder: Bool { true }

    /// 关键:hosting view 默认会吃掉 frame 内的鼠标事件。我们的卡片内部没有任何
    /// 交互控件(SwiftUI Text/Image/Color 都不响应),所有点击都应该回到 container 自己。
    /// 这里强制返回 self,事件直达 mouseDown / rightMouseDown / menu(for:)。
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard bounds.contains(convert(point, from: superview)) else { return nil }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        owner?.handleMouseDown(event)
    }

    override func rightMouseDown(with event: NSEvent) {
        // Control+左键也会进 menu(for:),走系统默认就行。这里只处理直接的右键。
        if let menu = owner?.buildContextMenu() {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        } else {
            super.rightMouseDown(with: event)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        return owner?.buildContextMenu()
    }
}
