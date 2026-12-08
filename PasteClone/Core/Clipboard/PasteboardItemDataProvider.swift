import AppKit
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers

/// Snapshot of everything needed to lazily write a clip to the pasteboard.
/// Captured up-front so paste still works after HUD dismiss or store refresh.
struct PastePayload: Sendable {
    let id: UUID
    let preview: String
    let plainText: String?
    let webURLString: String?
    let colorHex: String?
    let fileBookmarks: [Data]
    let rawUTITypes: [String]
    let thumbnailHash: String?
    let imageFullHash: String?
    let rtfHash: String?
    let htmlHash: String?
    let rawItemsHash: String?
    let blobs: CASBlobStore
    // Optional in-memory overrides for unit tests without disk CAS
    let inlineImageData: Data?
    let inlineRTFData: Data?
    let inlineHTMLData: Data?
    let inlineRawItemsData: Data?

    init(_ item: ClipboardItem, blobs: CASBlobStore = LocalStore.shared.blobs) {
        self.id = item.id
        self.preview = item.preview
        self.plainText = item.plainText
        self.webURLString = item.webURLString
        self.colorHex = item.colorHex
        self.fileBookmarks = item.fileBookmarks
        self.rawUTITypes = item.rawUTITypes
        self.thumbnailHash = item.thumbnailHash
        self.imageFullHash = item.imageFullHash
        self.rtfHash = item.rtfHash
        self.htmlHash = item.htmlHash
        self.rawItemsHash = item.rawItemsHash
        self.blobs = blobs
        self.inlineImageData = nil
        self.inlineRTFData = nil
        self.inlineHTMLData = nil
        self.inlineRawItemsData = nil
    }

    init(
        id: UUID = UUID(),
        preview: String,
        plainText: String? = nil,
        webURLString: String? = nil,
        colorHex: String? = nil,
        fileBookmarks: [Data] = [],
        rawUTITypes: [String] = [],
        thumbnailHash: String? = nil,
        imageFullHash: String? = nil,
        rtfHash: String? = nil,
        htmlHash: String? = nil,
        rawItemsHash: String? = nil,
        blobs: CASBlobStore = LocalStore.shared.blobs,
        inlineImageData: Data? = nil,
        inlineRTFData: Data? = nil,
        inlineHTMLData: Data? = nil,
        inlineRawItemsData: Data? = nil
    ) {
        self.id = id
        self.preview = preview
        self.plainText = plainText
        self.webURLString = webURLString
        self.colorHex = colorHex
        self.fileBookmarks = fileBookmarks
        self.rawUTITypes = rawUTITypes
        self.thumbnailHash = thumbnailHash
        self.imageFullHash = imageFullHash
        self.rtfHash = rtfHash
        self.htmlHash = htmlHash
        self.rawItemsHash = rawItemsHash
        self.blobs = blobs
        self.inlineImageData = inlineImageData
        self.inlineRTFData = inlineRTFData
        self.inlineHTMLData = inlineHTMLData
        self.inlineRawItemsData = inlineRawItemsData
    }
}

