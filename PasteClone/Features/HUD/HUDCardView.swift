import AppKit
import ImageIO
import SwiftUI

/// HUDCardView 每次 body 都会被调用,RelativeDateTimeFormatter 内部维护 locale / calendar /
/// data cache,实例化非常重 —— 全局共享一个实例,所有卡片复用。
/// Formatter 在 macOS 实测线程安全,关掉 Swift 6 strict-concurrency 检查。
nonisolated(unsafe) private let sharedRelativeFormatter: RelativeDateTimeFormatter = {
    let f = RelativeDateTimeFormatter()
    f.unitsStyle = .full
    return f
}()

struct HUDCardView: View {
    let item: ClipboardItem
    let index: Int
    /// 卡片实际宽高 —— 由外层 NSCollectionViewItem 在 configure 时传入精确尺寸。
    /// 不用 GeometryReader 包,避免 SwiftUI 每次外层 layout 变更都重新算 size + 重建 contentBody。
    let cardSize: CGSize
    /// Color 卡片显示格式：0=HEX, 1=RGB, 2=HSB（由 HUDCardCell 驱动切换）
    var colorFormatIndex: Int = 0

    private static let cardSurfaceColor = Color(nsColor: .controlBackgroundColor)

    var body: some View {
        cardBody(size: cardSize)
    }

    private func contentHeight(for size: CGSize) -> CGFloat {
        max(0, size.height - 58 - 28)
    }

    private func textLineLimit(for size: CGSize) -> Int {
        max(3, Int(contentHeight(for: size) / 18))
    }

    private func fileRowLimit(for size: CGSize) -> Int {
        max(2, Int(contentHeight(for: size) / 22))
    }

    @ViewBuilder
    private func cardBody(size: CGSize) -> some View {
        let bundleID = item.sourceBundleID
        let entry = AppColorExtractor.shared.entry(forBundleID: bundleID)
        let appColor = Color(nsColor: entry.color)
        let icon = entry.icon
        let onColor = Color(nsColor: entry.onColor)

        VStack(spacing: 0) {
            ZStack(alignment: .topTrailing) {
                appColor

                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(kindTitle)
                            .font(.system(size: 17, weight: .bold))
                            .foregroundStyle(onColor)
                        Text(timeAgo)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(onColor.opacity(0.78))
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.top, 11)

                appBadge(icon: icon, onColor: onColor)
                    .padding(.top, 1)
                    .padding(.trailing, 0)
            }
            .frame(height: 58)

            contentBody(size: size, onColor: .primary)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Self.cardSurfaceColor)

