import AppKit
import SwiftUI

/// SwiftUI 入口:在 HUDRootView 里把它放在原 cardScroll 的位置。
/// 内部走 NSViewControllerRepresentable → NSCollectionView,绕开 SwiftUI ForEach 的全量重 diff。
struct HUDCollectionRepresentable: NSViewControllerRepresentable {
    @Bindable var viewModel: HUDViewModel
    let onCommit: () -> Void
    let onItemAction: (ItemAction, ClipboardItem) -> Void

    func makeNSViewController(context: Context) -> HUDCollectionController {
        HUDCollectionController(viewModel: viewModel, onCommit: onCommit, onItemAction: onItemAction)
    }

    func updateNSViewController(_ controller: HUDCollectionController, context: Context) {
        controller.update(viewModel: viewModel, onCommit: onCommit, onItemAction: onItemAction)
    }
}

// MARK: - Controller

/// 持有 NSCollectionView + Diffable Data Source 的主控制器。
/// 选中态、滚动、cell 复用都交给 AppKit,SwiftUI 只负责单个 cell 的内容渲染。
@MainActor
final class HUDCollectionController: NSViewController, NSCollectionViewDelegate, NSCollectionViewDelegateFlowLayout {
    private var viewModel: HUDViewModel
    private var onCommit: () -> Void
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

    enum Section { case main }

    init(viewModel: HUDViewModel,
         onCommit: @escaping () -> Void,
         onItemAction: @escaping (ItemAction, ClipboardItem) -> Void) {
        self.viewModel = viewModel
        self.onCommit = onCommit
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
        applySnapshot(animated: false)
    }

    private func setupCollectionView() {
        let layout = NSCollectionViewFlowLayout()
        layout.scrollDirection = .horizontal
        layout.minimumLineSpacing = 24
        layout.minimumInteritemSpacing = 24
        layout.sectionInset = NSEdgeInsets(top: 2, left: 12, bottom: 20, right: 12)
        // 占位尺寸 —— 真实尺寸由 NSCollectionViewDelegateFlowLayout.itemSize(at:) 动态返回,
        // 跟着 ScrollView 高度变,卡片宽度按 195/200 比例缩放。
        layout.itemSize = NSSize(width: 200, height: 220)
        collectionView.collectionViewLayout = layout
        collectionView.isSelectable = true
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
        // ScrollView 内 documentVisibleRect 才是真实可用高度。
        // FlowLayout 要求 item.height < scrollView.height - inset.top - inset.bottom(严格小于),
        // 这里减 30(inset 22 + 8pt buffer),避免触发 "item height must be less than ..." 警告 ——
        // FlowLayout 内部 rounding 可能让 inset+1 都不够 buffer,保守一点。
        let h = max(120, min(520, scrollView.contentView.bounds.height - 30))
        let compact = UserDefaults.standard.bool(forKey: "compactMode")
        let aspect: CGFloat = compact ? (140.0 / 130.0) : (200.0 / 195.0)
        return NSSize(width: h * aspect, height: h)
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        // ScrollView 高度变了(HUD resize) → 通知 layout 重算 itemSize
        if let flow = collectionView.collectionViewLayout as? NSCollectionViewFlowLayout {
            let newSize = currentItemSize()
            if flow.itemSize != newSize {
                flow.itemSize = newSize
                flow.invalidateLayout()
            }
        }
    }

