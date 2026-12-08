import AppKit
import Foundation

/// Item-level actions matching Paste 6.5.2 `general.action.*` strings.
/// See docs/PasteReplicaSpec.md A.14.
enum ItemAction: Hashable {
    case paste
    case pasteToFrontmostApp
    case pasteAsPlainText
    case copy
    case copyAsPlainText
    case pin(Pinboard)
    case unpin
    case edit
    case rename
    case duplicate
    case delete
    case share
    case preview
    case open
    case openIn(URL)
    case openWith
    case revealInFinder

    var title: String {
        switch self {
        case .paste:               return "Paste"
        case .pasteToFrontmostApp: return "Paste to %@"  // template
        case .pasteAsPlainText:    return "Paste as Plain Text"
        case .copy:                return "Copy"
        case .copyAsPlainText:     return "Copy as Plain Text"
        case .pin:                 return "Pin"
        case .unpin:               return "Unpin"
        case .edit:                return "Edit"
        case .rename:              return "Rename"
        case .duplicate:           return "Duplicate"
        case .delete:              return "Delete"
        case .share:               return "Share"
        case .preview:             return "Preview"
        case .open:                return "Open"
        case .openIn:              return "Open in…"
        case .openWith:            return "Open with…"
        case .revealInFinder:      return "Reveal in Finder"
        }
    }

    var systemImage: String {
        switch self {
        case .paste, .pasteToFrontmostApp: return "doc.on.clipboard"
        case .pasteAsPlainText: return "doc.plaintext"
        case .copy: return "doc.on.doc"
        case .copyAsPlainText: return "doc.on.doc"
        case .pin: return "pin"
        case .unpin: return "pin.slash"
        case .edit: return "pencil"
        case .rename: return "character.cursor.ibeam"
        case .duplicate: return "plus.square.on.square"
        case .delete: return "trash"
        case .share: return "square.and.arrow.up"
        case .preview: return "eye"
        case .open: return "arrow.up.forward.app"
        case .openIn, .openWith: return "arrow.up.forward.app"
        case .revealInFinder: return "folder"
        }
    }
}

/// Returns the menu structure for an item, ordered like Paste's context menu.
struct ItemMenuBuilder {
    let item: ClipboardItem
    let pinboards: [Pinboard]
    let frontmostAppName: String?

    func actions() -> [ItemMenuSection] {
        var sections: [ItemMenuSection] = []

        // Section 1: paste / copy
        var primary: [ItemAction] = [.paste]
        if let app = frontmostAppName, app != "PasteClone" {
            primary.append(.pasteToFrontmostApp)
        }
        if item.primaryKind == .text || item.primaryKind == .richText || item.primaryKind == .html {
            primary.append(.pasteAsPlainText)
        }
        primary.append(.copy)
        if item.primaryKind == .richText || item.primaryKind == .html {
            primary.append(.copyAsPlainText)
        }
        sections.append(.init(items: primary))

        // Section 2: pin / unpin
        if item.pinboardID == nil {
            let pinTargets = pinboards.map { ItemAction.pin($0) }
            if !pinTargets.isEmpty { sections.append(.init(items: pinTargets)) }
        } else {
            sections.append(.init(items: [.unpin]))
        }

        // Section 3: edit / rename / duplicate
        var edit: [ItemAction] = []
        if item.primaryKind == .text || item.primaryKind == .richText || item.primaryKind == .html || item.primaryKind == .link {
            edit.append(.edit)
        }
        edit.append(.rename)
        edit.append(.duplicate)
        sections.append(.init(items: edit))

        // Section 4: preview / open / reveal
        var view: [ItemAction] = [.preview]
        if item.primaryKind == .link { view.append(.open); view.append(.openWith) }
        if item.primaryKind == .file { view.append(.open); view.append(.openWith); view.append(.revealInFinder) }
        if item.primaryKind == .image { view.append(.revealInFinder) }
        sections.append(.init(items: view))

        // Section 5: share / delete
        sections.append(.init(items: [.share]))
        sections.append(.init(items: [.delete]))

        return sections
    }
}

struct ItemMenuSection {
    let items: [ItemAction]
}
