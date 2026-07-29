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
    /// Binary plist of `[NSPasteboardItem]` for lossless paste-back (mirrors `ZRAWPASTEBOARDITEMS`).
    let rawPasteboardItems: Data?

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
