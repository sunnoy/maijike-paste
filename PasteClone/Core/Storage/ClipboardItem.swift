import Foundation
import SwiftData

@Model
final class ClipboardItem {
    #Index<ClipboardItem>([\.lastUsedAt], [\.createdAt], [\.contentHash])

    // CloudKit Mirroring 要求：no .unique、所有非可选字段必须有默认值、关系必须可选+有 inverse
    var id: UUID = UUID()
    var createdAt: Date = Date.distantPast
    var lastUsedAt: Date = Date.distantPast
    var sourceBundleID: String?
    var sourceAppName: String?
    var kindsRaw: [String] = []
    var preview: String = ""
    var plainText: String?
    @Attribute(.externalStorage) var rtfData: Data?
    @Attribute(.externalStorage) var htmlData: Data?
    @Attribute(.externalStorage) var imageData: Data?
    @Attribute(.externalStorage) var imageFullData: Data?
    /// 图像缩略图(HEIC, 最大边 ~512pt × backingScale)。HUD 卡片渲染只走这条路径,
    /// 不再用 imageData/imageFullData 在主线程反复解码全分辨率图。
    @Attribute(.externalStorage) var thumbnailData: Data?
    /// 原图像素宽高（捕获时写入）；HUD meta 直接读，避免每次开 CGImageSource。
    var imagePixelWidth: Int = 0
    var imagePixelHeight: Int = 0
    var imageText: String?
    @Attribute(.externalStorage) var rawPasteboardItems: Data?
    @Attribute(.externalStorage) var fileBookmarks: [Data] = []
    var webURLString: String?
    var colorHex: String?
    var contentHash: String = ""
    var isFavorite: Bool = false
    var pinboard: Pinboard?
    @Relationship(inverse: \Device.items) var device: Device?
    var displayOrderInPinboard: Int?

    init(
        id: UUID = UUID(),
        createdAt: Date = .now,
        lastUsedAt: Date = .now,
        sourceBundleID: String? = nil,
        sourceAppName: String? = nil,
        kinds: Set<ClipboardKind> = [],
        preview: String = "",
        plainText: String? = nil,
        rtfData: Data? = nil,
        htmlData: Data? = nil,
        imageData: Data? = nil,
        imageFullData: Data? = nil,
        thumbnailData: Data? = nil,
        imagePixelWidth: Int = 0,
        imagePixelHeight: Int = 0,
        imageText: String? = nil,
        rawPasteboardItems: Data? = nil,
        fileBookmarks: [Data] = [],
        webURLString: String? = nil,
        colorHex: String? = nil,
        contentHash: String = "",
        isFavorite: Bool = false,
        pinboard: Pinboard? = nil,
        device: Device? = nil,
        displayOrderInPinboard: Int? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.lastUsedAt = lastUsedAt
        self.sourceBundleID = sourceBundleID
        self.sourceAppName = sourceAppName
        self.kindsRaw = kinds.map(\.rawValue)
        self.preview = preview
        self.plainText = plainText
        self.rtfData = rtfData
        self.htmlData = htmlData
        self.imageData = imageData
        self.imageFullData = imageFullData
        self.thumbnailData = thumbnailData
        self.imagePixelWidth = imagePixelWidth
        self.imagePixelHeight = imagePixelHeight
        self.imageText = imageText
        self.rawPasteboardItems = rawPasteboardItems
        self.fileBookmarks = fileBookmarks
        self.webURLString = webURLString
        self.colorHex = colorHex
        self.contentHash = contentHash
        self.isFavorite = isFavorite
        self.pinboard = pinboard
        self.device = device
        self.displayOrderInPinboard = displayOrderInPinboard
    }

    var kinds: Set<ClipboardKind> {
        get { Set(kindsRaw.compactMap(ClipboardKind.init(rawValue:))) }
        set { kindsRaw = newValue.map(\.rawValue) }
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
}
