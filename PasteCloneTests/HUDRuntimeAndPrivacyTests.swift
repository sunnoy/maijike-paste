import AppKit
import Foundation
import Security
import UniformTypeIdentifiers
import XCTest
@testable import PasteClone

final class HUDRuntimeAndPrivacyTests: XCTestCase {
    private var tempDir: URL!
    private var store: LocalStore!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PasteCloneTests-HUD-\(UUID().uuidString)", isDirectory: true)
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

    @MainActor
    func testHUDCardCellZeroContentRebuildOnInsertAndMoveToTop() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let itemA = ClipboardItem(
            createdAt: baseDate.addingTimeInterval(30),
            lastUsedAt: baseDate.addingTimeInterval(30),
            kinds: [.text],
            preview: "Card A",
            plainText: "Card A",
            contentHash: "hud-a"
        )
        let itemB = ClipboardItem(
            createdAt: baseDate.addingTimeInterval(20),
            lastUsedAt: baseDate.addingTimeInterval(20),
            kinds: [.text],
            preview: "Card B",
            plainText: "Card B",
            contentHash: "hud-b"
        )
        let itemC = ClipboardItem(
            createdAt: baseDate.addingTimeInterval(10),
            lastUsedAt: baseDate.addingTimeInterval(10),
            kinds: [.text],
            preview: "Card C",
            plainText: "Card C",
            contentHash: "hud-c"
        )
        try store.insertItem(itemA)
        try store.insertItem(itemB)
        try store.insertItem(itemC)

        let vm = HUDViewModel(store: store)
        XCTAssertEqual(vm.items.map(\.id), [itemA.id, itemB.id, itemC.id])

        let controller = HUDCollectionController(
            viewModel: vm,
            onCommit: {},
            onPasteItem: { _ in },
            onItemAction: { _, _ in }
        )

