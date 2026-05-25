import AppKit
import SwiftUI

struct HUDRootView: View {
    @Bindable var viewModel: HUDViewModel
    let onCommit: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HUDResizeHandle(onResize: { _ in })
                .frame(height: 6)
            HUDTopBar(viewModel: viewModel)
                .frame(height: 38)
                .padding(.horizontal, 12)
                .padding(.top, 12)
                .padding(.bottom, 10)

            if viewModel.isPreviewing, let item = viewModel.selectedItem {
                PreviewRenderer(item: item, mode: .full)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 18)
            } else {
                cardScroll
            }
        }
        .animation(.easeInOut(duration: 0.15), value: viewModel.isPreviewing)
    }

    private var cardScroll: some View {
        ScrollViewReader { proxy in
            GeometryReader { geo in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 24) {
                        if viewModel.items.isEmpty {
                            emptyState
                        } else {
                            ForEach(Array(viewModel.items.enumerated()), id: \.element.id) { idx, item in
                                HUDCardView(
                                    item: item,
                                    index: idx,
                                    isSelected: idx == viewModel.selectedIndex,
                                    isMultiSelected: viewModel.multiSelection.contains(item.id),
                                    availableHeight: geo.size.height
                                )
                                .id(item.id)
                                .contentShape(Rectangle())
                                .onTapGesture(count: 2) {
                                    NSLog("[HUD] double-tap idx=\(idx)")
                                    viewModel.jumpToIndex(idx)
                                    onCommit()
                                }
                                .onTapGesture(count: 1) {
                                    NSLog("[HUD] single-tap idx=\(idx)")
                                    viewModel.jumpToIndex(idx)
                                }
                                .contextMenu {
                                    ItemContextMenu(
                                        item: item,
                                        pinboards: viewModel.pinboards,
                                        frontmostAppName: NSWorkspace.shared.frontmostApplication?.localizedName
                                    ) { action in
                                        handleItemAction(action, on: item)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 20)
                    .padding(.top, 2)
                }
                .onChange(of: viewModel.selectedIndex) { _, newValue in
                    guard viewModel.items.indices.contains(newValue) else { return }
                    withAnimation(.easeOut(duration: 0.12)) {
                        proxy.scrollTo(viewModel.items[newValue].id, anchor: .center)
                    }
                }
            }
        }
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
            // 搜索无结果时显示拼写建议
            if viewModel.isSearching && !viewModel.query.text.isEmpty {
                let suggestions = VocabularySuggester.shared.suggestions(for: viewModel.query.text, limit: 4)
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
        }
        .frame(width: 320, height: 260)
    }

    private func handleItemAction(_ action: ItemAction, on item: ClipboardItem) {
        switch action {
        case .paste:
            viewModel.jumpToIndex(viewModel.items.firstIndex(where: { $0.id == item.id }) ?? 0)
            onCommit()
        case .pasteToFrontmostApp:
            viewModel.jumpToIndex(viewModel.items.firstIndex(where: { $0.id == item.id }) ?? 0)
            onCommit()
        case .pasteAsPlainText:
            NotificationCenter.default.post(name: Notification.Name("PasteClone.pasteAsPlain"), object: item.id)
        case .copy:
            NotificationCenter.default.post(name: Notification.Name("PasteClone.copyItem"), object: item.id)
        case .copyAsPlainText:
            NotificationCenter.default.post(name: Notification.Name("PasteClone.copyAsPlain"), object: item.id)
        case .pin(let board):
            viewModel.pin(item, to: board)
        case .unpin:
            viewModel.pin(item, to: nil)
        case .edit:
            viewModel.editingItemID = item.id
        case .rename:
            viewModel.renamingItemID = item.id
        case .duplicate:
            viewModel.createNewTextItem(item.plainText ?? item.preview)
        case .delete:
            viewModel.deleteAndRemember(item)
        case .share:
            NotificationCenter.default.post(name: Notification.Name("PasteClone.shareItem"), object: item.id)
        case .preview:
            viewModel.isPreviewing = true
        case .open, .openIn:
            if let urlString = item.webURLString, let url = URL(string: urlString) {
                NSWorkspace.shared.open(url)
            } else if let fileURL = firstResolvedFileURL(for: item) {
                NSWorkspace.shared.open(fileURL)
            }
        case .openWith:
            // 弹 NSOpenPanel 让用户选 .app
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
            let urls = item.fileBookmarks.compactMap { data -> URL? in
                var stale = false
                return try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
            }
            if let url = urls.first {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        }
    }

    /// 拖拽 ClipboardItem 时的负载：内部用 `pasteclone-id:<UUID>` 编码 item.id，
    /// 落点（Pinboard chip）通过 id 反查 → 100% 准确。
    /// 拖到外部 App 时这串也会出现，但通常用户不会把 chip 当外部目标拖。
    /// 如果以后要拖到外部 App，可以改用 NSItemProvider 注册多 representation。
    private func itemProvider(for item: ClipboardItem) -> String {
        return "pasteclone-id:\(item.id.uuidString)"
    }

    /// 解析 item.fileBookmarks 拿到第一个可用的 URL
    private func firstResolvedFileURL(for item: ClipboardItem) -> URL? {
        for data in item.fileBookmarks {
            var stale = false
            if let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) {
                return url
            }
        }
        return nil
    }
}

private struct HUDTopBar: View {
    @Bindable var viewModel: HUDViewModel
    @FocusState private var searchFocused: Bool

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
                Image(systemName: "clock")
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
        if let id = viewModel.query.pinboardID,
           let board = viewModel.pinboards.first(where: { $0.id == id }) {
            return board.name
        }
        return "Clipboard History"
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
            TextField("Search", text: Binding(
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
        HStack(spacing: 16) {
            ForEach(viewModel.pinboards) { board in
                chip(
                    label: board.name,
                    color: pinboardColor(for: board),
                    id: board.id
                )
            }
        }
        .frame(height: 24)
    }

    private func chip(label: String, color: Color?, id: UUID?) -> some View {
        let selected = viewModel.query.pinboardID == id
        return Button {
            viewModel.selectPinboard(id)
        } label: {
            HStack(spacing: 5) {
                if let color {
                    Circle()
                        .fill(color)
                        .frame(width: 10, height: 10)
                }
                Text(label)
                    .font(.system(size: 14, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? Color.primary.opacity(0.84) : Color.primary.opacity(0.68))
            }
            .frame(height: 28)
        }
        .buttonStyle(.plain)
        .dropDestination(for: String.self) { droppedTexts, _ in
            // 解析 pasteclone-id:<UUID> → 通过 id 精确反查 item
            guard let id else { return false }
            let target = viewModel.pinboards.first(where: { $0.id == id })
            let prefix = "pasteclone-id:"
            var changed = false
            for raw in droppedTexts where raw.hasPrefix(prefix) {
                let uuidStr = String(raw.dropFirst(prefix.count))
                guard let uuid = UUID(uuidString: uuidStr),
                      let item = viewModel.items.first(where: { $0.id == uuid }) else { continue }
                viewModel.pin(item, to: target)
                changed = true
            }
            return changed
        }
    }

    private var addButton: some View {
        Button {
            viewModel.createNewPinboard()
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 18, weight: .regular))
                .frame(width: 28, height: 28)
                .foregroundStyle(.primary.opacity(0.72))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("New Pinboard")
    }

    private var menuButton: some View {
        Menu {
            Button("New Note") { viewModel.createNewTextItem() }
            Button("New Pinboard") { viewModel.createNewPinboard() }
            Divider()
            Button("Settings…") { openSettings() }
            Button("About PasteClone") {
                NSApp.orderFrontStandardAboutPanel(nil)
                NSApp.activate(ignoringOtherApps: true)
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
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
        }
    }

    private func pinboardColor(for board: Pinboard) -> Color {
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

private struct SearchFilterPanel: View {
    @Bindable var viewModel: HUDViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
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
