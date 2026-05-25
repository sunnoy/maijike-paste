import AppIntents
import Foundation
import SwiftData

/// Mirrors Paste's `ItemIntentType` (`text` / `link`).
enum ClipboardItemIntentKind: String, AppEnum {
    case text
    case link

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Clipboard Item Type"
    static let caseDisplayRepresentations: [ClipboardItemIntentKind: DisplayRepresentation] = [
        .text: "Text",
        .link: "Link",
    ]
}

/// `ListIntentEntity` parallel — selectable pinboards/history list.
struct ListIntentEntity: AppEntity {
    let id: String
    let name: String

    static let defaultQuery = ListIntentQuery()
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Pinboard"
    var displayRepresentation: DisplayRepresentation { .init(title: "\(name)") }
}

struct ListIntentQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [ListIntentEntity] {
        try await all().filter { identifiers.contains($0.id) }
    }

    func suggestedEntities() async throws -> [ListIntentEntity] {
        try await all()
    }

    private func all() async throws -> [ListIntentEntity] {
        await MainActor.run {
            let ctx = ModelContext(SharedModelContainer.shared)
            let boards = (try? ctx.fetch(FetchDescriptor<Pinboard>())) ?? []
            var entities: [ListIntentEntity] = [
                ListIntentEntity(id: "sharedPasteboardHistory", name: "Clipboard History")
            ]
            for board in boards {
                entities.append(ListIntentEntity(id: board.id.uuidString, name: board.name))
            }
            return entities
        }
    }
}

// MARK: - Intents

struct CreateClipboardItemIntent: AppIntent {
    static let title: LocalizedStringResource = "Create Item"
    static let description = IntentDescription("Create a new text or link clipboard item.")

    @Parameter(title: "Type") var kind: ClipboardItemIntentKind
    @Parameter(title: "Content") var content: String
    @Parameter(title: "Pinboard") var pinboard: ListIntentEntity?

    func perform() async throws -> some IntentResult {
        await MainActor.run {
            let ctx = ModelContext(SharedModelContainer.shared)
            let board: Pinboard? = pinboard.flatMap { ent -> Pinboard? in
                guard let uuid = UUID(uuidString: ent.id) else { return nil }
                let desc = FetchDescriptor<Pinboard>(predicate: #Predicate { $0.id == uuid })
                return try? ctx.fetch(desc).first
            }
            let kinds: Set<ClipboardKind> = kind == .link ? [.link, .text] : [.text]
            let item = ClipboardItem(
                kinds: kinds,
                preview: String(content.prefix(400)),
                plainText: content,
                webURLString: kind == .link ? content : nil,
                contentHash: "intent-\(UUID().uuidString)",
                pinboard: board
            )
            ctx.insert(item)
            try? ctx.save()
            SearchIndex.shared.upsert(item: item)
        }
        return .result()
    }
}

struct CreatePinboardIntent: AppIntent {
    static let title: LocalizedStringResource = "Create Pinboard"
    @Parameter(title: "Name") var name: String

    func perform() async throws -> some IntentResult & ReturnsValue<ListIntentEntity> {
        let entity: ListIntentEntity = await MainActor.run {
            let ctx = ModelContext(SharedModelContainer.shared)
            let board = Pinboard(name: name, sortOrder: 99, symbolName: "pin")
            ctx.insert(board)
            try? ctx.save()
            return ListIntentEntity(id: board.id.uuidString, name: board.name)
        }
        return .result(value: entity)
    }
}

struct GetItemAtIndexIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Item at Index"
    @Parameter(title: "Index", default: 1) var index: Int

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let result: String = await MainActor.run {
            let ctx = ModelContext(SharedModelContainer.shared)
            var desc = FetchDescriptor<ClipboardItem>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
            desc.fetchLimit = max(index, 1)
            let items = (try? ctx.fetch(desc)) ?? []
            guard items.indices.contains(index - 1) else { return "" }
            return items[index - 1].plainText ?? items[index - 1].preview
        }
        return .result(value: result)
    }
}

struct GetLatestItemIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Latest Item"

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let result: String = await MainActor.run {
            let ctx = ModelContext(SharedModelContainer.shared)
            var desc = FetchDescriptor<ClipboardItem>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
            desc.fetchLimit = 1
            let items = (try? ctx.fetch(desc)) ?? []
            return items.first?.plainText ?? items.first?.preview ?? ""
        }
        return .result(value: result)
    }
}

struct PasteCloneAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: GetLatestItemIntent(),
            phrases: ["Get latest from \(.applicationName)"],
            shortTitle: "Get Latest",
            systemImageName: "doc.on.clipboard"
        )
        AppShortcut(
            intent: CreateClipboardItemIntent(),
            phrases: ["Create item in \(.applicationName)"],
            shortTitle: "Create Item",
            systemImageName: "plus"
        )
        AppShortcut(
            intent: CreatePinboardIntent(),
            phrases: ["Create pinboard in \(.applicationName)"],
            shortTitle: "Create Pinboard",
            systemImageName: "pin"
        )
        AppShortcut(
            intent: GetItemAtIndexIntent(),
            phrases: ["Get item from \(.applicationName)"],
            shortTitle: "Get Item",
            systemImageName: "number"
        )
    }
}
