import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct HUDRootView: View {
    @Bindable var viewModel: HUDViewModel
    let onCommit: () -> Void
    var onPasteItem: ((ClipboardItem) -> Void)? = nil
    let onClose: () -> Void
    var onResize: ((CGFloat) -> Void)? = nil

    var body: some View {
        ZStack(alignment: .topTrailing) {
            VStack(spacing: 0) {
                HUDResizeHandle(onResize: { newHeight in
                    onResize?(newHeight)
                })
                .frame(height: 6)

                HUDTopBar(viewModel: viewModel)
                    .frame(height: 38)
                    .padding(.horizontal, 12)
                    .padding(.top, 12)
                    .padding(.bottom, viewModel.isSearching ? 4 : 10)

                if viewModel.isSearching && !viewModel.smartSearchHints.isEmpty {
                    SmartSearchHintsBar(viewModel: viewModel)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 8)
                }

                if viewModel.isPreviewing, let item = viewModel.selectedItem {
                    PreviewRenderer(item: item, mode: .full, store: viewModel.store)
                        .padding(.horizontal, 18)
                        .padding(.bottom, 18)
                } else if viewModel.items.isEmpty {
                    emptyState
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    HUDCollectionRepresentable(
                        viewModel: viewModel,
                        onCommit: onCommit,
                        onPasteItem: { item in
                            if let onPasteItem {
                                onPasteItem(item)
                            } else {
                                onCommit()
                            }
                        },
                        onItemAction: handleItemAction(_:on:)
                    )
                }
            }
            .animation(.easeInOut(duration: 0.15), value: viewModel.isPreviewing)
            #if DEBUG
            DebugFPSView()
                .padding(.top, 8)
                .padding(.trailing, 8)
            #endif
        }
        .sheet(item: editingItemBinding) { item in
            ItemEditSheet(
                item: item,
                onSave: { plainText, webURLString in
                    viewModel.endEdit(plainText: plainText, webURLString: webURLString)
                },
                onCancel: {
                    viewModel.cancelEdit()
                }
            )
        }
        .sheet(isPresented: $viewModel.isCreatingSnippet) {
            QuickCreateSnippetSheet(
                activePinboardName: singleActivePinboardName,
                onCreate: { title, text in
                    viewModel.createNewTextItem(text, title: title)
                    viewModel.isCreatingSnippet = false
                },
                onCancel: {
                    viewModel.isCreatingSnippet = false
                }
            )
        }
        .sheet(isPresented: $viewModel.isCreatingPinboard) {
            QuickCreatePinboardSheet(
                onCreate: { name, colorToken, isPrivate in
                    viewModel.createNewPinboard(
                        name: name,
                        symbolName: isPrivate ? "lock" : "pin",
                        colorToken: colorToken,
                        isPrivate: isPrivate
                    )
                    viewModel.isCreatingPinboard = false
                },
                onCancel: {
                    viewModel.isCreatingPinboard = false
                }
            )
        }
    }

    private var editingItemBinding: Binding<ClipboardItem?> {
        Binding(
            get: {
                guard let id = viewModel.editingItemID else { return nil }
                return viewModel.items.first(where: { $0.id == id })
                    ?? viewModel.store.fetchItem(id: id)
            },
            set: { newValue in
                if newValue == nil {
                    viewModel.editingItemID = nil
                }
            }
        )
    }

    private var singleActivePinboardName: String? {
        guard viewModel.query.pinboardIDs.count == 1,
              let id = viewModel.query.pinboardIDs.first else { return nil }
        return viewModel.pinboards.first(where: { $0.id == id })?.name
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Image(systemName: "doc.on.clipboard")
                .font(.system(size: 26))
                .foregroundStyle(.secondary)
            Text(viewModel.isSearching && !viewModel.query.text.isEmpty
                 ? "No results for \"\(viewModel.query.text)\""
                 : "No clips yet — copy something to start.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)

            let suggestions = viewModel.searchSuggestions
            if !suggestions.isEmpty {
                HStack(spacing: 6) {
                    Text("Did you mean:")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    ForEach(suggestions, id: \.self) { word in
                        Button(word) {
                            viewModel.setSearchText(word)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(.top, 6)
            }
        }
        .frame(width: 340, height: 260)
    }

    private func handleItemAction(_ action: ItemAction, on item: ClipboardItem) {
        switch action {
        case .paste, .pasteToFrontmostApp:
            viewModel.jumpToIndex(viewModel.indexOfItem(id: item.id) ?? 0)
            onCommit()
        case .pasteAsPlainText:
            NotificationCenter.default.post(name: Notification.Name("PasteClone.pasteAsPlain"), object: item.id)
        case .copy:
            NotificationCenter.default.post(name: Notification.Name("PasteClone.copyItem"), object: item.id)
        case .copyAsPlainText:
            NotificationCenter.default.post(name: Notification.Name("PasteClone.copyAsPlain"), object: item.id)
        case .pin(let board):
            viewModel.pin(itemIDs: [item.id], to: board.id)
        case .unpin:
            viewModel.pin(itemIDs: [item.id], to: nil)
        case .edit:
            viewModel.editingItemID = item.id
        case .rename:
            viewModel.beginRename(id: item.id)
        case .duplicate:
            viewModel.createNewTextItem(item.plainText ?? item.preview, title: item.title)
        case .delete:
            viewModel.deleteAndRemember(item)
        case .share:
            NotificationCenter.default.post(name: Notification.Name("PasteClone.shareItem"), object: item.id)
        case .preview:
            viewModel.revealPrivacy(for: item.id)
            viewModel.isPreviewing = true
        case .open, .openIn:
            if let urlString = item.webURLString, let url = URL(string: urlString) {
                NSWorkspace.shared.open(url)
            } else if let fileURL = firstResolvedFileURL(for: item) {
                NSWorkspace.shared.open(fileURL)
            }
        case .openWith:
            let urlsToOpen: [URL]
            if let urlString = item.webURLString, let url = URL(string: urlString) {
                urlsToOpen = [url]
            } else if let fileURL = firstResolvedFileURL(for: item) {
                urlsToOpen = [fileURL]
            } else {
                urlsToOpen = []
            }
            guard !urlsToOpen.isEmpty else { break }
            let panel = NSOpenPanel()
            panel.title = "Open with..."
            panel.directoryURL = URL(fileURLWithPath: "/Applications")
            panel.allowedContentTypes = [.application]
            panel.allowsMultipleSelection = false
            if panel.runModal() == .OK, let appURL = panel.url {
                let cfg = NSWorkspace.OpenConfiguration()
                NSWorkspace.shared.open(urlsToOpen, withApplicationAt: appURL, configuration: cfg)
            }
        case .revealInFinder:
            if let url = BookmarkResolver.resolve(item.fileBookmarks).first {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        }
    }

    private func firstResolvedFileURL(for item: ClipboardItem) -> URL? {
        BookmarkResolver.resolve(item.fileBookmarks).first
    }
}

// MARK: - Top Bar

private struct HUDTopBar: View {
    @Bindable var viewModel: HUDViewModel
    @FocusState private var searchFocused: Bool
    @State private var dropHighlightedPinboardID: UUID?
    @State private var draggingPinboardID: UUID?
    @State private var dragCleanupTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            HStack {
                Spacer()
                menuButton
                    .padding(.trailing, 2)
            }
            HStack(spacing: 14) {
                searchButton
                if !viewModel.isSearching {
                    titleCapsule
                }
                pinboardChips
                addButton
            }
        }
        .foregroundStyle(.primary)
        .onChange(of: viewModel.isSearching) { _, isSearching in
            if isSearching {
                DispatchQueue.main.async { searchFocused = true }
            } else {
                searchFocused = false
            }
        }
    }

    private var titleCapsule: some View {
        let title = currentListName
        return Button {
            viewModel.selectPinboard(nil)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: viewModel.query.pinboardIDs.count > 1 ? "pin.fill" : "clock")
                    .font(.system(size: 11, weight: .medium))
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
            }
            .foregroundStyle(.primary.opacity(0.76))
            .padding(.horizontal, 11)
            .padding(.vertical, 5)
            .background(Capsule().fill(Color.primary.opacity(0.08)))
        }
        .buttonStyle(.plain)
        .help("Show Clipboard History")
    }

    private var currentListName: String {
        let selectedIDs = viewModel.query.pinboardIDs
        if selectedIDs.isEmpty {
            return "Clipboard History"
        }
        if selectedIDs.count == 1, let id = selectedIDs.first,
           let board = viewModel.pinboards.first(where: { $0.id == id }) {
            return board.name
        }
        return "\(selectedIDs.count) Pinboards"
    }

    private var searchButton: some View {
        Group {
            if viewModel.isSearching {
                searchField
                    .frame(width: 430, height: 30)
            } else {
                Button {
                    viewModel.beginSearch()
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 18, weight: .regular))
                        .frame(width: 28, height: 28)
                        .foregroundStyle(.primary.opacity(0.74))
                }
                .buttonStyle(.plain)
                .help("Search (⌘F)")
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            TextField("Search (type:image, date:today, pin:name, is:fav)", text: Binding(
                get: { viewModel.query.text },
                set: { viewModel.setSearchText($0) }
            ))
            .textFieldStyle(.plain)
            .font(.system(size: 13))
            .focused($searchFocused)
            filterButton
            Button {
                viewModel.clearSearch()
                viewModel.isSearching = false
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .background(Capsule().fill(Color.primary.opacity(0.08)))
    }

    private var filterButton: some View {
        Button {
            viewModel.isFilterPanelPresented.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .font(.system(size: 13, weight: .medium))
                if viewModel.query.activeFilterCount > 0 {
                    Text("\(viewModel.query.activeFilterCount)")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                }
            }
            .foregroundStyle(viewModel.query.activeFilterCount > 0 ? Color.accentColor : Color.secondary)
        }
        .buttonStyle(.plain)
        .popover(isPresented: Binding(
            get: { viewModel.isFilterPanelPresented },
            set: { viewModel.isFilterPanelPresented = $0 }
        ), arrowEdge: .bottom) {
            SearchFilterPanel(viewModel: viewModel)
        }
        .help("Show all filters (⌘F)")
    }

    private var pinboardChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(viewModel.pinboards) { board in
                    chip(for: board)
                }
            }
            .padding(.horizontal, 4)
        }
        .frame(maxWidth: 520, maxHeight: 30)
    }

    private func chip(for board: Pinboard) -> some View {
        let selected = viewModel.query.pinboardIDs.contains(board.id)
        let isDropTarget = dropHighlightedPinboardID == board.id
        let color = pinboardColor(for: board)

        return Button {
            let additive = NSEvent.modifierFlags.contains(.command)
            viewModel.selectPinboard(board.id, additive: additive)
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(color)
                    .frame(width: 9, height: 9)
                Text(board.name)
                    .font(.system(size: 13, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? Color.primary.opacity(0.92) : Color.primary.opacity(0.68))
                if board.isPrivate {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(
                        isDropTarget
                        ? Color.accentColor.opacity(0.24)
                        : (selected ? Color.primary.opacity(0.11) : Color.clear)
                    )
            )
            .overlay(
                Capsule()
                    .strokeBorder(isDropTarget ? Color.accentColor : Color.clear, lineWidth: 1.5)
            )
            .frame(height: 28)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("Click to filter • ⌘-Click to combine • Drag items here to pin")
        .onDrag {
            dragCleanupTask?.cancel()
            draggingPinboardID = board.id
            dragCleanupTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(200))
                while !Task.isCancelled && draggingPinboardID != nil {
                    if NSEvent.pressedMouseButtons == 0 {
                        draggingPinboardID = nil
                        viewModel.reloadPinboards()
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            let provider = NSItemProvider()
            let payload = Data(board.id.uuidString.utf8)
            provider.registerDataRepresentation(
                forTypeIdentifier: HUDCardPasteboardWriter.pinboardDragUTType.identifier,
                visibility: .ownProcess
            ) { completion in
                completion(payload, nil)
                return nil
            }
            return provider
        }
        .onDrop(
            of: [HUDCardPasteboardWriter.internalItemUTType, HUDCardPasteboardWriter.pinboardDragUTType],
            delegate: PinboardChipDropDelegate(
                targetBoard: board,
                viewModel: viewModel,
                draggingPinboardID: $draggingPinboardID,
                dropHighlightedPinboardID: $dropHighlightedPinboardID,
                dragCleanupTask: $dragCleanupTask
            )
        )
    }

    private var addButton: some View {
        Menu {
            Button {
                viewModel.isCreatingSnippet = true
            } label: {
                Label("New Snippet (⌘N)", systemImage: "doc.text")
            }
            Button {
                viewModel.isCreatingPinboard = true
            } label: {
                Label("New Pinboard (⇧⌘N)", systemImage: "pin")
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 18, weight: .regular))
                .frame(width: 28, height: 28)
                .foregroundStyle(.primary.opacity(0.72))
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("New Snippet (⌘N) or Pinboard (⇧⌘N)")
    }

    private var menuButton: some View {
        Menu {
            Button("New Snippet (⌘N)") { viewModel.isCreatingSnippet = true }
            Button("New Pinboard (⇧⌘N)") { viewModel.isCreatingPinboard = true }
            Divider()
            Button("Settings…") { openSettings() }
            Button("About PasteClone") {
                ActivationPolicyCoordinator.shared.promoteToRegular()
                NSApp.orderFrontStandardAboutPanel(nil)
            }
            Divider()
            Button("Quit PasteClone") { NSApp.terminate(nil) }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 18, weight: .bold))
                .frame(width: 30, height: 28)
                .foregroundStyle(.primary.opacity(0.72))
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More")
    }

    private func openSettings() {
        ActivationPolicyCoordinator.shared.promoteToRegular()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
        }
    }

    private func pinboardColor(for board: Pinboard) -> Color {
        if let token = board.colorToken?.lowercased() {
            switch token {
            case "gray": return Color(nsColor: .systemGray)
            case "green": return Color(nsColor: .systemGreen)
            case "red": return Color(nsColor: .systemRed)
            case "blue": return Color(nsColor: .systemBlue)
            case "orange": return Color(nsColor: .systemOrange)
            case "purple": return Color(nsColor: .systemPurple)
            case "pink": return Color(nsColor: .systemPink)
            case "yellow": return Color(nsColor: .systemYellow)
            case "mint": return Color(nsColor: .systemMint)
            case "teal": return Color(nsColor: .systemTeal)
            default: break
            }
        }
        switch board.name {
        case "mima": return Color(nsColor: .systemGray)
        case "暂存": return Color(nsColor: .systemGreen)
        case "常用": return Color(nsColor: .systemRed)
        default: break
        }
        let palette: [Color] = [
            .green, .orange, .red, .blue, .purple, .pink, .yellow, .mint, .teal
        ]
        let idx = abs(board.name.hashValue) % palette.count
        return palette[idx]
    }
}

