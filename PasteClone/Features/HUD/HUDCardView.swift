import AppKit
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
    /// Color 卡片显示格式：0=HEX, 1=RGB, 2=HSB
    @State private var colorFormatIndex: Int = 0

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
                .background(Color.white.opacity(0.98))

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
            .background(Color.white.opacity(0.98))
        }
        .frame(width: size.width, height: size.height)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.black.opacity(0.08), lineWidth: 0.5)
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
            let chars = item.plainText?.count ?? item.preview.count
            return "\(chars) characters"
        }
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
                      let img = NSImage(data: data) {
                ZStack {
                    CheckerboardBackground()
                    Image(nsImage: img)
                        .resizable()
                        .scaledToFit()
                        .padding(9)
                }
            } else {
                Color.white.opacity(0.98)
            }
        case .file:
            VStack(alignment: .leading, spacing: 4) {
                ForEach(resolvedURLs().prefix(fileRowLimit(for: size)), id: \.self) { url in
                    HStack(spacing: 6) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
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
            // 点击切换 HEX → RGB → HSB
            .onTapGesture {
                colorFormatIndex = (colorFormatIndex + 1) % 3
            }
        default:
            Text(item.plainText ?? item.preview)
                .font(.system(size: 13))
                .lineLimit(textLineLimit(for: size))
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.horizontal, 14)
                .padding(.top, 14)
        }
    }

    private func resolvedURLs() -> [URL] {
        BookmarkResolver.resolve(item.fileBookmarks)
    }
}

private struct CheckerboardBackground: View {
    var squareSize: CGFloat = 9

    /// 进程级静态 tile —— 一次生成 2×2(18×18 像素)的棋盘图,所有卡片复用平铺。
    /// 比每帧用 SwiftUI Canvas 重建数百个 path 便宜两个数量级。
    private static let tile: Image = {
        let s = 9   // 单格像素
        let bmp = NSImage(size: NSSize(width: s * 2, height: s * 2))
        bmp.lockFocus()
        let light = NSColor.white.withAlphaComponent(0.96)
        let dark = NSColor.black.withAlphaComponent(0.08)
        light.setFill()
        NSRect(x: 0, y: 0, width: s, height: s).fill()
        NSRect(x: s, y: s, width: s, height: s).fill()
        dark.setFill()
        NSRect(x: s, y: 0, width: s, height: s).fill()
        NSRect(x: 0, y: s, width: s, height: s).fill()
        bmp.unlockFocus()
        return Image(nsImage: bmp)
    }()

    var body: some View {
        Self.tile
            .resizable(resizingMode: .tile)
    }
}
