import AppKit
import CryptoKit
import Foundation
import Highlightr

@MainActor
final class CodeHighlighter {
    static let shared = CodeHighlighter()
    private let highlightr: Highlightr?

    /// (text-hash + langHint) → NSAttributedString 缓存。同一段代码反复打开预览不会再跑 Highlightr。
    /// NSCache 自动按内存压力回收。
    private let cache: NSCache<NSString, NSAttributedString> = {
        let c = NSCache<NSString, NSAttributedString>()
        c.countLimit = 64
        return c
    }()

    init() {
        let h = Highlightr()
        h?.setTheme(to: "atom-one-dark")
        self.highlightr = h
    }

    func highlight(_ source: String, languageHint: String? = nil) -> NSAttributedString {
        let key = Self.cacheKey(text: source, lang: languageHint) as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let highlightr,
              let result = highlightr.highlight(source, as: languageHint, fastRender: true) else {
            let fallback = NSAttributedString(string: source)
            cache.setObject(fallback, forKey: key)
            return fallback
        }
        cache.setObject(result, forKey: key)
        return result
    }

    private static func cacheKey(text: String, lang: String?) -> String {
        // 短文本直接用 text;长文本用 SHA256 截断,避免 key 太大。
        let prefix = lang ?? "_"
        if text.utf8.count < 256 {
            return "\(prefix):\(text)"
        }
        let digest = SHA256.hash(data: Data(text.utf8))
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return "\(prefix):#\(text.utf8.count):\(hex)"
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
