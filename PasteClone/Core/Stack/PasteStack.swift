import Foundation
import Observation

enum PasteStackOrder: String, Codable, Sendable {
    case fifo
    case lifo
}

/// Paste Stack 2.0 — temporary ordered queue activated by ⇧⌘C or multi-selection.
/// Supports FIFO / LIFO ordering, drag reordering, double-click jump-paste,
/// batch Paste All (⌃⌥⌘V), and capped Undo history.
@MainActor
@Observable
final class PasteStack {
    private struct UndoEntry {
        let items: [ClipboardItem]
        let orderMode: PasteStackOrder
    }

    private static let maxUndoDepth = 50

    private(set) var items: [ClipboardItem] = []
    private(set) var isActive: Bool = false
    var orderMode: PasteStackOrder = .fifo
    private(set) var canUndo: Bool = false

    private var undoStack: [UndoEntry] = []

    var isReversed: Bool {
        get { orderMode == .lifo }
        set { orderMode = newValue ? .lifo : .fifo }
    }

    var count: Int { items.count }

    var orderedItems: [ClipboardItem] {
        orderMode == .lifo ? Array(items.reversed()) : items
    }

    var nextItem: ClipboardItem? {
        orderMode == .lifo ? items.last : items.first
    }

    /// Activate stack, optionally seeding with deduplicated initial items.
    func activate(with initialItems: [ClipboardItem] = []) {
        isActive = true
        var seen = Set<UUID>()
        var deduplicated: [ClipboardItem] = []
        deduplicated.reserveCapacity(initialItems.count)
        for item in initialItems where seen.insert(item.id).inserted {
            deduplicated.append(item)
        }
        items = deduplicated
    }

    /// Append a clip captured while stack is active.
    func append(_ item: ClipboardItem) {
        guard isActive else { return }
        if !items.contains(where: { $0.id == item.id }) {
            items.append(item)
        }
    }

    /// Append multiple items in order; activates stack if currently inactive.
    func appendBatch(_ newItems: [ClipboardItem]) {
        if !isActive {
            isActive = true
        }
        var seen = Set(items.map(\.id))
        for item in newItems where seen.insert(item.id).inserted {
            items.append(item)
        }
    }

    /// Drop the head (FIFO: first, LIFO: last) and return it.
    func popHead() -> ClipboardItem? {
        guard !items.isEmpty else { return nil }
        pushUndo()
        let head = (orderMode == .lifo) ? items.removeLast() : items.removeFirst()
        if items.isEmpty {
            isActive = false
        }
        AppSettings.shared.playStackPopSound()
        return head
    }

    /// Pop a specific item by ID (e.g. double-click jump-paste).
    func popItem(id: UUID) -> ClipboardItem? {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return nil }
        pushUndo()
        let item = items.remove(at: idx)
        if items.isEmpty {
            isActive = false
        }
        AppSettings.shared.playStackPopSound()
        return item
    }

    /// Pop all items in current `orderMode` (for ⌃⌥⌘V Paste All) as a single undoable step.
    func popAllInOrder() -> [ClipboardItem] {
        guard !items.isEmpty else { return [] }
        pushUndo()
        let ordered = (orderMode == .lifo) ? Array(items.reversed()) : items
        items.removeAll()
        isActive = false
        AppSettings.shared.playStackPopSound()
        return ordered
    }

    /// Remove a specific item without pasting it.
    func removeItem(id: UUID) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        pushUndo()
        items.remove(at: idx)
    }

    /// Reorder items safely with clamped destination bounds.
    func moveItem(from sourceIndex: Int, to destinationIndex: Int) {
        guard items.indices.contains(sourceIndex), !items.isEmpty else { return }
        let clampedDestination = max(0, min(items.count - 1, destinationIndex))
        guard sourceIndex != clampedDestination else { return }
        let moved = items.remove(at: sourceIndex)
        items.insert(moved, at: clampedDestination)
    }

    /// Toggle FIFO ↔ LIFO ordering.
    func toggleOrder() {
        orderMode = (orderMode == .fifo) ? .lifo : .fifo
    }

    /// Compatibility alias for toggling stack direction.
    func reverse() {
        toggleOrder()
    }

    /// Restore the last popped/removed snapshot and re-activate the stack.
    @discardableResult
    func undo() -> Bool {
        guard let entry = undoStack.popLast() else { return false }
        items = entry.items
        orderMode = entry.orderMode
        isActive = true
        canUndo = !undoStack.isEmpty
        return true
    }

    /// Clear & deactivate.
    func deactivate() {
        items.removeAll()
        isActive = false
    }

    /// Clear stack and undo history during local data wipe.
    func resetForLocalDataWipe() {
        items.removeAll()
        isActive = false
        orderMode = .fifo
        undoStack.removeAll()
        canUndo = false
    }

    private func pushUndo() {
        undoStack.append(UndoEntry(items: items, orderMode: orderMode))
        if undoStack.count > Self.maxUndoDepth {
            undoStack.removeFirst(undoStack.count - Self.maxUndoDepth)
        }
        canUndo = !undoStack.isEmpty
    }
}
