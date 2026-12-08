import AppKit
import Foundation

enum SearchHighlight {
    static func matchingRanges(in text: String, terms: [String]) -> [NSRange] {
        let cleanedTerms = normalizedTerms(terms)
        guard !text.isEmpty, !cleanedTerms.isEmpty else { return [] }

        let nsText = text as NSString
        let fullLength = nsText.length
        var ranges: [NSRange] = []

        for term in cleanedTerms {
            var searchStart = 0
            while searchStart < fullLength {
                let searchRange = NSRange(location: searchStart, length: fullLength - searchStart)
                let found = nsText.range(of: term, options: [.caseInsensitive, .diacriticInsensitive], range: searchRange)
                if found.location == NSNotFound || found.length == 0 {
                    break
                }
                ranges.append(found)
                searchStart = found.location + found.length
            }
        }

        guard !ranges.isEmpty else { return [] }
        ranges.sort {
            if $0.location != $1.location { return $0.location < $1.location }
            return $0.length > $1.length
        }

        // Merge overlapping ranges
        var merged: [NSRange] = []
        for r in ranges {
            if let last = merged.last, r.location <= last.location + last.length {
                let end = max(last.location + last.length, r.location + r.length)
                merged[merged.count - 1] = NSRange(location: last.location, length: end - last.location)
            } else {
                merged.append(r)
            }
        }
        return merged
    }

    static func attributedExcerpt(
        for text: String,
        terms: [String],
        maxLines: Int = 6,
        font: NSFont = .systemFont(ofSize: 13),
        textColor: NSColor = .labelColor,
        highlightBackgroundColor: NSColor = NSColor.systemYellow.withAlphaComponent(0.38),
        highlightTextColor: NSColor? = nil
    ) -> NSAttributedString {
        let baseAttributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: textColor,
        ]
        guard !text.isEmpty else {
            return NSAttributedString(string: "", attributes: baseAttributes)
        }

        let cleanedTerms = normalizedTerms(terms)
        let lineBudget = max(1, maxLines)
        let maxChars = max(160, lineBudget * 96)
        let excerpt = localizedExcerpt(from: text, terms: cleanedTerms, maxLines: lineBudget, maxChars: maxChars)

        let attributed = NSMutableAttributedString(string: excerpt, attributes: baseAttributes)
        guard !cleanedTerms.isEmpty else {
            return attributed
        }

        let ranges = matchingRanges(in: excerpt, terms: cleanedTerms)
        for range in ranges {
            attributed.addAttribute(.backgroundColor, value: highlightBackgroundColor, range: range)
            if let highlightTextColor {
                attributed.addAttribute(.foregroundColor, value: highlightTextColor, range: range)
            }
        }
        return attributed
    }

    private static func localizedExcerpt(
        from text: String,
        terms: [String],
        maxLines: Int,
        maxChars: Int
    ) -> String {
        guard !terms.isEmpty else {
            return sliceHead(text, maxLines: maxLines, maxChars: maxChars)
        }

        // Find the earliest match across all terms
        var earliestRange: Range<String.Index>?
        for term in terms {
            if let r = text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) {
                if let current = earliestRange {
                    if r.lowerBound < current.lowerBound {
                        earliestRange = r
                    }
                } else {
                    earliestRange = r
                }
            }
        }

        guard let matchRange = earliestRange else {
            return sliceHead(text, maxLines: maxLines, maxChars: maxChars)
        }

        // Split into lines keeping ranges
        var lineRanges: [Range<String.Index>] = []
        var idx = text.startIndex
        while idx < text.endIndex {
            let range = text.lineRange(for: idx..<idx)
            lineRanges.append(range)
            idx = range.upperBound
        }

        let matchLineIdx = lineRanges.firstIndex(where: { $0.contains(matchRange.lowerBound) }) ?? 0

        // If match is near the very beginning and early in the first line, keep start at 0
        let charOffsetFromStart = text.distance(from: text.startIndex, to: matchRange.lowerBound)
        if matchLineIdx < max(1, maxLines - 1) && charOffsetFromStart < maxChars / 2 {
            return sliceHead(text, maxLines: maxLines, maxChars: maxChars)
        }

        // Multi-line context: start 1 line before matching line if available
        if lineRanges.count > 1 && matchLineIdx > 0 {
            let startLineIdx = max(0, matchLineIdx - 1)
            let endLineIdx = min(lineRanges.count, startLineIdx + maxLines)
            let sliceStart = lineRanges[startLineIdx].lowerBound
            let sliceEnd = lineRanges[endLineIdx - 1].upperBound
            var snippet = String(text[sliceStart..<sliceEnd])
            let hasLeadingClip = sliceStart > text.startIndex
            var hasTrailingClip = sliceEnd < text.endIndex

            if snippet.count > maxChars {
                // Ensure the match stays inside the maxChars window
                let matchRel = text.distance(from: sliceStart, to: matchRange.lowerBound)
                if matchRel > maxChars / 2 {
                    let windowOffset = max(0, matchRel - 40)
                    let winStart = snippet.index(snippet.startIndex, offsetBy: min(windowOffset, snippet.count))
                    let winEnd = snippet.index(winStart, offsetBy: min(maxChars, snippet.distance(from: winStart, to: snippet.endIndex)))
                    snippet = String(snippet[winStart..<winEnd])
                    hasTrailingClip = true
                } else {
                    snippet = String(snippet.prefix(maxChars))
                    hasTrailingClip = true
                }
            }

            let trimmedTrailing = snippet.hasSuffix("\n") ? String(snippet.dropLast()) : snippet
            return (hasLeadingClip ? "…" : "") + trimmedTrailing + (hasTrailingClip ? "…" : "")
        }

        // Single-line (or match on line 0 far from start): center/lead around the match
        let leadChars = 36
        let startOffset = max(0, charOffsetFromStart - leadChars)
        let sliceStart = text.index(text.startIndex, offsetBy: startOffset)
        let remaining = text.distance(from: sliceStart, to: text.endIndex)
        let take = min(remaining, maxChars)
        let sliceEnd = text.index(sliceStart, offsetBy: take)
        let body = String(text[sliceStart..<sliceEnd])
        return (sliceStart > text.startIndex ? "…" : "") + body + (sliceEnd < text.endIndex ? "…" : "")
    }

    private static func sliceHead(_ text: String, maxLines: Int, maxChars: Int) -> String {
        var result = ""
        result.reserveCapacity(min(text.count, maxChars))
        var lineCount = 0
        var idx = text.startIndex
        var truncated = false

        while idx < text.endIndex {
            let lineRange = text.lineRange(for: idx..<idx)
            let line = text[lineRange]
            if lineCount >= maxLines || result.count + line.count > maxChars {
                let remaining = maxChars - result.count
                if remaining > 0 && lineCount < maxLines {
                    result.append(contentsOf: line.prefix(remaining))
                }
                truncated = true
                break
            }
            result.append(contentsOf: line)
            lineCount += 1
            idx = lineRange.upperBound
        }

        if result.hasSuffix("\n") {
            result.removeLast()
        }
        return truncated ? (result + "…") : result
    }

    private static func normalizedTerms(_ terms: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in terms {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                result.append(trimmed)
            }
        }
        return result
    }
}
