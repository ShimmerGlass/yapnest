import AppIntents
import Foundation

/// What Shortcuts shows when one of Yapnest's actions can't do its work. The
/// server's reason is passed on as it came, never replaced by a generic one.
/// Runs an action's work under the app's guard against suspending the
/// databases (`AppModel.runForShortcut`), or plainly in a launch that has no
/// model yet.
func runForShortcut<T: Sendable>(_ name: String, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
    guard let model = await MainActor.run(body: { AppModel.forIntents }) else { return try await work() }
    return try await model.runForShortcut(name, work)
}

enum IntentError: Error, Equatable, CustomLocalizedStringResourceConvertible {
    case notSignedIn
    case nothingToSend
    case chatNotFound
    case failed(String)
    /// The message was written, so running the action again would duplicate it.
    case failedInApp(String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .notSignedIn: "Sign in to Yapnest first."
        case .nothingToSend: "Give a message or a file to send."
        case .chatNotFound: "That chat can't be found."
        case .failed(let reason): "\(reason)"
        case .failedInApp(let reason): "\(reason) The message is waiting in Yapnest, where you can retry it."
        }
    }
}
