import AppKit
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

protocol PasteboardReading: AnyObject {
    /// 主线程：只做 pasteboard 拷贝，不做缩略图 / OCR / 重序列化。
    func captureDraft(from pasteboard: NSPasteboard, hints: PasteboardHints) -> PasteboardDraft?
}

extension PasteboardReading {
    func captureDraft(from pasteboard: NSPasteboard) -> PasteboardDraft? {
        captureDraft(from: pasteboard, hints: PasteboardHints(pasteboard: pasteboard))
    }
}

/// 主线程从 NSPasteboard 抠出来的原始字节；可安全丢到后台做重活。
struct PasteboardDraft: Sendable {
    let capturedAt: Date
    let sourceBundleID: String?
    let sourceAppName: String?
    let kinds: Set<ClipboardKind>
    let plainText: String?
    let rtfData: Data?
    let htmlData: Data?
    /// 剪贴板原始 TIFF/PNG（尚未转码）
    let rawImageData: Data?
    let fileURLs: [URL]
    let webURL: URL?
    let colorHex: String?
    let rawPasteboardItems: [[String: Data]]
    /// 捕获瞬间的屏幕 scale，后台缩略图用（避免碰 NSScreen）
    let screenScale: CGFloat
}

final class PasteboardReader: PasteboardReading {
    func captureDraft(from pasteboard: NSPasteboard, hints: PasteboardHints) -> PasteboardDraft? {
        guard pasteboard.pasteboardItems?.isEmpty == false else { return nil }

        var kinds: Set<ClipboardKind> = []
        var plainText: String?
        var rtfData: Data?
        var htmlData: Data?
        var rawImageData: Data?
        var fileURLs: [URL] = []
        var webURL: URL?
        var colorHex: String?

        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            fileURLs = urls
            kinds.insert(.file)
        }

        if let imageBytes = pasteboard.data(forType: .tiff) ?? pasteboard.data(forType: .png) {
            rawImageData = imageBytes
            kinds.insert(.image)
        }

        if let rtfd = pasteboard.data(forType: .rtfd) {
            rtfData = rtfd
            kinds.insert(.richText)
        } else if let rtf = pasteboard.data(forType: .rtf) {
            rtfData = rtf
            kinds.insert(.richText)
        }

        if let html = pasteboard.data(forType: .html) {
            htmlData = html
            kinds.insert(.html)
        }

        if let urlString = pasteboard.string(forType: .URL),
           let url = URL(string: urlString),
           url.scheme?.hasPrefix("http") == true {
            webURL = url
            kinds.insert(.link)
        } else if let str = pasteboard.string(forType: .string),
                  let detected = Self.detectURL(in: str) {
            webURL = detected
            kinds.insert(.link)
        }

        if let str = pasteboard.string(forType: .string), !str.isEmpty {
            plainText = str
            if kinds.isEmpty {
                kinds.insert(.text)
            } else if !kinds.contains(.image) && !kinds.contains(.file) && !kinds.contains(.color) {
                kinds.insert(.text)
            }
        }

        if let color = NSColor(from: pasteboard) {
            colorHex = color.usingColorSpace(.sRGB).map { Self.hexString(from: $0) }
            kinds.insert(.color)
        }

        guard !kinds.isEmpty else { return nil }

        let declaredBundleID = hints.declaredSourceBundleID
        let frontmost = NSWorkspace.shared.frontmostApplication
        let sourceBundleID: String?
        let sourceAppName: String?
        if let declared = declaredBundleID, !declared.isEmpty {
            sourceBundleID = declared
            sourceAppName = NSWorkspace.shared.urlForApplication(withBundleIdentifier: declared)
                .flatMap { Bundle(url: $0)?.localizedInfoDictionary?["CFBundleDisplayName"] as? String
                    ?? Bundle(url: $0)?.infoDictionary?["CFBundleName"] as? String }
                ?? frontmost?.localizedName
        } else {
            sourceBundleID = frontmost?.bundleIdentifier
            sourceAppName = frontmost?.localizedName
        }

        // 主线程只浅拷贝各 UTI 的 Data；大图的 plist 打包放到后台。
        let rawItems = Self.copyRawItems(pasteboard.pasteboardItems ?? [])

