import SwiftUI

struct ItemEditSheet: View {
    let item: ClipboardItem
    let onSave: (_ plainText: String, _ webURLString: String?) -> Void
    let onCancel: () -> Void

    @State private var draftText: String
    @FocusState private var fieldFocused: Bool

    init(
        item: ClipboardItem,
        onSave: @escaping (_ plainText: String, _ webURLString: String?) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.item = item
        self.onSave = onSave
        self.onCancel = onCancel
        let initial = item.primaryKind == .link
            ? (item.webURLString ?? item.plainText ?? item.preview)
            : (item.plainText ?? item.preview)
        self._draftText = State(initialValue: initial)
    }

    private var isLinkItem: Bool {
        item.primaryKind == .link
    }

    private var urlValidation: URLValidationResult {
        URLValidator.validate(draftText)
    }

    private var canSave: Bool {
        if isLinkItem {
            if case .valid = urlValidation { return true }
            return false
        }
        return !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(
                    isLinkItem ? "Edit Link" : "Edit \(item.primaryKind.displayName)",
                    systemImage: item.primaryKind.sfSymbol
                )
                .font(.headline)
                Spacer()
                if let title = item.title, !title.isEmpty {
                    Text(title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            if isLinkItem {
                linkEditor
            } else {
                textEditor
            }

            HStack {
                if !isLinkItem && (item.primaryKind == .richText || item.primaryKind == .html) {
                    Text("Editing saves updated plain text.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel", role: .cancel) {
                    onCancel()
                }
                .keyboardShortcut(.escape, modifiers: [])

                Button("Save") {
                    commitSave()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: [.command])
                .disabled(!canSave)
            }
        }
        .padding(16)
        .frame(width: isLinkItem ? 440 : 480, height: isLinkItem ? 180 : 300)
        .onAppear {
            DispatchQueue.main.async {
                fieldFocused = true
            }
        }
    }

    private var linkEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("https://example.com", text: $draftText)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 13, design: .monospaced))
                .focused($fieldFocused)
                .onSubmit {
                    if canSave { commitSave() }
                }

            switch urlValidation {
            case .valid(let url):
                Label(
                    "Valid URL • \(url.host ?? url.absoluteString)",
                    systemImage: "checkmark.circle.fill"
                )
                .font(.caption)
                .foregroundStyle(.green)
                .lineLimit(1)
            case .invalid(let reason):
                Label(reason, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
        }
    }

    private var textEditor: some View {
        TextEditor(text: $draftText)
            .font(.system(size: 13))
            .focused($fieldFocused)
            .padding(6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Color.primary.opacity(0.12), lineWidth: 1)
            )
    }

    private func commitSave() {
        if isLinkItem {
            guard case .valid(let url) = urlValidation else { return }
            onSave(url.absoluteString, url.absoluteString)
        } else {
            onSave(draftText, nil)
        }
    }
}