/// Lazy `NSPasteboardItemDataProvider` backed by `CASBlobStore` (or inline test data).
/// Synchronized via `OSAllocatedUnfairLock` so ObjC delegate callbacks execute safely
/// without `@MainActor` isolation or eager blob reads on `writeObjects`.
final class PasteboardItemDataProvider: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    private struct State: Sendable {
        var providedTypes: [NSPasteboard.PasteboardType] = []
        var onDataProvided: (@Sendable (NSPasteboard.PasteboardType) -> Void)?
        var onFinished: (@Sendable () -> Void)?
        var rawItemsLoaded: Bool = false
        var cachedRawDict: [String: Data]?
    }

    let payload: PastePayload
    let asPlainText: Bool
    let fileURL: URL?
    let declaredTypes: [NSPasteboard.PasteboardType]

    private let state = OSAllocatedUnfairLock(initialState: State())

    var providedTypes: [NSPasteboard.PasteboardType] {
        state.withLock { $0.providedTypes }
    }

    var onDataProvided: (@Sendable (NSPasteboard.PasteboardType) -> Void)? {
        get { state.withLock { $0.onDataProvided } }
        set { state.withLock { $0.onDataProvided = newValue } }
    }

    var onFinished: (@Sendable () -> Void)? {
        get { state.withLock { $0.onFinished } }
        set { state.withLock { $0.onFinished = newValue } }
    }

    init(payload: PastePayload, asPlainText: Bool = false, fileURL: URL? = nil) {
        self.payload = payload
        self.asPlainText = asPlainText
        self.fileURL = fileURL
        self.declaredTypes = Self.computeDeclaredTypes(
            payload: payload,
            asPlainText: asPlainText,
            fileURL: fileURL
        )
        super.init()
    }

    nonisolated func pasteboard(
        _ pasteboard: NSPasteboard?,
        item: NSPasteboardItem,
        provideDataForType type: NSPasteboard.PasteboardType
    ) {
        let data = resolveData(for: type)
        if let data {
            item.setData(data, forType: type)
        }
        let callback = state.withLock { s -> (@Sendable (NSPasteboard.PasteboardType) -> Void)? in
            if data != nil {
                s.providedTypes.append(type)
            }
            return s.onDataProvided
        }
        if data != nil {
            callback?(type)
        }
    }

    nonisolated func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {
        let callback = state.withLock { s -> (@Sendable () -> Void)? in
            s.cachedRawDict = nil
            s.rawItemsLoaded = false
            return s.onFinished
        }
        callback?()
    }

    // MARK: - Type Declaration (Zero CAS I/O)

    private static func computeDeclaredTypes(
        payload: PastePayload,
        asPlainText: Bool,
        fileURL: URL?
    ) -> [NSPasteboard.PasteboardType] {
        if fileURL != nil {
            return [.fileURL]
        }
        if asPlainText {
            return [.string]
        }

        var types: [NSPasteboard.PasteboardType] = []
        var seen = Set<NSPasteboard.PasteboardType>()
        func appendUnique(_ type: NSPasteboard.PasteboardType) {
            if seen.insert(type).inserted {
                types.append(type)
            }
        }

        let hasRawArchive = !payload.rawUTITypes.isEmpty
            && (payload.rawItemsHash != nil || payload.inlineRawItemsData != nil)
        let hasImage = payload.inlineImageData != nil
            || payload.imageFullHash != nil
            || payload.thumbnailHash != nil

        if hasRawArchive {
            for rawUTI in payload.rawUTITypes {
                appendUnique(NSPasteboard.PasteboardType(rawUTI))
            }
            if hasImage && seen.contains(.png) && !seen.contains(.tiff) {
                appendUnique(.tiff)
            }
            return types
        }

        if hasImage {
            appendUnique(.png)
            appendUnique(.tiff)
        }
        if !payload.fileBookmarks.isEmpty {
            appendUnique(.fileURL)
        }
        if payload.inlineRTFData != nil || payload.rtfHash != nil {
            if payload.rawUTITypes.contains(NSPasteboard.PasteboardType.rtfd.rawValue) {
                appendUnique(.rtfd)
            } else {
                appendUnique(.rtf)
            }
        }
        if payload.inlineHTMLData != nil || payload.htmlHash != nil {
            appendUnique(.html)
        }
        if payload.webURLString != nil {
            appendUnique(.URL)
            appendUnique(.string)
        }
        if payload.colorHex != nil {
            appendUnique(.color)
            appendUnique(.string)
        }
        if payload.plainText != nil || types.isEmpty {
            appendUnique(.string)
        }
        return types
    }

    // MARK: - On-Demand Materialization

    private func cachedRawDict() -> [String: Data]? {
        let already = state.withLock { s -> (loaded: Bool, dict: [String: Data]?) in
            (s.rawItemsLoaded, s.cachedRawDict)
        }
        if already.loaded {
            return already.dict
        }

        let rawData = payload.inlineRawItemsData ?? payload.rawItemsHash.flatMap { payload.blobs.get($0) }
        let parsed: [String: Data]? = rawData.flatMap { data in
            guard let plist = try? PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: nil
            ) else {
                return nil
            }
            if let array = plist as? [[String: Data]] {
                return array.first
            }
            return plist as? [String: Data]
        }

        return state.withLock { s in
            if !s.rawItemsLoaded {
                s.rawItemsLoaded = true
                s.cachedRawDict = parsed
            }
            return s.cachedRawDict
        }
    }

    private func resolveData(for type: NSPasteboard.PasteboardType) -> Data? {
        if let fileURL {
            if type == .fileURL {
                return fileURL.dataRepresentation
            }
            return nil
        }

        if asPlainText {
            if type == .string || type == NSPasteboard.PasteboardType("NSStringPboardType") {
                let text = payload.plainText ?? payload.webURLString ?? payload.colorHex ?? payload.preview
                return Data(text.utf8)
            }
            return nil
        }

        if payload.inlineRawItemsData != nil || payload.rawItemsHash != nil,
           let rawDict = cachedRawDict(),
           let rawEntry = rawDict[type.rawValue] {
            return rawEntry
        }

        switch type {
        case .png:
            return loadImageData(targetType: .png)
        case .tiff:
            return loadImageData(targetType: .tiff)
        case .rtf:
            guard let rtf = payload.inlineRTFData ?? payload.rtfHash.flatMap({ payload.blobs.get($0) }) else {
                return nil
            }
            return PasteboardReader.isRTFDData(rtf) ? nil : rtf
        case .rtfd:
            guard let rtfd = payload.inlineRTFData ?? payload.rtfHash.flatMap({ payload.blobs.get($0) }) else {
                return nil
            }
            return PasteboardReader.isRTFDData(rtfd) ? rtfd : nil
        case .html:
            return payload.inlineHTMLData ?? payload.htmlHash.flatMap { payload.blobs.get($0) }
        case .URL:
            return payload.webURLString.map { Data($0.utf8) }
        case .fileURL:
            guard let bookmark = payload.fileBookmarks.first,
                  let resolved = BookmarkResolver.resolve(bookmark) else {
                return nil
            }
            return resolved.dataRepresentation
        case .color:
            guard let hex = payload.colorHex, let color = Self.color(fromHex: hex) else {
                return nil
            }
            return try? NSKeyedArchiver.archivedData(withRootObject: color, requiringSecureCoding: true)
        case .string:
            if let plainText = payload.plainText {
                return Data(plainText.utf8)
            }
            if let urlString = payload.webURLString {
                return Data(urlString.utf8)
            }
            if let hex = payload.colorHex {
                return Data(hex.utf8)
            }
            return Data(payload.preview.utf8)
        default:
            return nil
        }
    }

    private func loadImageData(targetType: UTType) -> Data? {
        guard let sourceData = payload.inlineImageData
            ?? payload.imageFullHash.flatMap({ payload.blobs.get($0) })
            ?? payload.thumbnailHash.flatMap({ payload.blobs.get($0) }) else {
            return nil
        }
        guard let src = CGImageSourceCreateWithData(sourceData as CFData, nil) else {
            return nil
        }
        if let uti = CGImageSourceGetType(src) as String?,
           UTType(uti)?.conforms(to: targetType) == true {
            return sourceData
        }
        guard let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return nil
        }
        let buffer = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(buffer, targetType.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            return nil
        }
        return buffer as Data
    }

    private static func color(fromHex hex: String) -> NSColor? {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6 || cleaned.count == 8,
              let value = UInt64(cleaned, radix: 16) else {
            return nil
        }
        if cleaned.count == 6 {
            let r = CGFloat((value >> 16) & 0xFF) / 255.0
            let g = CGFloat((value >> 8) & 0xFF) / 255.0
            let b = CGFloat(value & 0xFF) / 255.0
            return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
        } else {
            let r = CGFloat((value >> 24) & 0xFF) / 255.0
            let g = CGFloat((value >> 16) & 0xFF) / 255.0
            let b = CGFloat((value >> 8) & 0xFF) / 255.0
            let a = CGFloat(value & 0xFF) / 255.0
            return NSColor(srgbRed: r, green: g, blue: b, alpha: a)
        }
    }
}
