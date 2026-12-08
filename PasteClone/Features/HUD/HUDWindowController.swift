import AppKit
import Quartz
import SwiftUI

@MainActor
final class HUDWindowController: NSWindowController, NSWindowDelegate {
    private let viewModel: HUDViewModel
    private let paster: Paster
    var onDismiss: (() -> Void)?
    /// HUD 显示前的前台 App —— dismiss + 粘贴前会先把焦点交还给它，
    /// 这样目标 app 的文本输入光标会恢复到原位，⌘V 才能写到那里
    private var previousFrontmostApp: NSRunningApplication?
    /// 持续跟踪「最近一个非 PasteClone 的前台 app」，避免菜单栏/open -a 把 target 冲掉
    private var lastExternalFrontmostApp: NSRunningApplication?
    nonisolated(unsafe) private var workspaceObserver: Any?
    nonisolated(unsafe) private var keyMonitor: Any?
    nonisolated(unsafe) private var globalClickMonitor: Any?
    private weak var visualEffectView: NSVisualEffectView?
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
        installFrontmostTracker()
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
        }
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        if let globalClickMonitor {
            NSEvent.removeMonitor(globalClickMonitor)
        }
    }

    private func installFrontmostTracker() {
        lastExternalFrontmostApp = Self.frontmostExternalApp()
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            Task { @MainActor in
                guard let self else { return }
                if app.bundleIdentifier != Bundle.main.bundleIdentifier {
                    self.lastExternalFrontmostApp = app
                }
            }
        }
    }

    /// toggle 的"过冷"时间戳。连按快捷键时,小于这个间隔的二次按键会被忽略 ——
    /// 避免 HUD 在弹出/收起间来回跳。值压到 ~120ms：防抖够用，又不拖慢体感。
    private var lastToggleAt: CFAbsoluteTime = 0
    private static let toggleDebounceInterval: CFAbsoluteTime = 0.12

    func toggle() {
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastToggleAt >= Self.toggleDebounceInterval else { return }
        lastToggleAt = now
        if window?.isVisible == true && !isDismissing {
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
        scrollAccumulator = 0

        // 先清 UI 态、立刻出窗（用内存里上一轮的 items），再异步 reload。
        // 以前先 reload(最多 500 条) 再 orderFront —— 快捷键按下到首帧可见会被 DB 卡住。
        let needsSyncReload = viewModel.prepareForShow()
        if needsSyncReload {
            viewModel.reloadPinboards()
            viewModel.reload()
        }

        // window.frame 一次到位,只动 contentView.layer 的 transform + opacity。
        // Core Animation 走合成器,主线程不参与每帧 layout。
        let finalFrame = Self.defaultFrame()
        window.setFrame(finalFrame, display: false, animate: false)
        // 记录唤起前的前台 app，dismiss 时还原焦点（实现"粘贴回原 app"）
        // 绝不能记成自己（菜单栏点击 / open -a / 设置窗会让 PasteClone 变成 frontmost）
        rememberFrontmostApp()
        window.alphaValue = 1
        window.ignoresMouseEvents = false
        visualEffectView?.state = .active
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)

        guard let contentView = window.contentView, let layer = contentView.layer else { return }
        updateShadowPath()
        // 更短位移 + 更硬弹簧 → 接近原版 Paste 的"按下即到"
        let offset: CGFloat = max(36, finalFrame.height * 0.22)
        animateLayerIn(layer: layer, offset: offset)

        installKeyMonitor()
        installGlobalClickMonitor()

        // 出窗后再刷数据；多数时候列表几乎不变，用户已看到 HUD
        if !needsSyncReload {
            viewModel.reloadPinboards()
            viewModel.reload()
        }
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

        // 更硬弹簧：settlingDuration ≈ 0.12s，按下后几乎立刻到位。
        let slide = CASpringAnimation(keyPath: "transform.translation.y")
        slide.fromValue = -offset
        slide.toValue = 0
        slide.mass = 0.8
        slide.stiffness = 720
        slide.damping = 42
        slide.initialVelocity = 0
        slide.duration = slide.settlingDuration
        slide.fillMode = .both
        slide.isRemovedOnCompletion = true

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = 0.06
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
        scrollAccumulator = 0
        removeKeyMonitor()
        removeGlobalClickMonitor()

        guard let contentView = window.contentView, let layer = contentView.layer else {
            window.orderOut(nil)
            isDismissing = false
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
        // 隐藏期关掉 vibrancy 合成，降低后台 GPU 开销
        visualEffectView?.state = .inactive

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
            // 期间被新 show() 或更新的 dismiss() 打断 → 不要 orderOut，也不要清掉新 dismiss 的 isDismissing。
            guard self.dismissNonce == myNonce else {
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
        // 下降参数:加快至接近原版 Paste 的出场速度,settlingDuration ≈ 0.20s
        //   - stiffness 420:硬弹簧,起步快
        //   - damping 32:接近临界,不过冲
        //   - mass 1.0:轻,响应迅速
        slide.mass = 1.0
        slide.stiffness = 420
        slide.damping = 32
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
        await pasteItems(items, asPlainText: asPlainText)
    }

    /// 双击卡片时走这条：直接粘贴被点中的条目，不依赖 selectedIndex 是否已更新。
    func pasteItem(_ item: ClipboardItem, asPlainText: Bool = false) async {
        await pasteItems([item], asPlainText: asPlainText)
    }

    private func pasteItems(_ items: [ClipboardItem], asPlainText: Bool) async {
        guard !items.isEmpty else { return }
        // 先快照数据：dismiss / reload 后 SwiftData 对象可能失效
        let payloads = items.map(PastePayload.init)
        let target = resolvedPasteTarget()
        NSLog("[PasteClone] pasteItems count=%d target=%@ preview=%@",
              payloads.count,
              target?.bundleIdentifier ?? "nil",
              String(payloads[0].preview.prefix(40)))

        // 先摘掉监听，避免注入的 ⌘V / 点击被 HUD 吃掉
        removeKeyMonitor()
        removeGlobalClickMonitor()

        // 粘贴路径立刻收窗（不做下沉动画），焦点才能干净交给目标 app
        hideImmediatelyForPaste()

        if let target {
            // macOS 14+：activateIgnoringOtherApps 已无效果，改用 yieldActivation
            if #available(macOS 14.0, *) {
                NSApp.yieldActivation(to: target)
            }
            let ok = target.activate(options: [.activateAllWindows])
            NSLog("[PasteClone] activate target=%@ ok=%d front=%@",
                  target.bundleIdentifier ?? "?",
                  ok ? 1 : 0,
                  NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil")
            if !ok {
                _ = target.activate()
            }
        } else {
            NSLog("[PasteClone] no paste target — ⌘V will likely hit nothing useful")
        }

        await waitUntilFrontmost(target, timeoutMs: 500)

        if payloads.count == 1 {
            await paster.paste(payloads[0], asPlainText: asPlainText, into: target)
        } else {
            await paster.pasteSequence(payloads, into: target)
        }
    }

    /// 粘贴目标：唤起前记录的外部 app → 持续跟踪的最近外部 app → 当前 frontmost（排除自己）。
    private func resolvedPasteTarget() -> NSRunningApplication? {
        let candidates = [previousFrontmostApp, lastExternalFrontmostApp, Self.frontmostExternalApp()]
        for app in candidates {
            guard let app,
                  app.bundleIdentifier != Bundle.main.bundleIdentifier,
                  !app.isTerminated else { continue }
            return app
        }
        return nil
    }

    private func rememberFrontmostApp() {
        if let app = Self.frontmostExternalApp() {
            previousFrontmostApp = app
            lastExternalFrontmostApp = app
        }
        // 若当前就是自己（设置窗 / Dock 点开），保留上一次记录的外部 app
    }

    private static func frontmostExternalApp() -> NSRunningApplication? {
        let front = NSWorkspace.shared.frontmostApplication
        if let front, front.bundleIdentifier != Bundle.main.bundleIdentifier {
            return front
        }
        return nil
    }

    /// 等到目标成为 frontmost，或超时。
    private func waitUntilFrontmost(_ target: NSRunningApplication?, timeoutMs: Int) async {
        guard let target else {
            try? await Task.sleep(for: .milliseconds(200))
            return
        }
        let deadline = ContinuousClock.now + .milliseconds(timeoutMs)
        while ContinuousClock.now < deadline {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier {
                // 焦点落稳再多等一丁点，避免 ⌘V 抢跑
                try? await Task.sleep(for: .milliseconds(60))
                return
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        NSLog("[PasteClone] waitUntilFrontmost timeout; front=%@",
              NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil")
        try? await Task.sleep(for: .milliseconds(80))
    }

    /// 粘贴时瞬关 HUD：不做动画，避免窗口仍占 key / 仍接事件。
    private func hideImmediatelyForPaste() {
        guard let window else { return }
        isDismissing = true
        dismissNonce += 1
        removeKeyMonitor()
        removeGlobalClickMonitor()
        window.ignoresMouseEvents = true
        visualEffectView?.state = .inactive
        if let layer = window.contentView?.layer {
            layer.removeAllAnimations()
            layer.opacity = 1
            layer.transform = CATransform3DIdentity
        }
        window.orderOut(nil)
        window.alphaValue = 1
        window.ignoresMouseEvents = false
        isDismissing = false
        onDismiss?()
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
        // 限制在 [180, visibleFrame.height] 且顶端不越过菜单栏
        let maxHeight = max(180, min(screen.visibleFrame.height, screen.visibleFrame.maxY - (full.minY + bottomInset) - 4))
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
        // 外层 wrapper:专门画阴影 + 吸收鼠标命中（透明窗口否则会点穿到下层 app）。
        let shadowContainer = HUDHitAbsorbingView()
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
        visualEffectView = visual

        let host = NSHostingView(rootView: HUDRootView(
            viewModel: viewModel,
            onCommit: { [weak self] in Task { await self?.pasteSelection() } },
            onPasteItem: { [weak self] item in Task { await self?.pasteItem(item) } },
            onClose: { [weak self] in self?.dismiss() },
            onResize: { [weak self] _ in self?.updateShadowPath() }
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
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .scrollWheel]) { [weak self] event in
            guard let self, let window = self.window, event.window === window else { return event }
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
            for item in items { viewModel.deleteAndRemember(item) }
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
        if QLPreviewPanel.sharedPreviewPanelExists(),
           let qlPanel = QLPreviewPanel.shared(),
           qlPanel.isVisible {
            return
        }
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

    /// 触控板横向滑动直接交给 NSScrollView 自然滚动（不触发 moveSelection，避免与 scrollToSelectedIfNeeded 打架）；
    /// 鼠标竖向滚轮则累计步进选中项并消费事件，由 scrollToSelectedIfNeeded 统一驱动视口。
    private var scrollAccumulator: CGFloat = 0
    private func handleScroll(_ event: NSEvent) -> NSEvent? {
        if event.phase == .began || event.phase == .ended || event.phase == .cancelled
            || event.momentumPhase == .ended || event.momentumPhase == .cancelled {
            scrollAccumulator = 0
        }

        // 触控板平滑滚动：有横向分量时完全交给 NSScrollView，不干涉选中态
        if event.hasPreciseScrollingDeltas && abs(event.scrollingDeltaX) >= abs(event.scrollingDeltaY) {
            return event
        }

        // 竖向滚轮（鼠标用户）或纯竖向滑动 → 转为选中项切换，并消费事件避免双通道打架
        let delta = event.scrollingDeltaY
        guard delta != 0 else { return event }
        scrollAccumulator += delta
        let step: CGFloat = event.hasPreciseScrollingDeltas ? 30 : 1
        while scrollAccumulator >= step {
            viewModel.moveSelection(by: -1)
            scrollAccumulator -= step
        }
        while scrollAccumulator <= -step {
            viewModel.moveSelection(by: 1)
            scrollAccumulator += step
        }
        return nil
    }
}
