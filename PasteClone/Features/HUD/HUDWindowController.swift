import AppKit
import SwiftUI

@MainActor
final class HUDWindowController: NSWindowController, NSWindowDelegate {
    private let viewModel: HUDViewModel
    private let paster: Paster
    var onDismiss: (() -> Void)?
    /// HUD 显示前的前台 App —— dismiss + 粘贴前会先把焦点交还给它，
    /// 这样目标 app 的文本输入光标会恢复到原位，⌘V 才能写到那里
    private var previousFrontmostApp: NSRunningApplication?
    private var keyMonitor: Any?
    private var globalClickMonitor: Any?

    init(viewModel: HUDViewModel, paster: Paster) {
        self.viewModel = viewModel
        self.paster = paster
        let frame = Self.defaultFrame()
        let panel = HUDPanel(contentRect: frame)
        super.init(window: panel)
        panel.delegate = self
        embedSwiftUI(into: panel)
    }

    required init?(coder: NSCoder) { fatalError() }

    func toggle() {
        if window?.isVisible == true {
            dismiss()
        } else {
            show()
        }
    }

    func show() {
        guard let window else { NSLog("[PasteClone] show: window nil"); return }
        // 屏幕正在被录制/共享 + 用户没勾 "Show during screen sharing" → 拒绝显示
        // PrivacySettings 启动时会调用 register(defaults:)，默认 false（隐私优先）
        let showDuringSharing = UserDefaults.standard.bool(forKey: "privacy.showDuringScreenSharing")
        if Self.isScreenBeingCaptured() && !showDuringSharing {
            NSLog("[PasteClone] show: screen sharing active, HUD suppressed")
            return
        }
        viewModel.reloadPinboards()
        viewModel.reload()
        viewModel.clearMultiSelection()
        viewModel.clearSearch()
        viewModel.isSearching = false
        viewModel.isPreviewing = false
        viewModel.selectedIndex = 0
        viewModel.selectionAnchorIndex = 0
        let finalFrame = Self.defaultFrame()
        // 起始位置：把 HUD 推到屏幕下方外面（offsetY = 全屏高度的 12% 或 60pt 取大），保持 alpha=0
        let offset: CGFloat = max(60, finalFrame.height * 0.45)
        var startFrame = finalFrame
        startFrame.origin.y = finalFrame.origin.y - offset
        NSLog("[PasteClone] show: from=\(startFrame) to=\(finalFrame)")
        window.alphaValue = 0
        window.setFrame(startFrame, display: false, animate: false)
        // 记录唤起前的前台 app，dismiss 时还原焦点（实现"粘贴回原 app"）
        previousFrontmostApp = NSWorkspace.shared.frontmostApplication
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
        // spring 动画：从底部上滑 + 渐入
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.32
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)  // 类似 spring damping
            ctx.allowsImplicitAnimation = true
            window.animator().setFrame(finalFrame, display: true)
            window.animator().alphaValue = 1
        }
        installKeyMonitor()
        installGlobalClickMonitor()
        NSLog("[PasteClone] show: visible=\(window.isVisible)")
    }

    func dismiss() {
        guard let window, window.isVisible else { return }
        removeKeyMonitor()
        removeGlobalClickMonitor()
        // 对称的退出动画：向下滑出 + 渐隐
        let currentFrame = window.frame
        let offset: CGFloat = max(60, currentFrame.height * 0.4)
        var exitFrame = currentFrame
        exitFrame.origin.y = currentFrame.origin.y - offset
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 0.6, 1.0)  // easeInOut
            ctx.allowsImplicitAnimation = true
            window.animator().setFrame(exitFrame, display: true)
            window.animator().alphaValue = 0
        }, completionHandler: {
            window.orderOut(nil)
            // 复位 frame 以便下次 show 用 defaultFrame
            window.setFrame(currentFrame, display: false, animate: false)
            self.onDismiss?()
        })
    }

    func pasteSelection(asPlainText: Bool = false) async {
        let selectedItems = viewModel.orderedMultiSelection()
        let items = selectedItems.isEmpty ? [viewModel.selectedItem].compactMap { $0 } : selectedItems
        guard !items.isEmpty else { return }
        // 1. 先把焦点交还给唤起前的前台 App —— 它的文本输入光标会回到原位
        let target = previousFrontmostApp
        target?.activate(options: [])
        // 2. 关 HUD
        dismiss()
        // 3. 等焦点完全回到目标 app（activate 是异步的）
        try? await Task.sleep(for: .milliseconds(220))
        NSLog("[HUD] pasteSelection target=\(target?.bundleIdentifier ?? "?") items=\(items.count)")
        if items.count == 1 {
            await paster.paste(items[0], asPlainText: asPlainText)
        } else {
            await paster.pasteSequence(items)
        }
    }

    func copySelection(asPlainText: Bool = false) {
        let selectedItems = viewModel.orderedMultiSelection()
        let items = selectedItems.isEmpty ? [viewModel.selectedItem].compactMap { $0 } : selectedItems
        guard !items.isEmpty else { return }
        if items.count == 1 {
            paster.copy(items[0], asPlainText: asPlainText)
        } else {
            paster.copySequence(items, asPlainText: asPlainText)
        }
    }

    func pasteLatestPlain() async {
        guard let item = viewModel.items.first ?? {
            viewModel.reload()
            return viewModel.items.first
        }() else { return }
        await paster.paste(item, asPlainText: true)
    }

    private static func defaultFrame() -> NSRect {
        let screen = currentScreen()
        // 用完整屏幕 frame（含 Dock 区），让 HUD 直接覆盖在 Dock 之上。
        let full = screen.frame
        let sideInset: CGFloat = 4
        let bottomInset: CGFloat = 4
        let width = full.width - sideInset * 2
        let storedHeight = UserDefaults.standard.object(forKey: "hud.height") as? CGFloat
        let defaultHeight: CGFloat = UserDefaults.standard.bool(forKey: "compactMode") ? 200 : 280
        // 限制在 [180, 屏幕高 - bottomInset] 内
        let maxHeight = full.height - bottomInset
        let height = max(180, min(maxHeight, storedHeight ?? defaultHeight))
        let x = full.minX + sideInset
        let y = full.minY + bottomInset
        return NSRect(x: x, y: y, width: width, height: height)
    }

    /// 进入搜索/退出搜索 —— HUD 本身就是 key window，TextField 在 HUD key 状态下能拿
    /// SwiftUI @FocusState 焦点。这两个方法保留只是为了清晰地标记搜索边界。
    private func enterTextInputMode() {}
    private func leaveTextInputMode() {}

    /// macOS 没有一个干净的 API 检测"屏幕正在被共享/录制"。
    /// 退而求次：只检测**毫无疑问就是当前在录屏/共享桌面**的进程在运行：
    ///   - macOS 内置 ScreenSharing / 远程桌面
    ///   - QuickTime 录屏面板 / ⌘⇧5 截图录屏 UI
    ///   - OBS
    ///   - Zoom 内置 screen share helper (不是主进程)
    /// 一般会议软件（Zoom/Teams/微信）光在运行不代表正在共享，**不**列入。
    static func isScreenBeingCaptured() -> Bool {
        let suspects: Set<String> = [
            "com.apple.ScreenSharing",
            "com.apple.RemoteDesktop",
            "com.apple.screencaptureui",   // ⌘⇧5 面板（处于活跃录屏状态时常驻）
            "com.obsproject.obs-studio",
        ]
        let running = NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier)
        return running.contains(where: suspects.contains)
    }

    private static func currentScreen() -> NSScreen {
        // 优先用鼠标所在屏幕；否则带 menu bar 的主屏；否则第一个
        let mouse = NSEvent.mouseLocation
        if let hit = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) {
            return hit
        }
        if let main = NSScreen.main { return main }
        // NSScreen.screens[0] 是带 menu bar 的主屏
        return NSScreen.screens.first ?? NSScreen()
    }

    private func embedSwiftUI(into panel: NSPanel) {
        let visual = NSVisualEffectView()
        visual.material = .hudWindow
        visual.blendingMode = .behindWindow
        visual.state = .active
        visual.wantsLayer = true
        visual.layer?.cornerRadius = 24
        visual.layer?.masksToBounds = true

        let host = NSHostingView(rootView: HUDRootView(
            viewModel: viewModel,
            onCommit: { [weak self] in Task { await self?.pasteSelection() } },
            onClose: { [weak self] in self?.dismiss() }
        ))
        host.translatesAutoresizingMaskIntoConstraints = false
        visual.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: visual.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: visual.trailingAnchor),
            host.topAnchor.constraint(equalTo: visual.topAnchor),
            host.bottomAnchor.constraint(equalTo: visual.bottomAnchor),
        ])
        panel.contentView = visual
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .scrollWheel, .leftMouseDown, .leftMouseUp]) { [weak self] event in
            guard let self else { return event }
            if event.type == .leftMouseDown {
                NSLog("[HUD] mouseDown clickCount=\(event.clickCount) loc=\(event.locationInWindow) in window=\(event.window === self.window)")
                return event
            }
            if event.type == .leftMouseUp {
                NSLog("[HUD] mouseUp clickCount=\(event.clickCount)")
                return event
            }
            if event.type == .scrollWheel { return self.handleScroll(event) }
            return self.handle(event)
        }
    }

    private func removeKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    private func installGlobalClickMonitor() {
        removeGlobalClickMonitor()
        // 点击 HUD 外区域时自动 dismiss。
        // Global monitor 收到的事件不会被传递到自己的窗口，所以点 HUD 内的点击不进入这里。
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            Task { @MainActor in
                guard let self, let window = self.window, window.isVisible else { return }
                // 用屏幕坐标判断；点中 HUD frame 内不 dismiss（防止 monitor 偶尔抓到自家事件）。
                let loc = NSEvent.mouseLocation
                if !window.frame.contains(loc) {
                    self.dismiss()
                }
            }
        }
    }

    private func removeGlobalClickMonitor() {
        if let monitor = globalClickMonitor {
            NSEvent.removeMonitor(monitor)
            globalClickMonitor = nil
        }
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        let chars = event.charactersIgnoringModifiers ?? ""
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if viewModel.isSearching {
            switch event.keyCode {
            case 53:
                viewModel.isSearching = false
                viewModel.clearSearch()
                leaveTextInputMode()
                return nil
            case 36, 76:
                viewModel.isSearching = false
                leaveTextInputMode()
                Task { await pasteSelection(asPlainText: modifiers.contains(.shift)) }
                return nil
            case 3 where modifiers.contains(.command):
                viewModel.isFilterPanelPresented.toggle()
                return nil
            case 5 where modifiers.contains(.command):
                viewModel.showSelectedInOrigin()
                return nil
            default:
                return event
            }
        }

        switch event.keyCode {
        case 53:
            dismiss()
            return nil
        case 36, 76:
            Task { await pasteSelection(asPlainText: modifiers.contains(.shift)) }
            return nil
        case 123 where !modifiers.contains(.command):
            if modifiers.contains(.shift) {
                viewModel.extendSelection(by: -1)
            } else {
                viewModel.moveSelection(by: -1)
            }
            return nil
        case 124 where !modifiers.contains(.command):
            if modifiers.contains(.shift) {
                viewModel.extendSelection(by: 1)
            } else {
                viewModel.moveSelection(by: 1)
            }
            return nil
        case 126 where modifiers.contains(.command):
            viewModel.jumpToFirst()
            return nil
        case 125 where modifiers.contains(.command):
            viewModel.jumpToLast()
            return nil
        case 123 where modifiers.contains(.command):
            viewModel.cyclePinboard(forward: false)
            return nil
        case 124 where modifiers.contains(.command):
            viewModel.cyclePinboard(forward: true)
            return nil
        case 49:
            // Space — Quick Look 系统大预览
            if let item = viewModel.selectedItem {
                QuickLookController.shared.show(item: item)
            }
            return nil
        case 3:
            if modifiers.contains(.command) {
                viewModel.beginSearch()
                enterTextInputMode()
                return nil
            }
        case 0 where modifiers.contains(.command):
            viewModel.selectAll()
            return nil
        case 8 where modifiers.contains(.command):
            copySelection()
            return nil
        case 51, 117:
            let selectedItems = viewModel.orderedMultiSelection()
            let items = selectedItems.isEmpty ? [viewModel.selectedItem].compactMap { $0 } : selectedItems
            for item in items { viewModel.delete(item) }
            viewModel.clearMultiSelection()
            return nil
        case 31 where modifiers.contains(.command):
            // ⌘O — open selected link/file in default app
            openSelectedItem()
            return nil
        case 15 where modifiers.contains(.command):
            // ⌘R — rename
            viewModel.beginRenameSelected()
            return nil
        case 14 where modifiers.contains(.command):
            // ⌘E — edit
            viewModel.beginEditSelected()
            return nil
        case 45 where modifiers == [.command, .shift]:
            // ⇧⌘N — new pinboard
            viewModel.createNewPinboard()
            return nil
        case 45 where modifiers.contains(.command):
            // ⌘N — new text item
            viewModel.createNewTextItem()
            return nil
        case 6 where modifiers.contains(.command):
            // ⌘Z — undo (simple stack-based: restore last deleted item if available)
            viewModel.undoLastAction()
            return nil
        case 17 where modifiers.contains(.command):
            // ⌘T — pause toggle
            togglePauseFromHUD()
            return nil
        case 48:
            // Tab / ⇧Tab — 切下一个 / 上一个 Pinboard（原版默认）
            viewModel.cyclePinboard(forward: !modifiers.contains(.shift))
            return nil
        default: break
        }

        if modifiers == [.command], let digit = Int(chars), (1...9).contains(digit) {
            viewModel.jumpToIndex(digit - 1)
            Task { await pasteSelection() }
            return nil
        }

        if modifiers == [.command, .shift], let digit = Int(chars), (1...9).contains(digit) {
            viewModel.jumpToIndex(digit - 1)
            Task { await pasteSelection(asPlainText: true) }
            return nil
        }

        if modifiers == [], isSearchStarter(chars) {
            viewModel.beginSearch(with: chars)
            enterTextInputMode()
            return nil
        }

        return event
    }

    private func isSearchStarter(_ chars: String) -> Bool {
        guard chars.count == 1,
              chars != " ",
              let scalar = chars.unicodeScalars.first else { return false }
        return !CharacterSet.controlCharacters.contains(scalar)
    }

    func windowDidResignKey(_ notification: Notification) {
        dismiss()
    }

    // MARK: - HUD-level actions

    private func openSelectedItem() {
        guard let item = viewModel.selectedItem else { return }
        if let urlString = item.webURLString, let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
            return
        }
        let urls = item.fileBookmarks.compactMap { data -> URL? in
            var stale = false
            return try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
        }
        for url in urls {
            NSWorkspace.shared.open(url)
        }
    }

    private func togglePauseFromHUD() {
        // Toggle via the watcher reference held by the HUD view model's context.
        // The actual ClipboardWatcher lives in AppEnvironment, broadcast a notification.
        NotificationCenter.default.post(name: Notification.Name("PasteClone.togglePause"), object: nil)
    }

    /// 让 ScrollView 自然处理滚动；同时把累积位移转成选择切换。
    private var scrollAccumulator: CGFloat = 0
    private func handleScroll(_ event: NSEvent) -> NSEvent? {
        // 优先用横向 delta；竖向滚轮时也累计为横向（鼠标用户）。
        let delta = event.scrollingDeltaX != 0 ? event.scrollingDeltaX : event.scrollingDeltaY
        scrollAccumulator += delta
        let step: CGFloat = 30
        while scrollAccumulator >= step {
            viewModel.moveSelection(by: -1)
            scrollAccumulator -= step
        }
        while scrollAccumulator <= -step {
            viewModel.moveSelection(by: 1)
            scrollAccumulator += step
        }
        return event
    }
}
