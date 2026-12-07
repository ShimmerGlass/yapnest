import SwiftUI
import YapnestKit

extension View {
    /// The alerts the conversation raises: failures, the choice about link
    /// previews. The dialogs about one message hang from it, `messageDialog`.
    func conversationPrompts(_ model: ConversationModel) -> some View {
        modifier(ConversationPrompts(model: model))
    }
}

private struct ConversationPrompts: ViewModifier {
    let model: ConversationModel
    @Environment(\.openURL) private var openURL

    private var alert: (title: String, message: String)? {
        switch model.prompt {
        case .error(let message): (String(localized: "Something went wrong"), message)
        case .notice(let title, let message): (title, message)
        case .linkPreviews:
            (String(localized: "Show link previews in this chat?"),
             String(localized: "Previews are loaded by your phone, so a linked site can see your IP address and that you received its link. You can change this in Chat Settings."))
        case .localNetwork:
            (String(localized: "Load files from your local network in this chat?"),
             String(localized: "A file link that points to your local network makes your device connect to other devices on the network you're on, such as a router, a printer or another computer, and whoever sent it learns whether something answered. Only allow it for people you trust. You can change this in Chat Settings."))
        case .failure(let id): (model.failureTitle(of: id), model.failureText(of: id))
        case .reactionFailure(let id): (String(localized: "Reaction not delivered"), model.reactionFailureText(of: id))
        case .quoteNotFound:
            (String(localized: "Message not found"), String(localized: "The message that was quoted may be too old, or have been deleted."))
        case .microphoneDenied:
            (String(localized: "Microphone access is off"), String(localized: "Allow Yapnest to use the microphone in Settings to record voice messages."))
        case .videoTooLarge(let limit):
            // The limit is the server's, or in an encrypted chat the size past which nobody could download it.
            (String(localized: "Video too large to send"),
             String(localized: "Files up to \(ByteCountFormatter.string(fromByteCount: limit, countStyle: .file)) can be sent in this chat. Yapnest can send a smaller version, in lower quality."))
        case .confirmRetraction, .confirmModeration, .reactions, nil: nil
        }
    }

    func body(content: Content) -> some View {
        content
            .alert(alert?.title ?? "", isPresented: Binding(get: { alert != nil }, set: { if !$0 { model.prompt = nil } })) {
                alertButtons
            } message: {
                Text(alert?.message ?? "")
            }
    }

    @ViewBuilder
    private var alertButtons: some View {
        switch model.prompt {
        case .linkPreviews:
            Button("Always Show") { model.setLinkPreviews(true) }
            Button("Never Show") { model.setLinkPreviews(false) }
            Button("Not Now", role: .cancel) {}
        case .localNetwork(let id):
            Button("Always Allow") { model.allowLocalNetwork(thenDownload: id) }
            Button("Cancel", role: .cancel) {}
        case .failure(let id):
            Button("Try Again") { model.retry(id) }
            Button("Cancel", role: .cancel) {}
        case .reactionFailure(let id):
            Button("Try Again") { model.retryReactions(id) }
            if model.canRemoveReactions(of: id) {
                Button("Remove", role: .destructive) { model.removeReactions(id) }
            }
            Button("Cancel", role: .cancel) {}
        case .videoTooLarge:
            Button("Send Smaller") { model.sendSmallerVideos() }
            Button("Keep Original", role: .cancel) { model.keepOriginalVideos() }
        case .microphoneDenied:
            Button("Open Settings") {
                if let url = Platform.privacySettingsURL("Privacy_Microphone") { openURL(url) }
            }
            Button("Cancel", role: .cancel) {}
        default:
            Button("OK", role: .cancel) {}
        }
    }
}

extension View {
    /// The dialogs about message `id` that this view raises: who reacted
    /// from its chip, confirming a deletion from its bubble. On the iPad and
    /// the Mac a dialog is a popover pointing at the view it hangs from, and
    /// from the whole screen it pointed at the top corner of the chat.
    func messageDialog(_ model: ConversationModel, for id: Int64, _ kinds: MessageDialog.Kind...) -> some View {
        modifier(MessageDialog(model: model, id: id, kinds: kinds))
    }
}

/// Its own view so only the rows' dialogs observe the model's prompt, not
/// the rows themselves.
struct MessageDialog: ViewModifier {
    enum Kind { case reactions, retraction, moderation }

    let model: ConversationModel
    let id: Int64
    let kinds: [Kind]

    private var shown: Kind? {
        switch model.prompt {
        case .reactions(id): kinds.contains(.reactions) ? .reactions : nil
        case .confirmRetraction(id): kinds.contains(.retraction) ? .retraction : nil
        case .confirmModeration(id): kinds.contains(.moderation) ? .moderation : nil
        default: nil
        }
    }

    func body(content: Content) -> some View {
        let shown = shown
        content.confirmationDialog(
            "",
            // Not once the choice has raised an alert of its own: the dialog goes
            // after that, and mustn't take the alert with it.
            isPresented: Binding(get: { shown != nil }, set: { if !$0, self.shown != nil { model.prompt = nil } }),
            titleVisibility: .hidden,
        ) {
            switch shown {
            case .reactions:
                ForEach(model.reactionChoices(for: id), id: \.emoji) { choice in
                    Button(choice.includesMe ? "\(choice.emoji)  \(choice.names) — tap to remove" : "\(choice.emoji)  \(choice.names)", role: choice.includesMe ? .destructive : nil) {
                        model.react(choice.emoji, to: id)
                    }
                }
                Button("Close", role: .cancel) {}
            case .retraction:
                Button("Delete for Everyone", role: .destructive) { model.retract(id) }
                Button("Cancel", role: .cancel) {}
            case .moderation:
                Button("Remove for Everyone", role: .destructive) { model.removeForEveryone(id) }
                Button("Cancel", role: .cancel) {}
            case nil:
                EmptyView()
            }
        } message: {
            switch shown {
            case .retraction:
                Text("This message will be deleted for everyone in the chat. Apps that don't support deleting may still show it.")
            case .moderation:
                Text("This message will be removed for everyone in the group, and will say a moderator removed it.")
            default:
                EmptyView()
            }
        }
    }
}
