import AppKit
import ApplicationServices
import Foundation
import os

@MainActor
final class Paster {
    private weak var watcher: ClipboardWatcher?
    private let pasteboard: NSPasteboard
    private let log = Logger(subsystem: "com.research.pasteclone", category: "Paster")

    init(watcher: ClipboardWatcher?, pasteboard: NSPasteboard = .general) {
        self.watcher = watcher
        self.pasteboard = pasteboard
    }

    func paste(_ item: ClipboardItem, asPlainText: Bool = false) async {
        let settings = AppSettings.shared
        let forcePlain = asPlainText || settings.alwaysPlainText
        await performPaste(items: [item], asPlainText: forcePlain)
    }

    func pasteSequence(_ items: [ClipboardItem]) async {
        let settings = AppSettings.shared
        for item in items {
            await performPaste(items: [item], asPlainText: settings.alwaysPlainText)
            try? await Task.sleep(for: .milliseconds(120))
        }
    }

    func copy(_ item: ClipboardItem, asPlainText: Bool = false) {
        watcher?.suspend()
        writeToPasteboard(item: item, asPlainText: asPlainText)
        watcher?.resume()
        AppSettings.shared.playCopySound()
    }

    func copySequence(_ items: [ClipboardItem], asPlainText: Bool = false) {
        watcher?.suspend()
        pasteboard.clearContents()
        let pasteboardItems = items.map { item -> NSPasteboardItem in
            let pasteboardItem = NSPasteboardItem()
            let text = asPlainText ? (item.plainText ?? item.preview) : item.preview
            pasteboardItem.setString(text, forType: .string)
            return pasteboardItem
        }
        pasteboard.writeObjects(pasteboardItems)
        watcher?.resume()
    }

    private func performPaste(items: [ClipboardItem], asPlainText: Bool) async {
        guard let item = items.first else { return }
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"
        let trusted = AXIsProcessTrusted()
        log.notice("performPaste start front=\(front, privacy: .public) trusted=\(trusted) plain=\(asPlainText)")
        watcher?.suspend()
        defer { watcher?.resume() }

        await Task.yield()
        try? await Task.sleep(for: .milliseconds(50))

        let backup = backupPasteboard()
        writeToPasteboard(item: item, asPlainText: asPlainText)
        let typesNow = NSPasteboard.general.types?.map(\.rawValue).joined(separator: ",") ?? "(nil)"
        log.notice("wrote pb types=\(typesNow, privacy: .public)")

        let destination = AppSettings.shared.pasteDestination
        log.notice("destination=\(destination.rawValue, privacy: .public) sendsCommandV=\(destination.sendsCommandV)")
        if destination.sendsCommandV {
            sendCommandV()
            log.notice("⌘V posted")
            AppSettings.shared.playPasteSound()
        }

        try? await Task.sleep(for: .milliseconds(220))
        if destination.sendsCommandV, let backup { restorePasteboard(backup) }

        if items.count > 1 {
            await pasteSequence(Array(items.dropFirst()))
        } else {
            item.lastUsedAt = .now
            try? item.modelContext?.save()
        }
    }

    private func writeToPasteboard(item: ClipboardItem, asPlainText: Bool) {
        pasteboard.clearContents()
        if asPlainText {
            pasteboard.setString(item.plainText ?? item.preview, forType: .string)
            return
        }
        // Lossless restore: prefer the original NSPasteboardItem tree when available.
        if let raw = item.rawPasteboardItems {
            let items = PasteboardReader.deserializeRawItems(raw)
            if !items.isEmpty {
                pasteboard.writeObjects(items)
                return
            }
        }
        if let image = item.imageFullData ?? item.imageData,
           let nsImage = NSImage(data: image) {
            pasteboard.writeObjects([nsImage])
        } else if !item.fileBookmarks.isEmpty {
            let urls = item.fileBookmarks.compactMap { bookmark -> URL? in
                var stale = false
                return try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
            }
            if !urls.isEmpty {
                pasteboard.writeObjects(urls as [NSURL])
            }
        } else if let rtf = item.rtfData {
            pasteboard.setData(rtf, forType: .rtf)
            if let text = item.plainText {
                pasteboard.setString(text, forType: .string)
            }
        } else if let html = item.htmlData {
            pasteboard.setData(html, forType: .html)
            if let text = item.plainText {
                pasteboard.setString(text, forType: .string)
            }
        } else if let url = item.webURLString {
            pasteboard.setString(url, forType: .URL)
            pasteboard.setString(url, forType: .string)
        } else if let text = item.plainText {
            pasteboard.setString(text, forType: .string)
        }
    }

    private func sendCommandV() {
        let src = CGEventSource(stateID: .combinedSessionState)
        let down = CGEvent(keyboardEventSource: src, virtualKey: 0x09, keyDown: true)
        down?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        let up = CGEvent(keyboardEventSource: src, virtualKey: 0x09, keyDown: false)
        up?.flags = .maskCommand
        up?.post(tap: .cghidEventTap)
    }

    private struct PasteboardBackup {
        let items: [[NSPasteboard.PasteboardType: Data]]
    }

    private func backupPasteboard() -> PasteboardBackup? {
        guard let entries = pasteboard.pasteboardItems else { return nil }
        let copies = entries.map { item -> [NSPasteboard.PasteboardType: Data] in
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    dict[type] = data
                }
            }
            return dict
        }
        return PasteboardBackup(items: copies)
    }

    private func restorePasteboard(_ backup: PasteboardBackup) {
        pasteboard.clearContents()
        let items = backup.items.map { dict -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in dict {
                item.setData(data, forType: type)
            }
            return item
        }
        pasteboard.writeObjects(items)
    }
}