        let panel = HUDPanel(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 280))
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        panel.contentViewController = controller
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }

        controller.view.frame = NSRect(x: 0, y: 0, width: 1200, height: 280)
        controller.view.layoutSubtreeIfNeeded()

        let scrollView = try XCTUnwrap(controller.view.subviews.first as? NSScrollView)
        let collectionView = try XCTUnwrap(scrollView.documentView as? NSCollectionView)

        try await waitUntil {
            collectionView.visibleItems().count == 3
        }

        let cellA = try XCTUnwrap(collectionView.item(at: IndexPath(item: 0, section: 0)) as? HUDCardCell)
        let cellB = try XCTUnwrap(collectionView.item(at: IndexPath(item: 1, section: 0)) as? HUDCardCell)
        let cellC = try XCTUnwrap(collectionView.item(at: IndexPath(item: 2, section: 0)) as? HUDCardCell)

        XCTAssertEqual(cellA.contentRebuildCount, 1)
        XCTAssertEqual(cellB.contentRebuildCount, 1)
        XCTAssertEqual(cellC.contentRebuildCount, 1)
        XCTAssertEqual(cellA.shortcutBadgeText, "⌘1")
        XCTAssertEqual(cellB.shortcutBadgeText, "⌘2")
        XCTAssertEqual(cellC.shortcutBadgeText, "⌘3")

        let badgeUpdatesA0 = cellA.badgeUpdateCount
        let badgeUpdatesB0 = cellB.badgeUpdateCount
        let badgeUpdatesC0 = cellC.badgeUpdateCount

        // Insert a brand-new item D at index 0
        let itemD = ClipboardItem(
            createdAt: baseDate.addingTimeInterval(40),
            lastUsedAt: baseDate.addingTimeInterval(40),
            kinds: [.text],
            preview: "Card D",
            plainText: "Card D",
            contentHash: "hud-d"
        )
        try store.insertItem(itemD)
        vm.reload()

        try await waitUntil {
            collectionView.visibleItems().count == 4 && cellA.shortcutBadgeText == "⌘2"
        }

        XCTAssertEqual(cellA.contentRebuildCount, 1, "Inserting at index 0 must not rebuild existing cell A")
        XCTAssertEqual(cellB.contentRebuildCount, 1, "Inserting at index 0 must not rebuild existing cell B")
        XCTAssertEqual(cellC.contentRebuildCount, 1, "Inserting at index 0 must not rebuild existing cell C")
        XCTAssertGreaterThan(cellA.badgeUpdateCount, badgeUpdatesA0)
        XCTAssertGreaterThan(cellB.badgeUpdateCount, badgeUpdatesB0)
        XCTAssertGreaterThan(cellC.badgeUpdateCount, badgeUpdatesC0)
        XCTAssertEqual(cellA.shortcutBadgeText, "⌘2")
        XCTAssertEqual(cellB.shortcutBadgeText, "⌘3")
        XCTAssertEqual(cellC.shortcutBadgeText, "⌘4")

        // Move item C to index 0
        try store.touchItem(id: itemC.id, at: baseDate.addingTimeInterval(100))
        vm.reload()

        try await waitUntil {
            cellC.shortcutBadgeText == "⌘1" && cellA.shortcutBadgeText == "⌘3"
        }

        XCTAssertEqual(cellC.contentRebuildCount, 1, "Moving item to top must not rebuild card content")
        XCTAssertEqual(cellA.contentRebuildCount, 1)
        XCTAssertEqual(cellB.contentRebuildCount, 1)
        XCTAssertEqual(cellC.shortcutBadgeText, "⌘1")
        XCTAssertEqual(cellA.shortcutBadgeText, "⌘3")
    }

    @MainActor
    func testHUDCardCellShortcutBadgeVisibilityRules() {
        let cell = HUDCardCell()
        _ = cell.view // triggers loadView

        let item = ClipboardItem(kinds: [.text], preview: "Badge test", plainText: "Badge test", contentHash: "badge-1")
        let size = CGSize(width: 240, height: 220)

        cell.configure(item: item, index: 8, isSelected: false, isMultiSelected: false, isMultiSelectActive: false, cardSize: size, store: store)
        XCTAssertEqual(cell.contentRebuildCount, 1)
        XCTAssertTrue(cell.isShortcutBadgeVisible)
        XCTAssertEqual(cell.shortcutBadgeText, "⌘9")

        // Index >= 9 hides shortcut badge without rebuilding content
        cell.configure(item: item, index: 9, isSelected: false, isMultiSelected: false, isMultiSelectActive: false, cardSize: size, store: store)
        XCTAssertEqual(cell.contentRebuildCount, 1)
        XCTAssertEqual(cell.badgeUpdateCount, 2)
        XCTAssertFalse(cell.isShortcutBadgeVisible)

        // Multi-select active hides shortcut badge even for index 0
        cell.configure(item: item, index: 0, isSelected: true, isMultiSelected: true, isMultiSelectActive: true, cardSize: size, store: store)
        XCTAssertEqual(cell.contentRebuildCount, 1)
        XCTAssertEqual(cell.badgeUpdateCount, 3)
        XCTAssertFalse(cell.isShortcutBadgeVisible)

        // Clearing multi-select shows ⌘1 again
        cell.configure(item: item, index: 0, isSelected: true, isMultiSelected: false, isMultiSelectActive: false, cardSize: size, store: store)
        XCTAssertEqual(cell.contentRebuildCount, 1)
        XCTAssertTrue(cell.isShortcutBadgeVisible)
        XCTAssertEqual(cell.shortcutBadgeText, "⌘1")
    }

    @MainActor
    func testPrivacyPinboardMaskAndReveal() throws {
        let boards = store.fetchPinboards()
        let mima = try XCTUnwrap(boards.first(where: { $0.name == "mima" && $0.isPrivate }))
        let staging = try XCTUnwrap(boards.first(where: { $0.name == "暂存" && !$0.isPrivate }))

        let secretItem = ClipboardItem(
            kinds: [.text],
            preview: "top-secret-password",
            plainText: "top-secret-password",
            contentHash: "priv-1",
            pinboardID: mima.id
        )
        let publicItem = ClipboardItem(
            kinds: [.text],
            preview: "public-snippet",
            plainText: "public-snippet",
            contentHash: "pub-1",
            pinboardID: staging.id
        )
        try store.insertItem(secretItem)
        try store.insertItem(publicItem)

        let vm = HUDViewModel(store: store)
        XCTAssertTrue(vm.isPrivacyMasked(secretItem))
        XCTAssertFalse(vm.isPrivacyMasked(publicItem))

        let cell = HUDCardCell()
        _ = cell.view
        let size = CGSize(width: 240, height: 220)

        cell.configure(
            item: secretItem,
            index: 0,
            isSelected: false,
            isMultiSelected: false,
            cardSize: size,
            isPrivacyMasked: vm.isPrivacyMasked(secretItem),
            pinboards: vm.pinboards,
            store: store
        )
        XCTAssertTrue(cell.isPrivacyMasked)

        vm.togglePrivacyReveal(for: secretItem.id)
        XCTAssertFalse(vm.isPrivacyMasked(secretItem))

        cell.configure(
            item: secretItem,
            index: 0,
            isSelected: false,
            isMultiSelected: false,
            cardSize: size,
            isPrivacyMasked: vm.isPrivacyMasked(secretItem),
            pinboards: vm.pinboards,
            store: store
        )
        XCTAssertFalse(cell.isPrivacyMasked)
    }

    @MainActor
    func testTargetScreenMultiMonitorRouting() {
        let primary = ScreenDescriptor(
            id: 1,
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 25, width: 1920, height: 1030)
        )
        let secondary = ScreenDescriptor(
            id: 2,
            frame: CGRect(x: 1920, y: 0, width: 2560, height: 1440),
            visibleFrame: CGRect(x: 1920, y: 0, width: 2560, height: 1415)
        )
        let screens = [primary, secondary]

        // 1. Mouse screen takes priority over focused window
        let hitMouse = HUDWindowController.targetScreen(
            mouseLocation: NSPoint(x: 2400, y: 500),
            focusedWindowFrame: CGRect(x: 100, y: 100, width: 800, height: 600),
            screens: screens,
            mainScreenID: primary.id
        )
        XCTAssertEqual(hitMouse?.id, secondary.id)

        // 2. Outside mouse falls back to focused window screen
        let hitFocus = HUDWindowController.targetScreen(
            mouseLocation: NSPoint(x: -500, y: -500),
            focusedWindowFrame: CGRect(x: 2100, y: 200, width: 900, height: 700),
            screens: screens,
            mainScreenID: primary.id
        )
        XCTAssertEqual(hitFocus?.id, secondary.id)

        // 3. Outside mouse and nil focused window falls back to mainScreenID
        let hitMain = HUDWindowController.targetScreen(
            mouseLocation: NSPoint(x: -500, y: -500),
            focusedWindowFrame: nil,
            screens: screens,
            mainScreenID: secondary.id
        )
        XCTAssertEqual(hitMain?.id, secondary.id)

        // 4. Nil mainScreenID falls back to first screen
        let hitFirst = HUDWindowController.targetScreen(
            mouseLocation: NSPoint(x: -500, y: -500),
            focusedWindowFrame: nil,
            screens: screens,
            mainScreenID: nil
        )
        XCTAssertEqual(hitFirst?.id, primary.id)
    }

    func testHorizontalScrollMapperWheelAndTrackpad() {
        // Notched mouse wheel deltaY maps smoothly with sensitivity
        let wheelRight = HorizontalScrollMapper.horizontalDelta(
            scrollingDeltaX: 0,
            scrollingDeltaY: -2,
            hasPreciseDeltas: false,
            sensitivity: 36
        )
        XCTAssertEqual(wheelRight, 72, accuracy: 0.001)

        let wheelLeft = HorizontalScrollMapper.horizontalDelta(
            scrollingDeltaX: 0,
            scrollingDeltaY: 1.5,
            hasPreciseDeltas: false,
            sensitivity: 36
        )
        XCTAssertEqual(wheelLeft, -54, accuracy: 0.001)

        // Precise trackpad vertical scroll maps 1:1
        let trackpadVertical = HorizontalScrollMapper.horizontalDelta(
            scrollingDeltaX: 2,
            scrollingDeltaY: -12,
            hasPreciseDeltas: true
        )
        XCTAssertEqual(trackpadVertical, 12, accuracy: 0.001)

        // Precise trackpad horizontal-dominant scroll delegates to native NSScrollView (returns 0)
        let trackpadHorizontal = HorizontalScrollMapper.horizontalDelta(
            scrollingDeltaX: 15,
            scrollingDeltaY: -4,
            hasPreciseDeltas: true
        )
        XCTAssertEqual(trackpadHorizontal, 0, accuracy: 0.001)

        // Zero deltaY returns 0
        XCTAssertEqual(
            HorizontalScrollMapper.horizontalDelta(scrollingDeltaX: 0, scrollingDeltaY: 0, hasPreciseDeltas: false),
            0,
            accuracy: 0.001
        )
    }

    @MainActor
    func testHUDPanelNonActivatingStyleAndPolicy() {
        let policyBefore = NSApp.activationPolicy()
        let panel = HUDPanel(contentRect: NSRect(x: 0, y: 0, width: 800, height: 260))
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)

        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }

        XCTAssertEqual(NSApp.activationPolicy(), policyBefore)
    }

    func testHUDCardPasteboardWriterUTIsAndCleanStrings() throws {
        let isolatedPB = NSPasteboard(name: NSPasteboard.Name("test-writer-\(UUID().uuidString)"))
        defer { isolatedPB.clearContents() }

        // 1. Text item: internalItemType + .string, never pollutes .string with "pasteclone-id:"
        let textItem = ClipboardItem(
            kinds: [.text],
            preview: "Clean text",
            plainText: "Clean text",
            contentHash: "writer-text"
        )
        let textWriter = HUDCardPasteboardWriter.writer(for: textItem, blobs: store.blobs)
        let textTypes = textWriter.writableTypes(for: isolatedPB)
        XCTAssertTrue(textTypes.contains(HUDCardPasteboardWriter.internalItemType))
        XCTAssertTrue(textTypes.contains(.string))

        let idData = try XCTUnwrap(textWriter.pasteboardPropertyList(forType: HUDCardPasteboardWriter.internalItemType) as? Data)
        XCTAssertEqual(HUDCardPasteboardWriter.decodeItemID(from: idData), textItem.id)

        let strVal = try XCTUnwrap(textWriter.pasteboardPropertyList(forType: .string) as? String)
        XCTAssertEqual(strVal, "Clean text")
        XCTAssertFalse(strVal.contains("pasteclone-id:"))

        // 2. Link item
        let linkItem = ClipboardItem(
            kinds: [.link],
            preview: "https://swift.org",
            plainText: "https://swift.org",
            webURLString: "https://swift.org",
            contentHash: "writer-link"
        )
        let linkWriter = HUDCardPasteboardWriter.writer(for: linkItem, blobs: store.blobs)
        let linkTypes = linkWriter.writableTypes(for: isolatedPB)
        XCTAssertTrue(linkTypes.contains(HUDCardPasteboardWriter.internalItemType))
        XCTAssertTrue(linkTypes.contains(.URL))
        XCTAssertTrue(linkTypes.contains(.string))
        XCTAssertEqual(linkWriter.pasteboardPropertyList(forType: .string) as? String, "https://swift.org")

        // 3. Image item: HUDImageFilePromiseWriter with internalItemType + .png + file promise
        let pngData = makeTestPNGData()
        let imgItem = try store.insertItem(
            ClipboardItem(kinds: [.image], preview: "4 × 4", imagePixelWidth: 4, imagePixelHeight: 4, contentHash: "writer-img"),
            imageFullData: pngData
        )
        let imgWriter = HUDCardPasteboardWriter.writer(for: imgItem, blobs: store.blobs)
        XCTAssertTrue(imgWriter is HUDImageFilePromiseWriter)
        let imgTypes = imgWriter.writableTypes(for: isolatedPB)
        XCTAssertTrue(imgTypes.contains(HUDCardPasteboardWriter.internalItemType))
        XCTAssertTrue(imgTypes.contains(.png))
        XCTAssertFalse(imgTypes.contains(.string))
        let promisedPNG = try XCTUnwrap(imgWriter.pasteboardPropertyList(forType: .png) as? Data)
        XCTAssertEqual(promisedPNG, pngData)

        // 4. File item
        let tempFile = tempDir.appendingPathComponent("dragged.txt")
        try Data("drag-file".utf8).write(to: tempFile)
        let bookmark = try tempFile.bookmarkData()
        let fileItem = ClipboardItem(
            kinds: [.file],
            preview: "dragged.txt",
            contentHash: "writer-file",
            fileBookmarks: [bookmark],
            fileNames: ["dragged.txt"]
        )
        let fileWriter = HUDCardPasteboardWriter.writer(for: fileItem, blobs: store.blobs)
        let fileTypes = fileWriter.writableTypes(for: isolatedPB)
        XCTAssertTrue(fileTypes.contains(HUDCardPasteboardWriter.internalItemType))
        XCTAssertTrue(fileTypes.contains(.fileURL))
    }

    func testStaticPureLocalRepoHygieneAndEntitlements() throws {
        // 1. Inspect runtime entitlements of the hosted PasteClone.app via Security framework
        // (avoids macOS TCC ~/Documents prompts when running inside PasteClone.app)
        var secCode: SecCode?
        let selfStatus = SecCodeCopySelf([], &secCode)
        if selfStatus == errSecSuccess, let secCode {
            var staticCode: SecStaticCode?
            if SecCodeCopyStaticCode(secCode, [], &staticCode) == errSecSuccess, let staticCode {
                var signingInfo: CFDictionary?
                let infoFlags = SecCSFlags(rawValue: kSecCSSigningInformation)
                if SecCodeCopySigningInformation(staticCode, infoFlags, &signingInfo) == errSecSuccess,
                   let info = signingInfo as? [String: Any],
                   let entitlements = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any] {
                    XCTAssertNil(entitlements["com.apple.developer.icloud-services"])
                    XCTAssertNil(entitlements["com.apple.developer.icloud-container-identifiers"])
                    XCTAssertNil(entitlements["com.apple.developer.aps-environment"])
                }
            }
        }

        // 2. Deleted R1/R2 classes and out-of-scope MCP server classes must NOT be compiled into PasteClone
        let forbiddenClasses = [
            "PasteClone.SyncCoordinator",
            "PasteClone.CKSyncDriver",
            "PasteClone.PinboardSharingCoordinator",
            "PasteClone.Device",
            "PasteClone.ListMetadata",
            "PasteClone.ObjectShare",
            "PasteClone.AutoBackupCoordinator",
            "PasteClone.StoreChangePublisher",
            "PasteClone.SearchIndex",
            "PasteClone.HUDCardView",
            "PasteClone.MCPServer",
            "PasteClone.PasteMCPServer",
        ]
        for className in forbiddenClasses {
            XCTAssertNil(NSClassFromString(className), "Forbidden class still linked: \(className)")
        }

        // 3. No legacy CloudKit entitlement plist bundled in PasteClone.app resources
        XCTAssertNil(Bundle.main.url(forResource: "PasteClone", withExtension: "entitlements"))
    }

    @MainActor
    private func waitUntil(
        timeout: TimeInterval = 2.0,
        condition: @escaping @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting for condition")
    }

    private func makeTestPNGData(width: Int = 4, height: Int = 4) -> Data {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.systemRed.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }
}
