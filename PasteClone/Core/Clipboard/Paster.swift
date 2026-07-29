import AppKit
import ApplicationServices
import Foundation
import os

/// Snapshot of everything needed to write a clip to the pasteboard.
/// Captured up-front so paste still works after HUD dismiss / SwiftData refresh.
struct PastePayload: Sendable {
    let id: UUID
    let preview: String
    let plainText: String?
    let rtfData: Data?
    let htmlData: Data?
    let imageFullData: Data?
    let imageData: Data?
    let rawPasteboardItems: Data?
    let fileBookmarks: [Data]
    let webURLString: String?

    @MainActor
    init(_ item: ClipboardItem) {
        self.id = item.id
        self.preview = item.preview
        self.plainText = item.plainText
        self.rtfData = item.rtfData
        self.htmlData = item.htmlData
        self.imageFullData = item.imageFullData
        self.imageData = item.imageData
        self.rawPasteboardItems = item.rawPasteboardItems
        self.fileBookmarks = item.fileBookmarks
        self.webURLString = item.webURLString
    }
}

@MainActor
final class Paster {
    private weak var watcher: ClipboardWatcher?
    private weak var interceptor: CommandVInterceptor?
    private let pasteboard: NSPasteboard
    private let log = Logger(subsystem: "com.research.pasteclone", category: "Paster")
    /// Called after a successful paste so HUD/VM can bump lastUsedAt without holding a live model across awaits.
    var onDidPaste: ((UUID) -> Void)?

    init(
        watcher: ClipboardWatcher?,
        interceptor: CommandVInterceptor? = nil,
        pasteboard: NSPasteboard = .general
    ) {
        self.watcher = watcher
        self.interceptor = interceptor
        self.pasteboard = pasteboard
    }

    func paste(_ item: ClipboardItem, asPlainText: Bool = false, into target: NSRunningApplication? = nil) async {
        let settings = AppSettings.shared
        let forcePlain = asPlainText || settings.alwaysPlainText
        await performPaste(payload: PastePayload(item), asPlainText: forcePlain, into: target)
    }

    func paste(_ payload: PastePayload, asPlainText: Bool = false, into target: NSRunningApplication? = nil) async {
        let settings = AppSettings.shared
        let forcePlain = asPlainText || settings.alwaysPlainText
        await performPaste(payload: payload, asPlainText: forcePlain, into: target)
    }

    func pasteSequence(_ items: [ClipboardItem], into target: NSRunningApplication? = nil) async {
        let settings = AppSettings.shared
        for item in items {
            await performPaste(payload: PastePayload(item), asPlainText: settings.alwaysPlainText, into: target)
            try? await Task.sleep(for: .milliseconds(80))
        }
    }

    func pasteSequence(_ payloads: [PastePayload], into target: NSRunningApplication? = nil) async {
        let settings = AppSettings.shared
        for payload in payloads {
            await performPaste(payload: payload, asPlainText: settings.alwaysPlainText, into: target)
            try? await Task.sleep(for: .milliseconds(80))
        }
    }

    func copy(_ item: ClipboardItem, asPlainText: Bool = false) {
        watcher?.suspend()
        writeToPasteboard(payload: PastePayload(item), asPlainText: asPlainText)
        watcher?.resume()
        item.lastUsedAt = .now
        try? item.modelContext?.save()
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
        let now = Date.now
        for item in items {
            item.lastUsedAt = now
        }
        try? items.first?.modelContext?.save()
    }

