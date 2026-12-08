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

    private final class CacheRecord {
        let entry: Entry
        /// 是否已完成本进程内的图标/主色解析（包括负结果：已卸载 app 查不到图标也记为 true，避免每次 render 重复触发）
        let iconResolved: Bool

        init(entry: Entry, iconResolved: Bool) {
            self.entry = entry
            self.iconResolved = iconResolved
        }
    }

    private struct EnrichmentResult: @unchecked Sendable {
        let icon: NSImage?
        let computedColor: NSColor?
    }

    private let cache: NSCache<NSString, CacheRecord> = {
        let c = NSCache<NSString, CacheRecord>()
        c.countLimit = 256
        return c
    }()
    private var inflight: Set<String> = []
    private let fallbackColor = NSColor(srgbRed: 0.16, green: 0.16, blue: 0.18, alpha: 1)
    private lazy var fallbackEntry = Entry(color: fallbackColor, onColor: Self.onColor(for: fallbackColor), icon: nil)
    private let persistenceKey = "appColorCache.v1"

    /// 启动时加载持久化的 bundleID → hex 映射，避免首次访问时算 dominantColor 卡顿
    private init() {
        if let stored = UserDefaults.standard.dictionary(forKey: persistenceKey) as? [String: UInt] {
            for (bundleID, hex) in stored {
                let c = NSColor(srgbHex: UInt32(hex))
                let entry = Entry(color: c, onColor: Self.onColor(for: c), icon: nil)
                cache.setObject(CacheRecord(entry: entry, iconResolved: false), forKey: bundleID as NSString)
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

    func onColor(forBundleID bundleID: String?) -> NSColor {
        entry(forBundleID: bundleID).onColor
    }

    /// 主入口：有缓存立刻返回；缺 icon / 未知 app 时异步补齐，不堵 HUD 首帧。
    func entry(forBundleID bundleID: String?) -> Entry {
        guard let bundleID, !bundleID.isEmpty else { return fallbackEntry }
        let key = bundleID as NSString
        if let cached = cache.object(forKey: key) {
            if cached.iconResolved {
                return cached.entry
            }
            scheduleEnrichment(bundleID: bundleID, knownColor: cached.entry.color)
            return cached.entry
        }
        if let verified = verifiedPalette[bundleID] {
            let entry = Entry(color: verified, onColor: Self.onColor(for: verified), icon: nil)
            cache.setObject(CacheRecord(entry: entry, iconResolved: false), forKey: key)
            persist(bundleID, color: verified)
            scheduleEnrichment(bundleID: bundleID, knownColor: verified)
            return entry
        }
        // 未知 app：先给 fallback，后台算 dominantColor + icon
        scheduleEnrichment(bundleID: bundleID, knownColor: nil)
        return fallbackEntry
    }

    private func scheduleEnrichment(bundleID: String, knownColor: NSColor?) {
        guard !inflight.contains(bundleID) else { return }
        if let cached = cache.object(forKey: bundleID as NSString), cached.iconResolved { return }
        inflight.insert(bundleID)

        let needsColor = (knownColor == nil)
        Task { @MainActor [weak self] in
            let result = await Task.detached(priority: .utility) {
                let icon = Self.lookupIcon(for: bundleID)
                let computedColor = needsColor ? icon.flatMap(Self.dominantColor(of:)) : nil
                return EnrichmentResult(icon: icon, computedColor: computedColor)
            }.value

            guard let self else { return }
            let color = knownColor ?? result.computedColor ?? self.fallbackColor
            let entry = Entry(color: color, onColor: Self.onColor(for: color), icon: result.icon)
            self.cache.setObject(CacheRecord(entry: entry, iconResolved: true), forKey: bundleID as NSString)
            if knownColor != nil || result.computedColor != nil {
                self.persist(bundleID, color: color)
            }
            self.inflight.remove(bundleID)
        }
    }

    nonisolated private static func lookupIcon(for bundleID: String) -> NSImage? {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.icon
    }

    private static func onColor(for background: NSColor) -> NSColor {
        let ns = background.usingColorSpace(.sRGB) ?? .white
        let lum = 0.299 * ns.redComponent + 0.587 * ns.greenComponent + 0.114 * ns.blueComponent
        return lum > 0.6 ? NSColor(white: 0, alpha: 0.85) : .white
    }

    nonisolated private static func dominantColor(of image: NSImage) -> NSColor? {
        var proposedRect = NSRect(x: 0, y: 0, width: 32, height: 32)
        guard let cgImage = image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) else {
            return nil
        }

        let width = 32
        let height = 32
        let bytesPerPixel = 4
        let bytesPerRow = width * bytesPerPixel
        var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: &pixels,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              ) else {
            return nil
        }

        context.interpolationQuality = .high
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        var buckets: [UInt32: (count: Int, r: CGFloat, g: CGFloat, b: CGFloat)] = [:]
        var avgR: CGFloat = 0
        var avgG: CGFloat = 0
        var avgB: CGFloat = 0
        var avgCount: CGFloat = 0

        for offset in stride(from: 0, to: pixels.count, by: bytesPerPixel) {
            let aByte = pixels[offset + 3]
            guard aByte > 127 else { continue }
            let alphaF = CGFloat(aByte)
            // premultipliedLast → 还原非预乘 sRGB 分量
            let r = min(1, CGFloat(pixels[offset]) / alphaF)
            let g = min(1, CGFloat(pixels[offset + 1]) / alphaF)
            let b = min(1, CGFloat(pixels[offset + 2]) / alphaF)

            avgR += r
            avgG += g
            avgB += b
            avgCount += 1

            let maxC = max(r, g, b)
            let minC = min(r, g, b)
            let sat = maxC == 0 ? 0 : (maxC - minC) / maxC
            let bri = maxC
            if bri < 0.18 || bri > 0.96 { continue }
            if sat < 0.18 { continue }
            let rb = UInt32(r * 7)
            let gb = UInt32(g * 7)
            let bb = UInt32(b * 7)
            let key = rb * 64 + gb * 8 + bb
            let prev = buckets[key] ?? (0, 0, 0, 0)
            buckets[key] = (prev.count + 1, prev.r + r, prev.g + g, prev.b + b)
        }

        guard let best = buckets.max(by: { $0.value.count < $1.value.count }) else {
            guard avgCount > 0 else { return nil }
            return NSColor(srgbRed: avgR / avgCount, green: avgG / avgCount, blue: avgB / avgCount, alpha: 1)
        }
        let n = CGFloat(best.value.count)
        var r = best.value.r / n
        var g = best.value.g / n
        var b = best.value.b / n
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
