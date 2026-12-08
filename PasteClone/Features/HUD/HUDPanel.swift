import AppKit

final class HUDPanel: NSPanel {
    var scrollHandler: ((NSEvent) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        self.isOpaque = false
        self.backgroundColor = .clear
        // 关闭 NSWindow 自带的系统阴影 —— 它根据 window frame 画,不跟 contentView.layer transform 走,
        // dismiss 时 layer 沉下去阴影还停在原地,视觉上就是"一个透明框框留在屏幕上"。
        // 改成在 contentView 的 layer 上自己画阴影(HUDWindowController.embedSwiftUI),
        // 这样阴影会跟 layer transform 一起平移/消失。
        self.hasShadow = false
        // 用 statusBar level（接近 menu bar 高度，能压在 Dock 之上，但不像 ShieldingWindow
        // 那样高到禁用鼠标事件）。原版 Paste 实测在 NSStatusWindowLevel 附近。
        self.level = NSWindow.Level(Int(CGWindowLevelForKey(.statusWindow)))
        self.isMovable = false
        self.isMovableByWindowBackground = false
        self.hidesOnDeactivate = false
        // Make the panel actually accept becoming key so windowDidResignKey fires.
        self.becomesKeyOnlyIfNeeded = false
        self.worksWhenModal = true
        // 透明 borderless 窗口默认可能把点击漏给下层 app；强制接收
        self.ignoresMouseEvents = false
        self.acceptsMouseMovedEvents = true
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .transient, .ignoresCycle]
        self.titleVisibility = .hidden
        self.titlebarAppearsTransparent = true
        // animationBehavior 设为 .none —— show()/dismiss() 由 layer transform + CASpringAnimation
        // 自己驱动,不需要 AppKit 给我们再加一次默认的 fade-in/out。
        self.animationBehavior = .none
    }
}

/// 透明窗口的 contentView：bounds 内 hitTest 绝不为 nil，避免点击穿透到下层 app。
final class HUDHitAbsorbingView: NSView {
    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard bounds.contains(point) else { return nil }
        return super.hitTest(point) ?? self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
