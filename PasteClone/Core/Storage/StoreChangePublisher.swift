import Combine
import Foundation
import SwiftData

/// Listens to SwiftData / Core Data store-did-save notifications and forwards them
/// as a Combine publisher. Acts as a thin wrapper that mirrors how Paste reacts to
/// `NSPersistentHistoryToken` updates instead of polling NSPasteboard for UI refresh.
@MainActor
final class StoreChangePublisher: ObservableObject {
    @Published private(set) var lastChange: Date = .distantPast
    private var observers: [NSObjectProtocol] = []

    init() {
        // Catches both SwiftData ModelContext save events and Core Data did-save.
        let names: [Notification.Name] = [
            Notification.Name("NSManagedObjectContextDidSave"),
            Notification.Name("NSPersistentStoreRemoteChange"),
            ModelContext.didSave,
        ]
        for name in names {
            let token = NotificationCenter.default.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.lastChange = .now }
            }
            observers.append(token)
        }
    }

    deinit {
        // Observers are removed automatically when the app exits.
    }
}
