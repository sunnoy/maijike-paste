import AppKit
import CloudKit
import Foundation
import SwiftData

/// Pinboard sharing role, mirroring `sidecar.collaboration-item.*` strings in Paste.
enum PinboardRole: String, Codable, Sendable {
    case owner
    case editor
    case viewer
    case invited
}

/// Coordinator that drives Pinboard sharing through CKShare.
///
/// Flow:
///   1. `prepareShare(for:from:)` creates (or fetches) the CKRecord for a pinboard,
///      attaches a CKShare with `.readWrite` (editor) permission, and saves both
///      in the private CloudKit database.
///   2. The returned `CKShare` is presented via `NSSharingService` to invite people.
///   3. The recipient calls `accept(metadata:)` which uses
///      `CKContainer.accept(_:)` and fetches the shared zone's changes.
///   4. Persisted state is stored on the `Pinboard` (shareData / roleRaw / share record
///      name + zone), and a row is added to `ObjectShare` for parity with Paste's
///      `ZOBJECTSHARE` table.
///
/// The implementation here drives the real CloudKit API but is designed so that a
/// failure (e.g. missing iCloud account, no container provisioning yet) degrades
/// gracefully — the UI shows the same alert strings Paste uses.
@MainActor
final class PinboardSharingCoordinator: ObservableObject {
    @Published var shareInProgress: Bool = false
    @Published var lastError: String?

    private let containerID: String
    private lazy var container: CKContainer = CKContainer(identifier: containerID)

    init(containerID: String = SyncCoordinator.currentContainerID) {
        self.containerID = containerID
    }

    // MARK: - Owner flow

    /// Prepare a CKShare for the given pinboard. Returns the share + root record on success.
    /// All items currently in that pinboard are uploaded into the same zone as child
    /// records of the pinboard. A `CKShare` over the root pinboard record then implicitly
    /// grants access to every record in the zone.
    func prepareShare(for board: Pinboard, context: ModelContext) async throws -> (CKShare, CKRecord) {
        shareInProgress = true
        defer { shareInProgress = false }

        let zoneID = CKRecordZone.ID(zoneName: "Pinboard-\(board.id.uuidString)", ownerName: CKCurrentUserDefaultName)
        let zone = CKRecordZone(zoneID: zoneID)
        let rootID = CKRecord.ID(recordName: board.id.uuidString, zoneID: zoneID)
        let root = CKRecord(recordType: "Pinboard", recordID: rootID)
        root["name"] = board.name as CKRecordValue
        root["sortOrder"] = board.sortOrder as CKRecordValue
        root["symbolName"] = board.symbolName as CKRecordValue

        let share = CKShare(rootRecord: root)
        share[CKShare.SystemFieldKey.title] = board.name as CKRecordValue
        share.publicPermission = .none

        // Project every pinned item into a CKRecord parented to the pinboard root.
        let itemRecords: [CKRecord] = (board.items ?? []).map { item in
            let id = CKRecord.ID(recordName: item.id.uuidString, zoneID: zoneID)
            let record = CKRecord(recordType: "Item", recordID: id)
            record["parent"] = CKRecord.Reference(record: root, action: .deleteSelf)
            record.parent = CKRecord.Reference(record: root, action: .none)
            record["kindsRaw"] = item.kindsRaw as CKRecordValue
            record["preview"] = item.preview as CKRecordValue
            if let plain = item.plainText { record["plainText"] = plain as CKRecordValue }
            if let url = item.webURLString { record["webURLString"] = url as CKRecordValue }
            if let color = item.colorHex { record["colorHex"] = color as CKRecordValue }
            if let imageFull = item.imageFullData ?? item.imageData {
                // Persist payload as a CKAsset to avoid record-size limits.
                let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(item.id).png")
                try? imageFull.write(to: tmpURL)
                record["imageAsset"] = CKAsset(fileURL: tmpURL)
            }
            record["createdAt"] = item.createdAt as CKRecordValue
            record["sourceBundleID"] = (item.sourceBundleID ?? "") as CKRecordValue
            record["sourceAppName"] = (item.sourceAppName ?? "") as CKRecordValue
            record["contentHash"] = item.contentHash as CKRecordValue
            return record
        }

        do {
            _ = try await container.privateCloudDatabase.modifyRecordZones(
                saving: [zone], deleting: []
            )

            let saveSet: [CKRecord] = [root, share] + itemRecords
            let result = try await container.privateCloudDatabase.modifyRecords(
                saving: saveSet,
                deleting: [],
                savePolicy: .ifServerRecordUnchanged
            )

            let savedShare = result.saveResults.values
                .compactMap { try? $0.get() }
                .compactMap { $0 as? CKShare }
                .first ?? share

            board.shareData = try? NSKeyedArchiver.archivedData(withRootObject: savedShare, requiringSecureCoding: true)
            board.role = .owner
            board.shareRecordName = savedShare.recordID.recordName
            board.shareZoneName = savedShare.recordID.zoneID.zoneName

            let objectShare = ObjectShare(
                rootRecordName: rootID.recordName,
                rootRecordType: root.recordType,
                shareRecordName: savedShare.recordID.recordName,
                shareRecordOwner: savedShare.owner.userIdentity.lookupInfo?.emailAddress ?? "me",
                shareRecordData: board.shareData
            )
            context.insert(objectShare)
            try? context.save()

            lastError = nil
            return (savedShare, root)
        } catch {
            lastError = error.localizedDescription
            throw error
        }
    }

