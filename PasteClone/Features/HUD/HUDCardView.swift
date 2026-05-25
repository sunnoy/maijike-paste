import AppKit
import SwiftUI

struct HUDCardView: View {
    let item: ClipboardItem
    let index: Int
    let isSelected: Bool
    let isMultiSelected: Bool
    /// HUD ScrollView 可用高度。卡片高度=该值减去 padding；宽度按宽高比缩放。
    var availableHeight: CGFloat = 0
    /// Color 卡片显示格式：0=HEX, 1=RGB, 2=HSB
    @State private var colorFormatIndex: Int = 0

    /// 卡片基准比例 (w/h) —— compact 比例略矮，正常比例瘦高
    private var aspectRatio: CGFloat {
        AppSettings.shared.compactMode ? (140.0 / 130.0) : (200.0 / 195.0)
    }

    /// 卡片最小/最大高度（防止极端值）
    private var minH: CGFloat { 120 }
    private var maxH: CGFloat { 520 }

    private var cardSize: CGSize {
        // ScrollView 自带 padding 22，扣掉得到卡片真实高度
        let h = max(minH, min(maxH, availableHeight - 22))
        // availableHeight==0 时（未测量）退回原来的默认尺寸
        if availableHeight <= 0 {
            return AppSettings.shared.compactMode
                ? CGSize(width: 140, height: 130)
                : CGSize(width: 200, height: 195)
        }
        return CGSize(width: h * aspectRatio, height: h)
    }

    /// 内容区高度（卡片高度 - 头 58 - 底 28）—— 给文字 lineLimit / 文件列表条数用
    private var contentHeight: CGFloat {
        max(0, cardSize.height - 58 - 28)
    }

    /// 文字卡片可显示行数：内容区每行约 18pt，留 2 行作 padding
    private var textLineLimit: Int {
        max(3, Int(contentHeight / 18))
    }

    /// 文件卡片可显示条数：每行 22pt
    private var fileRowLimit: Int {
        max(2, Int(contentHeight / 22))
    }

    var body: some View {
        let bundleID = item.sourceBundleID
        let appColor = Color(nsColor: AppColorExtractor.shared.color(forBundleID: bundleID))
        let icon = AppColorExtractor.shared.icon(forBundleID: bundleID)
        let onColor: Color = textColor(on: appColor)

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

            contentBody(onColor: .primary)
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
        .frame(width: cardSize.width, height: cardSize.height)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(isSelected ? Color.accentColor : Color.black.opacity(0.08),
                        lineWidth: isSelected ? 3 : 0.5)
        )
        .overlay(alignment: .topTrailing) {
            if isMultiSelected {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.white, Color.accentColor)
                    .padding(8)
            }
        }
        .shadow(color: .black.opacity(isSelected ? 0.34 : 0.16), radius: isSelected ? 10 : 5, y: 2)
        .animation(.easeOut(duration: 0.12), value: isSelected)
    }

    @ViewBuilder
    private func appBadge(icon: NSImage?, onColor: Color) -> some View {
        if let icon {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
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
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(for: item.createdAt, relativeTo: .now)
    }

    private var metaText: String {
        switch item.primaryKind {
        case .image:
            if let data = item.imageFullData ?? item.imageData,
               let img = NSImage(data: data) {
                return "\(Int(img.size.width)) × \(Int(img.size.height))"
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
    private func contentBody(onColor: Color) -> some View {
        switch item.primaryKind {
        case .image:
            if let data = item.imageData ?? item.imageFullData,
               let img = NSImage(data: data) {
                ZStack {
                    CheckerboardBackground()
                    Image(nsImage: img)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .padding(9)
                }
            } else {
                Color.white.opacity(0.98)
            }
        case .file:
            VStack(alignment: .leading, spacing: 4) {
                ForEach(resolvedURLs().prefix(fileRowLimit), id: \.self) { url in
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
                    .font(.system(size: max(36, min(72, contentHeight * 0.4)), weight: .light))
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
                .lineLimit(textLineLimit)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.horizontal, 14)
                .padding(.top, 14)
        }
    }

    private func resolvedURLs() -> [URL] {
        item.fileBookmarks.compactMap { data in
            var stale = false
            return try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
        }
    }

    private func textColor(on background: Color) -> Color {
        let ns = NSColor(background).usingColorSpace(.sRGB) ?? .white
        let lum = 0.299 * ns.redComponent + 0.587 * ns.greenComponent + 0.114 * ns.blueComponent
        return lum > 0.6 ? Color.black.opacity(0.85) : Color.white
    }
}

private struct CheckerboardBackground: View {
    var squareSize: CGFloat = 9

    var body: some View {
        Canvas { context, size in
            let light = Color.white.opacity(0.96)
            let dark = Color.black.opacity(0.08)
            let columns = Int(ceil(size.width / squareSize))
            let rows = Int(ceil(size.height / squareSize))

            for row in 0...rows {
                for column in 0...columns {
                    let rect = CGRect(
                        x: CGFloat(column) * squareSize,
                        y: CGFloat(row) * squareSize,
                        width: squareSize,
                        height: squareSize
                    )
                    context.fill(Path(rect), with: .color((row + column).isMultiple(of: 2) ? light : dark))
                }
            }
        }
    }
}
