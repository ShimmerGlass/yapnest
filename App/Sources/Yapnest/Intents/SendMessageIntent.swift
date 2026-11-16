import AppIntents
import Foundation
import UniformTypeIdentifiers
import YapnestKit

extension ShareSender.Outcome {
    /// What Shortcuts says once the message is stored, or the error to throw
    /// when it isn't safe.
    func dialog(chat: String) throws -> LocalizedStringResource {
        switch self {
        case .sent: "Sent to \(chat)"
        case .handedToApp: "On its way to \(chat)"
        // Stored, so not an error, but why it wasn't sent is the server's or
        // the lock's word, which the user should see.
        case .queued(let reason): "Will be sent when Yapnest connects. \(reason)"
        case .failed(let reason): throw IntentError.failed(reason)
        case .failedInApp(let reason): throw IntentError.failedInApp(reason)
        }
    }
}

/// Sends a message, a file or both to a chat, through the same path as the
/// share sheet, which stores the message first so it is never lost.
struct SendMessageIntent: AppIntent {
    static let title: LocalizedStringResource = "Send Message"
    static let description = IntentDescription("Sends a message or a file to a chat in Yapnest.")

    @Parameter(title: "Chat") var chat: ChatEntity
    @Parameter(title: "Message") var message: String?
    @Parameter(title: "File") var file: IntentFile?

    static var parameterSummary: some ParameterSummary {
        Summary("Send \(\.$message) to \(\.$chat)") {
            \.$file
        }
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let text = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty || file != nil else { throw IntentError.nothingToSend }
        guard let peer = JID(chat.id) else { throw IntentError.chatNotFound }
        guard var sender = ShareSender.current() else { throw IntentError.notSignedIn }
        // When this process runs the session the sender would wait for the
        // lock in vain: it signals the app, which sends what was stored.
        if await MainActor.run(body: { AppModel.forIntents?.lockedSession != nil }) { sender.lockTimeout = 0 }

        var content = ShareContent(texts: text.isEmpty ? [] : [text])
        if let file {
            // The name comes from whatever ran the shortcut: a path in it
            // would write outside the folder that is discarded afterwards.
            let name = SafeFileName.make(file.filename)
            let url = try await offMain { try AttachmentPicker.writeIntoOwnFolder(file.data, named: name) }
            content.files = [.init(url: url, name: name, isPhoto: SharedItemLoader.isPhoto(file.type))]
        }
        defer { content.files.forEach { AttachmentPicker.discardCopy($0.url) } }

        let outcome = try await runForShortcut("Send Message") { [content, sender] in await sender.send(content, to: peer) }
        let dialog = try outcome.dialog(chat: chat.title)
        return .result(dialog: IntentDialog(dialog))
    }
}