    private func setupScrollView() {
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.drawsBackground = false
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
                    pinboards: self.viewModel.pinboards,
                    onCommit: self.onCommit,
                    onTap: { [weak self] in
                        guard let self, let i = self.viewModel.indexOfItem(id: id) else { return }
                        self.viewModel.jumpToIndex(i)
                    },
                    onContextAction: { [weak self] action in self?.onItemAction(action, clip) }
                )
            }
            return item
        }
    }

    // MARK: - Observation
    //
    // @Observable 没有暴露 publisher;最简单也最稳的办法是在 view did appear 后用 DisplayLink 级别
    // 节流轮询 —— HUD 一旦显示就 60Hz 检查一次"上次 apply 的 ID 序列 vs 当前 items.id 序列",
    // 不一样才 apply。代价极低(N 个 UUID 比较),但完全避免错过 model 更新。

    private var pollTimer: Timer?
    private var windowObservers: [NSObjectProtocol] = []
    /// 滚动期间暂停 tick —— 监听 NSScrollView 的 live scroll 通知。
    private var isLiveScrolling = false

    private func startObservation() {
        pollTimer?.invalidate()
        // 30fps 节流就够 —— 用户感知"数据延迟"≤33ms 是无感的;而且 tick 里 SwiftData 字段访问
        // 会建立 @Observable 追踪图,频率越低越好。
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        if let t = pollTimer { RunLoop.main.add(t, forMode: .common) }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        pollTimer?.invalidate()
        pollTimer = nil
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        startObservation()
        // HUD 可能是常驻 panel 复用 —— viewDidAppear 第一次走完后不会再走。
        // 注册 window 通知,每次 HUD 从隐藏变可见时强制 reapply。
        attachWindowObserversIfNeeded()
        attachScrollObservers()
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

    /// 滚动期间不做 diff polling —— 滑动时 viewModel.items 不会变,polling 是纯浪费。
    /// 滚停后立即跑一次 tick 把可能错过的更新补上。
    private func attachScrollObservers() {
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
    }

    @objc private func scrollWillStartLive() { isLiveScrolling = true }
    @objc private func scrollDidEndLive() {
        isLiveScrolling = false
        tick()
    }

    private func onWindowDidBecomeKey() {
        // 强制重启 polling(防御 timer 在某次 dismiss 后没被重启)+ 强制 reapply snapshot,
        // 即使 ID 序列没变也要应用一次 —— 因为 NSCollectionView 在 panel 隐藏期间可能 invalidate 了。
        if pollTimer == nil { startObservation() }
        lastAppliedIDs = []  // 触发下次 tick 必 apply
        lastItemFingerprint = (-1, nil, nil)  // 同样让指纹失效
        applySnapshot(animated: false)
    }

    /// 上次 tick 看到的"轻量指纹":(count, firstID, lastID, selectedIndex)。
    /// 比 `items.map(\.id)` 全列表比较省一个量级 —— 滚动期间这几个值都不变,跳过 diff。
    private var lastItemFingerprint: (Int, UUID?, UUID?) = (0, nil, nil)

    private func tick() {
        if isLiveScrolling { return }
        // 便宜指纹比较 —— 99% 的情况(滚动、选中切换)items 序列不变,直接 short-circuit。
        // 真正出现增删改时 count 或首/末 id 一定会变。
        let items = viewModel.items
        let fp: (Int, UUID?, UUID?) = (items.count, items.first?.id, items.last?.id)
        if fp != lastItemFingerprint {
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
        snapshot.appendItems(ids, toSection: .main)
        dataSource.apply(snapshot, animatingDifferences: animated) { [weak self] in
            guard let self else { return }
            self.lastAppliedIDs = ids
            self.lastItemFingerprint = (items.count, items.first?.id, items.last?.id)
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
                onItemAction: @escaping (ItemAction, ClipboardItem) -> Void) {
        self.viewModel = viewModel
        self.onCommit = onCommit
        self.onItemAction = onItemAction
        // SwiftUI 任何上层 state 变化都会触发这里 —— 用这个时机确保 polling 在跑、
        // 且 cell 显示是和最新 viewModel.items 一致的(用便宜指纹比对,避免每次 alloc 一个 [UUID])。
        if pollTimer == nil { startObservation() }
        attachWindowObserversIfNeeded()
        let items = viewModel.items
        let fp: (Int, UUID?, UUID?) = (items.count, items.first?.id, items.last?.id)
        if fp != lastItemFingerprint {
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
    private var onTap: () -> Void = {}
    private var onContextAction: (ItemAction) -> Void = { _ in }
    private var configuredItem: ClipboardItem?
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
    fileprivate func handleMouseDown(_ event: NSEvent) {
        if event.clickCount >= 2 {
            onTap()
            onCommit()
        } else {
            onTap()
        }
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
                   pinboards: [Pinboard],
                   onCommit: @escaping () -> Void,
                   onTap: @escaping () -> Void,
                   onContextAction: @escaping (ItemAction) -> Void) {
        self.configuredItem = item
        self.pinboardsForMenu = pinboards
        self.onCommit = onCommit
        self.onTap = onTap
        self.onContextAction = onContextAction

        let card = HUDCardView(item: item, index: index, cardSize: cardSize)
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
            // 选中圈 CALayer 已经在 view.layer 的 sublayers 里 —— 用 zPosition 确保它压在 hosting view 上方
            selectionLayer.zPosition = 1000
            hosting = h
        }
        setSelected(isSelected)
        setMultiSelected(isMultiSelected)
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
