import Foundation

@MainActor
enum HistoryPruner {
    static let minRetainedCount: Int = 5000

    static func prune(store: LocalStore = .shared) {
        let settings = AppSettings.shared
        _ = try? store.prune(
            forever: settings.historyForever,
            maxAgeDays: max(1, settings.historyRetentionDays),
            minRetainedCount: minRetainedCount
        )
    }
}
