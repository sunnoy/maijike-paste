import Combine
import Foundation
import Observation

/// Paste Stack — temporary ordered queue activated by ⇧⌘C.
/// While active, newly copied items append to the stack.
/// ⌘V (handled by the OS) pastes the system clipboard normally.
/// `popAndPaste()` pastes the top-of-stack into the frontmost app and removes it.
/// `togglePastes` decides whether stacking is currently active.
@MainActor
@Observable
final class PasteStack {
    private(set) var items: [ClipboardItem] = []
    private(set) var isActive: Bool = false
    var isReversed: Bool = false

    /// Activate stack. Subsequent copies will append until `deactivate()`.
    func activate() {
        isActive = true
        items.removeAll()
    }

    /// Append a clip captured while stack is active. ClipboardWatcher calls this
    /// via stackHandler.
    func append(_ item: ClipboardItem) {
        guard isActive else { return }
        // Avoid duplicate appends if the same instance arrives twice.
        if !items.contains(where: { $0.id == item.id }) {
            items.append(item)
        }
    }

    /// Drop the head and return it (head = next to paste).
    func popHead() -> ClipboardItem? {
        guard !items.isEmpty else { return nil }
        let head = isReversed ? items.removeLast() : items.removeFirst()
        if items.isEmpty { isActive = false }
        AppSettings.shared.playStackPopSound()
        return head
    }

    /// Clear & deactivate.
    func deactivate() {
        items.removeAll()
        isActive = false
    }

    /// Toggle stack direction.
    func reverse() {
        isReversed.toggle()
    }

    var count: Int { items.count }
}