// MARK: - Pinboard Drop Delegate (Card-to-Pinboard & Chip Reorder)

private struct PinboardChipDropDelegate: DropDelegate {
    let targetBoard: Pinboard
    let viewModel: HUDViewModel
    @Binding var draggingPinboardID: UUID?
    @Binding var dropHighlightedPinboardID: UUID?
    @Binding var dragCleanupTask: Task<Void, Never>?

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [
            HUDCardPasteboardWriter.internalItemUTType,
            HUDCardPasteboardWriter.pinboardDragUTType,
        ])
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        if info.hasItemsConforming(to: [HUDCardPasteboardWriter.pinboardDragUTType]) {
            return DropProposal(operation: .move)
        }
        if info.hasItemsConforming(to: [HUDCardPasteboardWriter.internalItemUTType]) {
            return DropProposal(operation: .copy)
        }
        return nil
    }

    func dropEntered(info: DropInfo) {
        if info.hasItemsConforming(to: [HUDCardPasteboardWriter.pinboardDragUTType]) {
            guard let sourceID = draggingPinboardID, sourceID != targetBoard.id else { return }
            reorderInPlace(sourceID: sourceID, targetID: targetBoard.id, persist: false)
            return
        }
        if info.hasItemsConforming(to: [HUDCardPasteboardWriter.internalItemUTType]) {
            dropHighlightedPinboardID = targetBoard.id
        }
    }

    func dropExited(info: DropInfo) {
        if dropHighlightedPinboardID == targetBoard.id {
            dropHighlightedPinboardID = nil
        }
    }

    func performDrop(info: DropInfo) -> Bool {
        dropHighlightedPinboardID = nil

        if info.hasItemsConforming(to: [HUDCardPasteboardWriter.pinboardDragUTType]) {
            dragCleanupTask?.cancel()
            dragCleanupTask = nil
            let providers = info.itemProviders(for: [HUDCardPasteboardWriter.pinboardDragUTType])
            if let sourceID = draggingPinboardID {
                reorderInPlace(sourceID: sourceID, targetID: targetBoard.id, persist: true)
                draggingPinboardID = nil
                return true
            }
            if let provider = providers.first {
                provider.loadDataRepresentation(forTypeIdentifier: HUDCardPasteboardWriter.pinboardDragUTType.identifier) { data, _ in
                    guard let data, let sourceID = HUDCardPasteboardWriter.decodeItemID(from: data) else { return }
                    Task { @MainActor in
                        reorderInPlace(sourceID: sourceID, targetID: targetBoard.id, persist: true)
                        draggingPinboardID = nil
                    }
                }
                return true
            }
            draggingPinboardID = nil
            return false
        }

        let providers = info.itemProviders(for: [HUDCardPasteboardWriter.internalItemUTType])
        guard !providers.isEmpty else { return false }

        let targetID = targetBoard.id
        let itemTypeID = HUDCardPasteboardWriter.internalItemUTType.identifier
        for provider in providers {
            provider.loadDataRepresentation(forTypeIdentifier: itemTypeID) { data, _ in
                guard let data, let itemID = HUDCardPasteboardWriter.decodeItemID(from: data) else { return }
                Task { @MainActor in
                    viewModel.pin(itemIDs: [itemID], to: targetID)
                }
            }
        }
        return true
    }

    @MainActor
    private func reorderInPlace(sourceID: UUID, targetID: UUID, persist: Bool) {
        var boards = viewModel.pinboards
        guard let fromIdx = boards.firstIndex(where: { $0.id == sourceID }),
              let toIdx = boards.firstIndex(where: { $0.id == targetID }),
              fromIdx != toIdx else {
            if persist {
                viewModel.reorderPinboards(orderedIDs: boards.map(\.id))
            }
            return
        }
        let moved = boards.remove(at: fromIdx)
        boards.insert(moved, at: toIdx)
        viewModel.pinboards = boards
        if persist {
            viewModel.reorderPinboards(orderedIDs: boards.map(\.id))
        }
    }
}

