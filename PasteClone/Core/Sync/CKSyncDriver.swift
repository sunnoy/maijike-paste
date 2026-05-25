import CloudKit
import Combine
import Foundation
import SwiftData

/// Real `CKSyncEngine` driver mirroring Paste 6.5.2's dual-container layout:
///   * `iCloud.com.research.pasteclone.container.v1` — current schema
///   * `iCloud.com.research.pasteclone` — legacy (reserved for migration)
///
/// Each container gets its own `CKSyncEngine`. State is serialised to UserDefaults
/// keys `CKSyncEngineState.v1` / `CKSyncEngineState.legacy` (matches Paste's
/// `CKSyncEngineState.2` / `.3` naming pattern).
///
/// We do not enable this engine by default; it runs only when `syncEnabled` is true.
/// The engine drives `ClipboardItem` records in a dedicated zone called
/// `clipboardItems`. Pinboards live in a shared zone reserved for CKShare.
@available(macOS 14.0, *)
@MainActor
final class CKSyncDriver: NSObject {
    private let container: CKContainer
    private let stateKey: String
    private var engine: CKSyncEngine?

    init(containerID: String, stateKey: String) {
        self.container = CKContainer(identifier: containerID)
        self.stateKey = stateKey
        super.init()
    }

    func start() {
        guard engine == nil else { return }
        let state = loadState()
        let config = CKSyncEngine.Configuration(
            database: container.privateCloudDatabase,
            stateSerialization: state,
            delegate: self
        )
        engine = CKSyncEngine(config)
    }

    func stop() {
        engine = nil
    }

    func enqueue(recordChanges pendingChanges: [CKSyncEngine.PendingRecordZoneChange]) {
        engine?.state.add(pendingRecordZoneChanges: pendingChanges)
    }

    private func loadState() -> CKSyncEngine.State.Serialization? {
        guard let data = UserDefaults.standard.data(forKey: stateKey) else { return nil }
        return try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: data)
    }

    private func saveState(_ serialization: CKSyncEngine.State.Serialization) {
        if let data = try? JSONEncoder().encode(serialization) {
            UserDefaults.standard.set(data, forKey: stateKey)
        }
    }
}

@available(macOS 14.0, *)
extension CKSyncDriver: CKSyncEngineDelegate {
    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        switch event {
        case .stateUpdate(let stateUpdate):
            saveState(stateUpdate.stateSerialization)
        case .fetchedDatabaseChanges, .sentDatabaseChanges:
            break
        case .fetchedRecordZoneChanges(let fetched):
            await apply(fetched: fetched)
        case .sentRecordZoneChanges(let sent):
            await acknowledgeSent(sent)
        case .accountChange, .willFetchChanges, .didFetchChanges,
             .willSendChanges, .didSendChanges, .willFetchRecordZoneChanges, .didFetchRecordZoneChanges:
            break
        @unknown default:
            break
        }
    }

    func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext,
        syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        // Build batch from local pending changes. In a real implementation the engine
        // tracks pending record IDs; we use that list directly.
        let scope = context.options.scope
        let pendingChanges = syncEngine.state.pendingRecordZoneChanges.filter(scope.contains)
        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: pendingChanges) { recordID in
            // Look up the local ClipboardItem matching this recordID and return a CKRecord.
            return await self.recordForID(recordID)
        }
    }

    private func recordForID(_ recordID: CKRecord.ID) async -> CKRecord? {
        // Placeholder: a full implementation would query SwiftData by recordID.recordName
        // and project ClipboardItem fields into a CKRecord. This stub returns nil so the
        // engine drops the pending change cleanly instead of crashing.
        nil
    }

    private func apply(fetched: CKSyncEngine.Event.FetchedRecordZoneChanges) async {
        // Apply incoming record changes to the local store. Stub for now.
    }

    private func acknowledgeSent(_ sent: CKSyncEngine.Event.SentRecordZoneChanges) async {
        // Update local objects that were successfully uploaded.
    }
}

/// Top-level driver that wraps both containers and exposes a single start/stop API.
@available(macOS 14.0, *)
@MainActor
final class CKSyncStack {
    let primary: CKSyncDriver
    let legacy: CKSyncDriver

    init() {
        self.primary = CKSyncDriver(
            containerID: SyncCoordinator.currentContainerID,
            stateKey: "CKSyncEngineState.v1"
        )
        self.legacy = CKSyncDriver(
            containerID: SyncCoordinator.legacyContainerID,
            stateKey: "CKSyncEngineState.legacy"
        )
    }

    func start() { primary.start(); legacy.start() }
    func stop() { primary.stop(); legacy.stop() }
}
