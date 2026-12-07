import Foundation
@preconcurrency import Martin
@preconcurrency @testable import MartinOMEMO
import Testing
@testable import YapnestKit

private let me = YapnestKit.JID("me@example.org")!
private let bob = YapnestKit.JID("bob@example.org")!

/// Encryption is on for new chats, and a contact whose client has no OMEMO
/// can't get the first message. Once the user turns encryption off, what
/// they write next goes out, and what they wrote while it was on never does.
struct EncryptionTurnedOffTests {
    let database: AppDatabase
    let session: XMPPSession
    let wire = FakeWire()

    init() throws {
        database = try AppDatabase.inMemory()
        session = try makeSession(me, database: database)
        session.connectForTesting(wire)
        session.lock.withLock { $0.retryBackoff = 0 }
        try session.setEncrypted(true, with: bob)
        // Bob has no device list, and our own isn't there either.
        wire.answer { FakeWire.error(to: $0) }
    }

    private func stored(_ message: YapnestKit.Message) throws -> YapnestKit.Message {
        try #require(try database.reader.read { try YapnestKit.Message.fetchOne($0, key: message.id!) })
    }

    private func written(_ body: String) -> [Martin.Message] {
        wire.written.compactMap { $0 as? Martin.Message }.filter { $0.to?.bareJid.stringValue == bob.description && $0.body == body }
    }

    private func failedFirst() throws -> YapnestKit.Message {
        let first = try session.send("first", to: bob)
        session.drainSendQueue(bob)
        let failed = try stored(first)
        #expect(failed.status == .failed, "the first message didn't fail for want of OMEMO")
        try session.setEncrypted(false, with: bob)
        return failed
    }

    @Test func theNextMessageGoesOutOnceEncryptionIsOff() throws {
        _ = try failedFirst()
        let second = try session.send("second", to: bob)
        session.drainSendQueue(bob)
        #expect(written("second").count == 1, "the second message wasn't written")
        #expect(written("second").first?.firstChild(name: "encrypted") == nil)
        #expect(try stored(second).status != .failed)
    }

    /// The user chose encryption when they wrote it, so turning it off
    /// afterwards doesn't send it in the clear.
    @Test func retryingTheFailedMessageNeverSendsItInTheClear() throws {
        let failed = try failedFirst()
        try session.retry(failed)
        session.drainSendQueue(bob)
        #expect(written("first").isEmpty, "the message written encrypted went out in the clear")
        #expect(try stored(failed).status == .failed)
        #expect(try stored(failed).encryption == .omemo)
    }

    /// A reconnect sends what is pending again; the encrypted message that
    /// can't go must not keep the later one from going.
    @Test func aReconnectSendsTheNextMessageDespiteTheFailedOne() throws {
        _ = try failedFirst()
        let second = try session.send("second", to: bob)
        session.drainSendQueue(bob)
        session.sendUnclaimedPending()
        session.drainSendQueue(bob)
        #expect(written("first").isEmpty)
        #expect(written("second").count == 1)
        #expect(try stored(second).status != .failed)
    }

    /// A message still pending from while encryption was on, after a send
    /// that went offline or a server that never answered, was tried again on
    /// every reconnect: each try waited out the whole setup on the chat's
    /// send queue, and what was written after it waited behind. It isn't
    /// sent in the clear either, so it fails at once.
    @Test func aPendingEncryptedMessageFailsAtOnceAndHoldsNothingBack() throws {
        let first = try session.outgoingMessages.stage([.text("first")], to: bob)[0]
        try session.setEncrypted(false, with: bob)
        // Bob's server never answers, which held the queue for the setup's wait.
        session.omemo.setupTimeout = 30
        wire.answer { _ in nil }
        let started = Date()
        session.sendUnclaimedPending()
        let second = try session.send("second", to: bob)
        session.drainSendQueue(bob)
        #expect(Date().timeIntervalSince(started) < 10, "the next message waited on encrypting the old one")
        #expect(written("first").isEmpty, "the message written encrypted went out in the clear")
        #expect(try stored(first).status == .failed)
        #expect(try stored(first).encryption == .omemo)
        #expect(written("second").count == 1)
        #expect(try stored(second).status != .failed)
    }
}
