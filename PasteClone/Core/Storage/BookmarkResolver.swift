import Foundation

/// 进程级 bookmark 解析缓存。
///
/// 之前 HUDCardView body 里直接 `URL(resolvingBookmarkData:...)` —— 每次卡片 body 重算都同步走磁盘,
/// 滚动 / 选中切换时按 N 张卡 × M 个 bookmark 累加,直接拖慢主线程。
///
/// 这里用 `Data → [URL]` 的本地缓存(key 是 bookmark Data 本身),命中就直接返回,首次 miss 才解析。
/// stale bookmark 会被忽略掉 —— 跟之前行为一致。
enum BookmarkResolver {
    /// Bounded, thread-safe process-level bookmark cache (capped at 512 entries).
    nonisolated(unsafe) private static let cache: NSCache<NSData, NSURL> = {
        let c = NSCache<NSData, NSURL>()
        c.countLimit = 512
        return c
    }()

    /// 一次性解析多份 bookmark,丢弃失败和 stale。
    static func resolve(_ bookmarks: [Data]) -> [URL] {
        bookmarks.compactMap(resolve(_:))
    }

    /// 解析单份 bookmark。
    static func resolve(_ bookmark: Data) -> URL? {
        let key = bookmark as NSData
        if let cached = cache.object(forKey: key) {
            return cached as URL
        }

        var stale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmark,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        ) else { return nil }

        // stale 也照样缓存 —— 用户期望的行为是"显示文件名/打开文件",
        // 而不是因为系统挪了一下就消失。
        cache.setObject(url as NSURL, forKey: key)
        return url
    }

    /// 删除某 item 时配套清理(可选)。
    static func invalidate(_ bookmark: Data) {
        cache.removeObject(forKey: bookmark as NSData)
    }

    static func clearCache() {
        cache.removeAllObjects()
    }
}
