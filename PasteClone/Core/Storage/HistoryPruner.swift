import Foundation
import SwiftData

@MainActor
enum HistoryPruner {
    static let maxAgeDays: Int = 30
    static let minRetainedCount: Int = 5000

    static func prune(context: ModelContext) {
        let cutoff = Calendar.current.date(byAdding: .day, value: -maxAgeDays, to: .now) ?? .distantPast
        var descriptor = FetchDescriptor<ClipboardItem>(
            sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
        )
        descriptor.fetchLimit = 100_000
        let all = (try? context.fetch(descriptor)) ?? []
        guard all.count > minRetainedCount else { return }
        let extra = all.dropFirst(minRetainedCount)
        for item in extra where !item.isFavorite && item.pinboard == nil && item.createdAt < cutoff {
            let id = item.id
            context.delete(item)
            SearchIndex.shared.delete(id: id)
        }
        try? context.save()
    }
}
