import Foundation
import Testing
import YapnestKit

@testable import Yapnest

/// What the Shortcuts actions make of what the sender reports, and how their
/// chats and statuses are named.
struct ShortcutIntentsTests {
    @Test func storedOutcomesGiveADialog() throws {
        for outcome in [ShareSender.Outcome.sent, .handedToApp, .queued("Offline")] {
            _ = try outcome.dialog(chat: "Ada")
        }
    }

    /// Stored but not sent: why is the server's or the lock's word, and is shown.
    @Test func aQueuedMessageSaysWhyItWasntSent() throws {
        let dialog = String(localized: try ShareSender.Outcome.queued("The server didn't answer.").dialog(chat: "Ada"))
        #expect(dialog.contains("The server didn't answer."))
    }

    @Test func aMessageNothingWasWrittenForFailsWithItsReason() {
        #expect(throws: IntentError.failed("No server")) { try ShareSender.Outcome.failed("No server").dialog(chat: "Ada") }
    }

    @Test func aMessageThatFailedInTheAppSaysItWaitsThere() {
        #expect(throws: IntentError.failedInApp("Too big")) { try ShareSender.Outcome.failedInApp("Too big").dialog(chat: "Ada") }
        #expect(String(localized: IntentError.failedInApp("Too big").localizedStringResource).contains("Too big"))
    }

    @Test func everyAvailabilityConverts() {
        #expect(StatusAvailability.allCases.map(\.availability) == [.available, .away, .dnd])
    }
}
