import Foundation

struct ClipboardItem: Identifiable, Hashable, Codable, Sendable {
    let id: UUID
    var createdAt: Date
    var lastUsedAt: Date
    var sourceBundleID: String?
    var sourceAppName: String?
    var kinds: Set<ClipboardKind>
    var title: String?
    var preview: String
    var plainText: String?
    var imageText: String?
    var imagePixelWidth: Int
    var imagePixelHeight: Int
    var webURLString: String?
    var colorHex: String?
    var contentHash: String
    var isFavorite: Bool
    var pinboardID: UUID?
    var displayOrderInPinboard: Int?
    var revision: Int
    var thumbnailHash: String?
    var imageFullHash: String?
    var rtfHash: String?
    var htmlHash: String?
    var rawItemsHash: String?
    var rawUTITypes: [String]
    var fileBookmarks: [Data]
    var fileNames: [String]

    init(
        id: UUID = UUID(),
        createdAt: Date = .now,
        lastUsedAt: Date = .now,
        sourceBundleID: String? = nil,
        sourceAppName: String? = nil,
        kinds: Set<ClipboardKind> = [],
        title: String? = nil,
        preview: String = "",
        plainText: String? = nil,
        imageText: String? = nil,
        imagePixelWidth: Int = 0,
        imagePixelHeight: Int = 0,
        webURLString: String? = nil,
        colorHex: String? = nil,
        contentHash: String = "",
        isFavorite: Bool = false,
        pinboardID: UUID? = nil,
        displayOrderInPinboard: Int? = nil,
        revision: Int = 0,
        thumbnailHash: String? = nil,
        imageFullHash: String? = nil,
        rtfHash: String? = nil,
        htmlHash: String? = nil,
        rawItemsHash: String? = nil,
        rawUTITypes: [String] = [],
        fileBookmarks: [Data] = [],
        fileNames: [String] = []
    ) {
        self.id = id
        self.createdAt = createdAt
        self.lastUsedAt = lastUsedAt
        self.sourceBundleID = sourceBundleID
        self.sourceAppName = sourceAppName
        self.kinds = kinds
        self.title = title
        self.preview = preview
        self.plainText = plainText
        self.imageText = imageText
        self.imagePixelWidth = imagePixelWidth
        self.imagePixelHeight = imagePixelHeight
        self.webURLString = webURLString
        self.colorHex = colorHex
        self.contentHash = contentHash
        self.isFavorite = isFavorite
        self.pinboardID = pinboardID
        self.displayOrderInPinboard = displayOrderInPinboard
        self.revision = revision
        self.thumbnailHash = thumbnailHash
        self.imageFullHash = imageFullHash
        self.rtfHash = rtfHash
        self.htmlHash = htmlHash
        self.rawItemsHash = rawItemsHash
        self.rawUTITypes = rawUTITypes
        self.fileBookmarks = fileBookmarks
        self.fileNames = fileNames
    }

    var primaryKind: ClipboardKind {
        if kinds.contains(.image) { return .image }
        if kinds.contains(.file) { return .file }
        if kinds.contains(.link) { return .link }
        if kinds.contains(.color) { return .color }
        if kinds.contains(.richText) { return .richText }
        if kinds.contains(.html) { return .html }
        return .text
    }

    var headerTitle: String {
        if let title, !title.isEmpty {
            return title
        }
        return primaryKind.displayName
    }
}
