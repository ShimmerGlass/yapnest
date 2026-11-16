import Foundation
import Martin
import Testing
@testable import YapnestKit

/// Saving our status without a session, as a Shortcut does while the app is closed.
struct StoredStatusTests {
    let database = try! AppDatabase.inMemory()
    let session: XMPPSession

    init() throws {
        session = try makeSession(JID("me@example.org")!, database: database)
    }

    @Test func storedStatusIsWhatTheSessionShows() throws {
        try XMPPSession.storeStatus(availability: .dnd, message: "  in a\nmeeting ", in: database)
        #expect(session.availability == .dnd)
        #expect(session.statusMessage == "in a meeting")
        let own = try database.reader.read { try XMPPSession.ownStatus($0) }
        #expect(own == XMPPSession.OwnStatus(availability: .dnd, message: "in a meeting"))
    }

    @Test func aNilMessageKeepsTheStoredOne() throws {
        try XMPPSession.storeStatus(availability: .away, message: "lunch", in: database)
        try XMPPSession.storeStatus(availability: .available, message: nil, in: database)
        #expect(session.statusMessage == "lunch")
        #expect(session.availability == .available)
        try XMPPSession.storeStatus(availability: .available, message: "", in: database)
        #expect(session.statusMessage.isEmpty)
    }

    @Test func availableIsStoredAsNoValue() throws {
        try XMPPSession.storeStatus(availability: .away, message: nil, in: database)
        try XMPPSession.storeStatus(availability: .available, message: nil, in: database)
        #expect(try database.setting(.availability) == nil)
    }

    @Test func theChangeIsRecordedToSync() throws {
        #expect(try database.pendingSyncItems().isEmpty)
        try XMPPSession.storeStatus(availability: .away, message: "x", in: database)
        #expect(try database.pendingSyncItems().map(\.id) == ["global"])
    }
}

/// A status stored while the app's session was suspended goes out when its
/// stream comes back, which on its own repeats what the server last had.
struct StaleStatusTests {
    let session: XMPPSession
    let wire = FakeWire()

    init() throws {
        session = try makeSession(JID("me@example.org")!)
        session.connectForTesting(wire)
    }

    private var presences: [Martin.Presence] { wire.written.compactMap { $0 as? Martin.Presence } }

    @Test func aStatusStoredBehindTheSessionsBackIsSentOnResume() throws {
        try session.setStatus(availability: .away, message: "lunch")
        session.resumeWork()
        #expect(presences.last?.status == "lunch")
        try XMPPSession.storeStatus(availability: .dnd, message: "meeting", in: session.database)
        session.resumeWork()
        #expect(presences.last?.show == .dnd)
        #expect(presences.last?.status == "meeting")
    }
}
