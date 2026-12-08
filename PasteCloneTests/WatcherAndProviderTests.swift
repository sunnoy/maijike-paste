import AppKit
import ApplicationServices
import Foundation
import os
import XCTest
@testable import PasteClone

final class WatcherAndProviderTests: XCTestCase {
    private var tempDir: URL!
    private var store: LocalStore!
    private var suiteName: String!
    private var testDefaults: UserDefaults!
    private var testPasteboard: NSPasteboard!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PasteCloneTests-Watcher-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        store = LocalStore(baseDirectory: tempDir)

        suiteName = "com.research.pasteclone.tests.\(UUID().uuidString)"
        testDefaults = UserDefaults(suiteName: suiteName)!
        testPasteboard = NSPasteboard(name: NSPasteboard.Name("test-pb-\(UUID().uuidString)"))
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

    @MainActor
    func testPollOnceSynchronousCommitZeroLatencyCapture() throws {
        let excludes = ExcludeRuleStore(defaults: testDefaults)
        let watcher = ClipboardWatcher(
            reader: PasteboardReader(),
            store: store,
            excludes: excludes,
            pasteboard: testPasteboard
        )

        testPasteboard.clearContents()
        testPasteboard.setString("zero-latency-sync-capture", forType: .string)

        // Zero-latency synchronous commit: item must be present immediately without sleeping
        watcher.pollOnce(synchronousCommit: true)

        let items = store.fetchItems(limit: 10)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.plainText, "zero-latency-sync-capture")
    }

    @MainActor
    func testAdaptivePowerSavingPollingStateMachine() throws {
        var fakeNow = Date(timeIntervalSince1970: 1_700_000_000)
        var stackActive = false
        var hudVisible = false

        let excludes = ExcludeRuleStore(defaults: testDefaults)
        let watcher = ClipboardWatcher(
            reader: PasteboardReader(),
            store: store,
            excludes: excludes,
            pasteboard: testPasteboard,
            nowProvider: { fakeNow },
            idleTimeout: 30
        )
        watcher.isStackActiveProvider = { stackActive }
        watcher.isHUDVisibleProvider = { hudVisible }

        watcher.start()
        defer { watcher.stop() }

        // Starts in .active
        XCTAssertEqual(watcher.pollingTier, .active)
        XCTAssertEqual(watcher.currentPollInterval, 0.35, accuracy: 0.001)
        XCTAssertEqual(watcher.currentTimerTolerance, 0.08, accuracy: 0.001)
        XCTAssertTrue(watcher.isTimerScheduled)

        // Advance past idleTimeout -> .idle with timer tolerance > 0
        fakeNow = fakeNow.addingTimeInterval(31)
        XCTAssertEqual(watcher.evaluatePollingTier(), .idle)
        XCTAssertEqual(watcher.currentPollInterval, 1.8, accuracy: 0.001)
        XCTAssertGreaterThan(watcher.currentTimerTolerance, 0)
        XCTAssertTrue(watcher.isTimerScheduled)

        // HUD visible boosts back to .active
        hudVisible = true
        XCTAssertEqual(watcher.evaluatePollingTier(), .active)
        XCTAssertEqual(watcher.currentPollInterval, 0.35, accuracy: 0.001)
        hudVisible = false
        XCTAssertEqual(watcher.evaluatePollingTier(), .idle)

        // Stack active boosts to .stackActive
        stackActive = true
        XCTAssertEqual(watcher.evaluatePollingTier(), .stackActive)
        XCTAssertEqual(watcher.currentPollInterval, 0.15, accuracy: 0.001)
        XCTAssertEqual(watcher.currentTimerTolerance, 0.03, accuracy: 0.001)

        // Screen sleep -> .suspended with 0 wakeups (timer invalidated)
        watcher.handleScreenSleep()
        XCTAssertEqual(watcher.pollingTier, .suspended)
        XCTAssertEqual(watcher.currentPollInterval, 0)
        XCTAssertFalse(watcher.isTimerScheduled)

        // Clipboard changes while asleep; wake resumes timer and polls
        testPasteboard.clearContents()
        testPasteboard.setString("captured-on-wake", forType: .string)
        watcher.handleScreenWake()
        XCTAssertEqual(watcher.pollingTier, .stackActive)
        XCTAssertTrue(watcher.isTimerScheduled)

        // Pump briefly for async ingest triggered by handleScreenWake()'s pollOnce()
        let wakeExp = expectation(description: "Wake poll commits clip")
        Task { @MainActor in
            for _ in 0..<20 {
                if self.store.fetchItems(limit: 10).contains(where: { $0.plainText == "captured-on-wake" }) {
                    wakeExp.fulfill()
                    return
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        wait(for: [wakeExp], timeout: 2.0)

        // Screen lock -> .suspended (0 wakeups); unlock resumes & polls
        stackActive = false
        watcher.handleScreenLock()
        XCTAssertEqual(watcher.pollingTier, .suspended)
        XCTAssertFalse(watcher.isTimerScheduled)

        testPasteboard.clearContents()
        testPasteboard.setString("captured-on-unlock", forType: .string)
        watcher.handleScreenUnlock()
        XCTAssertNotEqual(watcher.pollingTier, .suspended)
        XCTAssertTrue(watcher.isTimerScheduled)

        let unlockExp = expectation(description: "Unlock poll commits clip")
        Task { @MainActor in
            for _ in 0..<20 {
                if self.store.fetchItems(limit: 10).contains(where: { $0.plainText == "captured-on-unlock" }) {
                    unlockExp.fulfill()
                    return
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        wait(for: [unlockExp], timeout: 2.0)
    }

    func testPasteboardItemDataProviderLazyDeferredWritingAndTypes() throws {
        // 1. Image lazy reading: verify blob is NOT loaded before pasteboard(_:item:provideDataForType:) is invoked
        let pngData = makeTestPNGData()
        let imgHash = try store.blobs.put(pngData)
        let blobURL = store.blobs.url(for: imgHash)
        let parkedURL = tempDir.appendingPathComponent("parked-blob.png")

        let imgPayload = PastePayload(
            preview: "4 × 4",
            imageFullHash: imgHash,
            blobs: store.blobs
        )
        let imgProvider = PasteboardItemDataProvider(payload: imgPayload)
        XCTAssertTrue(imgProvider.declaredTypes.contains(.png))
        XCTAssertTrue(imgProvider.declaredTypes.contains(.tiff))

        // Move blob temporarily before writeObjects to prove zero eager disk read during declaration/write
        try FileManager.default.moveItem(at: blobURL, to: parkedURL)

        let providedEvents = OSAllocatedUnfairLock(initialState: [NSPasteboard.PasteboardType]())
        imgProvider.onDataProvided = { type in
            providedEvents.withLock { $0.append(type) }
        }

        let pbImgItem = NSPasteboardItem()
        pbImgItem.setDataProvider(imgProvider, forTypes: imgProvider.declaredTypes)
        testPasteboard.clearContents()
        XCTAssertTrue(testPasteboard.writeObjects([pbImgItem]))
        XCTAssertTrue(imgProvider.providedTypes.isEmpty, "Blob must not be provided before consumer requests data")
        XCTAssertTrue(providedEvents.withLock { $0 }.isEmpty)

        // Restore blob before consumer actually requests .png and .tiff
        try FileManager.default.moveItem(at: parkedURL, to: blobURL)
        let readPNG = testPasteboard.data(forType: .png)
        XCTAssertEqual(readPNG, pngData)
        XCTAssertEqual(providedEvents.withLock { $0 }, [.png])
        XCTAssertEqual(imgProvider.providedTypes, [.png])

        let readTIFF = testPasteboard.data(forType: .tiff)
        XCTAssertNotNil(readTIFF)
        XCTAssertEqual(providedEvents.withLock { $0 }, [.png, .tiff])

        // 2. Text provider + onDataProvided
        let textPayload = PastePayload(
            preview: "Hello Lazy",
            plainText: "Hello Lazy",
            blobs: store.blobs
        )
        let textProvider = PasteboardItemDataProvider(payload: textPayload)
        let textProvided = OSAllocatedUnfairLock(initialState: [NSPasteboard.PasteboardType]())
        textProvider.onDataProvided = { type in
            textProvided.withLock { $0.append(type) }
        }
        let pbTextItem = NSPasteboardItem()
        pbTextItem.setDataProvider(textProvider, forTypes: textProvider.declaredTypes)
        testPasteboard.clearContents()
        XCTAssertTrue(testPasteboard.writeObjects([pbTextItem]))
        XCTAssertTrue(textProvided.withLock { $0 }.isEmpty)
        XCTAssertEqual(testPasteboard.string(forType: .string), "Hello Lazy")
        XCTAssertEqual(textProvided.withLock { $0 }, [.string])

        // 3. File URL lazy provider
        let tempFile = tempDir.appendingPathComponent("sample.txt")
        try Data("file-body".utf8).write(to: tempFile)
        let fileProvider = PasteboardItemDataProvider(payload: textPayload, fileURL: tempFile)
        XCTAssertEqual(fileProvider.declaredTypes, [.fileURL])
        let fileProvided = OSAllocatedUnfairLock(initialState: [NSPasteboard.PasteboardType]())
        fileProvider.onDataProvided = { type in
            fileProvided.withLock { $0.append(type) }
        }
        let pbFileItem = NSPasteboardItem()
        pbFileItem.setDataProvider(fileProvider, forTypes: fileProvider.declaredTypes)
        testPasteboard.clearContents()
        XCTAssertTrue(testPasteboard.writeObjects([pbFileItem]))
        XCTAssertTrue(fileProvided.withLock { $0 }.isEmpty)
        let readFileData = testPasteboard.data(forType: .fileURL)
        XCTAssertNotNil(readFileData)
        XCTAssertEqual(fileProvided.withLock { $0 }, [.fileURL])

        // 4. asPlainText strips rich types (.rtf, .html, .png, .URL, .color)
        let rtfData = Data("{\\rtf1 Rich}".utf8)
        let htmlData = Data("<b>Rich</b>".utf8)
        let richPayload = PastePayload(
            preview: "Plain fallback",
            plainText: "Plain fallback",
            webURLString: "https://example.com",
            colorHex: "#112233",
            imageFullHash: imgHash,
            blobs: store.blobs,
            inlineRTFData: rtfData,
            inlineHTMLData: htmlData
        )
        let richProvider = PasteboardItemDataProvider(payload: richPayload, asPlainText: false)
        XCTAssertTrue(richProvider.declaredTypes.contains(.rtf))
        XCTAssertTrue(richProvider.declaredTypes.contains(.html))
        XCTAssertTrue(richProvider.declaredTypes.contains(.png))

        let plainOnlyProvider = PasteboardItemDataProvider(payload: richPayload, asPlainText: true)
        XCTAssertEqual(plainOnlyProvider.declaredTypes, [.string])
        let pbPlainItem = NSPasteboardItem()
        pbPlainItem.setDataProvider(plainOnlyProvider, forTypes: plainOnlyProvider.declaredTypes)
        testPasteboard.clearContents()
        XCTAssertTrue(testPasteboard.writeObjects([pbPlainItem]))
        XCTAssertNil(testPasteboard.data(forType: .rtf))
        XCTAssertNil(testPasteboard.data(forType: .html))
        XCTAssertEqual(testPasteboard.string(forType: .string), "Plain fallback")
    }

    @MainActor
    func testPasterCopyAndOnDidPasteWithIsolatedPasteboard() async throws {
        let item = ClipboardItem(
            lastUsedAt: Date(timeIntervalSince1970: 1_700_000_000),
            kinds: [.text],
            preview: "Pasted text",
            plainText: "Pasted text",
            contentHash: "paster-item-hash"
        )
        try store.insertItem(item)

        let excludes = ExcludeRuleStore(defaults: testDefaults)
        let watcher = ClipboardWatcher(store: store, excludes: excludes, pasteboard: testPasteboard)
        let paster = Paster(watcher: watcher, interceptor: nil, store: store, pasteboard: testPasteboard)

        // Copy writes lazy provider to isolated pasteboard and bumps lastUsedAt
        paster.copy(item, asPlainText: false)
        XCTAssertEqual(testPasteboard.string(forType: .string), "Pasted text")
        let touchedAfterCopy = try XCTUnwrap(store.fetchItem(id: item.id))
        XCTAssertGreaterThan(touchedAfterCopy.lastUsedAt.timeIntervalSince1970, 1_700_000_000)

        // When AXIsProcessTrusted() is false (or pasteDestination does not send ⌘V),
        // Paster.paste completes safely on the isolated pasteboard and invokes onDidPaste.
        if !AXIsProcessTrusted() || !AppSettings.shared.pasteDestination.sendsCommandV {
            var didPasteID: UUID?
            paster.onDidPaste = { id in
                didPasteID = id
            }
            await paster.paste(item)
            XCTAssertEqual(didPasteID, item.id)
            XCTAssertEqual(testPasteboard.string(forType: .string), "Pasted text")
        }
    }

    @MainActor
    func testPasterCopySequenceRespectsAsPlainTextFlag() throws {
        let originalAlwaysPlain = AppSettings.shared.alwaysPlainText
        if originalAlwaysPlain {
            AppSettings.shared.alwaysPlainText = false
        }
        defer {
            if AppSettings.shared.alwaysPlainText != originalAlwaysPlain {
                AppSettings.shared.alwaysPlainText = originalAlwaysPlain
            }
        }

        let rtfData = Data("{\\rtf1\\ansi Rich Sequence}".utf8)
        let richItem = try store.insertItem(
            ClipboardItem(
                kinds: [.richText, .text],
                preview: "Rich Sequence",
                plainText: "Rich Sequence",
                contentHash: "seq-rich"
            ),
            rtfData: rtfData
        )
        let linkItem = try store.insertItem(
            ClipboardItem(
                kinds: [.link, .text],
                preview: "https://example.com/seq",
                plainText: "https://example.com/seq",
                webURLString: "https://example.com/seq",
                contentHash: "seq-link"
            )
        )

        let excludes = ExcludeRuleStore(defaults: testDefaults)
        let watcher = ClipboardWatcher(store: store, excludes: excludes, pasteboard: testPasteboard)
        let paster = Paster(watcher: watcher, interceptor: nil, store: store, pasteboard: testPasteboard)

        // 1. asPlainText: false preserves rich types (.rtf) and link types (.URL)
        paster.copySequence([richItem, linkItem], asPlainText: false)
        let richPBItems = try XCTUnwrap(testPasteboard.pasteboardItems)
        XCTAssertEqual(richPBItems.count, 2)
        XCTAssertTrue(richPBItems[0].types.contains(.rtf))
        XCTAssertEqual(richPBItems[0].data(forType: .rtf), rtfData)
        XCTAssertTrue(richPBItems[1].types.contains(.URL))
        XCTAssertEqual(richPBItems[1].string(forType: .URL), "https://example.com/seq")

        // 2. asPlainText: true strips rich/URL types and declares .string only
        paster.copySequence([richItem, linkItem], asPlainText: true)
        let plainPBItems = try XCTUnwrap(testPasteboard.pasteboardItems)
        XCTAssertEqual(plainPBItems.count, 2)
        XCTAssertEqual(plainPBItems[0].types, [.string])
        XCTAssertEqual(plainPBItems[0].string(forType: .string), "Rich Sequence")
        XCTAssertEqual(plainPBItems[1].types, [.string])
        XCTAssertEqual(plainPBItems[1].string(forType: .string), "https://example.com/seq")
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
        NSColor.systemBlue.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }
}