// MARK: - Smart Search Hints Bar

private struct SmartSearchHintsBar: View {
    @Bindable var viewModel: HUDViewModel

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(viewModel.smartSearchHints) { hint in
                    Button {
                        viewModel.applySearchHint(hint)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: hint.symbol)
                                .font(.system(size: 10, weight: .medium))
                            Text(hint.token)
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .foregroundStyle(.primary.opacity(0.82))
                        .background(Capsule().fill(Color.primary.opacity(0.08)))
                    }
                    .buttonStyle(.plain)
                    .help("Filter: \(hint.label)")
                }
            }
        }
        .frame(height: 24)
    }
}

// MARK: - Quick Create Sheets

private struct QuickCreateSnippetSheet: View {
    let activePinboardName: String?
    let onCreate: (_ title: String?, _ text: String) -> Void
    let onCancel: () -> Void

    @State private var title: String = ""
    @State private var bodyText: String = ""
    @FocusState private var editorFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("New Snippet", systemImage: "doc.text")
                    .font(.headline)
                Spacer()
                if let activePinboardName {
                    Text("Pin to \(activePinboardName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            TextField("Optional label / alias", text: $title)
                .textFieldStyle(.roundedBorder)

            TextEditor(text: $bodyText)
                .font(.system(size: 13))
                .focused($editorFocused)
                .padding(6)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color(nsColor: .textBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(Color.primary.opacity(0.12), lineWidth: 1)
                )

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { onCancel() }
                    .keyboardShortcut(.escape, modifiers: [])
                Button("Create") {
                    onCreate(title, bodyText)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: [.command])
                .disabled(bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 440, height: 280)
        .onAppear {
            DispatchQueue.main.async { editorFocused = true }
        }
    }
}

private struct QuickCreatePinboardSheet: View {
    let onCreate: (_ name: String, _ colorToken: String, _ isPrivate: Bool) -> Void
    let onCancel: () -> Void

