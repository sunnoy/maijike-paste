import AppKit
import Foundation
import Observation

@MainActor
final class PasteStackWindowController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    private static let rowDragType = NSPasteboard.PasteboardType("com.research.pasteclone.stack-row")
    private static let panelWidth: CGFloat = 328
    private static let minPanelHeight: CGFloat = 176
    private static let maxPanelHeight: CGFloat = 432
    private static let rowHeight: CGFloat = 64

    private let stack: PasteStack
    private let paster: Paster
    private let store: LocalStore
    private let onPasteAll: () async -> Void
    private let onUndo: () -> Void

    private var displayedItems: [ClipboardItem] = []
    private var pinboardsByID: [UUID: Pinboard] = [:]
    private var attributedPreviewCache: [UUID: (revision: Int, attributed: NSAttributedString)] = [:]
    private var wasStackActive: Bool = false
    private var userDismissed: Bool = false
    private var isObserving: Bool = false
    private var hasPositionedOnce: Bool = false

    nonisolated(unsafe) private var storeObservers: [any NSObjectProtocol] = []

    // UI elements
    private let frostedView = PasteStackFrostedView()
    private let headerStack = NSStackView()
    private let titleLabel = NSTextField(labelWithString: "Paste Stack")
    private let countBadge = NSTextField(labelWithString: "0")
    private let orderToggleButton = NSButton()
    private let pasteAllButton = NSButton()
    private let undoButton = NSButton()
    private let clearStopButton = NSButton()
    private let emptyHintLabel = NSTextField(labelWithString: "Copy items or press ⌃⌥⌘V / Undo")

    private let scrollView = NSScrollView()
    private let tableView = PasteStackTableView()

    init(
        stack: PasteStack,
        paster: Paster,
        store: LocalStore = .shared,
        onPasteAll: @escaping () async -> Void,
        onUndo: @escaping () -> Void
    ) {
        self.stack = stack
        self.paster = paster
        self.store = store
        self.onPasteAll = onPasteAll
        self.onUndo = onUndo

        let initialRect = NSRect(x: 0, y: 0, width: Self.panelWidth, height: 240)
        let panel = PasteStackPanel(contentRect: initialRect)
        super.init(window: panel)

        buildUI(into: panel)
        reloadPinboards()
        installStoreObservers()
        refresh()
        startObservationLoop()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        let nc = NotificationCenter.default
        for observer in storeObservers {
            nc.removeObserver(observer)
        }
    }

    // MARK: - Public Controls

    func show() {
        guard let window else { return }
        userDismissed = false
        reloadPinboards()
        refresh()
        if !hasPositionedOnce {
            positionWindowDefault(window)
            hasPositionedOnce = true
        }
        updateWindowHeightIfNeeded(animate: false)
        frostedView.state = .active
        window.orderFrontRegardless()
    }

    func hide() {
        frostedView.state = .inactive
        window?.orderOut(nil)
    }

    func refresh() {
        displayedItems = stack.orderedItems
        updateHeaderControls()
        tableView.reloadData()
        emptyHintLabel.isHidden = !displayedItems.isEmpty
        scrollView.isHidden = displayedItems.isEmpty
        if window?.isVisible == true {
            updateWindowHeightIfNeeded(animate: true)
        }
    }

    // MARK: - Observation & Store Sync

    private func startObservationLoop() {
        guard !isObserving else { return }
        isObserving = true
        observeNextChange()
    }

    private func observeNextChange() {
        withObservationTracking {
            _ = stack.items
            _ = stack.isActive
            _ = stack.orderMode
            _ = stack.canUndo
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.handleStackChanged()
                self.observeNextChange()
            }
        }
    }

    private func handleStackChanged() {
        let nowActive = stack.isActive
        if nowActive && !wasStackActive {
            userDismissed = false
            show()
        } else {
            refresh()
            if !nowActive && !stack.canUndo {
                hide()
            } else if (nowActive || stack.canUndo) && !userDismissed && window?.isVisible != true {
                show()
            }
        }
        wasStackActive = nowActive
    }

    private func installStoreObservers() {
        let nc = NotificationCenter.default
        storeObservers.append(
            nc.addObserver(forName: .localStoreDidChange, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.reloadPinboards()
                    self?.refresh()
                }
            }
        )
        storeObservers.append(
            nc.addObserver(forName: .localStoreDidReset, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.attributedPreviewCache.removeAll()
                    self?.reloadPinboards()
                    self?.refresh()
                }
            }
        )
    }

    private func reloadPinboards() {
        let boards = store.fetchPinboards()
        pinboardsByID = Dictionary(uniqueKeysWithValues: boards.map { ($0.id, $0) })
    }

    // MARK: - UI Construction

    private func buildUI(into panel: NSPanel) {
        frostedView.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView = frostedView

        // Header
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = .labelColor

        countBadge.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        countBadge.textColor = .secondaryLabelColor
        countBadge.alignment = .center

        configureHeaderButton(
            orderToggleButton,
            title: "FIFO",
            symbol: "arrow.up.arrow.down",
            tooltip: "Toggle FIFO / LIFO paste order",
            action: #selector(handleToggleOrder)
        )
        configureHeaderButton(
            pasteAllButton,
            title: "Paste All",
            symbol: "doc.on.clipboard",
            tooltip: "Paste all queued items (⌃⌥⌘V)",
            action: #selector(handlePasteAll)
        )
        configureHeaderButton(
            undoButton,
            title: "Undo",
            symbol: "arrow.uturn.backward",
            tooltip: "Undo last stack pop/remove (⌘Z)",
            action: #selector(handleUndo)
        )
        configureHeaderButton(
            clearStopButton,
            title: "Stop",
            symbol: "xmark",
            tooltip: "Clear & Stop Paste Stack",
            action: #selector(handleClearStop)
        )

        let topTitleRow = NSStackView(views: [titleLabel, countBadge, NSView(), orderToggleButton, clearStopButton])
        topTitleRow.orientation = .horizontal
        topTitleRow.alignment = .centerY
        topTitleRow.spacing = 6

        let actionRow = NSStackView(views: [pasteAllButton, undoButton])
        actionRow.orientation = .horizontal
        actionRow.alignment = .centerY
        actionRow.distribution = .fillEqually
        actionRow.spacing = 6

        headerStack.orientation = .vertical
        headerStack.spacing = 6
        headerStack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 8, right: 12)
        headerStack.addArrangedSubview(topTitleRow)
        headerStack.addArrangedSubview(actionRow)
        headerStack.translatesAutoresizingMaskIntoConstraints = false

        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false

        // Table
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("StackItemColumn"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.intercellSpacing = NSSize(width: 0, height: 4)
        tableView.rowHeight = Self.rowHeight
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(handleTableDoubleClick(_:))
        tableView.registerForDraggedTypes([Self.rowDragType])
        tableView.setDraggingSourceOperationMask(.move, forLocal: true)

        scrollView.documentView = tableView
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.contentInsets = NSEdgeInsets(top: 4, left: 8, bottom: 8, right: 8)
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        emptyHintLabel.font = .systemFont(ofSize: 12)
        emptyHintLabel.textColor = .secondaryLabelColor
        emptyHintLabel.alignment = .center
        emptyHintLabel.translatesAutoresizingMaskIntoConstraints = false

        frostedView.addSubview(headerStack)
        frostedView.addSubview(divider)
        frostedView.addSubview(scrollView)
        frostedView.addSubview(emptyHintLabel)

        NSLayoutConstraint.activate([
            headerStack.topAnchor.constraint(equalTo: frostedView.topAnchor),
            headerStack.leadingAnchor.constraint(equalTo: frostedView.leadingAnchor),
            headerStack.trailingAnchor.constraint(equalTo: frostedView.trailingAnchor),

            divider.topAnchor.constraint(equalTo: headerStack.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: frostedView.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: frostedView.trailingAnchor),

            scrollView.topAnchor.constraint(equalTo: divider.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: frostedView.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: frostedView.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: frostedView.bottomAnchor),

            emptyHintLabel.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyHintLabel.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            emptyHintLabel.leadingAnchor.constraint(greaterThanOrEqualTo: frostedView.leadingAnchor, constant: 16),
            emptyHintLabel.trailingAnchor.constraint(lessThanOrEqualTo: frostedView.trailingAnchor, constant: -16),
        ])
    }

    private func configureHeaderButton(
        _ button: NSButton,
        title: String,
        symbol: String,
        tooltip: String,
        action: Selector
    ) {
        button.title = title
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        button.imagePosition = .imageLeading
        button.bezelStyle = .accessoryBarAction
        button.controlSize = .small
        button.font = .systemFont(ofSize: 11, weight: .medium)
        button.toolTip = tooltip
        button.target = self
        button.action = action
    }

    private func updateHeaderControls() {
        countBadge.stringValue = "\(stack.count)"
        orderToggleButton.title = stack.orderMode == .fifo ? "FIFO" : "LIFO"
        pasteAllButton.isEnabled = !stack.items.isEmpty
        undoButton.isEnabled = stack.canUndo
        clearStopButton.title = stack.isActive ? "Stop" : "Close"
        if stack.items.isEmpty && stack.canUndo {
            emptyHintLabel.stringValue = "Stack empty — click Undo to restore"
        } else {
            emptyHintLabel.stringValue = "Copy items to queue • Double-click to paste"
        }
    }

    private func positionWindowDefault(_ window: NSWindow) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return }
        let x = visible.maxX - Self.panelWidth - 20
        let y = visible.maxY - window.frame.height - 20
        window.setFrameOrigin(NSPoint(x: x, y: max(visible.minY + 20, y)))
    }

    private func updateWindowHeightIfNeeded(animate: Bool) {
        guard let window else { return }
        let rowsHeight = CGFloat(max(1, displayedItems.count)) * (Self.rowHeight + 4)
        let targetHeight = min(Self.maxPanelHeight, max(Self.minPanelHeight, 78 + rowsHeight))
        var frame = window.frame
        if abs(frame.height - targetHeight) < 1 { return }
        let delta = targetHeight - frame.height
        frame.origin.y -= delta
        frame.size.height = targetHeight
        window.setFrame(frame, display: true, animate: animate)
    }

    // MARK: - Actions

    @objc private func handleToggleOrder() {
        stack.toggleOrder()
    }

    @objc private func handlePasteAll() {
        Task { @MainActor [weak self] in
            await self?.onPasteAll()
        }
    }

    @objc private func handleUndo() {
        onUndo()
    }

    @objc private func handleClearStop() {
        userDismissed = true
        stack.deactivate()
        hide()
    }

    @objc private func handleTableDoubleClick(_ sender: Any?) {
        let row = tableView.clickedRow
        guard displayedItems.indices.contains(row) else { return }
        let item = displayedItems[row]
        guard let popped = stack.popItem(id: item.id) else { return }
        let payload = PastePayload(popped, blobs: store.blobs)
        Task { @MainActor [paster] in
            await paster.paste(payload)
        }
    }

    // MARK: - NSTableViewDataSource

    func numberOfRows(in tableView: NSTableView) -> Int {
        displayedItems.count
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        guard displayedItems.indices.contains(row) else { return nil }
        let item = NSPasteboardItem()
        item.setString(String(row), forType: Self.rowDragType)
        return item
    }

    func tableView(
        _ tableView: NSTableView,
        validateDrop info: any NSDraggingInfo,
        proposedRow row: Int,
        proposedDropOperation dropOperation: NSTableView.DropOperation
    ) -> NSDragOperation {
        guard info.draggingPasteboard.types?.contains(Self.rowDragType) == true else {
            return []
        }
        guard dropOperation == .above else {
            tableView.setDropRow(row, dropOperation: .above)
            return .move
        }
        return .move
    }

    func tableView(
        _ tableView: NSTableView,
        acceptDrop info: any NSDraggingInfo,
        row: Int,
        dropOperation: NSTableView.DropOperation
    ) -> Bool {
        guard let str = info.draggingPasteboard.string(forType: Self.rowDragType),
              let sourceVisual = Int(str),
              displayedItems.indices.contains(sourceVisual) else {
            return false
        }
        let count = displayedItems.count
        let clampedProposed = max(0, min(count, row))
        let destVisual = clampedProposed > sourceVisual ? clampedProposed - 1 : clampedProposed
        guard sourceVisual != destVisual, displayedItems.indices.contains(destVisual) else {
            return false
        }

        switch stack.orderMode {
        case .fifo:
            stack.moveItem(from: sourceVisual, to: destVisual)
        case .lifo:
            let sourceUnderlying = count - 1 - sourceVisual
            let destUnderlying = count - 1 - destVisual
            stack.moveItem(from: sourceUnderlying, to: destUnderlying)
        }
        return true
    }

    // MARK: - NSTableViewDelegate

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard displayedItems.indices.contains(row) else { return nil }
        let item = displayedItems[row]
        let isPrivate = item.pinboardID.flatMap { pinboardsByID[$0]?.isPrivate } ?? false

        let cellID = NSUserInterfaceItemIdentifier("PasteStackRowCell")
        let cell = (tableView.makeView(withIdentifier: cellID, owner: self) as? PasteStackRowView)
            ?? PasteStackRowView(identifier: cellID)

        let attributedSnippet = attributedPreview(for: item)
        let thumbnailImage = thumbnail(for: item)
        let appIcon = AppColorExtractor.shared.icon(forBundleID: item.sourceBundleID)

        cell.configure(
            item: item,
            displayIndex: row,
            isNextToPaste: row == 0,
            isPrivate: isPrivate,
            thumbnail: thumbnailImage,
            attributedPreview: attributedSnippet,
            appIcon: appIcon,
            onRemove: { [weak self] itemID in
                self?.stack.removeItem(id: itemID)
            }
        )
        return cell
    }

    // MARK: - Preview Helpers

    private func thumbnail(for item: ClipboardItem) -> NSImage? {
        guard item.kinds.contains(.image) else { return nil }
        guard let data = store.blobData(for: item.thumbnailHash ?? item.imageFullHash),
              let cg = ThumbnailGenerator.cgImage(from: data) else {
            return nil
        }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    private func attributedPreview(for item: ClipboardItem) -> NSAttributedString? {
        guard item.kinds.contains(.richText) || item.kinds.contains(.html) else { return nil }
        if let cached = attributedPreviewCache[item.id], cached.revision == item.revision {
            return cached.attributed
        }

        var parsed: NSAttributedString?
        if let rtfData = store.blobData(for: item.rtfHash) {
            if PasteboardReader.isRTFDData(rtfData) {
                parsed = NSAttributedString(rtfd: rtfData, documentAttributes: nil)
            } else {
                parsed = NSAttributedString(rtf: rtfData, documentAttributes: nil)
            }
        } else if let htmlData = store.blobData(for: item.htmlHash) {
            parsed = NSAttributedString(
                html: htmlData,
                options: [
                    .documentType: NSAttributedString.DocumentType.html,
                    .characterEncoding: String.Encoding.utf8.rawValue
                ],
                documentAttributes: nil
            )
        }

        if let parsed {
            let trimmed = Self.normalizedSnippet(from: parsed)
            attributedPreviewCache[item.id] = (item.revision, trimmed)
            return trimmed
        }
        return nil
    }

    private static func normalizedSnippet(from attributed: NSAttributedString) -> NSAttributedString {
        let fullText = attributed.string
        let maxChars = 160
        let length = min(fullText.utf16.count, maxChars)
        let mutable = NSMutableAttributedString(attributedString: attributed.attributedSubstring(from: NSRange(location: 0, length: length)))
        let range = NSRange(location: 0, length: mutable.length)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        mutable.addAttribute(.paragraphStyle, value: paragraph, range: range)

        // Ensure legible foreground contrast on dark/light frosted HUD backgrounds.
        mutable.enumerateAttribute(.foregroundColor, in: range) { value, subrange, _ in
            if let color = value as? NSColor,
               let rgb = color.usingColorSpace(.sRGB),
               rgb.redComponent < 0.2 && rgb.greenComponent < 0.2 && rgb.blueComponent < 0.2 {
                mutable.addAttribute(.foregroundColor, value: NSColor.labelColor, range: subrange)
            } else if value == nil {
                mutable.addAttribute(.foregroundColor, value: NSColor.labelColor, range: subrange)
            }
        }
        return mutable
    }
}

