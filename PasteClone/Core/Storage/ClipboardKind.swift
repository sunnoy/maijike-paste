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

    var bitMask: Int {
        switch self {
        case .text:     return 1 << 0
        case .richText: return 1 << 1
        case .html:     return 1 << 2
        case .image:    return 1 << 3
        case .file:     return 1 << 4
        case .link:     return 1 << 5
        case .color:    return 1 << 6
        }
    }

    static func mask(for kinds: Set<ClipboardKind>) -> Int {
        kinds.reduce(0) { $0 | $1.bitMask }
    }

    static func fromMask(_ mask: Int) -> Set<ClipboardKind> {
        var result: Set<ClipboardKind> = []
        for kind in allCases where (mask & kind.bitMask) != 0 {
            result.insert(kind)
        }
        return result
    }
}