    @State private var name: String = ""
    @State private var colorToken: String = "blue"
    @State private var isPrivate: Bool = false
    @FocusState private var nameFocused: Bool

    private let colorChoices: [(token: String, color: Color)] = [
        ("gray", Color(nsColor: .systemGray)),
        ("green", Color(nsColor: .systemGreen)),
        ("red", Color(nsColor: .systemRed)),
        ("blue", Color(nsColor: .systemBlue)),
        ("orange", Color(nsColor: .systemOrange)),
        ("purple", Color(nsColor: .systemPurple)),
        ("pink", Color(nsColor: .systemPink)),
        ("teal", Color(nsColor: .systemTeal)),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("New Pinboard", systemImage: "pin")
                .font(.headline)

            TextField("Pinboard name", text: $name)
                .textFieldStyle(.roundedBorder)
                .focused($nameFocused)
                .onSubmit {
                    if !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        onCreate(name, colorToken, isPrivate)
                    }
                }

            HStack(spacing: 10) {
                Text("Color")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                ForEach(colorChoices, id: \.token) { choice in
                    Button {
                        colorToken = choice.token
                    } label: {
                        Circle()
                            .fill(choice.color)
                            .frame(width: 18, height: 18)
                            .overlay(
                                Circle()
                                    .strokeBorder(Color.primary, lineWidth: colorToken == choice.token ? 2 : 0)
                                    .padding(-2)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }

            Toggle("Private Pinboard (blur preview)", isOn: $isPrivate)
                .toggleStyle(.switch)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { onCancel() }
                    .keyboardShortcut(.escape, modifiers: [])
                Button("Create") {
                    onCreate(name, colorToken, isPrivate)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: [.command])
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 380)
        .onAppear {
            DispatchQueue.main.async { nameFocused = true }
        }
    }
}

// MARK: - Search Filter Panel

private struct SearchFilterPanel: View {
    @Bindable var viewModel: HUDViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !viewModel.pinboards.isEmpty {
                filterSection("Pinboards (multi-select)") {
                    FlowLayout(spacing: 8) {
                        filterPill(
                            label: "All History",
                            symbol: "clock",
                            isSelected: viewModel.query.pinboardIDs.isEmpty
                        ) {
                            viewModel.selectPinboard(nil)
                        }
                        ForEach(viewModel.pinboards) { board in
                            filterPill(
                                label: board.name,
                                symbol: board.isPrivate ? "lock.fill" : board.symbolName,
                                isSelected: viewModel.query.pinboardIDs.contains(board.id)
                            ) {
                                viewModel.selectPinboard(board.id, additive: true)
                            }
                        }
                    }
                }
            }

