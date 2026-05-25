import Foundation
import SwiftData

@MainActor
enum HistoryPruner {
    static let minRetainedCount: Int = 5000

    static func prune(context: ModelContext) {
        let settings = AppSettings.shared
        // 用户选了 Forever 就不按时间清，仅按数量上限兜底
        let forever = settings.historyForever
        let maxAgeDays = max(1, settings.historyRetentionDays)

        var descriptor = FetchDescriptor<ClipboardItem>(
            sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
        )
        descriptor.fetchLimit = 100_000
        let all = (try? context.fetch(descriptor)) ?? []
        guard all.count > minRetainedCount else { return }

        let extras = all.dropFirst(minRetainedCount)
        if forever {
            // Forever 模式：只删超出 5000 条上限的部分（且非收藏 / 非 pin）
            for item in extras where !item.isFavorite && item.pinboard == nil {
                let id = item.id
                context.delete(item)
                SearchIndex.shared.delete(id: id)
            }
        } else {
            let cutoff = Calendar.current.date(byAdding: .day, value: -maxAgeDays, to: .now) ?? .distantPast
            for item in extras where !item.isFavorite && item.pinboard == nil && item.createdAt < cutoff {
                let id = item.id
                context.delete(item)
                SearchIndex.shared.delete(id: id)
            }
        }
        try? context.save()
    }
}
