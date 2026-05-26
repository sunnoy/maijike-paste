import AppKit
import Foundation

@MainActor
final class AppColorExtractor {
    static let shared = AppColorExtractor()

    /// 每个 bundleID 的所有派生属性一次性算好缓存,HUD body 内 0 计算
    struct Entry {
        let color: NSColor
        /// 卡片头部文字配色:深底白字 / 亮底黑字
        let onColor: NSColor
        /// app 图标(可能 nil)
        let icon: NSImage?
    }

    private var cache: [String: Entry] = [:]
    private let fallbackColor = NSColor(srgbRed: 0.16, green: 0.16, blue: 0.18, alpha: 1)
    private lazy var fallbackEntry = Entry(color: fallbackColor, onColor: Self.onColor(for: fallbackColor), icon: nil)
    private let persistenceKey = "appColorCache.v1"

    /// 启动时加载持久化的 bundleID → hex 映射，避免首次访问时算 dominantColor 卡顿
    private init() {
        if let stored = UserDefaults.standard.dictionary(forKey: persistenceKey) as? [String: UInt] {
            for (bundleID, hex) in stored {
                let c = NSColor(srgbHex: UInt32(hex))
                cache[bundleID] = Entry(color: c, onColor: Self.onColor(for: c), icon: nil)
            }
        }
    }

    private func persist(_ bundleID: String, color: NSColor) {
        guard let s = color.usingColorSpace(.sRGB) else { return }
        let r = UInt32(s.redComponent * 255) & 0xFF
        let g = UInt32(s.greenComponent * 255) & 0xFF
        let b = UInt32(s.blueComponent * 255) & 0xFF
        let hex = (r << 16) | (g << 8) | b
        var stored = (UserDefaults.standard.dictionary(forKey: persistenceKey) as? [String: UInt]) ?? [:]
        stored[bundleID] = UInt(hex)
        UserDefaults.standard.set(stored, forKey: persistenceKey)
    }

    // 已知 App 主色：从 Paste 6.5.2 实际数据库 ZAPPLICATIONENTITY.ZRAWCOLOR 解码出来的真实值。
    // 这些值是 Paste 自己算出来的，保留作为"事实校准"——这样我们的算法选错时也能给出和原版一致的色。
    // 解码格式：ARGB packed UInt32 → #RRGGBB
    private let verifiedPalette: [String: NSColor] = [
        "com.apple.Preview":          NSColor(srgbHex: 0x2B8DF3),
        "com.tencent.qq":             NSColor(srgbHex: 0xF92407),
        "com.googlecode.iterm2":      NSColor(srgbHex: 0x200221),
        "com.apple.TextEdit":         NSColor(srgbHex: 0x9C9C9C),
        "com.microsoft.VSCode":       NSColor(srgbHex: 0x0D76BD),
        "com.apple.finder":           NSColor(srgbHex: 0x22697E),
        "dev.warp.Warp-Stable":       NSColor(srgbHex: 0x7F7F7F),
        "com.apple.systempreferences":NSColor(srgbHex: 0x3B70BD),
        "com.electron.kontena-lens":  NSColor(srgbHex: 0x3266E7),
        "com.apple.shortcuts":        NSColor(srgbHex: 0xFFAEC4),
        "notion.id":                  NSColor(srgbHex: 0x000000),
        "com.apple.iWork.Keynote":    NSColor(srgbHex: 0x15A7E5),
        "com.google.antigravity":     NSColor(srgbHex: 0x42C8F7),
        "com.apple.ActivityMonitor":  NSColor(srgbHex: 0x000000),
        "dev.kiro.desktop":           NSColor(srgbHex: 0x8FFAB7),
        "com.microsoft.to-do-mac":    NSColor(srgbHex: 0x4869F1),
        "cn.xterminal.www":           NSColor(srgbHex: 0x023F71),
    ]

    func color(forBundleID bundleID: String?) -> NSColor {
        entry(forBundleID: bundleID).color
    }

    func icon(forBundleID bundleID: String?) -> NSImage? {
        entry(forBundleID: bundleID).icon
    }

    /// HUD 卡片头部文字颜色（缓存好,避免 body 内重算亮度）
    func onColor(forBundleID bundleID: String?) -> NSColor {
        entry(forBundleID: bundleID).onColor
    }

