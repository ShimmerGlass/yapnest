#if !targetEnvironment(macCatalyst)
import PushKit
#endif
import SwiftUI
import UserNotifications
import YapnestKit

@main
struct YapnestApp: App {
    @UIApplicationDelegateAdaptor private var delegate: AppDelegate

    init() {
        #if DEBUG
        AppDatabase.trapsMainThreadAccess = true
        #endif
    }

    var body: some Scene {
        WindowGroup {
            // Stacked rather than a safe area inset: an inset leaves the
            // navigation bar's title where it was, under the call bar. The desktop
            // layout has it in the sidebar, over the account footer.
            VStack(spacing: 0) {
                RootCallBar(model: delegate.model)
                Group {
                    switch delegate.model.phase {
                    case .loading:
                        if delegate.model.loadingIsSlow { ProgressView() } else { Color.clear }
                    case .signedOut:
                        LoginView()
                    case .signedIn(let session):
                        // In the chat list's place, not over it: a sheet there
                        // would keep out the list's own, such as the
                        // confirmation for a link opened before signing in,
                        // which waits in `pendingLink` until the list is shown.
                        if delegate.model.showsWelcome {
                            WelcomeView(session: session)
                        } else {
                            ChatListView(session: session, opening: delegate.model.requestedConversation)
                        }
                    }
                }
            }
            .environment(delegate.model)
            .modifier(DesktopLayoutReader())
            // Taps on `xmpp:` links in messages stay in the app, whether or
            // not the system hands them back.
            .environment(\.openURL, OpenURLAction { url in
                guard url.scheme?.lowercased() == "xmpp" else { return .systemAction }
                delegate.model.open(link: url)
                return .handled
            })
            .onOpenURL { delegate.model.open(link: $0) }
            .diagnosticsErrorAlert(delegate.diagnostics)
            .errorAlert("Couldn't open the link", Bindable(delegate.model).linkProblem)
            .errorAlert("Couldn't open your account", Bindable(delegate.model).openProblem)
            .errorAlert("Couldn't reset encryption", Bindable(delegate.model).encryptionDeviceProblem)
            .errorAlert("Couldn't place the call", Bindable(delegate.model.calls).error)
            .fullScreenCover(isPresented: Binding(get: { delegate.model.calls.showsCallView }, set: { _ in })) {
                if let session = delegate.model.session, let state = delegate.model.calls.screen {
                    CallView(session: session, controller: delegate.model.calls, state: state)
                }
            }
            .task {
                if !AppModel.isHostingTests { delegate.model.start() }
            }
            // Room for the chat list beside a conversation.
            .minimumWindowSize(CGSize(width: 760, height: 520))
            .hidesWindowToolbar()
            .alwaysActiveAppearance()
        }
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { delegate.model.requestSheet(.settings) }
                    .keyboardShortcut(",")
                    .disabled(!delegate.model.acceptsMenuCommands)
            }
            CommandGroup(after: .help) {
                Button("Export Logs…") { Task { await delegate.diagnostics.start() } }
                    .disabled(delegate.diagnostics.isExporting)
            }
            CommandGroup(after: .textEditing) {
                Button("Find in Chat") { delegate.model.chatSearchRequests += 1 }
                    .keyboardShortcut("f")
                    .disabled(!delegate.model.acceptsMenuCommands)
                Button("Edit Last Message") { delegate.model.editLastRequests += 1 }
                    .keyboardShortcut("e")
                    .disabled(!delegate.model.acceptsMenuCommands)
            }
            CommandGroup(replacing: .newItem) {
                Button("New Chat") { delegate.model.requestSheet(.compose) }
                    .keyboardShortcut("n")
                    .disabled(!delegate.model.acceptsMenuCommands)
            }
        }
    }
}

/// The call bar across the top of the window, for the layouts whose chat list
/// has none of its own (`sidebarCallBar`), so one shows at any width.
private struct RootCallBar: View {
    let model: AppModel
    @Environment(\.desktopLayout) private var desktopLayout