    private func performPaste(payload: PastePayload, asPlainText: Bool, into target: NSRunningApplication?) async {
        if let target, !target.isTerminated {
            if #available(macOS 14.0, *) {
                NSApp.yieldActivation(to: target)
            }
            _ = target.activate(options: [.activateAllWindows])
            // 等到目标真正 frontmost，防止其它 app（终端/IDE）抢焦点
            let deadline = ContinuousClock.now + .milliseconds(400)
            while ContinuousClock.now < deadline {
                if NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier {
                    break
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }

        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"
        let trusted = AXIsProcessTrusted()
        NSLog("[PasteClone] performPaste start front=%@ target=%@ trusted=%d plain=%d preview=%@",
              front,
              target?.bundleIdentifier ?? "nil",
              trusted ? 1 : 0,
              asPlainText ? 1 : 0,
              String(payload.preview.prefix(40)))
        if !trusted {
            NSLog("[PasteClone] Accessibility NOT trusted — ⌘V injection will fail")
            log.error("Accessibility not trusted — ⌘V injection will fail")
        }
        if let target,
           NSWorkspace.shared.frontmostApplication?.processIdentifier != target.processIdentifier {
            NSLog("[PasteClone] WARNING frontmost mismatch; forcing activate again")
            _ = target.activate(options: [.activateAllWindows])
            try? await Task.sleep(for: .milliseconds(80))
        }

        watcher?.suspend()
        interceptor?.pauseInterception()
        defer {
            interceptor?.resumeInterception()
            watcher?.resume()
        }

        await Task.yield()
        try? await Task.sleep(for: .milliseconds(40))

        let backup = backupPasteboard()
        writeToPasteboard(payload: payload, asPlainText: asPlainText)
        let typesNow = NSPasteboard.general.types?.map(\.rawValue).joined(separator: ",") ?? "(nil)"
        let sample = NSPasteboard.general.string(forType: .string)?.prefix(60) ?? "(no string)"
        NSLog("[PasteClone] wrote pb types=%@ string=%@", typesNow, String(sample))

        let destination = AppSettings.shared.pasteDestination
        NSLog("[PasteClone] destination=%@ sendsCommandV=%d",
              destination.rawValue, destination.sendsCommandV ? 1 : 0)
        if destination.sendsCommandV {
            // ⌘V 直前再确认焦点
            if let target, !target.isTerminated {
                _ = target.activate(options: [.activateAllWindows])
                try? await Task.sleep(for: .milliseconds(30))
            }
            if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Bundle.main.bundleIdentifier {
                NSLog("[PasteClone] still frontmost before ⌘V — cannot inject into self")
            }
            sendCommandV()
            NSLog("[PasteClone] ⌘V posted; front=%@",
                  NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil")
            AppSettings.shared.playPasteSound()
            // 目标 app 读剪贴板不会改 changeCount；必须等够再 restore
            try? await Task.sleep(for: .milliseconds(400))
            if let backup { restorePasteboard(backup) }
            NSLog("[PasteClone] pasteboard restored")
        }

        onDidPaste?(payload.id)
    }

    private func writeToPasteboard(payload: PastePayload, asPlainText: Bool) {
        pasteboard.clearContents()
        if asPlainText {
            pasteboard.setString(payload.plainText ?? payload.preview, forType: .string)
            return
        }
        if let raw = payload.rawPasteboardItems {
            let items = PasteboardReader.deserializeRawItems(raw)
            if !items.isEmpty {
                pasteboard.writeObjects(items)
                return
            }
        }
        if let image = payload.imageFullData ?? payload.imageData,
           let nsImage = NSImage(data: image) {
            pasteboard.writeObjects([nsImage])
        } else if !payload.fileBookmarks.isEmpty {
            let urls = payload.fileBookmarks.compactMap { bookmark -> URL? in
                var stale = false
                return try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
            }
            if !urls.isEmpty {
                pasteboard.writeObjects(urls as [NSURL])
            }
        } else if let rtf = payload.rtfData {
            pasteboard.setData(rtf, forType: .rtf)
            if let text = payload.plainText {
                pasteboard.setString(text, forType: .string)
            }
        } else if let html = payload.htmlData {
            pasteboard.setData(html, forType: .html)
            if let text = payload.plainText {
                pasteboard.setString(text, forType: .string)
            }
        } else if let url = payload.webURLString {
            pasteboard.setString(url, forType: .URL)
            pasteboard.setString(url, forType: .string)
        } else if let text = payload.plainText {
            pasteboard.setString(text, forType: .string)
        } else {
            pasteboard.setString(payload.preview, forType: .string)
        }
    }

    private func sendCommandV() {
        // 先试 hidSystemState（更接近真实键鼠），失败再试 combinedSessionState
        for state in [CGEventSourceStateID.hidSystemState, .combinedSessionState] {
            let src = CGEventSource(stateID: state)
            src?.localEventsSuppressionInterval = 0
            let keyV: CGKeyCode = 0x09
            guard let down = CGEvent(keyboardEventSource: src, virtualKey: keyV, keyDown: true),
                  let up = CGEvent(keyboardEventSource: src, virtualKey: keyV, keyDown: false) else {
                continue
            }
            down.flags = .maskCommand
            up.flags = .maskCommand
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            return
        }
        NSLog("[PasteClone] failed to create CGEvent for ⌘V")
        log.error("failed to create CGEvent for ⌘V")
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