    /// 主入口:一次性把 color + onColor + icon 全部填好并落 cache。
    func entry(forBundleID bundleID: String?) -> Entry {
        guard let bundleID, !bundleID.isEmpty else { return fallbackEntry }
        if let cached = cache[bundleID], cached.icon != nil { return cached }
        // 之前 init 只恢复了 color,这里如果 icon 还没填充就走完整流程一次
        if let verified = verifiedPalette[bundleID] {
            let icon = lookupIcon(for: bundleID)
            let entry = Entry(color: verified, onColor: Self.onColor(for: verified), icon: icon)
            cache[bundleID] = entry
            persist(bundleID, color: verified)
            return entry
        }
        let icon = lookupIcon(for: bundleID)
        let color: NSColor
        if let cached = cache[bundleID] {
            color = cached.color
        } else {
            color = icon.flatMap(Self.dominantColor(of:)) ?? fallbackColor
        }
        let entry = Entry(color: color, onColor: Self.onColor(for: color), icon: icon)
        cache[bundleID] = entry
        persist(bundleID, color: color)
        return entry
    }

    /// 仅做"按 bundleID 找 NSImage"的工作,不算色。
    private func lookupIcon(for bundleID: String) -> NSImage? {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.icon
    }

    /// 根据底色算"上面应该用黑字还是白字"。用 sRGB 加权亮度。
    private static func onColor(for background: NSColor) -> NSColor {
        let ns = background.usingColorSpace(.sRGB) ?? .white
        let lum = 0.299 * ns.redComponent + 0.587 * ns.greenComponent + 0.114 * ns.blueComponent
        return lum > 0.6 ? NSColor(white: 0, alpha: 0.85) : .white
    }

    private static func dominantColor(of image: NSImage) -> NSColor? {
        let targetSize = NSSize(width: 32, height: 32)
        guard let tiff = image.tiffRepresentation,
              let src = NSBitmapImageRep(data: tiff) else { return nil }

        let resized = NSImage(size: targetSize)
        resized.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .high
        src.draw(in: NSRect(origin: .zero, size: targetSize),
                 from: .zero,
                 operation: .copy,
                 fraction: 1.0,
                 respectFlipped: false,
                 hints: nil)
        resized.unlockFocus()

        guard let tiff2 = resized.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff2) else { return nil }

        var buckets: [UInt32: (count: Int, r: CGFloat, g: CGFloat, b: CGFloat)] = [:]
        let w = rep.pixelsWide
        let h = rep.pixelsHigh

        for y in 0..<h {
            for x in 0..<w {
                guard let px = rep.colorAt(x: x, y: y) else { continue }
                let alpha = px.alphaComponent
                guard alpha > 0.5 else { continue }
                guard let s = px.usingColorSpace(.sRGB) else { continue }
                let r = s.redComponent
                let g = s.greenComponent
                let b = s.blueComponent
                let maxC = max(r, g, b)
                let minC = min(r, g, b)
                let sat = maxC == 0 ? 0 : (maxC - minC) / maxC
                let bri = maxC
                // 跳过近黑/近白/低饱和度（过滤背景）
                if bri < 0.18 || bri > 0.96 { continue }
                if sat < 0.18 { continue }
                let rb = UInt32(r * 7)
                let gb = UInt32(g * 7)
                let bb = UInt32(b * 7)
                let key = rb * 64 + gb * 8 + bb
                let prev = buckets[key] ?? (0, 0, 0, 0)
                buckets[key] = (prev.count + 1, prev.r + r, prev.g + g, prev.b + b)
            }
        }

        guard let best = buckets.max(by: { $0.value.count < $1.value.count }) else {
            return averageOpaqueColor(rep: rep)
        }
        let n = CGFloat(best.value.count)
        var r = best.value.r / n
        var g = best.value.g / n
        var b = best.value.b / n
        // 提升一点饱和度让色块更鲜明
        let h2 = NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
        var hue: CGFloat = 0, sat: CGFloat = 0, bri: CGFloat = 0, _a: CGFloat = 0
        h2.getHue(&hue, saturation: &sat, brightness: &bri, alpha: &_a)
        sat = min(1, sat * 1.15)
        bri = min(1, max(0.45, bri))
        let boosted = NSColor(hue: hue, saturation: sat, brightness: bri, alpha: 1)
        if let s = boosted.usingColorSpace(.sRGB) {
            r = s.redComponent; g = s.greenComponent; b = s.blueComponent
        }
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
    }

    private static func averageOpaqueColor(rep: NSBitmapImageRep) -> NSColor? {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, n: CGFloat = 0
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                guard let px = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                      px.alphaComponent > 0.5 else { continue }
                r += px.redComponent; g += px.greenComponent; b += px.blueComponent; n += 1
            }
        }
        guard n > 0 else { return nil }
        return NSColor(srgbRed: r / n, green: g / n, blue: b / n, alpha: 1)
    }
}

extension NSColor {
    /// 0xRRGGBB sRGB hex literal helper.
    convenience init(srgbHex hex: UInt32) {
        let r = CGFloat((hex >> 16) & 0xFF) / 255
        let g = CGFloat((hex >> 8) & 0xFF) / 255
        let b = CGFloat(hex & 0xFF) / 255
        self.init(srgbRed: r, green: g, blue: b, alpha: 1)
    }
}
