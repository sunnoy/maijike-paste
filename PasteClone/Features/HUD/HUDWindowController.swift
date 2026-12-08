import AppKit
import ApplicationServices
import Quartz
import SwiftUI

struct ScreenDescriptor: Equatable, Sendable {
    let id: CGDirectDisplayID
    let frame: CGRect
    let visibleFrame: CGRect
}

@MainActor
final class HUDWindowController: NSWindowController, NSWindowDelegate {
    private let viewModel: HUDViewModel
    private let paster: Paster

    var onBeforeShow: (() -> Void)?
    var onShow: (() -> Void)?
    var onDismiss: (() -> Void)?

    private var previousFrontmostApp: NSRunningApplication?
    private var lastExternalFrontmostApp: NSRunningApplication?
    nonisolated(unsafe) private var workspaceObserver: (any NSObjectProtocol)?
    nonisolated(unsafe) private var keyMonitor: Any?
    nonisolated(unsafe) private var globalClickMonitor: Any?
    private weak var visualEffectView: NSVisualEffectView?
    private var dismissNonce: Int = 0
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

        let showDuringSharing = UserDefaults.standard.bool(forKey: "privacy.showDuringScreenSharing")
        if Self.isScreenBeingCaptured() && !showDuringSharing {
            NSLog("[PasteClone] show: screen sharing active, HUD suppressed")
            return
        }

        dismissNonce += 1
        isDismissing = false

        // Zero-latency capture: flush clipboard synchronously BEFORE reloading HUD items.
        onBeforeShow?()

        _ = viewModel.prepareForShow()
        viewModel.reloadPinboards()
        viewModel.reload()

        let finalFrame = Self.defaultFrame()
        window.setFrame(finalFrame, display: false, animate: false)
        rememberFrontmostApp()
        window.alphaValue = 1
        window.ignoresMouseEvents = false
        visualEffectView?.state = .active

        // Never call NSApp.activate or alter .accessory policy; panel is .nonactivatingPanel.
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
        onShow?()

        if let contentView = window.contentView, let layer = contentView.layer {
            updateShadowPath()
            let offset: CGFloat = max(36, finalFrame.height * 0.22)
            animateLayerIn(layer: layer, offset: offset)
        }

