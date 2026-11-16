import AppIntents
import YapnestKit

/// Sets the availability, and the status message, contacts see.
struct SetStatusIntent: AppIntent {
    static let title: LocalizedStringResource = "Set Status"
    static let description = IntentDescription(
        "Sets what your contacts see. Leave the message empty to keep the current one.",
    )

    @Parameter(title: "Availability") var availability: StatusAvailability
    @Parameter(title: "Message") var message: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Set my status to \(\.$availability) with \(\.$message)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let availability = availability.availability
        // An empty message keeps the current one, as a blank field can't tell "clear" from "left alone".
        let message = XMPPSession.normalizedStatus(self.message)
        if let session = await MainActor.run(body: { AppModel.forIntents?.lockedSession }) {
            try await runForShortcut("Set Status") {
                try await offMain {
                    if let message {
                        try session.setStatus(availability: availability, message: message)
                    } else {
                        try session.setAvailability(availability)
                    }
                }
            }
            return .result(dialog: "Status set")
        }
        guard let sender = ShareSender.current() else { throw IntentError.notSignedIn }
        // The app's session, if suspended, sends it when its stream comes
        // back, as it finds the stored status changed.
        try await runForShortcut("Set Status") {
            try await offMain { try sender.storeStatus(availability: availability, message: message) }
        }
        return .result(dialog: "Contacts will see your status when Yapnest next connects")
    }
}
