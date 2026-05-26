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
    /// 标记一次 dismiss 正在进行 —— show() 时如果置位,要主动 cancel 掉旧动画 + 阻止
    /// 旧 dismiss 的 completion 把新 show 的窗口 orderOut 掉。
    /// nonce 每次 dismiss 自增,completion 里检查 nonce 一致才执行真正的 orderOut。
    private var dismissNonce: Int = 0
    /// reentry 守卫:dismiss() 内部会主动 resignKey,resignKey 触发 windowDidResignKey 又会调 dismiss()
    /// → 无穷递归 → 栈爆。这个 flag 让 windowDidResignKey 在我们主动 resignKey 期间不再二次进入 dismiss。
    private var isDismissing: Bool = false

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

    /// toggle 的"过冷"时间戳。连按 ⇧⌘V 时,小于这个间隔的二次按键会被忽略 ——
    /// 避免出现"连按导致 HUD 在弹出/收起间来回跳"的反人类体验。
    /// CASpringAnimation 在中途被打断接续时观感上可以接受,但 model 状态(visible/不可见)
    /// 反复切换会让用户分不清到底想要什么状态。
    private var lastToggleAt: CFAbsoluteTime = 0
    private static let toggleDebounceInterval: CFAbsoluteTime = 0.35

    func toggle() {
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastToggleAt >= Self.toggleDebounceInterval else { return }
        lastToggleAt = now
        if window?.isVisible == true {
            dismiss()
        } else {
            show()
        }
    }

    func show() {
        guard let window else { NSLog("[PasteClone] show: window nil"); return }
        let signpost = HUDSignpost.begin(.hudShow)
        defer { HUDSignpost.end(.hudShow, signpost) }
        // 屏幕正在被录制/共享 + 用户没勾 "Show during screen sharing" → 拒绝显示
        // PrivacySettings 启动时会调用 register(defaults:)，默认 false（隐私优先）
        let showDuringSharing = UserDefaults.standard.bool(forKey: "privacy.showDuringScreenSharing")
        if Self.isScreenBeingCaptured() && !showDuringSharing {
            NSLog("[PasteClone] show: screen sharing active, HUD suppressed")
            return
        }
        // 让任何在跑的 dismiss completion 不要把这次 show 的窗口 orderOut 掉。
        // dismissNonce 自增后,上一轮 dismiss 的 completion 拿到的是旧值 → 自动跳过。
        dismissNonce += 1
        isDismissing = false  // show 重置守卫,不论上一轮 completion 是否跑过
        viewModel.reloadPinboards()
        viewModel.reload()
        viewModel.clearMultiSelection()
        viewModel.clearSearch()
        viewModel.isSearching = false
        viewModel.isPreviewing = false
        viewModel.selectedIndex = 0
        viewModel.selectionAnchorIndex = 0

        // ⚠️ 重点改动:
        // 之前是用 NSAnimationContext 同时 animate window.frame + alphaValue —— frame 变化会让
        // NSHostingView/SwiftUI 在 0.32s 内每一帧重 layout(GeometryReader.size 也跟着变),整棵 HUD
        // 在弹起期间反复 layout 是肉眼可感的卡顿源。
        //
        // 改成:window.frame 一次到位,然后只动 contentView.layer 的 transform(translation.y)
        // + opacity。Core Animation 把这两条单独走合成器,主线程 0 参与,SwiftUI 不会被打扰。
        // spring 用 CASpringAnimation —— 物理 spring 在快速连按时能正确接续速度,不会硬切。
        let finalFrame = Self.defaultFrame()
        window.setFrame(finalFrame, display: false, animate: false)
        // 记录唤起前的前台 app，dismiss 时还原焦点（实现"粘贴回原 app"）
        previousFrontmostApp = NSWorkspace.shared.frontmostApplication
        // window.alphaValue 保持 1。所有视觉淡入/淡出都走 contentView.layer.opacity,
        // 跟 layer.transform 同一根管子,不会出现"layer 跑完 alpha 还在飞"的撕裂。
        window.alphaValue = 1
        // 复位 dismiss 期间设的 ignoresMouseEvents,让 HUD 重新接收鼠标事件
        window.ignoresMouseEvents = false
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)

        guard let contentView = window.contentView, let layer = contentView.layer else { return }
        updateShadowPath()
        // 起始位置:从底部向下推 60pt 或卡片高度 45%(取大)。
        // 如果 dismiss 跑到一半被打断,presentation layer 的 transform 已经有 translation,
        // CASpringAnimation 会从那里接续(initialVelocity 走默认 0,但起点是当前值)。
        let offset: CGFloat = max(60, finalFrame.height * 0.45)
        animateLayerIn(layer: layer, offset: offset)

        installKeyMonitor()
        installGlobalClickMonitor()
        NSLog("[PasteClone] show: visible=\(window.isVisible)")
    }

    /// HUD 出现:layer translation.y 从 -offset → 0,opacity 0 → 1。
    /// 阴影画在 contentView 的 layer 上,所以 layer.transform 平移时阴影一起平移,
    /// layer.opacity 渐变时阴影一起淡出 —— 不会出现"内容沉下去阴影框还停在原地"。
    ///
    /// 选用 CASpringAnimation 而非固定时长贝塞尔曲线,目的是连按 ⇧⌘V 触发 toggle 时,
    /// dismiss 还没跑完就 show 进来,spring 系统会用当前 presentation layer 的速度做接续,
    /// 不会出现"硬切回去"的撕裂感。
    private func animateLayerIn(layer: CALayer, offset: CGFloat) {
        // 保险:清掉任何遗留的 dismiss 动画 + 重置 model 层。这样不论上一轮 dismiss
        // 完成与否、是否被打断,这次 show 都从干净状态开始。
        layer.removeAnimation(forKey: "hud.slide.out")
        layer.removeAnimation(forKey: "hud.fade.out")
        layer.removeAnimation(forKey: "hud.slide")
        layer.removeAnimation(forKey: "hud.fade")
        layer.opacity = 1
        layer.transform = CATransform3DIdentity

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        // 物理参数:接近原版 SwiftUI .spring(response: 0.45, dampingFraction: 0.86)
        // —— 快进慢停,几乎不过冲。
        let slide = CASpringAnimation(keyPath: "transform.translation.y")
        slide.fromValue = -offset
        slide.toValue = 0
        slide.mass = 1
        slide.stiffness = 220
        slide.damping = 28
        slide.initialVelocity = 0
        slide.duration = slide.settlingDuration
        slide.fillMode = .both
        slide.isRemovedOnCompletion = true

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = 0.22
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        fade.fillMode = .both
        fade.isRemovedOnCompletion = true

        layer.add(slide, forKey: "hud.slide")
        layer.add(fade, forKey: "hud.fade")

        CATransaction.commit()
    }

    func dismiss() {
        guard let window, window.isVisible else { return }
        // reentry 守卫:resignKey 触发 windowDidResignKey 会重新调 dismiss(),这里直接 short-circuit。
        if isDismissing { return }
        isDismissing = true
        removeKeyMonitor()
        removeGlobalClickMonitor()

        guard let contentView = window.contentView, let layer = contentView.layer else {
            window.orderOut(nil)
            onDismiss?()
            return
        }

        // 下降距离要足够远,让 HUD 真正沉出屏幕底部,而不是"飞一半就消失"。
        // 用窗口自身高度作为下沉距离 → 一定能完全离开可视区。
        let offset: CGFloat = window.frame.height

        // ⚠️ 立刻让 panel 不再接收任何输入事件,即使 layer 还在飞:
        //  - ignoresMouseEvents = true:鼠标穿过 HUD 落到下面的 app
        //  - resignKey + 让目标 app 立刻接管 key window:键盘 ⌘V 事件路由到下面,不被 HUD local monitor 拦截
        // 这是 paste 失败的根本原因 —— 没这两条的话,Paster 注入的 ⌘V 还会被 HUD 接住。
        window.ignoresMouseEvents = true
        window.resignKey()

        // 标记这次 dismiss 的 nonce。如果在动画期间 show() 被调,
        // 那边会把 dismissNonce 自增 → 本次 completion 里发现 nonce 已变就直接放弃 orderOut。
        dismissNonce += 1
        let myNonce = dismissNonce

        // ⚠️ 关键:isRemovedOnCompletion = true,动画结束后自动从 layer 上摘除,
        // model 层的 opacity/transform 才会重新生效(否则下次 show 时 layer 仍被锁在
        // opacity=0、translation=-offset 状态,导致看到 HUD frame 但卡片不显示)。
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak window, weak layer] in
            guard let self else { return }
            // 期间被新 show() 打断 → 不要 orderOut,新 show 已经在用这个 window。
            guard self.dismissNonce == myNonce else {
                self.isDismissing = false
                return
            }
            window?.orderOut(nil)
            // 显式复位 model 值,以防 fillMode 的残留影响
            layer?.opacity = 1
            layer?.transform = CATransform3DIdentity
            layer?.removeAnimation(forKey: "hud.slide.out")
            layer?.removeAnimation(forKey: "hud.fade.out")
            // 复位 window.alphaValue + ignoresMouseEvents,下次 show 才不会从异常状态开始
            window?.alphaValue = 1
            window?.ignoresMouseEvents = false
            self.isDismissing = false
            self.onDismiss?()
        }

        let slide = CASpringAnimation(keyPath: "transform.translation.y")
        slide.fromValue = 0
        slide.toValue = -offset
        // 下降参数:慢启动 + 持续匀加速 + 末段平稳,体感接近"沉下去"而不是"弹走"。
        //   - stiffness 90:很软的弹簧,前段几乎线性加速,不会"嘣"一下
        //   - damping 18:中等阻尼,配 stiffness 90 → 临界附近,不过冲
        //   - mass 1.4:稍重 → 起步更柔
        // 实测 settlingDuration ≈ 0.75-0.85s,视觉上是"缓缓沉下去"
        slide.mass = 1.4
        slide.stiffness = 90
        slide.damping = 18
        slide.initialVelocity = 0
        slide.duration = slide.settlingDuration
        slide.fillMode = .forwards
        slide.isRemovedOnCompletion = true

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        // fade 与 slide 完全同步,且用 easeIn 让"消失"集中在后半段 ——
        // 视觉上是"HUD 一直可见地在下沉,直到沉出屏幕的最后一刻才彻底淡掉"
        fade.duration = slide.duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeIn)
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = true

        // 在动画 commit 前就把 model 层 opacity 改为 0,这样动画移除后 layer 保持 0,
        // 视觉上不会闪回到 1 —— show() 里再把它改回 1 + 加上 fadeIn 动画。
        // (我们的 show() 已经会显式设 layer.opacity = 1,所以这里设 0 也安全)
        layer.opacity = 0
        layer.transform = CATransform3DMakeTranslation(0, -offset, 0)

        layer.add(slide, forKey: "hud.slide.out")
        layer.add(fade, forKey: "hud.fade.out")
        // 阴影画在 contentView 自己的 layer 上(shadowContainer),layer.transform 平移时阴影一起走、
        // layer.opacity 淡出时阴影一起淡 —— 不需要再去动 window.alphaValue,避免独立动画线程打架。

        CATransaction.commit()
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
        // 外层 wrapper:专门画阴影。masksToBounds=false 才不会裁阴影,
        // 不画底色,把视觉效果完全交给内层 visual。
        // dismiss 时整层 layer.transform 平移,阴影会跟着走 —— 不会留在原地。
        let shadowContainer = NSView()
        shadowContainer.wantsLayer = true
        shadowContainer.layer?.masksToBounds = false
        shadowContainer.layer?.shadowColor = NSColor.black.cgColor
        shadowContainer.layer?.shadowOpacity = 0.35
        shadowContainer.layer?.shadowRadius = 28
        shadowContainer.layer?.shadowOffset = CGSize(width: 0, height: -10)
        // shadowPath 在 viewDidLayout 时再设(那时 bounds 才知道),没设之前 Core Animation 会按
        // alpha 通道算 offscreen shadow —— 仍然能显示,只是首次稍慢。
        shadowContainer.layerContentsRedrawPolicy = .onSetNeedsDisplay

        let visual = NSVisualEffectView()
        visual.material = .hudWindow
        visual.blendingMode = .behindWindow
        visual.state = .active
        visual.wantsLayer = true
        visual.layer?.cornerRadius = 24
        visual.layer?.cornerCurve = .continuous   // iOS-style smooth corner,GPU 合成更省
        visual.layer?.masksToBounds = true        // 裁内容到圆角内
        visual.layerContentsRedrawPolicy = .onSetNeedsDisplay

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

        visual.translatesAutoresizingMaskIntoConstraints = false
        shadowContainer.addSubview(visual)
        NSLayoutConstraint.activate([
            visual.leadingAnchor.constraint(equalTo: shadowContainer.leadingAnchor),
            visual.trailingAnchor.constraint(equalTo: shadowContainer.trailingAnchor),
            visual.topAnchor.constraint(equalTo: shadowContainer.topAnchor),
            visual.bottomAnchor.constraint(equalTo: shadowContainer.bottomAnchor),
        ])
        panel.contentView = shadowContainer
    }

    /// shadowContainer 在 viewDidLayout 时把 shadowPath 设成圆角矩形 —— 避免 Core Animation
    /// 每帧按 alpha 通道算阴影(那个走 offscreen pass,昂贵)。
    /// 用 NSPanel 的 layout-related 调用挂这个;最简单是在 show() 后手动调一次。
    private func updateShadowPath() {
        guard let container = window?.contentView, container.bounds.width > 0 else { return }
        container.layer?.shadowPath = CGPath(
            roundedRect: container.bounds,
            cornerWidth: 24,
            cornerHeight: 24,
            transform: nil
        )
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .scrollWheel, .leftMouseDown, .leftMouseUp]) { [weak self] event in
            guard let self else { return event }
            if event.type == .leftMouseDown { return event }
            if event.type == .leftMouseUp { return event }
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
        for url in BookmarkResolver.resolve(item.fileBookmarks) {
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
