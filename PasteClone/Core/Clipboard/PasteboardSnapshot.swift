import AppKit
import Foundation

struct PasteboardSnapshot: Sendable {
    let capturedAt: Date
    let sourceBundleID: String?
    let sourceAppName: String?
    let kinds: Set<ClipboardKind>
    let plainText: String?
    let rtfData: Data?
    let htmlData: Data?
    let imageData: Data?
    let imageFullData: Data?
    let imageText: String?
    let imagePixelWidth: Int
    let imagePixelHeight: Int
    let fileURLs: [URL]
    let webURL: URL?
    let colorHex: String?
    let contentHash: String
    /// Binary plist of `[NSPasteboardItem]` for lossless paste-back.
    let rawPasteboardItems: Data?
    /// Ordered unique UTI strings present in `rawPasteboardItems` for zero-IO lazy pasteboard declaration.
    let rawUTITypes: [String]

    init(
        capturedAt: Date,
        sourceBundleID: String?,
        sourceAppName: String?,
        kinds: Set<ClipboardKind>,
        plainText: String?,
        rtfData: Data?,
        htmlData: Data?,
        imageData: Data?,
        imageFullData: Data?,
        imageText: String?,
        imagePixelWidth: Int,
        imagePixelHeight: Int,
        fileURLs: [URL],
        webURL: URL?,
        colorHex: String?,
        contentHash: String,
        rawPasteboardItems: Data?,
        rawUTITypes: [String] = []
    ) {
        self.capturedAt = capturedAt
        self.sourceBundleID = sourceBundleID
        self.sourceAppName = sourceAppName
        self.kinds = kinds
        self.plainText = plainText
        self.rtfData = rtfData
        self.htmlData = htmlData
        self.imageData = imageData
        self.imageFullData = imageFullData
        self.imageText = imageText
        self.imagePixelWidth = imagePixelWidth
        self.imagePixelHeight = imagePixelHeight
        self.fileURLs = fileURLs
        self.webURL = webURL
        self.colorHex = colorHex
        self.contentHash = contentHash
        self.rawPasteboardItems = rawPasteboardItems
        self.rawUTITypes = rawUTITypes
    }

    var preview: String {
        if let plainText, !plainText.isEmpty {
            return String(plainText.prefix(400))
        }
        if !fileURLs.isEmpty {
            return fileURLs.map(\.lastPathComponent).joined(separator: ", ")
        }
        if let webURL { return webURL.absoluteString }
        if let colorHex { return colorHex }
        if imageData != nil || imageFullData != nil {
            if imagePixelWidth > 0, imagePixelHeight > 0 {
                return "\(imagePixelWidth) × \(imagePixelHeight)"
            }
            return "Image"
        }
        return "(empty)"
    }
}
