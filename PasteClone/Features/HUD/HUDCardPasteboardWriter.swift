import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Pasteboard writer for dragging HUD cards to external apps (Finder, Figma, WeChat, Terminal)
/// AND onto internal Pinboard chips (`com.research.pasteclone.item-id`) without polluting `.string`.
final class HUDCardPasteboardWriter: NSObject, NSPasteboardWriting {
    static let internalItemType = NSPasteboard.PasteboardType("com.research.pasteclone.item-id")
    static let internalItemUTType: UTType = UTType("com.research.pasteclone.item-id") ?? UTType(exportedAs: "com.research.pasteclone.item-id")
    static let pinboardDragType = NSPasteboard.PasteboardType("com.research.pasteclone.pinboard-id")
    static let pinboardDragUTType: UTType = UTType("com.research.pasteclone.pinboard-id") ?? UTType(exportedAs: "com.research.pasteclone.pinboard-id")

    private let item: ClipboardItem
    private let blobs: CASBlobStore
    private lazy var resolvedFileURL: URL? = {
        guard !item.fileBookmarks.isEmpty else { return nil }
        return BookmarkResolver.resolve(item.fileBookmarks).first
    }()

    static func writer(for item: ClipboardItem, blobs: CASBlobStore = LocalStore.shared.blobs) -> any NSPasteboardWriting {
        if item.primaryKind == .image && (item.imageFullHash != nil || item.thumbnailHash != nil) {
            return HUDImageFilePromiseWriter(item: item, blobs: blobs)
        }
        return HUDCardPasteboardWriter(item: item, blobs: blobs)
    }

    static func decodeItemID(from data: Data) -> UUID? {
        guard let str = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) else {
            return nil
        }
        return UUID(uuidString: str)
    }

    init(item: ClipboardItem, blobs: CASBlobStore = LocalStore.shared.blobs) {
        self.item = item
        self.blobs = blobs
        super.init()
    }

    func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        var types: [NSPasteboard.PasteboardType] = [Self.internalItemType]

        switch item.primaryKind {
        case .file:
            if let fileURL = resolvedFileURL {
                for t in (fileURL as NSURL).writableTypes(for: pasteboard) where !types.contains(t) {
                    types.append(t)
                }
            } else {
                types.append(.string)
            }
        case .link:
            types.append(contentsOf: [.URL, .string])
        case .richText, .html:
            if let rtfHash = item.rtfHash, let rtfData = blobs.get(rtfHash) {
                types.append(PasteboardReader.isRTFDData(rtfData) ? .rtfd : .rtf)
            }
            if item.htmlHash != nil {
                types.append(.html)
            }
            types.append(.string)
        case .color:
            types.append(contentsOf: [.color, .string])
        case .image:
            types.append(.png)
        case .text:
            types.append(.string)
        }

        return types
    }

    func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        if type == Self.internalItemType {
            return Data(item.id.uuidString.utf8)
        }

        switch item.primaryKind {
        case .file:
            if let fileURL = resolvedFileURL {
                return (fileURL as NSURL).pasteboardPropertyList(forType: type)
            }
            if type == .string {
                return item.fileNames.isEmpty ? item.preview : item.fileNames.joined(separator: "\n")
            }
            return nil

        case .link:
            let urlString = item.webURLString ?? item.plainText ?? item.preview
            if type == .URL || type == .string {
                return urlString
            }
            return nil

        case .richText, .html:
            if type == .rtfd || type == .rtf, let rtfHash = item.rtfHash {
                return blobs.get(rtfHash)
            }
            if type == .html, let htmlHash = item.htmlHash {
                return blobs.get(htmlHash)
            }
            if type == .string {
                return item.plainText ?? item.preview
            }
            return nil

        case .color:
            if type == .color, let hex = item.colorHex, let color = NSColor(hex: hex) {
                return color.pasteboardPropertyList(forType: .color)
            }
            if type == .string {
                return item.colorHex ?? item.preview
            }
            return nil

        case .image:
            if type == .png {
                return Self.loadPNGData(for: item, blobs: blobs)
            }
            return nil

        case .text:
            if type == .string {
                return item.plainText ?? item.preview
            }
            return nil
        }
    }

    fileprivate static func loadPNGData(for item: ClipboardItem, blobs: CASBlobStore) -> Data? {
        if let fullHash = item.imageFullHash, let data = blobs.get(fullHash) {
            return ensurePNG(data) ?? data
        }
        if let thumbHash = item.thumbnailHash, let data = blobs.get(thumbHash) {
            return ensurePNG(data) ?? data
        }
        return nil
    }

    private static func ensurePNG(_ data: Data) -> Data? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        if let uti = CGImageSourceGetType(src) as String?,
           UTType(uti)?.conforms(to: .png) == true {
            return data
        }
        guard let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutable, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutable as Data
    }
}

/// File-promise + PNG + internal item-id pasteboard writer for `.image` cards.
final class HUDImageFilePromiseWriter: NSFilePromiseProvider {
    private var item: ClipboardItem?
    private var blobs: CASBlobStore?
    private var promiseDelegate: ImagePromiseDelegate?

    override init() {
        super.init()
    }

    convenience init(item: ClipboardItem, blobs: CASBlobStore = LocalStore.shared.blobs) {
        let del = ImagePromiseDelegate(item: item, blobs: blobs)
        self.init(fileType: UTType.png.identifier, delegate: del)
        self.item = item
        self.blobs = blobs
        self.promiseDelegate = del
    }

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        var types: [NSPasteboard.PasteboardType] = [HUDCardPasteboardWriter.internalItemType]
        for t in super.writableTypes(for: pasteboard) where !types.contains(t) {
            types.append(t)
        }
        if !types.contains(.png) {
            types.append(.png)
        }
        return types
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        guard let item, let blobs else {
            return super.pasteboardPropertyList(forType: type)
        }
        if type == HUDCardPasteboardWriter.internalItemType {
            return Data(item.id.uuidString.utf8)
        }
        if type == .png {
            return HUDCardPasteboardWriter.loadPNGData(for: item, blobs: blobs)
        }
        return super.pasteboardPropertyList(forType: type)
    }
}

private final class ImagePromiseDelegate: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
    private let item: ClipboardItem
    private let blobs: CASBlobStore

    init(item: ClipboardItem, blobs: CASBlobStore) {
        self.item = item
        self.blobs = blobs
        super.init()
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        let base: String
        if let title = item.title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let sanitized = title
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "/", with: "-")
                .replacingOccurrences(of: ":", with: "-")
            base = String(sanitized.prefix(48))
        } else {
            base = "PasteClone-\(item.id.uuidString.prefix(8))"
        }
        return base.lowercased().hasSuffix(".png") ? base : "\(base).png"
    }

    func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping ((any Error)?) -> Void
    ) {
        guard let pngData = HUDCardPasteboardWriter.loadPNGData(for: item, blobs: blobs) else {
            completionHandler(NSError(
                domain: "com.research.pasteclone",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Image data unavailable"]
            ))
            return
        }
        do {
            try pngData.write(to: url, options: .atomic)
            completionHandler(nil)
        } catch {
            completionHandler(error)
        }
    }
}