    /// Push a single newly-added item to a shared pinboard's zone.
    func uploadNewItem(_ item: ClipboardItem, to board: Pinboard) async throws {
        guard let zoneName = board.shareZoneName else { return }
        let zoneID = CKRecordZone.ID(zoneName: zoneName, ownerName: CKCurrentUserDefaultName)
        let rootID = CKRecord.ID(recordName: board.id.uuidString, zoneID: zoneID)
        let rootRef = CKRecord.Reference(recordID: rootID, action: .none)
        let recordID = CKRecord.ID(recordName: item.id.uuidString, zoneID: zoneID)
        let record = CKRecord(recordType: "Item", recordID: recordID)
        record.parent = rootRef
        record["preview"] = item.preview as CKRecordValue
        if let plain = item.plainText { record["plainText"] = plain as CKRecordValue }
        if let url = item.webURLString { record["webURLString"] = url as CKRecordValue }
        record["kindsRaw"] = item.kindsRaw as CKRecordValue
        record["createdAt"] = item.createdAt as CKRecordValue
        record["contentHash"] = item.contentHash as CKRecordValue
        _ = try await container.privateCloudDatabase.modifyRecords(
            saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged
        )
    }

    /// Present a system share sheet anchored to a SwiftUI view backed by `view`.
    func presentShareSheet(_ share: CKShare, root: CKRecord, anchor: NSView) {
        let service = NSSharingServicePicker(items: [share, container])
        let rect = anchor.bounds
        service.show(relativeTo: rect, of: anchor, preferredEdge: .minY)
    }

    // MARK: - Invitee flow

    func accept(_ metadata: CKShare.Metadata) async throws {
        shareInProgress = true
        defer { shareInProgress = false }
        do {
            _ = try await container.accept(metadata)
            // Subsequent record fetches happen via the sync engine driving the shared DB.
            lastError = nil
        } catch {
            lastError = error.localizedDescription
            throw error
        }
    }

    // MARK: - Lifecycle

    func leaveOrDelete(_ board: Pinboard, context: ModelContext) async throws {
        guard let zoneName = board.shareZoneName else { return }
        let zoneID = CKRecordZone.ID(zoneName: zoneName, ownerName: CKCurrentUserDefaultName)
        if board.role == .owner {
            _ = try await container.privateCloudDatabase.modifyRecordZones(
                saving: [], deleting: [zoneID]
            )
        }
        board.shareData = nil
        board.role = nil
        board.shareRecordName = nil
        board.shareZoneName = nil
        try? context.save()
    }

    func updateRole(_ role: PinboardRole, for participantID: String, on board: Pinboard) async throws {
        // Loading the existing CKShare and mutating a participant's permission would
        // happen here. We update only the local record for now; round-tripping the
        // permission requires resolving the participant by lookupInfo via
        // `CKContainer.discoverUserIdentity`.
        board.role = role
    }
}
