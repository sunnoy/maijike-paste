import AppKit
import Quartz

/// 系统级 Quick Look 面板（QLPreviewPanel）封装。Space 唤起、Space/Esc 关闭。
@MainActor
final class QuickLookController: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    static let shared = QuickLookController()

    private var previewItems: [QLPreviewItemRef] = []

    func show(item: ClipboardItem) {
        previewItems.removeAll()

        // 把内容物化成临时文件再交给 QLPreviewPanel
        let tmp = FileManager.default.temporaryDirectory
        if let png = item.imageFullData ?? item.imageData {
            let url = tmp.appendingPathComponent("pasteclone-preview-\(item.id).png")
            try? png.write(to: url)
            previewItems.append(url as NSURL)
        } else if let text = item.plainText {
            let url = tmp.appendingPathComponent("pasteclone-preview-\(item.id).txt")
            try? text.write(to: url, atomically: true, encoding: .utf8)
            previewItems.append(url as NSURL)
        } else if let urlString = item.webURLString, let url = URL(string: urlString) {
            previewItems.append(url as NSURL)
        } else {
            let url = tmp.appendingPathComponent("pasteclone-preview-\(item.id).txt")
            try? item.preview.write(to: url, atomically: true, encoding: .utf8)
            previewItems.append(url as NSURL)
        }

        let panel = QLPreviewPanel.shared()!
        panel.delegate = self
        panel.dataSource = self
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
    }

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { previewItems.count }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        // 从 nonisolated 上下文里取 MainActor 隔离的 [NSURL] —— 用 unsafe transfer。
        let url: NSURL? = MainActor.assumeIsolated {
            guard previewItems.indices.contains(index) else { return nil }
            return previewItems[index]
        }
        return url
    }
}

typealias QLPreviewItemRef = NSURL