            HStack {
                Text(metaText)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Text("\(index + 1)")
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 13)
            .frame(height: 28)
            .background(Self.cardSurfaceColor)
        }
        .frame(width: size.width, height: size.height)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.primary.opacity(0.12), lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private func appBadge(icon: NSImage?, onColor: Color) -> some View {
        if let icon {
            Image(nsImage: icon)
                .resizable()
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .shadow(color: .black.opacity(0.14), radius: 2, y: 1)
        } else {
            Image(systemName: item.primaryKind.sfSymbol)
                .font(.system(size: 22, weight: .semibold))
                .frame(width: 56, height: 56)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.20)))
                .foregroundStyle(onColor)
        }
    }

    /// Color 卡的当前格式文本。点击 colorBody 后 cycle HEX → RGB → HSB
    private var colorMetaText: String {
        guard let hex = item.colorHex, let c = NSColor(hex: hex)?.usingColorSpace(.sRGB) else {
            return item.colorHex ?? "Color"
        }
        switch colorFormatIndex {
        case 1:
            let r = Int(c.redComponent * 255)
            let g = Int(c.greenComponent * 255)
            let b = Int(c.blueComponent * 255)
            return "rgb(\(r),\(g),\(b))"
        case 2:
            var h: CGFloat = 0, s: CGFloat = 0, br: CGFloat = 0, _a: CGFloat = 0
            c.getHue(&h, saturation: &s, brightness: &br, alpha: &_a)
            return String(format: "hsb(%d°,%d%%,%d%%)", Int(h * 360), Int(s * 100), Int(br * 100))
        default:
            return hex
        }
    }

    private var kindTitle: String {
        switch item.primaryKind {
        case .image: return "Image"
        case .file: return "File"
        case .link: return "Link"
        case .color: return "Color"
        case .richText: return "Rich Text"
        case .html: return "HTML"
        case .text: return "Text"
        }
    }

    private var timeAgo: String {
        // 按「当前分钟」取整，同分钟内多次 body 重算复用同一字符串。
        let bucket = Int(Date().timeIntervalSince1970 / 60)
        if let cached = Self.timeAgoCache[item.id], cached.bucket == bucket {
            return cached.text
        }
        let flooredNow = Date(timeIntervalSince1970: TimeInterval(bucket * 60))
        let text = sharedRelativeFormatter.localizedString(for: item.createdAt, relativeTo: flooredNow)
        Self.timeAgoCache[item.id] = (bucket, text)
        if Self.timeAgoCache.count > 400 {
            Self.timeAgoCache = Dictionary(uniqueKeysWithValues: Self.timeAgoCache.suffix(200))
        }
        return text
    }

    nonisolated(unsafe) private static var timeAgoCache: [UUID: (bucket: Int, text: String)] = [:]

    private var metaText: String {
        switch item.primaryKind {
        case .image:
            if item.imagePixelWidth > 0, item.imagePixelHeight > 0 {
                return "\(item.imagePixelWidth) × \(item.imagePixelHeight)"
            }
            return "Image"
        case .file:
            return "\(item.fileBookmarks.count) file\(item.fileBookmarks.count == 1 ? "" : "s")"
        case .link:
            if let host = item.webURLString.flatMap(URL.init(string:))?.host { return host }
            return "Link"
        case .color:
            return colorMetaText
        default:
            return cachedCharCountLabel
        }
    }

    private var cachedCharCountLabel: String {
        let source = item.plainText ?? item.preview
        let utf8Count = source.utf8.count
        if let cached = Self.charCountCache[item.id], cached.utf8Count == utf8Count {
            return cached.label
        }
        let label: String
        if utf8Count > 20_000 {
            // Avoid O(N) grapheme-cluster iteration on huge strings; utf8.count is O(1).
            label = "\(utf8Count) characters"
        } else {
            label = "\(source.count) characters"
        }
        Self.charCountCache[item.id] = (utf8Count, label)
        if Self.charCountCache.count > 400 {
            Self.charCountCache = Dictionary(uniqueKeysWithValues: Self.charCountCache.suffix(200))
        }
        return label
    }

    private var displayText: String {
        let source: String
        if let plain = item.plainText, !plain.isEmpty {
            source = plain
        } else {
            source = item.preview
        }
        if source.utf8.count <= 600 {
            return source
        }
        return String(source.prefix(600))
    }

    nonisolated(unsafe) private static var charCountCache: [UUID: (utf8Count: Int, label: String)] = [:]

    nonisolated(unsafe) private static let resolvedURLCache: NSCache<NSUUID, ResolvedURLBox> = {
        let cache = NSCache<NSUUID, ResolvedURLBox>()
        cache.countLimit = 256
        return cache
    }()

    nonisolated(unsafe) private static let fileIconCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 256
        return cache
    }()

    nonisolated(unsafe) private static let fallbackImageCache: NSCache<NSUUID, NSImage> = {
        let cache = NSCache<NSUUID, NSImage>()
        cache.countLimit = 128
        return cache
    }()

    private static func cachedFileIcon(for path: String) -> NSImage {
        let key = path as NSString
        if let cached = fileIconCache.object(forKey: key) {
            return cached
        }
        let icon = NSWorkspace.shared.icon(forFile: path)
        fileIconCache.setObject(icon, forKey: key)
        return icon
    }

    private static func downsampledFallbackImage(for id: UUID, data: Data) -> NSImage? {
        let key = id as NSUUID
        if let cached = fallbackImageCache.object(forKey: key) {
            return cached
        }
        let maxPixelSize: CGFloat = 1024
        if let src = CGImageSourceCreateWithData(data as CFData, nil) {
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
                let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                fallbackImageCache.setObject(img, forKey: key)
                return img
            }
        }
        if let img = ThumbnailGenerator.nsImage(from: data) {
            fallbackImageCache.setObject(img, forKey: key)
            return img
        }
        return nil
    }

    @ViewBuilder
    private func contentBody(size: CGSize, onColor: Color) -> some View {
        switch item.primaryKind {
        case .image:
            // 优先走 thumbnailData(捕获时已生成 512pt HEIC,NSCache 命中后零成本);
            // 老存量(没缩略图)fallback 到原图,后台 worker 会逐步补全。
            if let thumb = item.thumbnailData, let img = ThumbnailGenerator.nsImage(from: thumb) {
                ZStack {
                    CheckerboardBackground()
                    Image(nsImage: img)
                        .resizable()
                        .scaledToFit()
                        .padding(9)
                }
            } else if let data = item.imageData ?? item.imageFullData,
                      let img = Self.downsampledFallbackImage(for: item.id, data: data) {
                ZStack {
                    CheckerboardBackground()
                    Image(nsImage: img)
                        .resizable()
                        .scaledToFit()
                        .padding(9)
                }
            } else {
                Self.cardSurfaceColor
            }
        case .file:
            VStack(alignment: .leading, spacing: 4) {
                ForEach(resolvedURLs().prefix(fileRowLimit(for: size)), id: \.self) { url in
                    HStack(spacing: 6) {
                        Image(nsImage: Self.cachedFileIcon(for: url.path))
                            .resizable()
                            .frame(width: 18, height: 18)
                        Text(url.lastPathComponent)
                            .font(.system(size: 13))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.primary)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(10)
        case .link:
            VStack {
                Spacer()
                Image(systemName: "safari")
                    .font(.system(size: max(36, min(72, contentHeight(for: size) * 0.4)), weight: .light))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        case .color:
            ZStack {
                if let hex = item.colorHex, let c = NSColor(hex: hex) {
                    Color(nsColor: c)
                } else {
                    Color.gray
                }
            }
        default:
            Text(displayText)
                .font(.system(size: 13))
                .lineLimit(textLineLimit(for: size))
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.horizontal, 14)
                .padding(.top, 14)
        }
    }

    private func resolvedURLs() -> [URL] {
        let key = item.id as NSUUID
        let count = item.fileBookmarks.count
        if let cached = Self.resolvedURLCache.object(forKey: key), cached.bookmarkCount == count {
            return cached.urls
        }
        let urls = BookmarkResolver.resolve(item.fileBookmarks)
        Self.resolvedURLCache.setObject(ResolvedURLBox(bookmarkCount: count, urls: urls), forKey: key)
        return urls
    }
}

private final class ResolvedURLBox {
    let bookmarkCount: Int
    let urls: [URL]
    init(bookmarkCount: Int, urls: [URL]) {
        self.bookmarkCount = bookmarkCount
        self.urls = urls
    }
}

private struct CheckerboardBackground: View {
    @Environment(\.colorScheme) private var colorScheme
    var squareSize: CGFloat = 9

    private static let lightTile: Image = makeTile(
        light: NSColor.white.withAlphaComponent(0.96),
        dark: NSColor.black.withAlphaComponent(0.08)
    )

    private static let darkTile: Image = makeTile(
        light: NSColor(white: 0.22, alpha: 1.0),
        dark: NSColor(white: 0.16, alpha: 1.0)
    )

    /// 进程级静态 tile —— 一次生成 2×2(18×18 像素)的棋盘图,所有卡片复用平铺。
    /// 比每帧用 SwiftUI Canvas 重建数百个 path 便宜两个数量级。
    private static func makeTile(light: NSColor, dark: NSColor) -> Image {
        let s = 9   // 单格像素
        let bmp = NSImage(size: NSSize(width: s * 2, height: s * 2))
        bmp.lockFocus()
        light.setFill()
        NSRect(x: 0, y: 0, width: s, height: s).fill()
        NSRect(x: s, y: s, width: s, height: s).fill()
        dark.setFill()
        NSRect(x: s, y: 0, width: s, height: s).fill()
        NSRect(x: 0, y: s, width: s, height: s).fill()
        bmp.unlockFocus()
        return Image(nsImage: bmp)
    }

    var body: some View {
        (colorScheme == .dark ? Self.darkTile : Self.lightTile)
            .resizable(resizingMode: .tile)
    }
}
