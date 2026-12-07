import Foundation
import GRDB
import os
import Testing
@testable import YapnestKit

private let me = JID("me@example.org")!
private let alice = JID("alice@example.org")!

/// A received file is fetched without being asked, so where it is fetched
/// from is checked for the first request and for every redirect.
struct DownloadRedirectTests {
    private func redirect(to location: String) -> LocalHTTPServer.Reply {
        .send([LocalHTTPServer.response(302, ["Location": location, "Connection": "close"])])
    }

    private func download(_ url: URL, allowingInsecure: Bool) async throws -> HTTPURLResponse {
        let delegate = ProgressDelegate(limit: nil, policy: DownloadPolicy(allowsInsecure: allowingInsecure)) { _ in }
        let (file, response) = try await URLSession(configuration: .ephemeral).download(from: url, delegate: delegate)
        try? FileManager.default.removeItem(at: file)
        return try #require(response as? HTTPURLResponse)
    }

    @Test func aRedirectIntoTheLocalNetworkIsNotFollowed() async throws {
        let server = try await LocalHTTPServer()
        defer { server.stop() }
        server.queue(redirect(to: "http://127.0.0.1:\(server.port)/secret"))
        server.queue(.send([LocalHTTPServer.response(200, body: "secret")]))

        let response = try await download(URL(string: "http://127.0.0.1:\(server.port)/pic.png")!, allowingInsecure: false)

        #expect(response.statusCode == 302)
        // Nothing asked the second address.
        try await Task.sleep(for: .milliseconds(200))
        #expect(server.requests.count == 1)
    }