    var body: some View {
        if !desktopLayout, let session = model.session, let state = model.calls.callBar {
            CallBar(session: session, controller: model.calls, state: state)
        }
    }
}

/// Sets `desktopLayout` from the window's width, which the iPad changes
/// while the app runs.
private struct DesktopLayoutReader: ViewModifier {
    @Environment(\.horizontalSizeClass) private var sizeClass

    func body(content: Content) -> some View {
        content.environment(\.desktopLayout, Platform.usesDesktopLayout(isMac: Platform.isMac, isPad: Platform.isPad, sizeClass: sizeClass))
    }
}

/// Receives what only an app delegate gets: the push token, and taps on
/// notifications.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    @MainActor let model = AppModel()
    @MainActor let diagnostics = DiagnosticsExporter()

    #if !targetEnvironment(macCatalyst)
    /// Where the notification extension's calls arrive (`CXProvider.reportNewIncomingVoIPPushPayload`).
    /// Set up at every launch, before it returns, as iOS delivers the call that launched the app to it.
    private var voipRegistry: PKPushRegistry?
    #endif

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        #if !targetEnvironment(macCatalyst)
        let registry = PKPushRegistry(queue: .main)
        registry.delegate = self
        registry.desiredPushTypes = [.voIP]
        voipRegistry = registry
        #endif
        MainActor.assumeIsolated {
            model.registerForIntents()
            model.followLifecycle()
            // The Mac shows windows live in Mission Control, and a cover there
            // would hide the chat whenever another app is in front.
            if !Platform.isMac { AppSwitcherCover.shared.start() }
            #if targetEnvironment(macCatalyst)
            WindowClose.hidesApp()
            #endif
        }
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        model.receivedPushToken(deviceToken)
    }

    /// The relay's silent pushes, for publishes that don't need an alert. The
    /// app may have been launched in the background for one.
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        nonisolated(unsafe) let completion = completionHandler
        Task { @MainActor in
            switch await model.receivedBackgroundPush() {
            case .newData: completion(.newData)
            case .noData: completion(.noData)
            case .failed: completion(.failed)
            }
        }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        DiagLog.error(.push, "No push token", .error(error))
    }

    /// The app posts its own notifications whenever it isn't active, which
    /// includes being merely inactive (app switcher, Notification Center, a
    /// call banner) and, on the Mac, another app being in front; the system
    /// would still hold those back as "foreground", so show them. When the
    /// app is active the user is looking at it, and anything arriving is a
    /// push that raced the connection: the app has the message already. Except
    /// for another chat than the one in front, which hides the list.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        // Delegate callbacks come on the main thread.
        nonisolated(unsafe) let userInfo = notification.request.content.userInfo
        let shown = MainActor.assumeIsolated { model.showsNotification(userInfo: userInfo) }
        completionHandler(shown ? [.banner, .list, .sound] : [])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let userInfo = response.notification.request.content.userInfo
        let peer = (userInfo[MessageNotification.peerKey] as? String).flatMap(JID.init(_:))
        let isInvitation = userInfo[MessageNotification.invitationKey] != nil
        // Delegate callbacks come on the main thread.
        MainActor.assumeIsolated {
            if let peer { model.open(peer) } else if isInvitation { model.requestsChatList = true }
        }
        completionHandler()
    }
}

#if !targetEnvironment(macCatalyst)
extension AppDelegate: PKPushRegistryDelegate {
    /// No server sends VoIP pushes: calls come only from the notification
    /// extension, on this device, so the token goes nowhere.
    nonisolated func pushRegistry(_ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType) {}

    /// The registry's queue is the main one.
    nonisolated func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload, for type: PKPushType, completion: @escaping () -> Void) {
        nonisolated(unsafe) let completion = completion
        nonisolated(unsafe) let dictionary = payload.dictionaryPayload
        MainActor.assumeIsolated {
            model.receivedHandedOffCall(dictionary) { completion() }
        }
    }
}
#endif
