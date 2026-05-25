import AppKit
import Foundation
import Highlightr

@MainActor
final class CodeHighlighter {
    static let shared = CodeHighlighter()
    private let highlightr: Highlightr?

    init() {
        let h = Highlightr()
        h?.setTheme(to: "atom-one-dark")
        self.highlightr = h
    }

    func highlight(_ source: String, languageHint: String? = nil) -> NSAttributedString {
        guard let highlightr,
              let result = highlightr.highlight(source, as: languageHint, fastRender: true) else {
            return NSAttributedString(string: source)
        }
        return result
    }

    static func detectLanguage(in text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") { return "json" }
        if trimmed.hasPrefix("<?xml") || trimmed.hasPrefix("<!DOCTYPE") { return "xml" }
        if trimmed.hasPrefix("#!/bin/bash") || trimmed.hasPrefix("#!/bin/sh") { return "bash" }
        if trimmed.contains("func ") && trimmed.contains("->") { return "swift" }
        if trimmed.contains("def ") && trimmed.contains(":") { return "python" }
        if trimmed.contains("function ") || trimmed.contains("const ") { return "javascript" }
        return nil
    }
}