        installKeyMonitor()
        installGlobalClickMonitor()
    }

    private func animateLayerIn(layer: CALayer, offset: CGFloat) {
        layer.removeAnimation(forKey: "hud.slide.out")
        layer.removeAnimation(forKey: "hud.fade.out")
        layer.removeAnimation(forKey: "hud.slide")
        layer.removeAnimation(forKey: "hud.fade")
        layer.opacity = 1
        layer.transform = CATransform3DIdentity

        CATransaction.begin()
        CATransaction.setDisableActions(true)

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
        if isDismissing { return }
        isDismissing = true
        removeKeyMonitor()
        removeGlobalClickMonitor()

        guard let contentView = window.contentView, let layer = contentView.layer else {
            window.orderOut(nil)
            isDismissing = false
            onDismiss?()
            return
        }

        let offset: CGFloat = window.frame.height
        window.ignoresMouseEvents = true
        window.resignKey()
        visualEffectView?.state = .inactive

        dismissNonce += 1
        let myNonce = dismissNonce

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak window, weak layer] in
            guard let self else { return }
            guard self.dismissNonce == myNonce else { return }
            window?.orderOut(nil)
            layer?.opacity = 1
            layer?.transform = CATransform3DIdentity
            layer?.removeAnimation(forKey: "hud.slide.out")
            layer?.removeAnimation(forKey: "hud.fade.out")
            window?.alphaValue = 1
            window?.ignoresMouseEvents = false
            self.isDismissing = false
            self.onDismiss?()
        }

        let slide = CASpringAnimation(keyPath: "transform.translation.y")
        slide.fromValue = 0
        slide.toValue = -offset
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
        fade.duration = slide.duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeIn)
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = true

        layer.opacity = 0
        layer.transform = CATransform3DMakeTranslation(0, -offset, 0)

        layer.add(slide, forKey: "hud.slide.out")
        layer.add(fade, forKey: "hud.fade.out")

        CATransaction.commit()
    }

    func pasteSelection(asPlainText: Bool = false) async {
        let selectedItems = viewModel.orderedMultiSelection()
        let items = selectedItems.isEmpty ? [viewModel.selectedItem].compactMap { $0 } : selectedItems
        guard !items.isEmpty else { return }
        await pasteItems(items, asPlainText: asPlainText)
    }

    func pasteItem(_ item: ClipboardItem, asPlainText: Bool = false) async {
        await pasteItems([item], asPlainText: asPlainText)
    }

    private func pasteItems(_ items: [ClipboardItem], asPlainText: Bool) async {
        guard !items.isEmpty else { return }
        let payloads = items.map { PastePayload($0, blobs: viewModel.store.blobs) }
        let target = resolvedPasteTarget()

        removeKeyMonitor()
        removeGlobalClickMonitor()
        hideImmediatelyForPaste()

        if let target {
            if #available(macOS 14.0, *) {
                NSApp.yieldActivation(to: target)
            }
            let ok = target.activate(options: [.activateAllWindows])
            if !ok {
                _ = target.activate()
            }
        }

        await waitUntilFrontmost(target, timeoutMs: 500)

        if payloads.count == 1 {
            await paster.paste(payloads[0], asPlainText: asPlainText, into: target)
        } else {
            await paster.pasteSequence(payloads, into: target)
        }
    }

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
    }

    private static func frontmostExternalApp() -> NSRunningApplication? {
        let front = NSWorkspace.shared.frontmostApplication
        if let front, front.bundleIdentifier != Bundle.main.bundleIdentifier {
            return front
        }
        return nil
    }

    private func waitUntilFrontmost(_ target: NSRunningApplication?, timeoutMs: Int) async {
        guard let target else {
            try? await Task.sleep(for: .milliseconds(200))
            return
        }
        let deadline = ContinuousClock.now + .milliseconds(timeoutMs)
        while ContinuousClock.now < deadline {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier {
                try? await Task.sleep(for: .milliseconds(60))
                return
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        try? await Task.sleep(for: .milliseconds(80))
    }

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

    // MARK: - Active Screen Tracking & Geometry

    static func targetScreen(
        mouseLocation: NSPoint,
        focusedWindowFrame: CGRect?,
        screens: [ScreenDescriptor],
        mainScreenID: CGDirectDisplayID?
    ) -> ScreenDescriptor? {
        if let hit = screens.first(where: { $0.frame.contains(mouseLocation) }) {
            return hit
        }
        if let focused = focusedWindowFrame, !focused.isEmpty {
            let center = CGPoint(x: focused.midX, y: focused.midY)
            if let hit = screens.first(where: { $0.frame.contains(center) }) {
                return hit
            }
        }
        if let mainScreenID, let main = screens.first(where: { $0.id == mainScreenID }) {
            return main
        }
        return screens.first
    }

    /// Reads the frontmost external app's focused window frame via Accessibility and converts
    /// top-left AX coordinates into AppKit bottom-left screen coordinates.
    static func focusedWindowFrameInAppKitCoordinates() -> CGRect? {
        guard AXIsProcessTrusted(),
              let front = frontmostExternalApp() else {
            return nil
        }
        let appElem = AXUIElementCreateApplication(front.processIdentifier)
        var focusedWindowRef: CFTypeRef?
        let winErr = AXUIElementCopyAttributeValue(appElem, kAXFocusedWindowAttribute as CFString, &focusedWindowRef)
        guard winErr == .success, let windowElem = focusedWindowRef else {
            return nil
        }
        let axWindow = unsafeBitCast(windowElem, to: AXUIElement.self)

        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axWindow, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(axWindow, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef,
              let sizeVal = sizeRef else {
            return nil
        }
        var axOrigin = CGPoint.zero
        var axSize = CGSize.zero
        guard AXValueGetValue(unsafeBitCast(posVal, to: AXValue.self), .cgPoint, &axOrigin),
              AXValueGetValue(unsafeBitCast(sizeVal, to: AXValue.self), .cgSize, &axSize),
              axSize.width > 0, axSize.height > 0 else {
            return nil
        }

        let primaryMaxY = NSScreen.screens.first?.frame.maxY ?? NSScreen.main?.frame.maxY ?? 0
        let appKitY = primaryMaxY - axOrigin.y - axSize.height
        return CGRect(x: axOrigin.x, y: appKitY, width: axSize.width, height: axSize.height)
    }

    private static func displayID(for screen: NSScreen) -> CGDirectDisplayID {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
            .map { CGDirectDisplayID($0.uint32Value) } ?? 0
    }

    private static func currentScreen() -> NSScreen {
        let screens = NSScreen.screens
        let descriptors = screens.map {
            ScreenDescriptor(id: displayID(for: $0), frame: $0.frame, visibleFrame: $0.visibleFrame)
        }
        let mainID = NSScreen.main.map(displayID(for:))
        let chosen = targetScreen(
            mouseLocation: NSEvent.mouseLocation,
            focusedWindowFrame: focusedWindowFrameInAppKitCoordinates(),
            screens: descriptors,
            mainScreenID: mainID
        )
        if let chosen, let matched = screens.first(where: { displayID(for: $0) == chosen.id }) {
            return matched
        }
        return NSScreen.main ?? screens.first ?? NSScreen()
    }

    private static func defaultFrame() -> NSRect {
        let screen = currentScreen()
        let full = screen.frame
        let sideInset: CGFloat = 4
        let bottomInset: CGFloat = 4
        let width = full.width - sideInset * 2
        let storedHeight = UserDefaults.standard.object(forKey: "hud.height") as? CGFloat
        let defaultHeight: CGFloat = UserDefaults.standard.bool(forKey: "compactMode") ? 200 : 280
        let maxHeight = max(180, min(screen.visibleFrame.height, screen.visibleFrame.maxY - (full.minY + bottomInset) - 4))
        let height = max(180, min(maxHeight, storedHeight ?? defaultHeight))
        let x = full.minX + sideInset
        let y = full.minY + bottomInset
        return NSRect(x: x, y: y, width: width, height: height)
    }

    static func isScreenBeingCaptured() -> Bool {
        let suspects: Set<String> = [
            "com.apple.ScreenSharing",
            "com.apple.RemoteDesktop",
            "com.apple.screencaptureui",
            "com.obsproject.obs-studio",
        ]
        let running = NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier)
        return running.contains(where: suspects.contains)
    }

    // MARK: - SwiftUI Embedding

    private func embedSwiftUI(into panel: NSPanel) {
        let shadowContainer = HUDHitAbsorbingView()
        shadowContainer.wantsLayer = true
        shadowContainer.layer?.masksToBounds = false
        shadowContainer.layer?.shadowColor = NSColor.black.cgColor
        shadowContainer.layer?.shadowOpacity = 0.35
        shadowContainer.layer?.shadowRadius = 28
        shadowContainer.layer?.shadowOffset = CGSize(width: 0, height: -10)
        shadowContainer.layerContentsRedrawPolicy = .onSetNeedsDisplay

        let visual = NSVisualEffectView()
        visual.material = .hudWindow
        visual.blendingMode = .behindWindow
        visual.state = .active
        visual.wantsLayer = true
        visual.layer?.cornerRadius = 24
        visual.layer?.cornerCurve = .continuous
        visual.layer?.masksToBounds = true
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

    private func updateShadowPath() {
        guard let container = window?.contentView, container.bounds.width > 0 else { return }
        container.layer?.shadowPath = CGPath(
            roundedRect: container.bounds,
            cornerWidth: 24,
            cornerHeight: 24,
            transform: nil
        )
    }

    // MARK: - Event Monitors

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
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in
                guard let self, let window = self.window, window.isVisible else { return }
                let loc = NSEvent.mouseLocation
                if window.frame.contains(loc) { return }
                if let attached = window.attachedSheet, attached.frame.contains(loc) { return }
                if let children = window.childWindows, children.contains(where: { $0.isVisible && $0.frame.contains(loc) }) {
                    return
                }
                self.dismiss()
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
        // Let modal sheets, popovers, or active inline card rename fields handle keys naturally.
        if window?.attachedSheet != nil
            || viewModel.editingItemID != nil
            || viewModel.isCreatingSnippet
            || viewModel.isCreatingPinboard
            || viewModel.renamingItemID != nil {
            return event
        }

        let chars = event.charactersIgnoringModifiers ?? ""
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if viewModel.isSearching {
            switch event.keyCode {
            case 53:
                viewModel.isSearching = false
                viewModel.clearSearch()
                return nil
            case 36, 76:
                viewModel.isSearching = false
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
            if let item = viewModel.selectedItem {
                QuickLookController.shared.show(item: item, store: viewModel.store)
            }
            return nil
        case 3 where modifiers.contains(.command):
            viewModel.beginSearch()
            return nil
        case 0 where modifiers.contains(.command):
            viewModel.selectAll()
            return nil
        case 8 where modifiers.contains(.command) && !modifiers.contains(.shift):
            copySelection()
            return nil
        case 51, 117:
            let selectedItems = viewModel.orderedMultiSelection()
            let items = selectedItems.isEmpty ? [viewModel.selectedItem].compactMap { $0 } : selectedItems
            for item in items { viewModel.deleteAndRemember(item) }
            viewModel.clearMultiSelection()
            return nil
        case 31 where modifiers.contains(.command):
            openSelectedItem()
            return nil
        case 15 where modifiers.contains(.command):
            viewModel.beginRenameSelected()
            return nil
        case 14 where modifiers.contains(.command):
            viewModel.beginEditSelected()
            return nil
        case 45 where modifiers == [.command, .shift]:
            viewModel.isCreatingPinboard = true
            return nil
        case 45 where modifiers.contains(.command):
            viewModel.isCreatingSnippet = true
            return nil
        case 6 where modifiers.contains(.command):
            viewModel.undoLastAction()
            return nil
        case 17 where modifiers.contains(.command):
            togglePauseFromHUD()
            return nil
        case 48:
            viewModel.cyclePinboard(forward: !modifiers.contains(.shift))
            return nil
        default:
            break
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
        if let window, window.attachedSheet != nil {
            return
        }
        if let window,
           let children = window.childWindows,
           children.contains(where: { $0.isVisible }) {
            return
        }
        dismiss()
    }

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
        NotificationCenter.default.post(name: Notification.Name("PasteClone.togglePause"), object: nil)
    }

    private func handleScroll(_ event: NSEvent) -> NSEvent? {
        if let panel = window as? HUDPanel, let handler = panel.scrollHandler, handler(event) {
            return nil
        }
        return event
    }
}
