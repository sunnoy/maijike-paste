import Foundation

enum ClipboardKind: String, Codable, CaseIterable, Hashable, Sendable {
    case text
    case richText
    case html
    case image
    case file
    case link
    case color

    var displayName: String {
        switch self {
        case .text: return "Text"
        case .richText: return "Rich Text"
        case .html: return "HTML"
        case .image: return "Image"
        case .file: return "File"
        case .link: return "Link"
        case .color: return "Color"
        }
    }

    var sfSymbol: String {
        switch self {
        case .text: return "text.alignleft"
        case .richText: return "doc.richtext"
        case .html: return "chevron.left.forwardslash.chevron.right"
        case .image: return "photo"
        case .file: return "doc"
        case .link: return "link"
        case .color: return "paintpalette"
        }
    }
}
