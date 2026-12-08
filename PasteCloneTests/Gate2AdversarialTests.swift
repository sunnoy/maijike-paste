import AppKit
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers
import XCTest
@testable import PasteClone

final class Gate2AdversarialTests: XCTestCase {
    private var tempDir: URL!
    private var store: LocalStore!
    private var suiteName: String!
    private var testDefaults: UserDefaults!
    private var testPasteboard: NSPasteboard!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PasteCloneTests-Gate2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        store = LocalStore(baseDirectory: tempDir)

        suiteName = "com.research.pasteclone.gate2.\(UUID().uuidString)"
        testDefaults = UserDefaults(suiteName: suiteName)!
        testPasteboard = NSPasteboard(name: NSPasteboard.Name("test-gate2-\(UUID().uuidString)"))
        testPasteboard.clearContents()
    }

    override func tearDownWithError() throws {
        testPasteboard?.clearContents()
        testPasteboard = nil
        if let suiteName {
            testDefaults?.removePersistentDomain(forName: suiteName)
        }
        testDefaults = nil
        suiteName = nil
        store = nil
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
        try super.tearDownWithError()
    }

    // MARK: - 1. FTS5 Adversarial Queries, CJK & Highlighting

    @MainActor
    func testFTS5AdversarialQueriesCJKAndHighlight() throws {
        let boards = store.fetchPinboards()
        let staging = try XCTUnwrap(boards.first(where: { $0.name == "暂存" }))

        let cjkItem = ClipboardItem(
            kinds: [.text],
            preview: "这是暂存测试内容，包含密码管理",
            plainText: "这是暂存测试内容，包含密码管理",
            contentHash: "g2-cjk",
            pinboardID: staging.id
        )
        let specialItem = ClipboardItem(
            kinds: [.text],
            preview: "hello world -flag OR AND * : {json} [0] %PATH% $HOME a_b.c-d #FF5733",
            plainText: "hello world -flag OR AND * : {json} [0] %PATH% $HOME a_b.c-d #FF5733",
            contentHash: "g2-special"
        )
        try store.insertItem(cjkItem)
        try store.insertItem(specialItem)

        let service = SearchService(store: store, suggester: VocabularySuggester(store: store))

        // Unbalanced quotes, FTS5 boolean/wildcard/colon operators must not crash or throw syntax errors
        let safeQueries = ["\"", "\"\"", "\"\"\"", "\"hello", "hello\"", "-", "OR", "AND", "NOT", "*", ":", "foo:bar", "()", "NEAR"]
        for q in safeQueries {
            _ = service.search(SearchQuery(text: q), limit: 20)
        }

        // Literal tokenchars & operators
        XCTAssertEqual(service.search(SearchQuery(text: "-flag"), limit: 20).map(\.item.id), [specialItem.id])
        XCTAssertEqual(service.search(SearchQuery(text: "{json}"), limit: 20).map(\.item.id), [specialItem.id])
        XCTAssertEqual(service.search(SearchQuery(text: "[0]"), limit: 20).map(\.item.id), [specialItem.id])
        XCTAssertEqual(service.search(SearchQuery(text: "%PATH%"), limit: 20).map(\.item.id), [specialItem.id])
        XCTAssertEqual(service.search(SearchQuery(text: "$HOME"), limit: 20).map(\.item.id), [specialItem.id])
        XCTAssertEqual(service.search(SearchQuery(text: "a_b.c-d"), limit: 20).map(\.item.id), [specialItem.id])
        XCTAssertEqual(service.search(SearchQuery(text: "#FF5733"), limit: 20).map(\.item.id), [specialItem.id])
        XCTAssertEqual(service.search(SearchQuery(text: "OR"), limit: 20).map(\.item.id), [specialItem.id])
        XCTAssertEqual(service.search(SearchQuery(text: "AND"), limit: 20).map(\.item.id), [specialItem.id])

        // Non-ASCII CJK substring & pinboard queries
        let cjkHits = service.search(SearchQuery(text: "暂存"), limit: 20)
        XCTAssertEqual(cjkHits.map(\.item.id), [cjkItem.id])
        let cjkSubHits = service.search(SearchQuery(text: "密码"), limit: 20)
        XCTAssertEqual(cjkSubHits.map(\.item.id), [cjkItem.id])
        let pinCJKHits = service.search(SearchQuery(text: "pin:暂存"), limit: 20)
        XCTAssertEqual(pinCJKHits.map(\.item.id), [cjkItem.id])

        // Unbalanced quote query `"hello` should still match `hello` and highlight `hello`
        let unbalancedHits = service.search(SearchQuery(text: "\"hello"), limit: 20)
        XCTAssertEqual(unbalancedHits.map(\.item.id), [specialItem.id])
        if let hit = unbalancedHits.first {
            let excerpt = SearchHighlight.attributedExcerpt(for: specialItem.plainText ?? "", terms: hit.matchedTerms)
            let range = (excerpt.string as NSString).range(of: "hello")
            XCTAssertNotEqual(range.location, NSNotFound)
            let bg = excerpt.attribute(.backgroundColor, at: range.location, effectiveRange: nil)
            XCTAssertNotNil(bg, "Unbalanced quote query `\"hello` should still highlight `hello`")
        }
    }

    // MARK: - 2. ImportExport Edge Cases & Large CAS Dedup

    func testImportExportCorruptedEmptyV2V1AndLargeCASDedup() throws {
        // Corrupted JSON must throw and not mutate store
        let beforeCount = store.fetchItems(limit: 50).count
        XCTAssertThrowsError(try ImportExport.import(Data("{broken json".utf8), into: store))
        XCTAssertThrowsError(try ImportExport.import(Data("{\"version\": 2, \"items\": [{\"bad\": 1}]}".utf8), into: store))
        XCTAssertEqual(store.fetchItems(limit: 50).count, beforeCount)

        // Empty v2 backup
        let emptyBackup = ImportExport.PortableBackup(version: 2, exportedAt: .now, pinboards: [], items: [])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let emptyV2Data = try encoder.encode(emptyBackup)
        XCTAssertEqual(try ImportExport.import(emptyV2Data, into: store), 0)

        // Legacy v1 backup without pinboards
        let v1NoBoard = [
            ImportExport.PortableItem(
                id: UUID(),
                createdAt: .now,
                lastUsedAt: .now,
                sourceBundleID: nil,
                sourceAppName: nil,
                kinds: ["text"],
                title: nil,
                preview: "Legacy v1 text",
                plainText: "Legacy v1 text",
                imageText: nil,
                webURLString: nil,
                colorHex: nil,
                contentHash: "g2-v1-noboard",
                isFavorite: false,
                pinboardID: nil,
                pinboardName: nil,
                imagePixelWidth: nil,
                imagePixelHeight: nil,
                displayOrderInPinboard: nil,
                thumbnailBase64: nil,
                imageBase64: nil,
                rtfBase64: nil,
                htmlBase64: nil,
                rawItemsBase64: nil,
                rawUTITypes: nil
            )
        ]
        XCTAssertEqual(try ImportExport.import(try encoder.encode(v1NoBoard), into: store), 1)

        // Large CAS deduplication across multiple items sharing identical 512KB payload
        let largePayload = Data(repeating: 0xAB, count: 512 * 1024)
        var insertedHashes: Set<String> = []
        for idx in 0..<5 {
            let item = ClipboardItem(
                kinds: [.image],
                preview: "DupImage \(idx)",
                contentHash: "g2-large-\(idx)"
            )
            let saved = try store.insertItem(item, imageFullData: largePayload)
            if let h = saved.imageFullHash {
                insertedHashes.insert(h)
            }
        }
        XCTAssertEqual(insertedHashes.count, 1, "Identical large payloads must share a single CAS hash")

        let exported = try ImportExport.export(from: store)
        let destDir = tempDir.appendingPathComponent("dest-large", isDirectory: true)
        let destStore = LocalStore(baseDirectory: destDir)
        let importedCount = try ImportExport.import(exported, into: destStore)
        XCTAssertEqual(importedCount, 6)

        // Verify only 1 CAS file exists in destStore for all 5 large image items
        let casFiles = try FileManager.default.subpathsOfDirectory(atPath: destStore.blobs.rootDirectory.path)
            .filter { !$0.hasPrefix(".") && $0.contains("/") }
        XCTAssertEqual(casFiles.count, 1)
    }

    // MARK: - 3. LocalStore.updateContent (⌘E) Collision, Re-edit, Export/Re-import & Paste Consistency

    func testUpdateContentCollisionReEditExportReimportAndPasteConsistency() throws {
        // Capture two items with rawPasteboardItems (just like real clipboard captures)
        let pbItem1 = NSPasteboardItem()
        pbItem1.setString("Original Clip One", forType: .string)
        testPasteboard.clearContents()
        testPasteboard.writeObjects([pbItem1])
        let draft1 = try XCTUnwrap(PasteboardReader().captureDraft(from: testPasteboard))
        let snap1 = PasteboardReader.enrich(draft1)
        let saved1 = try store.upsertCapture(snap1).item

        let pbItem2 = NSPasteboardItem()
        pbItem2.setString("Original Clip Two", forType: .string)
        testPasteboard.clearContents()
        testPasteboard.writeObjects([pbItem2])
        let draft2 = try XCTUnwrap(PasteboardReader().captureDraft(from: testPasteboard))
        let snap2 = PasteboardReader.enrich(draft2)
        let saved2 = try store.upsertCapture(snap2).item

        XCTAssertNotNil(saved1.rawItemsHash, "Real clipboard capture stores rawItemsHash")

        // Edit saved1 to "Shared Edited Text"
        try store.updateContent(id: saved1.id, plainText: "Shared Edited Text")
        let edited1 = try XCTUnwrap(store.fetchItem(id: saved1.id))
        XCTAssertEqual(edited1.plainText, "Shared Edited Text")

        // Pasting edited1 via PasteboardItemDataProvider MUST yield "Shared Edited Text", NOT "Original Clip One"!
        let provider1 = PasteboardItemDataProvider(payload: PastePayload(edited1, blobs: store.blobs))
        let outPB = NSPasteboardItem()
        outPB.setDataProvider(provider1, forTypes: provider1.declaredTypes)
        testPasteboard.clearContents()
        XCTAssertTrue(testPasteboard.writeObjects([outPB]))
        XCTAssertEqual(testPasteboard.string(forType: .string), "Shared Edited Text",
                       "Editing an item via ⌘E must not paste stale rawItemsHash content")

        // Edit saved2 to identical text -> triggers content_hash collision fallback
        try store.updateContent(id: saved2.id, plainText: "Shared Edited Text")
        let edited2 = try XCTUnwrap(store.fetchItem(id: saved2.id))
        XCTAssertEqual(edited2.contentHash, "edited-\(saved2.id.uuidString)")

        // Edit saved2 AGAIN to same text, then to another text, then back to identical text
        try store.updateContent(id: saved2.id, plainText: "Shared Edited Text")
        try store.updateContent(id: saved2.id, plainText: "Intermediate Text")
        try store.updateContent(id: saved2.id, plainText: "Shared Edited Text")
        let reEdited2 = try XCTUnwrap(store.fetchItem(id: saved2.id))
        XCTAssertEqual(reEdited2.plainText, "Shared Edited Text")

        // Export & re-import into fresh store: both items must survive!
        let backupData = try ImportExport.export(from: store)
        let destStore = LocalStore(baseDirectory: tempDir.appendingPathComponent("reimport-collide", isDirectory: true))
        XCTAssertEqual(try ImportExport.import(backupData, into: destStore), 2)
        XCTAssertEqual(destStore.fetchItem(id: saved1.id)?.plainText, "Shared Edited Text")
        XCTAssertEqual(destStore.fetchItem(id: saved2.id)?.plainText, "Shared Edited Text")

        // Also verify link edit (⌘E) with rawItemsHash pastes the NEW URL
        let linkPB = NSPasteboardItem()
        linkPB.setString("https://old.example.com", forType: .URL)
        linkPB.setString("https://old.example.com", forType: .string)
        testPasteboard.clearContents()
        testPasteboard.writeObjects([linkPB])
        let linkDraft = try XCTUnwrap(PasteboardReader().captureDraft(from: testPasteboard))
        let savedLink = try store.upsertCapture(PasteboardReader.enrich(linkDraft)).item
        try store.updateContent(id: savedLink.id, plainText: "https://new.example.org/path", webURLString: "https://new.example.org/path")
        let editedLink = try XCTUnwrap(store.fetchItem(id: savedLink.id))
        let linkProvider = PasteboardItemDataProvider(payload: PastePayload(editedLink, blobs: store.blobs))
        let outLinkPB = NSPasteboardItem()
        outLinkPB.setDataProvider(linkProvider, forTypes: linkProvider.declaredTypes)
        testPasteboard.clearContents()
        XCTAssertTrue(testPasteboard.writeObjects([outLinkPB]))
        XCTAssertEqual(testPasteboard.string(forType: .URL), "https://new.example.org/path")
        XCTAssertEqual(testPasteboard.string(forType: .string), "https://new.example.org/path")
    }

    // MARK: - 4. ClipboardWatcher Concurrent pollOnce & Rapid Power/Lock State Transitions

    @MainActor
    func testWatcherConcurrentPollOnceAndRapidSleepLockTransitions() async throws {
        let excludes = ExcludeRuleStore(defaults: testDefaults)
        let watcher = ClipboardWatcher(
            reader: PasteboardReader(),
            store: store,
            excludes: excludes,
            pasteboard: testPasteboard
        )

        // Trigger async background ingest, then immediately overwrite pasteboard & call synchronousCommit
        testPasteboard.clearContents()
        testPasteboard.setString("first-async-item", forType: .string)
        watcher.pollOnce(synchronousCommit: false)

        testPasteboard.clearContents()
        testPasteboard.setString("second-sync-item", forType: .string)
        watcher.pollOnce(synchronousCommit: true)

        // Immediately after synchronousCommit, second-sync-item must be at index 0
        let immediateItems = store.fetchItems(limit: 10)
        XCTAssertEqual(immediateItems.first?.plainText, "second-sync-item")

        // Wait for background ingest to settle; second-sync-item must remain newest
        try await Task.sleep(for: .milliseconds(120))
        let settledItems = store.fetchItems(limit: 10)
        XCTAssertEqual(settledItems.first?.plainText, "second-sync-item")

        // Rapid sleep/lock/wake/unlock transitions: wake while locked MUST stay .suspended!
        watcher.start()
        defer { watcher.stop() }
        watcher.handleScreenSleep()
        XCTAssertEqual(watcher.pollingTier, .suspended)
        XCTAssertFalse(watcher.isTimerScheduled)

        watcher.handleScreenLock()
        XCTAssertEqual(watcher.pollingTier, .suspended)

        watcher.handleScreenWake()
        XCTAssertEqual(watcher.pollingTier, .suspended, "Waking while screen is still locked must remain suspended")
        XCTAssertFalse(watcher.isTimerScheduled)

        watcher.handleScreenUnlock()
        XCTAssertNotEqual(watcher.pollingTier, .suspended)
        XCTAssertTrue(watcher.isTimerScheduled)

        // Rapid sleep/wake cycle
        for _ in 0..<5 {
            watcher.handleScreenSleep()
            XCTAssertFalse(watcher.isTimerScheduled)
            watcher.handleScreenWake()
            XCTAssertTrue(watcher.isTimerScheduled)
        }
    }

    // MARK: - 5. PasteboardItemDataProvider Ordering, TIFF Conversion & Missing CAS Fallback

    func testDataProviderMultiTypeOrderingTIFFConversionAndMissingCAS() throws {
        let pngData = makeTestPNGData(width: 8, height: 6)
        let imgHash = try store.blobs.put(pngData)
        let imgPayload = PastePayload(preview: "8 × 6", imageFullHash: imgHash, blobs: store.blobs)
        let provider = PasteboardItemDataProvider(payload: imgPayload)

        let pbItem = NSPasteboardItem()
        pbItem.setDataProvider(provider, forTypes: provider.declaredTypes)
        testPasteboard.clearContents()
        XCTAssertTrue(testPasteboard.writeObjects([pbItem]))

        // Request TIFF BEFORE PNG
        let tiffData = try XCTUnwrap(testPasteboard.data(forType: .tiff))
        let src = try XCTUnwrap(CGImageSourceCreateWithData(tiffData as CFData, nil))
        let uti = try XCTUnwrap(CGImageSourceGetType(src) as String?)
        XCTAssertTrue(UTType(uti)?.conforms(to: .tiff) == true)

        let readPNG = try XCTUnwrap(testPasteboard.data(forType: .png))
        XCTAssertEqual(readPNG, pngData)
        XCTAssertEqual(provider.providedTypes, [.tiff, .png])

        // Missing CAS blob fallback: rawItemsHash deleted, plainText still resolves cleanly
        let rawBlob = try PropertyListSerialization.data(
            fromPropertyList: [["public.utf8-plain-text": Data("StaleRaw".utf8)]],
            format: .binary,
            options: 0
        )
        let missingRawHash = try store.blobs.put(rawBlob)
        try FileManager.default.removeItem(at: store.blobs.url(for: missingRawHash))

        let fallbackPayload = PastePayload(
            preview: "Fallback Plain",
            plainText: "Fallback Plain",
            rawUTITypes: ["public.utf8-plain-text"],
            rawItemsHash: missingRawHash,
            blobs: store.blobs
        )
        let fallbackProvider = PasteboardItemDataProvider(payload: fallbackPayload)
        let pbFallback = NSPasteboardItem()
        pbFallback.setDataProvider(fallbackProvider, forTypes: fallbackProvider.declaredTypes)
        testPasteboard.clearContents()
        XCTAssertTrue(testPasteboard.writeObjects([pbFallback]))
        XCTAssertEqual(testPasteboard.string(forType: .string), "Fallback Plain")

        // Missing image CAS blob returns nil without crashing
        let missingImgPayload = PastePayload(preview: "Missing", imageFullHash: String(repeating: "0", count: 64), blobs: store.blobs)
        let missingImgProvider = PasteboardItemDataProvider(payload: missingImgPayload)
        let pbMissingImg = NSPasteboardItem()
        pbMissingImg.setDataProvider(missingImgProvider, forTypes: missingImgProvider.declaredTypes)
        testPasteboard.clearContents()
        XCTAssertTrue(testPasteboard.writeObjects([pbMissingImg]))
        XCTAssertNil(testPasteboard.data(forType: .png))
    }

    // MARK: - 6. PasteStack Edge Cases & PasteStackWindowController Rich HTML / Thumbnail / Privacy

    @MainActor
    func testPasteStackEdgeCasesAndWindowControllerPreview() throws {
        let stack = PasteStack()
        // Empty popAllInOrder
        XCTAssertTrue(stack.popAllInOrder().isEmpty)
        XCTAssertFalse(stack.canUndo)
        XCTAssertFalse(stack.isActive)

        let a = ClipboardItem(kinds: [.text], preview: "A", plainText: "A", contentHash: "ps-a")
        let b = ClipboardItem(kinds: [.text], preview: "B", plainText: "B", contentHash: "ps-b")
        let c = ClipboardItem(kinds: [.text], preview: "C", plainText: "C", contentHash: "ps-c")

        stack.activate(with: [a, b, c])
        // Out-of-bounds moveItem
        stack.moveItem(from: -1, to: 1)
        stack.moveItem(from: 99, to: 0)
        XCTAssertEqual(stack.items.map(\.id), [a.id, b.id, c.id])
        stack.moveItem(from: 0, to: -10)
        XCTAssertEqual(stack.items.map(\.id), [a.id, b.id, c.id])

        // LIFO popItem + popAllInOrder + undo
        stack.toggleOrder()
        XCTAssertEqual(stack.orderMode, .lifo)
        XCTAssertEqual(stack.popHead()?.id, c.id) // items = [A, B]
        let remainingLIFO = stack.popAllInOrder()
        XCTAssertEqual(remainingLIFO.map(\.id), [b.id, a.id])
        XCTAssertTrue(stack.undo()) // restores [A, B] in LIFO
        XCTAssertEqual(stack.orderedItems.map(\.id), [b.id, a.id])
        XCTAssertTrue(stack.undo()) // restores [A, B, C] in LIFO
        XCTAssertEqual(stack.orderedItems.map(\.id), [c.id, b.id, a.id])

        // PasteStackWindowController richText, UTF-8 HTML, image thumbnail, privacy blur
        let mima = try XCTUnwrap(store.fetchPinboards().first(where: { $0.name == "mima" && $0.isPrivate }))
        let rtfData = Data("{\\rtf1\\ansi {\\b BoldRTF} text}".utf8)
        let htmlData = Data("<p><b>你好世界</b> HTML</p>".utf8)
        let pngData = makeTestPNGData(width: 12, height: 12)

        let rtfItem = try store.insertItem(
            ClipboardItem(kinds: [.richText, .text], preview: "BoldRTF text", plainText: "BoldRTF text", contentHash: "ps-rtf"),
            rtfData: rtfData
        )
        let htmlItem = try store.insertItem(
            ClipboardItem(kinds: [.html, .text], preview: "你好世界 HTML", plainText: "你好世界 HTML", contentHash: "ps-html"),
            htmlData: htmlData
        )
        let imgItem = try store.insertItem(
            ClipboardItem(kinds: [.image], preview: "12 × 12", imagePixelWidth: 12, imagePixelHeight: 12, contentHash: "ps-img"),
            thumbnailData: pngData,
            imageFullData: pngData
        )
        let privItem = try store.insertItem(
            ClipboardItem(kinds: [.text], preview: "secret-pin", plainText: "secret-pin", contentHash: "ps-priv", pinboardID: mima.id)
        )

        let excludes = ExcludeRuleStore(defaults: testDefaults)
        let watcher = ClipboardWatcher(store: store, excludes: excludes, pasteboard: testPasteboard)
        let paster = Paster(watcher: watcher, store: store, pasteboard: testPasteboard)
        stack.activate(with: [rtfItem, htmlItem, imgItem, privItem])
        if stack.orderMode == .lifo { stack.toggleOrder() }

        let wc = PasteStackWindowController(stack: stack, paster: paster, store: store, onPasteAll: {}, onUndo: {})
        wc.show()
        defer { wc.hide() }

        let tableView = try XCTUnwrap(findSubview(ofType: NSTableView.self, in: wc.window?.contentView))
        XCTAssertEqual(wc.numberOfRows(in: tableView), 4)

        // Row 0: RTF
        let row0 = try XCTUnwrap(wc.tableView(tableView, viewFor: nil, row: 0))
        let row0Labels = findAllSubviews(ofType: NSTextField.self, in: row0).map(\.stringValue)
        XCTAssertTrue(row0Labels.contains(where: { $0.contains("BoldRTF") }))

        // Row 1: HTML UTF-8 CJK must NOT mojibake!
        let row1 = try XCTUnwrap(wc.tableView(tableView, viewFor: nil, row: 1))
        let row1Labels = findAllSubviews(ofType: NSTextField.self, in: row1).map(\.stringValue)
        XCTAssertTrue(row1Labels.contains(where: { $0.contains("你好世界") }),
                      "HTML preview in PasteStack must preserve UTF-8 CJK characters, got: \(row1Labels)")

        // Row 2: Image thumbnail rendered
        let row2 = try XCTUnwrap(wc.tableView(tableView, viewFor: nil, row: 2))
        let row2Images = findAllSubviews(ofType: NSImageView.self, in: row2)
        XCTAssertTrue(row2Images.contains(where: { !$0.isHidden && $0.image != nil }))

        // Row 3: Private pinboard item has visible blur overlay and masks secret text
        let row3 = try XCTUnwrap(wc.tableView(tableView, viewFor: nil, row: 3))
        let blurViews = findAllSubviews(ofType: NSVisualEffectView.self, in: row3)
        XCTAssertTrue(blurViews.contains(where: { !$0.isHidden }))
        let row3Labels = findAllSubviews(ofType: NSTextField.self, in: row3).map(\.stringValue)
        XCTAssertFalse(row3Labels.contains(where: { $0.contains("secret-pin") }))
    }

    // MARK: - 7. Objective HUD & UI Functional Checklist Verification

    @MainActor
    func testHUDCardVisualsRenameEditQuickCreateAndDragWriters() async throws {
        let vm = HUDViewModel(store: store)
        let staging = try XCTUnwrap(vm.pinboards.first(where: { $0.name == "暂存" }))

        // Quick create Pinboard (with isPrivate) & Snippet
        vm.createNewPinboard(name: "Gate2Private", symbolName: "lock", colorToken: "purple", isPrivate: true)
        let createdBoard = try XCTUnwrap(vm.pinboards.first(where: { $0.name == "Gate2Private" }))
        XCTAssertTrue(createdBoard.isPrivate)

        // Single pinboard active -> new snippet auto-pins to it
        vm.selectPinboard(staging.id)
        vm.createNewTextItem("Snippet body", title: "MySnippet")
        let snippet = try XCTUnwrap(vm.items.first(where: { $0.title == "MySnippet" }))
        XCTAssertEqual(snippet.pinboardID, staging.id)

        // Clear pinboard filter -> create unpinned link item & image item
        vm.selectPinboard(nil)
        let pngData = makeTestPNGData(width: 24, height: 18)
        let imgItem = try store.insertItem(
            ClipboardItem(kinds: [.image], preview: "24 × 18", imagePixelWidth: 24, imagePixelHeight: 18, contentHash: "g2-hud-img"),
            thumbnailData: pngData,
            imageFullData: pngData
        )
        let linkItem = try store.insertItem(
            ClipboardItem(kinds: [.link, .text], preview: "https://apple.com", plainText: "https://apple.com", webURLString: "https://apple.com", contentHash: "g2-hud-link")
        )
        let colorItem = try store.insertItem(
            ClipboardItem(kinds: [.color], preview: "#336699", colorHex: "#336699", contentHash: "g2-hud-color")
        )
        vm.reload()

        // ⌘R Inline rename via HUDCollectionController + HUDCardCell
        let controller = HUDCollectionController(
            viewModel: vm,
            onCommit: {},
            onPasteItem: { _ in },
            onItemAction: { _, _ in }
        )
        let panel = HUDPanel(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 280))
        panel.alphaValue = 0.01
        panel.ignoresMouseEvents = false
        panel.contentViewController = controller
        panel.orderFrontRegardless()
        panel.makeKeyAndOrderFront(nil)
        defer { panel.orderOut(nil) }

        controller.view.frame = NSRect(x: 0, y: 0, width: 1200, height: 280)
        controller.view.layoutSubtreeIfNeeded()

        let scrollView = try XCTUnwrap(controller.view.subviews.first as? NSScrollView)
        let collectionView = try XCTUnwrap(scrollView.documentView as? NSCollectionView)

        try await waitUntil {
            collectionView.visibleItems().count >= 4
        }

        // Verify 6.6/7.0 borderless card & 8pt inner image corner radius
        let imgIndex = try XCTUnwrap(vm.indexOfItem(id: imgItem.id))
        let imgCell = try XCTUnwrap(collectionView.item(at: IndexPath(item: imgIndex, section: 0)) as? HUDCardCell)
        XCTAssertEqual(imgCell.view.layer?.borderWidth ?? -1, 0, accuracy: 0.001)
        let cardContentView = try XCTUnwrap(imgCell.view.subviews.first)
        XCTAssertEqual(cardContentView.layer?.borderWidth ?? -1, 0, accuracy: 0.001)
        XCTAssertEqual(cardContentView.layer?.cornerRadius ?? 0, 14, accuracy: 0.001)

        // Find bodyContainerView's sublayer with cornerRadius == 8
        let allSublayers = cardContentView.subviews.flatMap { $0.layer?.sublayers ?? [] }
        XCTAssertTrue(allSublayers.contains(where: { abs($0.cornerRadius - 8) < 0.01 && $0.masksToBounds }),
                      "Image card must have 8pt continuous inner image corner radius")

        // ⌘R inline rename flow on snippet
        let snipIdx = try XCTUnwrap(vm.indexOfItem(id: snippet.id))
        vm.jumpToIndex(snipIdx)
        panel.makeKey()
        vm.beginRenameSelected()
        try await Task.sleep(for: .milliseconds(150))
        let snipCell = try XCTUnwrap(collectionView.item(at: IndexPath(item: snipIdx, section: 0)) as? HUDCardCell)
        let tfVisible = findAllSubviews(ofType: NSTextField.self, in: snipCell.view)
            .contains(where: { $0.isEditable && !$0.isHidden })
        XCTAssertTrue(tfVisible, "Inline rename field should be visible; isKey=\(panel.isKeyWindow) renamingID=\(String(describing: vm.renamingItemID)) storedTitle=\(String(describing: store.fetchItem(id: snippet.id)?.title))")
        vm.endRename(with: "SearchableRenamedAlias")
        let aliasHits = vm.search.search(SearchQuery(text: "SearchableRenamedAlias"), limit: 10)
        XCTAssertEqual(aliasHits.map(\.item.id), [snippet.id])

        // Also verify HUDWindowController.show() zero-latency onBeforeShow + non-activating policy
        let excludes = ExcludeRuleStore(defaults: testDefaults)
        let watcher = ClipboardWatcher(store: store, excludes: excludes, pasteboard: testPasteboard)
        let paster = Paster(watcher: watcher, store: store, pasteboard: testPasteboard)
        let hudWC = HUDWindowController(viewModel: vm, paster: paster)
        hudWC.onBeforeShow = { [weak watcher] in
            watcher?.pollOnce(synchronousCommit: true)
        }
        testPasteboard.clearContents()
        testPasteboard.setString("summon-zero-latency-item", forType: .string)
        let policyBefore = NSApp.activationPolicy()
        hudWC.show()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(NSApp.activationPolicy(), policyBefore)
        XCTAssertTrue(hudWC.window?.styleMask.contains(.nonactivatingPanel) == true)
        XCTAssertEqual(vm.items.first?.plainText, "summon-zero-latency-item")
        hudWC.dismiss()
        try await Task.sleep(for: .milliseconds(250))

        // ⌘E link edit validation & saving
        let linkIdx = try XCTUnwrap(vm.indexOfItem(id: linkItem.id))
        vm.jumpToIndex(linkIdx)
        vm.beginEditSelected()
        XCTAssertEqual(vm.editingItemID, linkItem.id)
        if case .valid(let validated) = URLValidator.validate("https://developer.apple.com/macos") {
            vm.endEdit(plainText: validated.absoluteString, webURLString: validated.absoluteString)
        } else {
            XCTFail("Expected valid URL")
        }
        XCTAssertNil(vm.editingItemID)
        XCTAssertEqual(store.fetchItem(id: linkItem.id)?.webURLString, "https://developer.apple.com/macos")

        // Color writer + multi-selection drag writers
        let colorWriter = HUDCardPasteboardWriter.writer(for: colorItem, blobs: store.blobs)
        let isolatedPB = NSPasteboard(name: NSPasteboard.Name("test-g2-color-\(UUID().uuidString)"))
        defer { isolatedPB.clearContents() }
        XCTAssertTrue(colorWriter.writableTypes(for: isolatedPB).contains(.color))
        XCTAssertEqual(colorWriter.pasteboardPropertyList(forType: .string) as? String, "#336699")

        vm.selectAll()
        XCTAssertGreaterThanOrEqual(vm.orderedMultiSelection().count, 4)

        // Pinboard reorder
        let origOrder = vm.pinboards.map(\.id)
        let reversed = Array(origOrder.reversed())
        vm.reorderPinboards(orderedIDs: reversed)
        XCTAssertEqual(store.fetchPinboards().map(\.id), reversed)
    }

    // MARK: - Helpers

    @MainActor
    private func waitUntil(timeout: TimeInterval = 2.0, condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting for condition")
    }

    @MainActor
    private func findSubview<T: NSView>(ofType type: T.Type, in root: NSView?) -> T? {
        guard let root else { return nil }
        if let match = root as? T { return match }
        for sub in root.subviews {
            if let match = findSubview(ofType: type, in: sub) { return match }
        }
        return nil
    }

    @MainActor
    private func findAllSubviews<T: NSView>(ofType type: T.Type, in root: NSView?) -> [T] {
        guard let root else { return [] }
        var result: [T] = []
        if let match = root as? T { result.append(match) }
        for sub in root.subviews {
            result.append(contentsOf: findAllSubviews(ofType: type, in: sub))
        }
        return result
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
        NSColor.systemGreen.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }
}