        return PasteboardDraft(
            capturedAt: .now,
            sourceBundleID: sourceBundleID,
            sourceAppName: sourceAppName,
            kinds: kinds,
            plainText: plainText,
            rtfData: rtfData,
            htmlData: htmlData,
            rawImageData: rawImageData,
            fileURLs: fileURLs,
            webURL: webURL,
            colorHex: colorHex,
            rawPasteboardItems: rawItems,
            screenScale: NSScreen.main?.backingScaleFactor ?? 2.0
        )
    }

    /// 后台：转码 / 缩略图 / 尺寸 / hash / 序列化。不含 OCR（OCR 另开任务）。
    static func enrich(_ draft: PasteboardDraft) -> PasteboardSnapshot {
        var imageData: Data?
        var imageFullData: Data?
        var imagePixelWidth = 0
        var imagePixelHeight = 0

        if let raw = draft.rawImageData {
            if let png = Self.pngData(from: raw) {
                imageFullData = png
                imageData = ThumbnailGenerator.makeThumbnail(from: png, scale: draft.screenScale) ?? Self.downscaleIfNeeded(png)
                if let dims = Self.imageDimensions(from: png) {
                    imagePixelWidth = dims.width
                    imagePixelHeight = dims.height
                }
            } else {
                // 无法转 PNG 时仍保留原字节，避免丢图
                imageFullData = raw
                imageData = ThumbnailGenerator.makeThumbnail(from: raw, scale: draft.screenScale) ?? raw
                if let dims = Self.imageDimensions(from: raw) {
                    imagePixelWidth = dims.width
                    imagePixelHeight = dims.height
                }
            }
        }

        let hash = contentHash(
            plainText: draft.plainText,
            rtfData: draft.rtfData,
            htmlData: draft.htmlData,
            imageFullData: imageFullData,
            fileURLs: draft.fileURLs,
            webURL: draft.webURL,
            colorHex: draft.colorHex
        )

        // 超大剪贴板跳过整树序列化，避免主存翻倍；粘贴仍可用 typed 字段回写。
        let rawSerialized: Data?
        let rawBytes = draft.rawPasteboardItems.reduce(0) { $0 + $1.values.reduce(0) { $0 + $1.count } }
        if rawBytes <= 8 * 1024 * 1024 {
            rawSerialized = try? PropertyListSerialization.data(
                fromPropertyList: draft.rawPasteboardItems,
                format: .binary,
                options: 0
            )
        } else {
            rawSerialized = nil
        }

        return PasteboardSnapshot(
            capturedAt: draft.capturedAt,
            sourceBundleID: draft.sourceBundleID,
            sourceAppName: draft.sourceAppName,
            kinds: draft.kinds,
            plainText: draft.plainText,
            rtfData: draft.rtfData,
            htmlData: draft.htmlData,
            imageData: imageData,
            imageFullData: imageFullData,
            imageText: nil,
            imagePixelWidth: imagePixelWidth,
            imagePixelHeight: imagePixelHeight,
            fileURLs: draft.fileURLs,
            webURL: draft.webURL,
            colorHex: draft.colorHex,
            contentHash: hash,
            rawPasteboardItems: rawSerialized
        )
    }

    /// 后台 OCR；失败返回 nil。
    static func recognizeText(in imageData: Data) -> String? {
        guard let src = CGImageSourceCreateWithData(imageData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(src, 0, [
                  kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else {
            return nil
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.02

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
            let text = request.results?
                .compactMap { $0.topCandidates(1).first?.string }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return text?.isEmpty == false ? text : nil
        } catch {
            return nil
        }
    }

    static func deserializeRawItems(_ data: Data) -> [NSPasteboardItem] {
        guard let raw = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let array = raw as? [[String: Data]] else { return [] }
        return array.map { dict in
            let item = NSPasteboardItem()
            for (typeRaw, payload) in dict {
                item.setData(payload, forType: NSPasteboard.PasteboardType(typeRaw))
            }
            return item
        }
    }

    private static func copyRawItems(_ items: [NSPasteboardItem]) -> [[String: Data]] {
        items.compactMap { item -> [String: Data]? in
            var dict: [String: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    dict[type.rawValue] = data
                }
            }
            return dict.isEmpty ? nil : dict
        }
    }

    private static func pngData(from raw: Data) -> Data? {
        if let src = CGImageSourceCreateWithData(raw as CFData, nil),
           let uti = CGImageSourceGetType(src) as String?,
           UTType(uti)?.conforms(to: .png) == true {
            return raw
        }
        guard let rep = NSBitmapImageRep(data: raw) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    private static func downscaleIfNeeded(_ png: Data, maxBytes: Int = 256 * 1024) -> Data {
        guard png.count > maxBytes else { return png }
        return ThumbnailGenerator.makeThumbnail(from: png) ?? png
    }

    static func imageDimensions(from data: Data) -> (width: Int, height: Int)? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (w, h)
    }

    private static func detectURL(in text: String) -> URL? {
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = detector?.firstMatch(in: text, options: [], range: range),
              match.range == range else { return nil }
        return match.url
    }

    private static func hexString(from color: NSColor) -> String {
        let r = Int((color.redComponent * 255).rounded())
        let g = Int((color.greenComponent * 255).rounded())
        let b = Int((color.blueComponent * 255).rounded())
        return String(format: "#%02X%02X%02X", r, g, b)
    }

    static func contentHash(
        plainText: String?,
        rtfData: Data?,
        htmlData: Data?,
        imageFullData: Data?,
        fileURLs: [URL],
        webURL: URL?,
        colorHex: String?
    ) -> String {
        var hasher = SHA256()
        if let plainText { hasher.update(data: Data("T:\(plainText)".utf8)) }
        if let rtfData { hasher.update(data: rtfData) }
        if let htmlData { hasher.update(data: htmlData) }
        if let imageFullData { hasher.update(data: imageFullData) }
        for url in fileURLs { hasher.update(data: Data("F:\(url.path)".utf8)) }
        if let webURL { hasher.update(data: Data("U:\(webURL.absoluteString)".utf8)) }
        if let colorHex { hasher.update(data: Data("C:\(colorHex)".utf8)) }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
