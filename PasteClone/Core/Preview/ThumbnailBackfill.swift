import AppKit
import Foundation
import SwiftData

/// 把存量(没有 thumbnailData 但有 imageData/imageFullData)的 ClipboardItem 批量补全缩略图。
///
/// 触发时机:App 启动后 ~3s,等 HUD 第一次唤起的高峰过去再开始;并发限制为 1,
/// 缩略图压缩本身在 Task 里跑,SwiftData 写回必须主线程。每 20 条 yield 一次让 UI 喘口气。
enum ThumbnailBackfill {
    @MainActor private static var didRun = false

    /// 在 bootstrap 结束后调用一次。
    @MainActor
    static func scheduleIfNeeded(context: ModelContext) {
        guard !didRun else { return }
        didRun = true
        Task { @MainActor in
            // 让出 3 秒,让启动期 IO 走完(SearchIndex 重建、HistoryPruner 等)
            try? await Task.sleep(for: .seconds(3))
            await runBackfill(context: context)
        }
    }

    @MainActor
    private static func runBackfill(context: ModelContext) async {
        // 拉所有"有图但没缩略图"的 item —— SwiftData 不支持复杂 predicate 时
        // 退化到全表过滤(history 量级在几百到几千,可接受)。
        let allItems: [ClipboardItem]
        do {
            let descriptor = FetchDescriptor<ClipboardItem>()
            allItems = try context.fetch(descriptor)
        } catch {
            NSLog("[ThumbnailBackfill] fetch failed: \(error)")
            return
        }

        let targets = allItems.filter {
            ($0.thumbnailData == nil && ($0.imageData != nil || $0.imageFullData != nil))
            || (($0.imageData != nil || $0.imageFullData != nil) && $0.imagePixelWidth == 0)
        }
        guard !targets.isEmpty else { return }
        NSLog("[ThumbnailBackfill] backfill \(targets.count) items")

        let screenScale = NSScreen.main?.backingScaleFactor ?? 2.0

        var batch = 0
        for item in targets {
            let data = item.imageFullData ?? item.imageData
            guard let data else { continue }
            let result: (thumb: Data?, width: Int, height: Int) = await Task.detached(priority: .utility) {
                let thumb = ThumbnailGenerator.makeThumbnail(from: data, scale: screenScale)
                let dims = PasteboardReader.imageDimensions(from: data)
                return (thumb, dims?.width ?? 0, dims?.height ?? 0)
            }.value
            if item.thumbnailData == nil, let thumb = result.thumb {
                item.thumbnailData = thumb
            }
            if item.imagePixelWidth == 0, result.width > 0 {
                item.imagePixelWidth = result.width
                item.imagePixelHeight = result.height
            }
            batch += 1
            if batch.isMultiple(of: 20) {
                try? context.save()
                await Task.yield()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        try? context.save()
        NSLog("[ThumbnailBackfill] done")
    }
}
