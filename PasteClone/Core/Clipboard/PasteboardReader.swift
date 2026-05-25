import AppKit
import CryptoKit
import Foundation
import UniformTypeIdentifiers
import Vision

protocol PasteboardReading: AnyObject {
    func snapshot(from pasteboard: NSPasteboard, hints: PasteboardHints) -> PasteboardSnapshot?
}

extension PasteboardReading {
    func snapshot(from pasteboard: NSPasteboard) -> PasteboardSnapshot? {
        snapshot(from: pasteboard, hints: PasteboardHints(pasteboard: pasteboard))
    }
}

final class PasteboardReader: PasteboardReading {
    private let thumbnailMaxBytes = 256 * 1024

    func snapshot(from pasteboard: NSPasteboard, hints: PasteboardHints) -> PasteboardSnapshot? {
        guard pasteboard.pasteboardItems?.isEmpty == false else { return nil }

        var kinds: Set<ClipboardKind> = []
        var plainText: String?
        var rtfData: Data?
        var htmlData: Data?
        var imageData: Data?
        var imageFullData: Data?
        var imageText: String?
        var fileURLs: [URL] = []
        var webURL: URL?
        var colorHex: String?

        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            fileURLs = urls
            kinds.insert(.file)
        }

        if let tiff = pasteboard.data(forType: .tiff) ?? pasteboard.data(forType: .png) {
            if let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:]) {
                imageFullData = png
                imageData = makeThumbnail(from: png) ?? png
                imageText = recognizeText(in: png)
                kinds.insert(.image)
            }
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
                  let detected = detectURL(in: str) {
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
            colorHex = color.usingColorSpace(.sRGB).map { hexString(from: $0) }
            kinds.insert(.color)
        }

        guard !kinds.isEmpty else { return nil }

        // Prefer declared source from nspasteboard.com protocol if present.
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

        let hash = Self.contentHash(
            plainText: plainText,
            rtfData: rtfData,
            htmlData: htmlData,
            imageFullData: imageFullData,
            fileURLs: fileURLs,
            webURL: webURL,
            colorHex: colorHex
        )

        let rawData = Self.serializeRawItems(pasteboard.pasteboardItems ?? [])

        return PasteboardSnapshot(
            capturedAt: .now,
            sourceBundleID: sourceBundleID,
            sourceAppName: sourceAppName,
            kinds: kinds,
            plainText: plainText,
            rtfData: rtfData,
            htmlData: htmlData,
            imageData: imageData,
            imageFullData: imageFullData,
            imageText: imageText,
            fileURLs: fileURLs,
            webURL: webURL,
            colorHex: colorHex,
            contentHash: hash,
            rawPasteboardItems: rawData
        )
    }

    /// Serialise the entire `[NSPasteboardItem]` tree (all UTIs) to a binary plist.
    /// Mirrors Paste 6.5.2's `ZRAWPASTEBOARDITEMS` so paste-back is lossless
    /// even for unknown / custom UTIs.
    static func serializeRawItems(_ items: [NSPasteboardItem]) -> Data? {
        guard !items.isEmpty else { return nil }
        var serialized: [[String: Data]] = []
        for item in items {
            var dict: [String: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    dict[type.rawValue] = data
                }
            }
            if !dict.isEmpty {
                serialized.append(dict)
            }
        }
        return try? PropertyListSerialization.data(fromPropertyList: serialized, format: .binary, options: 0)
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

    private func makeThumbnail(from png: Data) -> Data? {
        guard png.count > thumbnailMaxBytes,
              let image = NSImage(data: png) else { return png.count <= thumbnailMaxBytes ? png : nil }
        let targetSize = NSSize(width: 512, height: 512)
        let scale = min(targetSize.width / image.size.width, targetSize.height / image.size.height, 1)
        let newSize = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        let thumb = NSImage(size: newSize)
        thumb.lockFocus()
        image.draw(in: NSRect(origin: .zero, size: newSize))
        thumb.unlockFocus()
        guard let tiff = thumb.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [.compressionFactor: 0.8])
    }

    private func recognizeText(in png: Data) -> String? {
        guard let image = NSImage(data: png),
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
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

    private func detectURL(in text: String) -> URL? {
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = detector?.firstMatch(in: text, options: [], range: range),
              match.range == range else { return nil }
        return match.url
    }

    private func hexString(from color: NSColor) -> String {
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
