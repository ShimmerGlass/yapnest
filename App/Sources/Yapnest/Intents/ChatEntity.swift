import AppIntents
import Foundation
import YapnestKit

/// A chat as Shortcuts and Siri offer it: a contact or a group the user can
/// write to. Built from the database's read model, so it names the same chats
/// as the share sheet.
struct ChatEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Chat"
    static let defaultQuery = ChatQuery()

    /// The chat's bare address.
    let id: String
    let title: String
    let subtitle: String
    let avatar: URL?

    init(_ item: ChatListItem, avatar: URL? = nil) {
        let address = item.conversation.peer.description
        id = address
        title = item.title
        subtitle = item.groupChat != nil ? String(localized: "Group \(address)") : address
        self.avatar = avatar
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(title)", subtitle: "\(subtitle)",
            image: avatar.map { DisplayRepresentation.Image(url: $0) },
        )
    }
}

/// Finds chats for Shortcuts: its suggestions, its search and the lookup of
/// one it saved earlier. Signed out, there are none to offer.
struct ChatQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [ChatEntity] {
        try await Self.load { sender in
            let wanted = Set(identifiers)
            return try Self.entities(try sender.recipients().filter { wanted.contains($0.conversation.peer.description) }, sender)
        }
    }

    func suggestedEntities() async throws -> [ChatEntity] {
        try await Self.load { sender in try Self.entities(try sender.recipients(), sender) }
    }

    func entities(matching string: String) async throws -> [ChatEntity] {
        try await Self.load { sender in
            try Self.entities(ChatListItem.matching(string, in: try sender.recipients()), sender)
        }
    }

    private static func entities(_ items: [ChatListItem], _ sender: ShareSender) throws -> [ChatEntity] {
        items.map { ChatEntity($0, avatar: sender.avatarURL(for: $0)) }
    }

    /// Database work, off the main thread, and kept from the app's suspension.
    private static func load(_ work: @escaping @Sendable (ShareSender) throws -> [ChatEntity]) async throws -> [ChatEntity] {
        try await runForShortcut("Find Chats") {
            try await offMain { () throws -> [ChatEntity] in
                guard let sender = ShareSender.current() else { return [] }
                return try work(sender)
            }
        }
    }
}
