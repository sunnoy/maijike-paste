import AppKit
import Foundation

/// 把存量(没有 thumbnailHash 但有 imageFullHash)的 ClipboardItem 批量补全缩略图。
///
/// 触发时机:App 启动后 ~3s,等 HUD 第一次唤起的高峰过去再开始;并发限制为 1,
/// 缩略图压缩本身在 Task 里跑,写回 LocalStore。每 20 条 yield 一次让 UI 喘口气。
enum ThumbnailBackfill {
    @MainActor private static var didRun = false

    @MainActor
    static func scheduleIfNeeded(store: LocalStore = .shared) {
        guard !didRun else { return }
        didRun = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            await runBackfill(store: store)
        }
    }

    @MainActor
    private static func runBackfill(store: LocalStore) async {
        let allItems = store.fetchItems(limit: 5000)
        let targets = allItems.filter {
            ($0.thumbnailHash == nil && $0.imageFullHash != nil)
            || (($0.imageFullHash != nil || $0.thumbnailHash != nil) && $0.imagePixelWidth == 0)
        }
        guard !targets.isEmpty else { return }
        NSLog("[ThumbnailBackfill] backfill \(targets.count) items")

        let screenScale = NSScreen.main?.backingScaleFactor ?? 2.0

        var batch = 0
        for item in targets {
            let sourceHash = item.imageFullHash ?? item.thumbnailHash
            guard let data = store.blobData(for: sourceHash) else { continue }
            let result: (thumb: Data?, width: Int, height: Int) = await Task.detached(priority: .utility) {
                let thumb = ThumbnailGenerator.makeThumbnail(from: data, scale: screenScale)
                let dims = PasteboardReader.imageDimensions(from: data)
                return (thumb, dims?.width ?? 0, dims?.height ?? 0)
            }.value

            if let thumb = result.thumb {
                try? store.updateThumbnail(
                    id: item.id,
                    thumbnailData: thumb,
                    pixelWidth: result.width,
                    pixelHeight: result.height
                )
            }
            batch += 1
            if batch.isMultiple(of: 20) {
                await Task.yield()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        NSLog("[ThumbnailBackfill] done")
    }
}
