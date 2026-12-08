import AppKit
import Foundation
import XCTest
@testable import PasteClone

final class PasteStack2Tests: XCTestCase {
    private var tempDir: URL!
    private var store: LocalStore!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PasteCloneTests-Stack-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        store = LocalStore(baseDirectory: tempDir)
    }

    override func tearDownWithError() throws {
        store = nil
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
        try super.tearDownWithError()
    }

    private func makeItem(_ label: String, offset: TimeInterval = 0) -> ClipboardItem {
        ClipboardItem(
            createdAt: Date(timeIntervalSince1970: 1_700_000_000 + offset),
            lastUsedAt: Date(timeIntervalSince1970: 1_700_000_000 + offset),
            kinds: [.text],
            preview: label,
            plainText: label,
            contentHash: "stack-\(label)-\(UUID().uuidString)"
        )
    }

    @MainActor
    func testFIFOAndLIFOToggleOrderAndPopHead() {
        let a = makeItem("A")
        let b = makeItem("B")
        let c = makeItem("C")

        let stack = PasteStack()
        stack.activate(with: [a, b, a, c]) // deduplicates second `a`
        XCTAssertTrue(stack.isActive)
        XCTAssertEqual(stack.orderMode, .fifo)
        XCTAssertEqual(stack.items.map(\.id), [a.id, b.id, c.id])
        XCTAssertEqual(stack.orderedItems.map(\.id), [a.id, b.id, c.id])
        XCTAssertEqual(stack.nextItem?.id, a.id)

        // Toggle FIFO -> LIFO
        stack.toggleOrder()
        XCTAssertEqual(stack.orderMode, .lifo)
        XCTAssertTrue(stack.isReversed)
        XCTAssertEqual(stack.orderedItems.map(\.id), [c.id, b.id, a.id])
        XCTAssertEqual(stack.nextItem?.id, c.id)

        // Pop head in LIFO returns C
        XCTAssertEqual(stack.popHead()?.id, c.id)
        XCTAssertTrue(stack.canUndo)
        XCTAssertEqual(stack.items.map(\.id), [a.id, b.id])

        // Toggle back LIFO -> FIFO, pop head returns A
        stack.toggleOrder()
        XCTAssertEqual(stack.orderMode, .fifo)
        XCTAssertEqual(stack.popHead()?.id, a.id)
        XCTAssertEqual(stack.popHead()?.id, b.id)
        XCTAssertFalse(stack.isActive)
    }

    @MainActor
    func testBatchBuildFromHUDMultiSelectAndDragReorder() throws {
        let a = makeItem("First", offset: 30)
        let b = makeItem("Second", offset: 20)
        let c = makeItem("Third", offset: 10)
        try store.insertItem(a)
        try store.insertItem(b)
        try store.insertItem(c)

        let vm = HUDViewModel(store: store)
        XCTAssertEqual(vm.items.map(\.id), [a.id, b.id, c.id])

        // Multi-select A and C (simulating ⌘-click then ⇧⌘C batch build)
        vm.toggleMultiSelect(at: 0)
        vm.toggleMultiSelect(at: 2)
        let selected = vm.orderedMultiSelection()
        XCTAssertEqual(selected.map(\.id), [a.id, c.id])

        let stack = PasteStack()
        stack.activate(with: selected)
        stack.append(b)
        XCTAssertEqual(stack.items.map(\.id), [a.id, c.id, b.id])

        // Drag reorder: move index 2 (b) to index 0
        stack.moveItem(from: 2, to: 0)
        XCTAssertEqual(stack.items.map(\.id), [b.id, a.id, c.id])

        // Clamped bounds safety
        stack.moveItem(from: 0, to: 99)
        XCTAssertEqual(stack.items.map(\.id), [a.id, c.id, b.id])
        stack.moveItem(from: 99, to: 0) // out-of-range source is no-op
        XCTAssertEqual(stack.items.map(\.id), [a.id, c.id, b.id])
    }

    @MainActor
    func testPopItemJumpPasteRemoveAndUndoStateMachine() {
        let a = makeItem("Item1")
        let b = makeItem("Item2")
        let c = makeItem("Item3")

        let stack = PasteStack()
        stack.activate(with: [a, b, c])

        // Double-click jump-paste middle item B
        let jumped = stack.popItem(id: b.id)
        XCTAssertEqual(jumped?.id, b.id)
        XCTAssertTrue(stack.isActive)
        XCTAssertTrue(stack.canUndo)
        XCTAssertEqual(stack.items.map(\.id), [a.id, c.id])

        // Remove item A
        stack.removeItem(id: a.id)
        XCTAssertEqual(stack.items.map(\.id), [c.id])
        XCTAssertTrue(stack.canUndo)

        // Jump-paste last remaining item C -> deactivates stack
        XCTAssertEqual(stack.popItem(id: c.id)?.id, c.id)
        XCTAssertFalse(stack.isActive)
        XCTAssertTrue(stack.items.isEmpty)

        // Undo 1: restores C and re-activates
        XCTAssertTrue(stack.undo())
        XCTAssertTrue(stack.isActive)
        XCTAssertEqual(stack.items.map(\.id), [c.id])

        // Undo 2: restores A + C
        XCTAssertTrue(stack.undo())
        XCTAssertEqual(stack.items.map(\.id), [a.id, c.id])

        // Undo 3: restores A + B + C
        XCTAssertTrue(stack.undo())
        XCTAssertEqual(stack.items.map(\.id), [a.id, b.id, c.id])
        XCTAssertFalse(stack.canUndo)
        XCTAssertFalse(stack.undo())
    }

    @MainActor
    func testPopAllInOrderUndoAndResetForLocalDataWipe() {
        let a = makeItem("One")
        let b = makeItem("Two")
        let c = makeItem("Three")

        let stack = PasteStack()
        stack.appendBatch([a, b, c])
        XCTAssertTrue(stack.isActive)

        // Switch to LIFO before Paste All (⌃⌥⌘V)
        stack.toggleOrder()
        let poppedLIFO = stack.popAllInOrder()
        XCTAssertEqual(poppedLIFO.map(\.id), [c.id, b.id, a.id])
        XCTAssertFalse(stack.isActive)
        XCTAssertTrue(stack.items.isEmpty)
        XCTAssertTrue(stack.canUndo, "canUndo must stay true after Paste All")

        // Undo restores all items, LIFO mode, and re-activates stack
        XCTAssertTrue(stack.undo())
        XCTAssertTrue(stack.isActive)
        XCTAssertEqual(stack.orderMode, .lifo)
        XCTAssertEqual(stack.items.map(\.id), [a.id, b.id, c.id])

        // Switch back to FIFO and verify popAllInOrder returns FIFO order
        stack.toggleOrder()
        let poppedFIFO = stack.popAllInOrder()
        XCTAssertEqual(poppedFIFO.map(\.id), [a.id, b.id, c.id])
        XCTAssertTrue(stack.canUndo)

        // resetForLocalDataWipe clears everything including undo history
        stack.resetForLocalDataWipe()
        XCTAssertFalse(stack.isActive)
        XCTAssertTrue(stack.items.isEmpty)
        XCTAssertEqual(stack.orderMode, .fifo)
        XCTAssertFalse(stack.canUndo)
        XCTAssertFalse(stack.undo())
    }

    @MainActor
    func testPasteStackPanelIsNonActivating() {
        let panel = PasteStackPanel(contentRect: NSRect(x: 0, y: 0, width: 328, height: 240))
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertFalse(panel.canBecomeKey)
    }
}
