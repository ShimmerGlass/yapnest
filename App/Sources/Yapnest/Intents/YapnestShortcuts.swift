import AppIntents

/// The phrases that run Yapnest's actions from Siri and Spotlight, and the
/// shortcuts the Shortcuts app lists without setup. The chat in Open Chat's
/// phrase is learned from the account, so it is refreshed once signed in.
struct YapnestShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: SendMessageIntent(),
            phrases: ["Send a message with \(.applicationName)", "Send a \(.applicationName) message"],
            shortTitle: "Send Message", systemImageName: "paperplane",
        )
        AppShortcut(
            intent: OpenChatIntent(),
            phrases: ["Open \(\.$chat) in \(.applicationName)", "Open a chat in \(.applicationName)"],
            shortTitle: "Open Chat", systemImageName: "bubble.left.and.bubble.right",
        )
        AppShortcut(
            intent: SetStatusIntent(),
            phrases: ["Set my \(.applicationName) status"],
            shortTitle: "Set Status", systemImageName: "person.crop.circle.badge.checkmark",
        )
    }
}