    private func redirectedDelegate(to location: String, allowingLocalNetwork: Bool) async throws -> (ProgressDelegate, Int) {
        let server = try await LocalHTTPServer()
        defer { server.stop() }
        server.queue(redirect(to: location))
        let policy = DownloadPolicy(allowsInsecure: false, localNetwork: allowingLocalNetwork ? .allowed : .reported)
        let delegate = ProgressDelegate(limit: nil, policy: policy) { _ in }
        let (file, response) = try await URLSession(configuration: .ephemeral).download(from: URL(string: "http://127.0.0.1:\(server.port)/pic.png")!, delegate: delegate)
        try? FileManager.default.removeItem(at: file)
        return (delegate, try #require(response as? HTTPURLResponse).statusCode)
    }

    @Test func aRedirectToTheLocalNetworkIsReportedAsLocalWhereTheChatDoesntAllowIt() async throws {
        let (delegate, status) = try await redirectedDelegate(to: "https://192.168.1.10/secret", allowingLocalNetwork: false)
        #expect(status == 302)
        #expect(delegate.localRefusal == .local(resolved: false))
    }

    @Test func aRedirectToLoopbackIsRefusedEvenWhereTheChatAllowsTheLocalNetwork() async throws {
        let (delegate, status) = try await redirectedDelegate(to: "https://127.0.0.1/secret", allowingLocalNetwork: true)
        #expect(status == 302)
        #expect(delegate.localRefusal == nil)
    }

    @Test func aRedirectToLoopbackIsNotSomethingAChatCouldAllow() async throws {
        let (delegate, _) = try await redirectedDelegate(to: "https://127.0.0.1/secret", allowingLocalNetwork: false)
        #expect(delegate.localRefusal == nil)
    }

    @Test func progressIsReportedInHalfPercentSteps() {
        let reports = OSAllocatedUnfairLock<[Double]>(initialState: [])
        let delegate = ProgressDelegate(policy: DownloadPolicy(allowsInsecure: false)) { value in reports.withLock { $0.append(value) } }
        let session = URLSession(configuration: .ephemeral)
        let task = session.downloadTask(with: URL(string: "https://example.org/a")!)
        // A chunk at a time, a thousand of them.
        for written in stride(from: 1, through: 1000, by: 1) {
            delegate.urlSession(session, downloadTask: task, didWriteData: 1, totalBytesWritten: Int64(written), totalBytesExpectedToWrite: 1000)
        }
        let seen = reports.withLock { $0 }
        #expect(seen.count <= 201)
        #expect(seen.last == 1)
        #expect(zip(seen, seen.dropFirst()).allSatisfy { $1 > $0 })
    }

    @Test func aDevelopmentServerMayRedirectAnywhere() async throws {
        let server = try await LocalHTTPServer()
        defer { server.stop() }
        server.queue(redirect(to: "http://127.0.0.1:\(server.port)/next"))
        server.queue(.send([LocalHTTPServer.response(200, ["Connection": "close"], body: "ok")]))

        let response = try await download(URL(string: "http://127.0.0.1:\(server.port)/pic.png")!, allowingInsecure: true)

        #expect(response.statusCode == 200)
        #expect(server.requests.count == 2)
    }

    @Test func aFileAtAnAddressInTheLocalNetworkIsNeverRequested() async throws {
        let server = try await LocalHTTPServer()
        defer { server.stop() }
        let database = try AppDatabase.inMemory()
        let session = try makeSession(me, database: database)
        let conversation = try database.conversation(with: alice)
        let message = try database.insert(Message(conversationId: conversation.id!, direction: .incoming, sender: alice, body: "https://127.0.0.1:\(server.port)/pic.png", remoteId: "m1"))
        let attachment = Attachment(messageId: message.id!, url: "https://127.0.0.1:\(server.port)/pic.png", name: "pic.png", mimeType: "image/png", state: .remote)
        try await database.writer.write { try attachment.insert($0) }

        session.download(attachment)

        let failed = await eventually { (try? database.attachment(messageId: message.id!))?.state == .downloadFailed }
        #expect(failed)
        #expect(server.accepted == 0)
    }

    @Test func aFileOnTheLocalNetworkWaitsForTheChatToAllowIt() async throws {
        let database = try AppDatabase.inMemory()
        let session = try makeSession(me, database: database)
        let conversation = try database.conversation(with: alice)
        var attachments: [YapnestKit.Attachment] = []
        for (n, url) in ["https://192.168.1.10/a.png", "https://printer.local/b.png"].enumerated() {
            let message = try database.insert(Message(conversationId: conversation.id!, direction: .incoming, sender: alice, body: url, remoteId: "m\(n)"))
            let attachment = Attachment(messageId: message.id!, url: url, name: "a.png", mimeType: "image/png", state: .remote)
            try await database.writer.write { try attachment.insert($0) }
            attachments.append(attachment)
        }

        // Automatic, then by a tap.
        session.autoDownload(attachments[0])
        session.download(attachments[1])

        for attachment in attachments {
            let waits = await eventually { (try? database.attachment(messageId: attachment.messageId))?.state == .localNetwork }
            #expect(waits)
        }
        #expect(try database.missedImages(since: .distantPast, limit: 10, maxSize: XMPPSession.autoDownloadSize).isEmpty)
    }

    @Test func aLocalFileInAGroupFailsAsBefore() async throws {
        let room = JID("cake@rooms.example.org")!
        let database = try AppDatabase.inMemory()
        let session = try makeSession(me, database: database)
        let conversation = try database.conversation(with: room, kind: .groupchat)
        let url = "https://192.168.1.10/a.png"
        let message = try database.insert(Message(conversationId: conversation.id!, direction: .incoming, sender: alice, body: url, remoteId: "m1"))
        let attachment = YapnestKit.Attachment(messageId: message.id!, url: url, name: "a.png", mimeType: "image/png", state: .remote)
        try await database.writer.write { try attachment.insert($0) }
        #expect(try database.localNetworkAccess(messageId: message.id!) == .refused)

        session.download(attachment)

        let failed = await eventually { (try? database.attachment(messageId: message.id!))?.state == .downloadFailed }
        #expect(failed)
        // Nothing offers to allow it, in a group or by the setting.
        try database.setAllowsLocalNetwork(true, peer: room)
        #expect(try !database.allowsLocalNetwork(peer: room))
    }

    @Test func anUploadRedirectedIntoTheLocalNetworkIsNotFollowed() async throws {
        let server = try await LocalHTTPServer()
        defer { server.stop() }
        server.queue(redirect(to: "http://127.0.0.1:\(server.port)/secret"))
        server.queue(.send([LocalHTTPServer.response(201, ["Connection": "close"])]))
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try Data("payload".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/slot")!)
        request.httpMethod = "PUT"

        let delegate = ProgressDelegate(policy: DownloadPolicy(allowsInsecure: false)) { _ in }
        let (_, response) = try await URLSession(configuration: .ephemeral).upload(for: request, fromFile: file, delegate: delegate)

        #expect((response as? HTTPURLResponse)?.statusCode == 302)
        try await Task.sleep(for: .milliseconds(200))
        #expect(server.requests.count == 1)
    }
}
