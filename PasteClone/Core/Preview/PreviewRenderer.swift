import AppKit
import LinkPresentation
import SwiftUI

enum PreviewMode: Hashable { case card, full }

private struct PreviewTaskKey: Hashable {
    let id: UUID
    let revision: Int
    let mode: PreviewMode
}

private struct SendableBox<Value>: @unchecked Sendable {
    let value: Value
}

struct PreviewRenderer: View {
    let item: ClipboardItem
    let mode: PreviewMode
    var store: LocalStore = .shared

    var body: some View {
        switch item.primaryKind {
        case .image:
            ImagePreview(item: item, mode: mode, store: store)
        case .file:
            FilePreview(item: item, mode: mode)
        case .link:
            LinkPreview(item: item, mode: mode)
        case .color:
            ColorPreview(item: item, mode: mode)
        case .richText, .html:
            RichTextPreview(item: item, mode: mode, store: store)
        case .text:
            TextPreview(item: item, mode: mode)
        }
    }
}

private struct TextPreview: View {
    private static let maxHighlightLength = 20_000

    let item: ClipboardItem
    let mode: PreviewMode
    @State private var highlighted: NSAttributedString?

    var body: some View {
        let text = item.plainText ?? item.preview
        Group {
            if mode == .card {
                Text(text)
                    .font(.system(size: 12, weight: .regular, design: .default))
                    .lineLimit(8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(8)
            } else if let highlighted {
                CodeView(attributed: highlighted)
            } else {
                ScrollView {
                    Text(String(text.prefix(2_000)))
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(Color(white: 0.85))
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .padding(12)
                }
                .background(Color(white: 0.12))
            }
        }
        .task(id: PreviewTaskKey(id: item.id, revision: item.revision, mode: mode)) {
            guard mode == .full else {
                highlighted = nil
                return
            }
            highlighted = nil
            await Task.yield()
            guard !Task.isCancelled else { return }

            let fullText = item.plainText ?? item.preview
            let isTruncated = fullText.count > Self.maxHighlightLength
            let capped = isTruncated ? String(fullText.prefix(Self.maxHighlightLength)) : fullText
            let language = CodeHighlighter.detectLanguage(in: capped)
            let base = CodeHighlighter.shared.highlight(capped, languageHint: language)
            guard !Task.isCancelled else { return }

            if isTruncated {
                let mutable = NSMutableAttributedString(attributedString: base)
                let notice = NSAttributedString(
                    string: "\n\n… (syntax highlighting capped at \(Self.maxHighlightLength) characters; \(fullText.count) total)",
                    attributes: [
                        .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                        .foregroundColor: NSColor.secondaryLabelColor,
                    ]
                )
                mutable.append(notice)
                highlighted = mutable
            } else {
                highlighted = base
            }
        }
    }
}

private struct CodeView: NSViewRepresentable {
    let attributed: NSAttributedString

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        if let tv = scroll.documentView as? NSTextView {
            tv.isEditable = false
            tv.drawsBackground = true
            tv.backgroundColor = NSColor(white: 0.12, alpha: 1.0)
            tv.textContainerInset = NSSize(width: 12, height: 12)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        (scroll.documentView as? NSTextView)?.textStorage?.setAttributedString(attributed)
    }
}

private struct RichTextPreview: View {
    let item: ClipboardItem
    let mode: PreviewMode
    let store: LocalStore
    @State private var attributed: NSAttributedString?

    var body: some View {
        Group {
            if let attributed {
                AttributedTextView(attributed: attributed)
            } else {
                Text(item.plainText ?? item.preview)
                    .font(.system(size: 12))
                    .lineLimit(mode == .card ? 8 : nil)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(8)
            }
        }
        .task(id: PreviewTaskKey(id: item.id, revision: item.revision, mode: mode)) {
            attributed = nil
            if let rtfHash = item.rtfHash {
                let box = await Task.detached(priority: .userInitiated) {
                    guard let rtf = store.blobData(for: rtfHash) else {
                        return SendableBox<NSAttributedString?>(value: nil)
                    }
                    let attr = NSAttributedString(rtf: rtf, documentAttributes: nil)
                        ?? NSAttributedString(rtfd: rtf, documentAttributes: nil)
                    return SendableBox(value: attr)
                }.value
                guard !Task.isCancelled else { return }
                attributed = box.value
            } else if let htmlHash = item.htmlHash, let html = store.blobData(for: htmlHash) {
                await Task.yield()
                guard !Task.isCancelled else { return }
                attributed = NSAttributedString(
                    html: html,
                    options: [.characterEncoding: String.Encoding.utf8.rawValue],
                    documentAttributes: nil
                )
            }
        }
    }
}

private struct AttributedTextView: NSViewRepresentable {
    let attributed: NSAttributedString

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        if let tv = scroll.documentView as? NSTextView {
            tv.isEditable = false
            tv.textContainerInset = NSSize(width: 12, height: 12)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        (scroll.documentView as? NSTextView)?.textStorage?.setAttributedString(attributed)
    }
}

private struct ImagePreview: View {
    let item: ClipboardItem
    let mode: PreviewMode
    let store: LocalStore
    @State private var loadedImage: NSImage?
    @State private var didAttemptLoad = false