// MARK: - Supporting Views

private final class PasteStackTableView: NSTableView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var needsPanelToBecomeKey: Bool { false }
}

@MainActor
private final class PasteStackRowView: NSTableViewCellViewPlaceholder {
    private var itemID: UUID?
    private var onRemove: ((UUID) -> Void)?

    private let cardLayerView = NSView()
    private let indexBadgeLabel = NSTextField(labelWithString: "#1")
    private let previewImageView = NSImageView()
    private let colorSwatchView = NSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let bodyLabel = NSTextField(wrappingLabelWithString: "")
    private let removeButton = NSButton()
    private let privacyBlurView = NSVisualEffectView()
    private let privacyLockIcon = NSImageView()
    private let privacyTextLabel = NSTextField(labelWithString: "Private")

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        setupViews()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupViews() {
        wantsLayer = true

        cardLayerView.wantsLayer = true
        cardLayerView.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.38).cgColor
        cardLayerView.layer?.cornerRadius = 10
        cardLayerView.layer?.cornerCurve = .continuous
        cardLayerView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(cardLayerView)

        indexBadgeLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .bold)
        indexBadgeLabel.alignment = .center
        indexBadgeLabel.wantsLayer = true
        indexBadgeLabel.layer?.cornerRadius = 5
        indexBadgeLabel.layer?.cornerCurve = .continuous
        indexBadgeLabel.translatesAutoresizingMaskIntoConstraints = false

        previewImageView.imageScaling = .scaleProportionallyUpOrDown
        previewImageView.wantsLayer = true
        previewImageView.layer?.cornerRadius = 6
        previewImageView.layer?.cornerCurve = .continuous
        previewImageView.layer?.masksToBounds = true
        previewImageView.translatesAutoresizingMaskIntoConstraints = false

        colorSwatchView.wantsLayer = true
        colorSwatchView.layer?.cornerRadius = 6
        colorSwatchView.layer?.cornerCurve = .continuous
        colorSwatchView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        bodyLabel.font = .systemFont(ofSize: 12)
        bodyLabel.textColor = .labelColor
        bodyLabel.maximumNumberOfLines = 2
        bodyLabel.lineBreakMode = .byTruncatingTail
        bodyLabel.cell?.truncatesLastVisibleLine = true
        bodyLabel.translatesAutoresizingMaskIntoConstraints = false

        removeButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Remove")
        removeButton.isBordered = false
        removeButton.contentTintColor = .tertiaryLabelColor
        removeButton.target = self
        removeButton.action = #selector(handleRemoveTapped)
        removeButton.translatesAutoresizingMaskIntoConstraints = false

        privacyBlurView.material = .hudWindow
        privacyBlurView.blendingMode = .withinWindow
        privacyBlurView.state = .active
        privacyBlurView.wantsLayer = true
        privacyBlurView.layer?.cornerRadius = 8
        privacyBlurView.layer?.cornerCurve = .continuous
        privacyBlurView.layer?.masksToBounds = true
        privacyBlurView.isHidden = true
        privacyBlurView.translatesAutoresizingMaskIntoConstraints = false

        privacyLockIcon.image = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: "Private")
        privacyLockIcon.contentTintColor = .secondaryLabelColor
        privacyLockIcon.translatesAutoresizingMaskIntoConstraints = false

        privacyTextLabel.font = .systemFont(ofSize: 11, weight: .medium)
        privacyTextLabel.textColor = .secondaryLabelColor
        privacyTextLabel.translatesAutoresizingMaskIntoConstraints = false

        let privacyStack = NSStackView(views: [privacyLockIcon, privacyTextLabel])
        privacyStack.orientation = .horizontal
        privacyStack.spacing = 4
        privacyStack.alignment = .centerY
        privacyStack.translatesAutoresizingMaskIntoConstraints = false
        privacyBlurView.addSubview(privacyStack)

        cardLayerView.addSubview(indexBadgeLabel)
        cardLayerView.addSubview(previewImageView)
        cardLayerView.addSubview(colorSwatchView)
        cardLayerView.addSubview(titleLabel)
        cardLayerView.addSubview(bodyLabel)
        cardLayerView.addSubview(removeButton)
        cardLayerView.addSubview(privacyBlurView)

        NSLayoutConstraint.activate([
            cardLayerView.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            cardLayerView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            cardLayerView.leadingAnchor.constraint(equalTo: leadingAnchor),
            cardLayerView.trailingAnchor.constraint(equalTo: trailingAnchor),

            indexBadgeLabel.leadingAnchor.constraint(equalTo: cardLayerView.leadingAnchor, constant: 8),
            indexBadgeLabel.topAnchor.constraint(equalTo: cardLayerView.topAnchor, constant: 8),
            indexBadgeLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 24),
            indexBadgeLabel.heightAnchor.constraint(equalToConstant: 16),

            previewImageView.leadingAnchor.constraint(equalTo: indexBadgeLabel.trailingAnchor, constant: 8),
            previewImageView.centerYAnchor.constraint(equalTo: cardLayerView.centerYAnchor),
            previewImageView.widthAnchor.constraint(equalToConstant: 40),
            previewImageView.heightAnchor.constraint(equalToConstant: 40),

            colorSwatchView.leadingAnchor.constraint(equalTo: indexBadgeLabel.trailingAnchor, constant: 8),
            colorSwatchView.centerYAnchor.constraint(equalTo: cardLayerView.centerYAnchor),
            colorSwatchView.widthAnchor.constraint(equalToConstant: 26),
            colorSwatchView.heightAnchor.constraint(equalToConstant: 26),

            removeButton.trailingAnchor.constraint(equalTo: cardLayerView.trailingAnchor, constant: -8),
            removeButton.topAnchor.constraint(equalTo: cardLayerView.topAnchor, constant: 8),
            removeButton.widthAnchor.constraint(equalToConstant: 18),
            removeButton.heightAnchor.constraint(equalToConstant: 18),

            titleLabel.topAnchor.constraint(equalTo: cardLayerView.topAnchor, constant: 7),
            titleLabel.leadingAnchor.constraint(equalTo: previewImageView.trailingAnchor, constant: 8),
            titleLabel.trailingAnchor.constraint(equalTo: removeButton.leadingAnchor, constant: -6),

            bodyLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
            bodyLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            bodyLabel.trailingAnchor.constraint(equalTo: removeButton.leadingAnchor, constant: -6),
            bodyLabel.bottomAnchor.constraint(lessThanOrEqualTo: cardLayerView.bottomAnchor, constant: -6),

            privacyBlurView.leadingAnchor.constraint(equalTo: indexBadgeLabel.trailingAnchor, constant: 6),
            privacyBlurView.trailingAnchor.constraint(equalTo: removeButton.leadingAnchor, constant: -4),
            privacyBlurView.topAnchor.constraint(equalTo: cardLayerView.topAnchor, constant: 4),
            privacyBlurView.bottomAnchor.constraint(equalTo: cardLayerView.bottomAnchor, constant: -4),

            privacyStack.centerXAnchor.constraint(equalTo: privacyBlurView.centerXAnchor),
            privacyStack.centerYAnchor.constraint(equalTo: privacyBlurView.centerYAnchor),
        ])
    }

    func configure(
        item: ClipboardItem,
        displayIndex: Int,
        isNextToPaste: Bool,
        isPrivate: Bool,
        thumbnail: NSImage?,
        attributedPreview: NSAttributedString?,
        appIcon: NSImage?,
        onRemove: @escaping (UUID) -> Void
    ) {
        self.itemID = item.id
        self.onRemove = onRemove

        indexBadgeLabel.stringValue = "#\(displayIndex + 1)"
        if isNextToPaste {
            indexBadgeLabel.textColor = .white
            indexBadgeLabel.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        } else {
            indexBadgeLabel.textColor = .secondaryLabelColor
            indexBadgeLabel.layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
        }

        titleLabel.stringValue = item.headerTitle

        colorSwatchView.isHidden = true
        previewImageView.isHidden = false

        if isPrivate {
            previewImageView.image = NSImage(systemSymbolName: "lock.shield", accessibilityDescription: "Private")
            bodyLabel.font = .systemFont(ofSize: 12)
            bodyLabel.textColor = .secondaryLabelColor
            bodyLabel.stringValue = "Protected item"
            privacyBlurView.isHidden = false
            return
        }

        privacyBlurView.isHidden = true
        bodyLabel.font = .systemFont(ofSize: 12)
        bodyLabel.textColor = .labelColor

        if item.kinds.contains(.image), let thumbnail {
            previewImageView.image = thumbnail
            let dims = item.imagePixelWidth > 0 ? "\(item.imagePixelWidth) × \(item.imagePixelHeight)" : item.preview
            bodyLabel.stringValue = dims
        } else if item.kinds.contains(.color), let hex = item.colorHex {
            previewImageView.isHidden = true
            colorSwatchView.isHidden = false
            colorSwatchView.layer?.backgroundColor = Self.nsColor(fromHex: hex)?.cgColor ?? NSColor.gray.cgColor
            bodyLabel.stringValue = hex
        } else if let attributedPreview {
            previewImageView.image = appIcon ?? NSImage(systemSymbolName: item.primaryKind.sfSymbol, accessibilityDescription: nil)
            bodyLabel.attributedStringValue = attributedPreview
        } else {
            previewImageView.image = appIcon ?? NSImage(systemSymbolName: item.primaryKind.sfSymbol, accessibilityDescription: nil)
            bodyLabel.stringValue = item.preview.replacingOccurrences(of: "\n", with: " ")
        }
    }

    @objc private func handleRemoveTapped() {
        guard let itemID else { return }
        onRemove?(itemID)
    }

    private static func nsColor(fromHex hex: String) -> NSColor? {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else { return nil }
        let r = CGFloat((value >> 16) & 0xFF) / 255.0
        let g = CGFloat((value >> 8) & 0xFF) / 255.0
        let b = CGFloat(value & 0xFF) / 255.0
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
    }
}

private class NSTableViewCellViewPlaceholder: NSView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