            filterSection("Content") {
                FlowLayout(spacing: 8) {
                    ForEach(ClipboardKind.allCases, id: \.self) { kind in
                        filterPill(
                            label: kind.displayName,
                            symbol: kind.sfSymbol,
                            isSelected: viewModel.query.kinds.contains(kind)
                        ) {
                            viewModel.toggleKind(kind)
                        }
                    }
                }
            }

            filterSection("Source App") {
                FlowLayout(spacing: 8) {
                    filterPill(label: "Any App", symbol: "app", isSelected: viewModel.query.sourceBundleID == nil) {
                        viewModel.selectSourceApp(nil)
                    }
                    ForEach(viewModel.sourceApps.prefix(8)) { app in
                        filterPill(
                            label: app.name,
                            symbol: "app.fill",
                            isSelected: viewModel.query.sourceBundleID == app.bundleID
                        ) {
                            viewModel.selectSourceApp(app.bundleID)
                        }
                    }
                }
            }

            filterSection("Date") {
                FlowLayout(spacing: 8) {
                    filterPill(label: "Any Time", symbol: "calendar", isSelected: viewModel.query.dateFilter == nil) {
                        viewModel.selectDateFilter(nil)
                    }
                    ForEach(SearchDateFilter.allCases) { dateFilter in
                        filterPill(
                            label: dateFilter.label,
                            symbol: "calendar.badge.clock",
                            isSelected: viewModel.query.dateFilter == dateFilter
                        ) {
                            viewModel.selectDateFilter(dateFilter)
                        }
                    }
                }
            }

            Toggle("Favorites only", isOn: Binding(
                get: { viewModel.query.favoritesOnly },
                set: { viewModel.setFavoritesOnly($0) }
            ))
            .toggleStyle(.switch)

            HStack {
                Spacer()
                Button("Clear Filters") {
                    viewModel.clearSearch()
                    viewModel.isSearching = true
                }
                .buttonStyle(.borderless)
            }
        }
        .frame(width: 360)
        .padding(16)
        .onAppear { viewModel.ensureSourceApps() }
    }

    private func filterSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            content()
        }
    }

    private func filterPill(label: String, symbol: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .medium))
                Text(label)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .foregroundStyle(isSelected ? Color.white : Color.primary.opacity(0.74))
            .background(
                Capsule()
                    .fill(isSelected ? Color.accentColor : Color.primary.opacity(0.08))
            )
        }
        .buttonStyle(.plain)
    }
}

private struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? 320
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + (x > 0 ? spacing : 0)
            rowHeight = max(rowHeight, size.height)
        }

        return CGSize(width: maxWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
