import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// 图像缩略图生成 + 进程级解码缓存。
///
/// 设计目标:
/// - 写入(捕获时):用 CGImageSourceCreateThumbnailAtIndex 把任意尺寸截图压成 max-edge 512 × scale 的 HEIC,
///   存进 ClipboardItem.thumbnailData。原图保留在 imageData / imageFullData(@externalStorage)用于粘贴回写。
/// - 读取(HUD 渲染时):从 thumbnailData 解出 CGImage,塞 layer.contents 或 SwiftUI Image。
///   同 id 多次解码命中 NSCache,主线程零负担。
///
/// 为什么不用 NSImage:NSImage 内部维护 representation 数组、lazy 解码,行为不可控。CGImage 更接近
/// "一份准备好上传 GPU 的位图",HUD 卡片墙这种"显示就完事"的场景是首选。
enum ThumbnailGenerator {

    // MARK: 写入路径

    /// 从一份完整图像数据生成缩略图 Data。返回 nil 表示输入不是合法图。
    /// maxPixelEdge 是逻辑像素；`scale` 由调用方传入（后台线程不要碰 NSScreen）。
    static func makeThumbnail(from imageData: Data, maxPixelEdge: CGFloat = 512, scale: CGFloat? = nil) -> Data? {
        let signpost = HUDSignpost.begin(.thumbnailMake)
        defer { HUDSignpost.end(.thumbnailMake, signpost) }
        guard let src = CGImageSourceCreateWithData(imageData as CFData, nil) else { return nil }
        let resolvedScale = scale ?? (Thread.isMainThread ? (NSScreen.main?.backingScaleFactor ?? 2.0) : 2.0)
        let maxSize = maxPixelEdge * resolvedScale
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSize,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let buffer = NSMutableData()
        // HEIC 体积压缩 4-8 倍,质量足够 HUD 卡片。
        guard let dest = CGImageDestinationCreateWithData(
            buffer,
            UTType.heic.identifier as CFString,
            1,
            nil
        ) else {
            // HEIC 不可用(极少见)时降级到 JPEG。
            return jpegFallback(from: thumb)
        }
        let destOpts: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.82,
        ]
        CGImageDestinationAddImage(dest, thumb, destOpts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            return jpegFallback(from: thumb)
        }
        return buffer as Data
    }

    private static func jpegFallback(from cg: CGImage) -> Data? {
        let buffer = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            buffer,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else { return nil }
        CGImageDestinationAddImage(dest, cg, [
            kCGImageDestinationLossyCompressionQuality: 0.85,
        ] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return buffer as Data
    }

    // MARK: 读取路径

    /// 进程级解码缓存 —— HUD 卡片墙反复 body 重算时,同一 thumbnailData 只解一次码。
    /// NSCache 自动按内存压力回收,无需手动管理。
    /// NSCache 内部已加锁线程安全,这里用 nonisolated(unsafe) 关闭 Swift 6 的严格并发检查。
    nonisolated(unsafe) private static let imageCache: NSCache<NSData, CGImageHolder> = {
        let cache = NSCache<NSData, CGImageHolder>()
        cache.countLimit = 256
        cache.totalCostLimit = 64 * 1024 * 1024   // 64MB 上限
        return cache
    }()

    /// 把 thumbnailData 解为 CGImage(命中缓存就直接返回)。
    static func cgImage(from data: Data) -> CGImage? {
        let key = data as NSData
        if let holder = imageCache.object(forKey: key) {
            return holder.image
        }
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(
                src,
                0,
                [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
              )
        else { return nil }
        let cost = (cg.width * cg.height * 4)   // RGBA 字节估算
        imageCache.setObject(CGImageHolder(image: cg), forKey: key, cost: cost)
        return cg
    }

    /// SwiftUI 友好接口:返回 NSImage。
    static func nsImage(from data: Data) -> NSImage? {
        guard let cg = cgImage(from: data) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    static func clearCache() {
        imageCache.removeAllObjects()
    }
}

/// NSCache 要求引用类型,CGImage 是 Core Foundation 引用类型但 NSCache 不直接吃,所以包一层。
private final class CGImageHolder {
    let image: CGImage
    init(image: CGImage) { self.image = image }
}
