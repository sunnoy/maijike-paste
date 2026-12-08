import Combine
import Foundation
import SwiftData

/// Listens to SwiftData / Core Data store-did-save notifications and forwards them
/// as a Combine publisher. Acts as a thin wrapper that mirrors how Paste reacts to
/// `NSPersistentHistoryToken` updates instead of polling NSPasteboard for UI refresh.
@MainActor
final class StoreChangePublisher: ObservableObject {
    @Published private(set) var lastChange: Date = .distantPast
    nonisolated(unsafe) private var observers: [any NSObjectProtocol] = []
    private var publishScheduled = false

    init() {
        // Observe SwiftData ModelContext saves and CloudKit remote changes,
        // omitting redundant NSManagedObjectContextDidSave and coalescing bursts.
        let names: [Notification.Name] = [
            ModelContext.didSave,
            Notification.Name("NSPersistentStoreRemoteChange"),
        ]
        for name in names {
            let token = NotificationCenter.default.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.schedulePublish() }
            }
            observers.append(token)
        }
    }

    private func schedulePublish() {
        guard !publishScheduled else { return }
        publishScheduled = true
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self else { return }
            self.publishScheduled = false
            self.lastChange = .now
        }
    }

    deinit {
        for token in observers {
            NotificationCenter.default.removeObserver(token)
        }
    }
}
