import AppKit

final class HUDPanel: NSPanel {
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
        self.hasShadow = true
        // 用 statusBar level（接近 menu bar 高度，能压在 Dock 之上，但不像 ShieldingWindow
        // 那样高到禁用鼠标事件）。原版 Paste 实测在 NSStatusWindowLevel 附近。
        self.level = NSWindow.Level(Int(CGWindowLevelForKey(.statusWindow)))
        self.isMovable = false
        self.isMovableByWindowBackground = false
        self.hidesOnDeactivate = false
        // Make the panel actually accept becoming key so windowDidResignKey fires.
        self.becomesKeyOnlyIfNeeded = false
        self.worksWhenModal = true
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .transient]
        self.titleVisibility = .hidden
        self.titlebarAppearsTransparent = true
        self.animationBehavior = .utilityWindow
    }
}
