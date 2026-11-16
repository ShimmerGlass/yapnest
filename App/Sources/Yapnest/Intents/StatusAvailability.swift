import AppIntents
import YapnestKit

/// The availability a Shortcut can set, as Shortcuts lists it. The raw values
/// are the session's, so the two can't drift apart.
enum StatusAvailability: String, AppEnum {
    case available, away, dnd

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Availability"
    static let caseDisplayRepresentations: [StatusAvailability: DisplayRepresentation] = [
        .available: "Available",
        .away: "Away",
        .dnd: "Do Not Disturb",
    ]

    var availability: XMPPSession.Availability { XMPPSession.Availability(rawValue: rawValue)! }
}
