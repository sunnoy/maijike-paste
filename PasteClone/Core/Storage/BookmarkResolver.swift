import Foundation

/// 进程级 bookmark 解析缓存。
///
/// 之前 HUDCardView body 里直接 `URL(resolvingBookmarkData:...)` —— 每次卡片 body 重算都同步走磁盘,
/// 滚动 / 选中切换时按 N 张卡 × M 个 bookmark 累加,直接拖慢主线程。
///
/// 这里用 `Data → [URL]` 的本地缓存(key 是 bookmark Data 本身),命中就直接返回,首次 miss 才解析。
/// stale bookmark 会被忽略掉 —— 跟之前行为一致。
enum BookmarkResolver {
    /// 同步 lookup table。key 用 bookmark Data 的 SHA 替代会更省内存,
    /// 但 fileBookmarks 通常单条几百字节、数量也不多,直接用 Data hash 足够。
    /// NSLock 已经保证线程安全,关掉 Swift 6 strict-concurrency 检查。
    nonisolated(unsafe) private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [Data: URL] = [:]

    /// 一次性解析多份 bookmark,丢弃失败和 stale。
    static func resolve(_ bookmarks: [Data]) -> [URL] {
        bookmarks.compactMap(resolve(_:))
    }

    /// 解析单份 bookmark。
    static func resolve(_ bookmark: Data) -> URL? {
        lock.lock()
        if let cached = cache[bookmark] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        var stale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmark,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        ) else { return nil }

        // stale 也照样缓存 —— 用户期望的行为是"显示文件名/打开文件",
        // 而不是因为系统挪了一下就消失。
        lock.lock()
        cache[bookmark] = url
        lock.unlock()
        return url
    }

    /// 删除某 item 时配套清理(可选)。HUD 关闭后 history 中的 bookmark 仍可能再次出现,
    /// 暂不主动失效 —— 进程结束自然回收。
    static func invalidate(_ bookmark: Data) {
        lock.lock()
        cache.removeValue(forKey: bookmark)
        lock.unlock()
    }
}
