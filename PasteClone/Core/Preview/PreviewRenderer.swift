import AppKit
import LinkPresentation
import SwiftUI

enum PreviewMode { case card, full }

struct PreviewRenderer: View {
    let item: ClipboardItem
    let mode: PreviewMode

    var body: some View {
        switch item.primaryKind {
        case .image:
            ImagePreview(item: item, mode: mode)
        case .file:
            FilePreview(item: item, mode: mode)
        case .link:
            LinkPreview(item: item, mode: mode)
        case .color:
            ColorPreview(item: item, mode: mode)
        case .richText, .html:
            RichTextPreview(item: item, mode: mode)
        case .text:
            TextPreview(item: item, mode: mode)
        }
    }
}

private struct TextPreview: View {
    let item: ClipboardItem
    let mode: PreviewMode

    var body: some View {
        let text = item.plainText ?? item.preview
        Group {
            if mode == .card {
                Text(text)
                    .font(.system(size: 12, weight: .regular, design: .default))
                    .lineLimit(8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(8)
            } else {
                CodeView(text: text, language: CodeHighlighter.detectLanguage(in: text))
            }
        }
    }
}

private struct CodeView: NSViewRepresentable {
    let text: String
    let language: String?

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
        guard let tv = scroll.documentView as? NSTextView else { return }
        let attr = CodeHighlighter.shared.highlight(text, languageHint: language)
        tv.textStorage?.setAttributedString(attr)
    }
}

private struct RichTextPreview: View {
    let item: ClipboardItem
    let mode: PreviewMode

    var body: some View {
        if let rtf = item.rtfData,
           let attr = NSAttributedString(rtf: rtf, documentAttributes: nil) {
            AttributedTextView(attributed: attr)
        } else if let html = item.htmlData,
                  let attr = NSAttributedString(html: html, options: [.characterEncoding: String.Encoding.utf8.rawValue], documentAttributes: nil) {
            AttributedTextView(attributed: attr)
        } else {
            Text(item.plainText ?? item.preview)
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

    var body: some View {
        if let data = item.imageData ?? item.imageFullData,
           let nsImage = NSImage(data: data) {
            Image(nsImage: nsImage)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(4)
        } else {
            Text("(no image)")
        }
    }
}

private struct FilePreview: View {
    let item: ClipboardItem
    let mode: PreviewMode

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(resolvedURLs(), id: \.self) { url in
                HStack(spacing: 6) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                        .resizable()
                        .frame(width: 16, height: 16)
                    Text(url.lastPathComponent)
                        .lineLimit(1)
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func resolvedURLs() -> [URL] {
        item.fileBookmarks.compactMap { data in
            var stale = false
            return try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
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
        .task {
            if let str = item.webURLString, let url = URL(string: str) {
                self.metadata = await LinkMetadataLoader.shared.metadata(for: url)
            }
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
