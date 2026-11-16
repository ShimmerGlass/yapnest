import AppIntents
import YapnestKit

/// Opens a chat in the app, the way tapping its notification does.
struct OpenChatIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Chat"
    static let description = IntentDescription("Opens a chat in Yapnest.")
    static let openAppWhenRun = true

    @Parameter(title: "Chat") var chat: ChatEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Open \(\.$chat) in Yapnest")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let peer = JID(chat.id) else { throw IntentError.chatNotFound }
        guard let model = AppModel.forIntents else {
            throw IntentError.failed(String(localized: "Yapnest isn't ready yet. Try again."))
        }
        model.open(peer)
        return .result()
    }
}