    var body: some View {
        Group {
            if mode == .card,
               let thumbData = store.blobData(for: item.thumbnailHash),
               let thumbImage = ThumbnailGenerator.nsImage(from: thumbData) {
                imageView(thumbImage)
            } else if let loadedImage {
                imageView(loadedImage)
            } else if mode == .full,
                      let thumbData = store.blobData(for: item.thumbnailHash),
                      let thumbImage = ThumbnailGenerator.nsImage(from: thumbData) {
                imageView(thumbImage)
            } else if didAttemptLoad || (item.thumbnailHash == nil && item.imageFullHash == nil) {
                Text("(no image)")
            } else {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: PreviewTaskKey(id: item.id, revision: item.revision, mode: mode)) {
            if mode == .card && item.thumbnailHash != nil {
                loadedImage = nil
                didAttemptLoad = false
                return
            }
            loadedImage = nil
            didAttemptLoad = false
            let hash = mode == .full
                ? (item.imageFullHash ?? item.thumbnailHash)
                : (item.thumbnailHash ?? item.imageFullHash)
            guard let hash else {
                didAttemptLoad = true
                return
            }
            let box = await Task.detached(priority: .userInitiated) {
                guard let data = store.blobData(for: hash) else {
                    return SendableBox<NSImage?>(value: nil)
                }
                return SendableBox(value: NSImage(data: data))
            }.value
            guard !Task.isCancelled else { return }
            loadedImage = box.value
            didAttemptLoad = true
        }
    }

    private func imageView(_ nsImage: NSImage) -> some View {
        Image(nsImage: nsImage)
            .resizable()
            .scaledToFit()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(4)
    }
}

private struct ResolvedFile: Identifiable, @unchecked Sendable {
    let url: URL
    let icon: NSImage
    var id: URL { url }
}

private struct FilePreview: View {
    let item: ClipboardItem
    let mode: PreviewMode
    @State private var resolvedFiles: [ResolvedFile] = []
    @State private var didLoad = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !resolvedFiles.isEmpty {
                ForEach(resolvedFiles) { file in
                    HStack(spacing: 6) {
                        Image(nsImage: file.icon)
                            .resizable()
                            .frame(width: 16, height: 16)
                        Text(file.url.lastPathComponent)
                            .lineLimit(1)
                    }
                }
            } else if !item.preview.isEmpty {
                Text(item.preview)
                    .font(.system(size: 12))
                    .foregroundStyle(didLoad ? .primary : .secondary)
                    .lineLimit(3)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: PreviewTaskKey(id: item.id, revision: item.revision, mode: mode)) {
            resolvedFiles = []
            didLoad = false
            let bookmarks = item.fileBookmarks
            guard !bookmarks.isEmpty else {
                didLoad = true
                return
            }
            let files = await Task.detached(priority: .userInitiated) {
                BookmarkResolver.resolve(bookmarks).map { url in
                    ResolvedFile(url: url, icon: NSWorkspace.shared.icon(forFile: url.path))
                }
            }.value
            guard !Task.isCancelled else { return }
            resolvedFiles = files
            didLoad = true
        }
    }
}

private struct LinkPreview: View {
    let item: ClipboardItem
    let mode: PreviewMode
    @State private var metadata: LPLinkMetadata?

    var body: some View {
        Group {
            if let metadata, mode == .full {
                LPLinkViewRepresentable(metadata: metadata)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Image(systemName: "link")
                        .font(.title2)
                    Text(item.webURLString ?? item.preview)
                        .lineLimit(3)
                        .font(.system(size: 12))
                }
                .padding(8)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .task(id: mode == .full ? item.webURLString : nil) {
            guard mode == .full,
                  let str = item.webURLString,
                  let url = URL(string: str) else {
                metadata = nil
                return
            }
            metadata = nil
            let fetched = await LinkMetadataLoader.shared.metadata(for: url)
            guard !Task.isCancelled else { return }
            metadata = fetched
        }
    }
}

private struct LPLinkViewRepresentable: NSViewRepresentable {
    let metadata: LPLinkMetadata

    func makeNSView(context: Context) -> LPLinkView { LPLinkView(metadata: metadata) }
    func updateNSView(_ nsView: LPLinkView, context: Context) { nsView.metadata = metadata }
}

private struct ColorPreview: View {
    let item: ClipboardItem
    let mode: PreviewMode

    var body: some View {
        let hex = item.colorHex ?? "#000000"
        let color = Color(nsColor: NSColor(hex: hex) ?? .black)
        VStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 8)
                .fill(color)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Text(hex)
                .font(.system(size: 11, design: .monospaced))
        }
        .padding(6)
    }
}

extension NSColor {
    convenience init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let val = UInt32(s, radix: 16) else { return nil }
        let r = CGFloat((val >> 16) & 0xFF) / 255
        let g = CGFloat((val >> 8) & 0xFF) / 255
        let b = CGFloat(val & 0xFF) / 255
        self.init(srgbRed: r, green: g, blue: b, alpha: 1)
    }
}
