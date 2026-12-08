import Foundation

struct ParsedSearchQuery: Equatable, Sendable {
    var freeText: String
    var kinds: Set<ClipboardKind>
    var dateFilter: SearchDateFilter?
    var pinboardIDs: Set<UUID>
    var sourceAppQuery: String?
    var favoritesOnly: Bool
}

enum SearchQueryParser {
    static let defaultHints: [SearchHint] = [
        SearchHint(id: "type:image", label: "Images", token: "type:image", symbol: "photo"),
        SearchHint(id: "type:link", label: "Links", token: "type:link", symbol: "link"),
        SearchHint(id: "type:file", label: "Files", token: "type:file", symbol: "doc"),
        SearchHint(id: "type:text", label: "Text", token: "type:text", symbol: "text.alignleft"),
        SearchHint(id: "date:today", label: "Today", token: "date:today", symbol: "calendar"),
        SearchHint(id: "is:fav", label: "Favorites", token: "is:fav", symbol: "star.fill"),
    ]

    static func hints(for pinboards: [Pinboard]) -> [SearchHint] {
        var result = defaultHints
        for board in pinboards {
            let needsQuotes = board.name.contains(where: \.isWhitespace)
            let tokenValue = needsQuotes ? "\"\(board.name)\"" : board.name
            result.append(
                SearchHint(
                    id: "pin:\(board.id.uuidString)",
                    label: board.name,
                    token: "pin:\(tokenValue)",
                    symbol: board.symbolName
                )
            )
        }
        return result
    }

    static func parse(_ raw: String, pinboards: [Pinboard] = []) -> ParsedSearchQuery {
        let tokens = tokenize(raw)
        var freeTokens: [String] = []
        var kinds: Set<ClipboardKind> = []
        var dateFilter: SearchDateFilter?
        var pinboardIDs: Set<UUID> = []
        var sourceAppQuery: String?
        var favoritesOnly = false

        for token in tokens {
            guard let colonIndex = token.firstIndex(of: ":") else {
                freeTokens.append(token)
                continue
            }
            let prefix = token[..<colonIndex].lowercased()
            let rawValue = String(token[token.index(after: colonIndex)...])
            let value = stripQuotes(rawValue)

            guard !value.isEmpty else {
                freeTokens.append(token)
                continue
            }

            switch prefix {
            case "type":
                if let kind = parseKind(value) {
                    kinds.insert(kind)
                } else {
                    freeTokens.append(token)
                }
            case "date":
                if let parsedDate = parseDateFilter(value) {
                    dateFilter = parsedDate
                } else {
                    freeTokens.append(token)
                }
            case "pin":
                if let board = matchPinboard(named: value, in: pinboards) {
                    pinboardIDs.insert(board.id)
                } else {
                    freeTokens.append(token)
                }
            case "app":
                sourceAppQuery = value
            case "is":
                let lower = value.lowercased()
                if lower == "fav" || lower == "favorite" || lower == "favorites" {
                    favoritesOnly = true
                } else {
                    freeTokens.append(token)
                }
            default:
                freeTokens.append(token)
            }
        }

        return ParsedSearchQuery(
            freeText: freeTokens.joined(separator: " "),
            kinds: kinds,
            dateFilter: dateFilter,
            pinboardIDs: pinboardIDs,
            sourceAppQuery: sourceAppQuery,
            favoritesOnly: favoritesOnly
        )
    }

    private static func tokenize(_ raw: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inQuotes = false

        for ch in raw {
            if ch == "\"" {
                inQuotes.toggle()
                current.append(ch)
            } else if ch.isWhitespace && !inQuotes {
                if !current.isEmpty {
                    tokens.append(current)
                    current.removeAll(keepingCapacity: true)
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    private static func stripQuotes(_ s: String) -> String {
        guard s.count >= 2, s.first == "\"", s.last == "\"" else { return s }
        return String(s.dropFirst().dropLast())
    }

    private static func parseKind(_ value: String) -> ClipboardKind? {
        switch value.lowercased() {
        case "text", "txt", "plain":
            return .text
        case "image", "img", "photo", "pic":
            return .image
        case "link", "url":
            return .link
        case "file", "files":
            return .file
        case "color":
            return .color
        case "rich", "richtext", "rtf":
            return .richText
        case "html":
            return .html
        default:
            return nil
        }
    }

    private static func parseDateFilter(_ value: String) -> SearchDateFilter? {
        switch value.lowercased() {
        case "today":
            return .today
        case "yesterday":
            return .yesterday
        case "7d", "7days", "week", "last7days":
            return .last7Days
        case "30d", "30days", "month", "last30days":
            return .last30Days
        default:
            return nil
        }
    }

    private static func matchPinboard(named query: String, in pinboards: [Pinboard]) -> Pinboard? {
        let lower = query.lowercased()
        if let exact = pinboards.first(where: { $0.name.lowercased() == lower }) {
            return exact
        }
        if let prefixed = pinboards.first(where: { $0.name.lowercased().hasPrefix(lower) }) {
            return prefixed
        }
        return pinboards.first(where: { $0.name.lowercased().contains(lower) })
    }
}
