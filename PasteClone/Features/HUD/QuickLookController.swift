import AppKit
import Quartz

/// 系统级 Quick Look 面板（QLPreviewPanel）封装。Space 唤起、Space/Esc 关闭。
@MainActor
final class QuickLookController: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    static let shared = QuickLookController()

    private var previewItems: [QLPreviewItemRef] = []
    private var tempFileURLs: [URL] = []
    nonisolated(unsafe) private var closeObserver: (any NSObjectProtocol)?

    deinit {
        if let closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
        }
    }

    func show(item: ClipboardItem) {
        cleanupTempFiles()
        previewItems.removeAll()

        let tmp = FileManager.default.temporaryDirectory
        if item.primaryKind == .file || !item.fileBookmarks.isEmpty {
            let urls = BookmarkResolver.resolve(item.fileBookmarks)
            for url in urls {
                previewItems.append(url as NSURL)
            }
        }

        if previewItems.isEmpty {
            // 把内容物化成临时文件再交给 QLPreviewPanel
            if let png = item.imageFullData ?? item.imageData {
                let url = tmp.appendingPathComponent("pasteclone-preview-\(item.id).png")
                if (try? png.write(to: url)) != nil {
                    tempFileURLs.append(url)
                    previewItems.append(url as NSURL)
                }
            } else if let text = item.plainText {
                let url = tmp.appendingPathComponent("pasteclone-preview-\(item.id).txt")
                if (try? text.write(to: url, atomically: true, encoding: .utf8)) != nil {
                    tempFileURLs.append(url)
                    previewItems.append(url as NSURL)
                }
            } else if let urlString = item.webURLString, let url = URL(string: urlString) {
                previewItems.append(url as NSURL)
            } else {
                let url = tmp.appendingPathComponent("pasteclone-preview-\(item.id).txt")
                if (try? item.preview.write(to: url, atomically: true, encoding: .utf8)) != nil {
                    tempFileURLs.append(url)
                    previewItems.append(url as NSURL)
                }
            }
        }

        guard !previewItems.isEmpty, let panel = QLPreviewPanel.shared() else {
            cleanupTempFiles()
            return
        }
        observePanelCloseIfNeeded(panel)
        panel.delegate = self
        panel.dataSource = self
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
    }

    private func observePanelCloseIfNeeded(_ panel: QLPreviewPanel) {
        guard closeObserver == nil else { return }
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.cleanupTempFiles()
                self?.previewItems.removeAll()
            }
        }
    }

    private func cleanupTempFiles() {
        for url in tempFileURLs {
            try? FileManager.default.removeItem(at: url)
        }
        tempFileURLs.removeAll()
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
