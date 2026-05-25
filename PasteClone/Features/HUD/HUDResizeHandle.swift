import AppKit
import SwiftUI

/// 顶部一条 4pt 的拖拽条，鼠标按下拖动可调 HUD 高度（顶边上移、底边不动），并持久化。
/// 像 Paste 原版那样，HUD 顶部可见处提供垂直 resize 把手。
struct HUDResizeHandle: NSViewRepresentable {
    let onResize: (CGFloat) -> Void

    func makeNSView(context: Context) -> ResizeHandleView {
        let v = ResizeHandleView()
        v.onResize = onResize
        return v
    }

    func updateNSView(_ nsView: ResizeHandleView, context: Context) {
        nsView.onResize = onResize
    }
}

final class ResizeHandleView: NSView {
    var onResize: ((CGFloat) -> Void)?
    private var trackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        updateTrackingAreas()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        updateTrackingAreas()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseEnteredAndExited, .cursorUpdate, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        self.trackingArea = area
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.resizeUpDown.set()
    }

    override func mouseEntered(with event: NSEvent) {
        NSCursor.resizeUpDown.set()
    }

    override func mouseExited(with event: NSEvent) {
        NSCursor.arrow.set()
    }

    // NSPanel(nonactivating) 下，首次 click 默认被窗口吞掉。
    // 必须返回 true，事件才能进到 mouseDown(_:)
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let window, let screen = window.screen ?? NSScreen.main else { return }
        let startMouseY = NSEvent.mouseLocation.y
        let startHeight = window.frame.height
        let originY = window.frame.minY
        let maxHeight = screen.frame.maxY - originY - 4  // 顶端不超出屏幕
        NSLog("[Resize] DOWN startMouseY=\(startMouseY) startH=\(startHeight) originY=\(originY) maxH=\(maxHeight)")

        var keepGoing = true
        while keepGoing, let nextEvent = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            switch nextEvent.type {
            case .leftMouseDragged:
                let dy = NSEvent.mouseLocation.y - startMouseY
                // 鼠标往上拖 → HUD 变高（顶边上移，底边不动）
                let newHeight = max(180, min(maxHeight, startHeight + dy))
                var newFrame = window.frame
                newFrame.origin.y = originY
                newFrame.size.height = newHeight
                window.setFrame(newFrame, display: true)
                let actual = window.frame
                NSLog("[Resize] DRAG dy=\(dy) newH=\(newHeight) actual=\(actual)")
                onResize?(newHeight)
            case .leftMouseUp:
                keepGoing = false
            default:
                break
            }
        }
        UserDefaults.standard.set(window.frame.height, forKey: "hud.height")
        NSLog("[Resize] UP saved=\(window.frame.height)")
    }
}
