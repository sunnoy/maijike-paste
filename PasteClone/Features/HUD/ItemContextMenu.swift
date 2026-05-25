import SwiftUI

/// Builds a SwiftUI context menu for a `ClipboardItem` from `ItemMenuBuilder`.
struct ItemContextMenu: View {
    let item: ClipboardItem
    let pinboards: [Pinboard]
    let frontmostAppName: String?
    let handler: (ItemAction) -> Void

    var body: some View {
        let sections = ItemMenuBuilder(
            item: item,
            pinboards: pinboards,
            frontmostAppName: frontmostAppName
        ).actions()

        ForEach(Array(sections.enumerated()), id: \.offset) { idx, section in
            if idx > 0 { Divider() }
            ForEach(section.items, id: \.self) { action in
                button(for: action)
            }
        }
    }

    @ViewBuilder
    private func button(for action: ItemAction) -> some View {
        switch action {
        case .pin(let board):
            Button {
                handler(.pin(board))
            } label: {
                Label("Pin to \(board.name)", systemImage: board.symbolName)
            }
        case .pasteToFrontmostApp:
            let name = frontmostAppName ?? "current app"
            Button("Paste to \(name)") { handler(.pasteToFrontmostApp) }
        default:
            Button {
                handler(action)
            } label: {
                Label(action.title, systemImage: action.systemImage)
            }
            .keyboardShortcut(action.keyboardShortcut)
        }
    }
}

private extension ItemAction {
    var keyboardShortcut: KeyboardShortcut? {
        switch self {
        case .paste: return KeyboardShortcut(.return, modifiers: [])
        case .pasteAsPlainText: return KeyboardShortcut(.return, modifiers: [.shift])
        case .copy: return KeyboardShortcut("c", modifiers: [.command])
        case .copyAsPlainText: return KeyboardShortcut("c", modifiers: [.command, .shift])
        case .delete: return KeyboardShortcut(.delete, modifiers: [])
        case .preview: return KeyboardShortcut(.space, modifiers: [])
        case .edit: return KeyboardShortcut("e", modifiers: [.command])
        case .rename: return KeyboardShortcut(.return, modifiers: [.command])
        case .duplicate: return KeyboardShortcut("d", modifiers: [.command])
        case .share: return KeyboardShortcut("s", modifiers: [.command, .shift])
        case .revealInFinder: return KeyboardShortcut("r", modifiers: [.command])
        default: return nil
        }
    }
}
