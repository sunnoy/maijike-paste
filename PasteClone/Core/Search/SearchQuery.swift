import Foundation

enum SearchDateFilter: String, CaseIterable, Identifiable, Sendable {
    case today
    case yesterday
    case last7Days
    case last30Days

    var id: String { rawValue }

    var label: String {
        switch self {
        case .today: return "Today"
        case .yesterday: return "Yesterday"
        case .last7Days: return "Last 7 days"
        case .last30Days: return "Last 30 days"
        }
    }

    func contains(_ date: Date, calendar: Calendar = .current, now: Date = .now) -> Bool {
        switch self {
        case .today:
            return calendar.isDate(date, inSameDayAs: now)
        case .yesterday:
            guard let yesterday = calendar.date(byAdding: .day, value: -1, to: now) else { return false }
            return calendar.isDate(date, inSameDayAs: yesterday)
        case .last7Days:
            guard let start = calendar.date(byAdding: .day, value: -7, to: now) else { return false }
            return date >= start
        case .last30Days:
            guard let start = calendar.date(byAdding: .day, value: -30, to: now) else { return false }
            return date >= start
        }
    }
}

struct SearchQuery: Equatable, Sendable {
    var text: String = ""
    var kinds: Set<ClipboardKind> = []
    var pinboardIDs: Set<UUID> = []
    var favoritesOnly: Bool = false
    var sourceBundleID: String? = nil
    var dateFilter: SearchDateFilter? = nil

    var isEmpty: Bool {
        text.isEmpty
        && kinds.isEmpty
        && pinboardIDs.isEmpty
        && !favoritesOnly
        && sourceBundleID == nil
        && dateFilter == nil
    }

    var activeFilterCount: Int {
        kinds.count
        + pinboardIDs.count
        + (favoritesOnly ? 1 : 0)
        + (sourceBundleID == nil ? 0 : 1)
        + (dateFilter == nil ? 0 : 1)
    }
}

struct SearchResultItem: Identifiable, Hashable, Sendable {
    let item: ClipboardItem
    let snippet: String?
    let matchedTerms: [String]
    var id: UUID { item.id }
}

struct SearchHint: Identifiable, Hashable, Sendable {
    let id: String
    let label: String
    let token: String
    let symbol: String
}

struct SearchSourceApp: Identifiable, Hashable, Sendable {
    let bundleID: String
    let name: String

    var id: String { bundleID }
}
