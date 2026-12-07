import Foundation
import os
@preconcurrency import Martin

/// The server's XEP-0363 upload service.
struct UploadService: Sendable {
    var jid: Martin.JID
    var maxSize: Int?
}

extension XMPPSession {
    /// For every upload and download: no cookies and no cache, so a file host
    /// can't tie one fetch to the next, and no plaintext file is kept by the
    /// system. Redirects are still checked by `DownloadPolicy`.
    static let transferSession = URLSession.privateEphemeral()

    /// Files larger than this are never downloaded.
    public static let maxDownloadSize: Int64 = 200 * 1024 * 1024
    /// Images from contacts download on their own up to this size.
    static let autoDownloadSize: Int64 = 15 * 1024 * 1024

    /// A sweep for missed images looks back this far (7 days)...
    static let sweepAge: TimeInterval = 7 * 24 * 60 * 60
    /// ...and starts at most this many downloads.
    static let sweepLimit = 50
    /// A picture whose automatic downloads failed this many times, or once
    /// for a reason that won't pass, is left for the user to tap. Sweeps run
    /// on every new session and every chat opened, so without a limit a dead
    /// link would be fetched again and again.
    static let autoDownloadAttemptLimit = 3

    public enum AttachmentError: Error, LocalizedError, Equatable {
        case unreadable
        /// A video or image whose location and camera details couldn't be
        /// taken out, such as a RAW photo or a video AVFoundation can't export.
        case cantBeSent
        case noUploadService
        /// `max` is what the server said it takes, if it did.
        case tooLarge(max: Int?)
        /// An encrypted file is sealed whole in memory, and a recipient's
        /// Yapnest can't download more than `maxDownloadSize` anyway.
        case tooLargeToEncrypt(max: Int64)
        case uploadFailed(String)

        public var errorDescription: String? {
            switch self {
            case .unreadable: String(localized: "The file couldn't be read.")
            case .cantBeSent: String(localized: "This kind of file can't be sent, as its location and camera details can't be taken out of it.")
            case .noUploadService: String(localized: "Your server doesn't support sending files.")
            case .tooLarge(let max?):
                String(localized: "The file is too large. Your server accepts up to \(ByteCountFormatter.string(fromByteCount: Int64(max), countStyle: .file)).")
            case .tooLarge(nil): String(localized: "The file is too large for your server.")
            case .tooLargeToEncrypt(let max):
                String(localized: "Too large to send encrypted (max \(ByteCountFormatter.string(fromByteCount: max, countStyle: .file))).")
            case .uploadFailed(let reason): String(localized: "Upload failed: \(reason)")
            }
        }
    }

    /// Stores a file and sends it once uploaded. Photos are scaled down and
    /// stripped of metadata, unless animated; other files go as they are.
    @discardableResult
    public func sendFile(at fileURL: URL, name: String? = nil, asPhoto: Bool = false, to peer: JID) async throws -> Message {
        let outgoing = outgoingMessages
        let file = try await outgoing.prepareFile(at: fileURL, name: name, asPhoto: asPhoto)
        let stored: Message
        do {
            stored = try outgoing.stage([.file(file)], to: peer)[0]
        } catch {
            outgoing.discard([file])
            throw error
        }
        donateSuggestion(for: peer)
        transmit(stored, to: peer)
        return stored
    }

    /// Uploads the file, then sends the message with its URL.
    func upload(_ message: Message, _ attachment: Attachment, to peer: JID) {
        guard let messageId = message.id, let id = message.remoteId, beginTransfer(messageId) else { return }
        let transferId = Redacted.id(id)
        Task.detached { [self] in
            defer { endTransfer(messageId) }
            var phase = UploadPhase.prepare
            var started = Date()
            do {
                guard let file = attachments.url(for: attachment), (try? file.checkResourceIsReachable()) == true else {
                    throw AttachmentError.unreadable
                }
                // Refused before anything is read or sealed, and for good: the
                // message fails at once, offline too, and no connect retries it.
                if message.encryption == .omemo, file.fileSize > Self.maxDownloadSize {
                    let failure = AttachmentError.tooLargeToEncrypt(max: Self.maxDownloadSize)
                    DiagLog.notice(.upload, "Upload refused, too large to encrypt", .id("msg", transferId), .size("bytes", Int(file.fileSize)))
                    try? database.markFailed(conversationId: message.conversationId, remoteId: id, error: failure.errorDescription ?? "")
                    return
                }
                phase = .service
                let service = try await retryingPassingErrors { try await uploadService() }
                // Refused before it is read: a file the server can't take
                // may be too big to hold in memory.
                if let max = service.maxSize, file.fileSize > Int64(max) { throw AttachmentError.tooLarge(max: max) }
                // Plain files go up from where they are stored. Encrypted ones
                // are sealed into a file of ours, which is uploaded from disk;
                // sealing itself holds the file and its ciphertext in memory
                // at once. It's in the system's temporary folder, not the
                // attachments', whose partial files a reconnect sweeps.
                var source = file
                var fragment: String?
                var temporary: URL?
                defer { if let temporary { try? FileManager.default.removeItem(at: temporary) } }
                if message.encryption == .omemo {
                    let sealed = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
                    temporary = sealed
                    fragment = try FileCrypto.encrypt(fileAt: file, to: sealed)
                    source = sealed
                }
                let size = Int(source.fileSize)
                // Encryption adds to the size.
                if let max = service.maxSize, size > max { throw AttachmentError.tooLarge(max: max) }
                // An encrypted file is opaque bytes under a random name, so the
                // upload server, which sees the slot request and often puts the
                // name in the URL, learns no more than its extension.
                let contentType = fragment == nil ? attachment.mimeType ?? "application/octet-stream" : "application/octet-stream"
                let slotName = fragment == nil ? attachment.name : AttachmentStore.freshName(keeping: attachment.name)
                // A slot and the PUT go again together while what failed may pass:
                // a slot is only good for the file it was asked for, once.
                let slot = try await retryingPassingErrors {
                    phase = .slot
                    started = Date()
                    let slot = try await requestUploadSlot(from: service, filename: slotName, size: size, contentType: contentType)
                    DiagLog.info(.upload, "Upload slot granted", .id("msg", transferId), .size("bytes", size), .duration("took", since: started))
                    phase = .put
                    started = Date()
                    let policy = DownloadPolicy(allowsInsecure: allowsInsecureTransfers)
                    try await Self.check(slot, policy: policy)

                    var request = URLRequest(url: slot.putURL)
                    request.httpMethod = "PUT"
                    request.setValue(contentType, forHTTPHeaderField: "Content-Type")
                    for (header, value) in slot.putHeaders { request.setValue(value, forHTTPHeaderField: header) }
                    let delegate = ProgressDelegate(policy: policy) { [weak self] progress in self?.setProgress(progress, for: messageId) }
                    let (_, response) = try await Self.transferSession.upload(for: request, fromFile: source, delegate: delegate)
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    DiagLog.info(.upload, "Upload finished", .id("msg", transferId), .int("status", status), .size("bytes", size), .duration("took", since: started))
                    guard (200..<300).contains(status) else {
                        // A host that won't take this file at all may be told so by 413.
                        if status == 413 { throw AttachmentError.tooLarge(max: service.maxSize) }
                        let failure = ServerError.http(status: status)
                        throw failure.isPassing ? failure : AttachmentError.uploadFailed(HTTPURLResponse.localizedString(forStatusCode: status))
                    }
                    return slot
                }

                let url = fragment.flatMap { FileCrypto.aesgcmURL(for: slot.getURL, fragment: $0) } ?? slot.getURL
                phase = .store
                guard let uploaded = try database.setUploaded(messageId: messageId, url: url.absoluteString) else { return }
                transmit(uploaded, to: peer)
            } catch {
                // A server that can't take the file may not be the only way to get it there.
                if await sendOverJingleInstead(after: error, message, attachment, to: peer) {
                    DiagLog.notice(.upload, "Upload handed to Jingle", .id("msg", transferId), .value("phase", phase), .error(error), .duration("took", since: started))
                    return
                }
                // Offline: the upload is retried when the connection is back, by the resend after a resume or a catch-up.
                guard isConnected else {
                    DiagLog.notice(.upload, "Upload deferred, offline", .id("msg", transferId), .value("phase", phase), .error(error), .duration("took", since: started))
                    return
                }
                DiagLog.error(.upload, "Upload failed", .id("msg", transferId), .value("phase", phase), .error(error), .duration("took", since: started), .bool("connected", true))
                // The server's reason, whether it was the slot's or the file host's.
                let reason = ServerError(error).map { $0.describe(String(localized: "Upload failed")) }
                    ?? (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                try? database.markFailed(conversationId: message.conversationId, remoteId: id, error: reason)
            }
        }
    }

    /// A slot is the server's word on where the file goes, so it could send
    /// the PUT, with headers of its choosing, to a host on this device's own
    /// network. The PUT gets a download's checks. The get URL is only fetched
    /// by the recipients, who check it themselves, but one that isn't HTTPS
    /// would be refused by them, so the file isn't sent to be lost.
    static func check(_ slot: UploadSlot, policy: DownloadPolicy) async throws {
        let refused = AttachmentError.uploadFailed(String(localized: "your server gave an address to upload to that isn't allowed."))
        do {
            try await policy.check(slot.putURL)
        } catch let error as FetchError {
            switch error {
            // The name didn't resolve this time, which may pass.
            case .timedOut: throw URLError(.timedOut)
            case .unreachable: throw URLError(.cannotFindHost)
            default: throw refused
            }
        }
        guard policy.allowsInsecure || slot.getURL.scheme?.lowercased() == "https" else { throw refused }
    }

    /// Asks the upload service for a slot (XEP-0363). A file-too-large answer
    /// becomes `tooLarge`, which hands the file to Jingle where that works. A
    /// `retry` stamp is waited for once, up to a minute; without one, or
    /// after, the error is the server's, for the caller to retry if it passes.
    private func requestUploadSlot(from service: UploadService, filename: String, size: Int, contentType: String) async throws -> UploadSlot {
        var waited = false
        while true {
            do {
                return try await withCheckedThrowingContinuation { continuation in
                    client.module(.httpFileUpload).requestUploadSlot(
                        componentJid: service.jid, filename: filename, size: size, contentType: contentType,
                        errorDecoder: UploadSlotParser.error(from:),
                        completionHandler: { (result: Result<Iq, Error>) in
                            continuation.resume(with: result.flatMap { iq in
                                UploadSlotParser.slot(from: iq).map { .success($0) } ?? .failure(ServerError(condition: "undefined-condition"))
                            })
                        },
                    )
                }
            } catch let refusal as UploadSlotError {
                if refusal.isFileTooLarge { throw AttachmentError.tooLarge(max: refusal.maxFileSize ?? service.maxSize) }
                if let retryAt = refusal.retryAt, !waited {
                    waited = true
                    let delay = min(max(retryAt.timeIntervalSinceNow, 0), 60)
                    if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
                    continue
                }
                throw refusal.error
            }
        }
    }

    private func uploadService() async throws -> UploadService {
        if let service = lock.withLock({ $0.uploadService }) { return service }
        let components = try await client.module(.httpFileUpload).findHttpUploadComponents()
        guard let component = components.first else { throw AttachmentError.noUploadService }
        // Martin reports a service that announces no limit as Int.max.
        let service = UploadService(jid: component.jid, maxSize: component.maxSize > 0 && component.maxSize != .max ? component.maxSize : nil)
        lock.withLock { $0.uploadService = service }
        return service
    }

    /// The largest file, in bytes as stored before sealing, that an upload in
    /// a chat can carry, or nil when that isn't known. The server's limit
    /// applies to what is sent, which is the sealed file in an encrypted chat,
    /// and an encrypted file over `maxDownloadSize` is refused whatever the
    /// server says. Offline, nothing is discovered: the answer is what is known.
    public func uploadLimit(encrypted: Bool) async -> Int64? {
        var service = lock.withLock { $0.uploadService }
        if service == nil, isConnected { service = try? await uploadService() }
        let server = service?.maxSize.map(Int64.init)
        guard encrypted else { return server }
        return min(server.map { max($0 - FileCrypto.tagLength, 0) } ?? Self.maxDownloadSize, Self.maxDownloadSize)
    }

    /// Downloads (and decrypts) a received file, or accepts a contact's offer
    /// of one that has not been taken yet.
    public func download(_ attachment: Attachment) {
        // A contact's Jingle offer has no link to fetch: this takes it.
        if attachment.state == .offered, attachment.url == nil {
            acceptFileOffer(attachment)
            return
        }
        download(attachment, limit: Self.maxDownloadSize, automatic: false)
    }

    /// Whether a picture from someone in a private group we haven't added
    /// downloads by itself. Off, only the group's members the user added do;
    /// the rest show tap-to-download.
    public var downloadsFromGroupMembers: Bool { database.flag(.downloadsFromGroupMembers, default: true) }

    /// Whether we fetch a received image without being asked, which reveals
    /// our IP address to the sender's upload server: ours, in a private group
    /// (or a private message from a room), or from someone the user added
    /// or approved (`Contact.hasConsent`).
    /// `isOutgoing` is `Message.isTrustedOutgoing`, which in a group doesn't
    /// take a room's word that a message is ours. `trustsGroupMembers` is the
    /// setting that lets a private group's members through. `isTrusted` is
    /// for the 1:1 peer, or for the real address of a group message's sender.
    static func trustsForAutoDownload(
        isOutgoing: Bool, isPrivateGroup: Bool, trustsGroupMembers: Bool, isTrusted: @autoclosure () -> Bool,
    ) -> Bool {
        isOutgoing || (isPrivateGroup && trustsGroupMembers) || isTrusted()
    }

    /// Downloads the recent images that should have come on their own but
    /// didn't: the notification extension stored them first, a download
    /// failed, or we were offline. At most `Self.sweepLimit` per sweep, from
    /// the last `Self.sweepAge`. `peer` limits it to one conversation.
    public func downloadMissedImages(in peer: JID? = nil) {
        guard policy.fetchesImages else { return }
        Task.detached(priority: .utility) { [self] in
            let found = try? database.missedImages(
                since: Date().addingTimeInterval(-Self.sweepAge), limit: Self.sweepLimit, maxSize: Self.autoDownloadSize, peer: peer,
            )
            for attachment in found ?? [] { autoDownload(attachment) }
        }
    }

    /// Fetches a received image (what's shown inline) right away. Callers
    /// decide whose: fetching reveals our IP address to the sender's server.
    func autoDownload(_ attachment: Attachment) {
        // The notification extension has neither the time nor the memory.
        guard attachment.isImage, policy.fetchesImages else { return }
        download(attachment, limit: Self.autoDownloadSize, automatic: true)
    }

    /// Whether a download ended for pointing to the local network, which the
    /// file then waits on the chat for. A name that only resolved to a local
    /// address may be a captive portal's: an automatic download counts it as a
    /// failure to retry, and only a tap settles it. `redirect` is what stopped a redirect.
    static func isLocalNetworkRefusal(_ error: Error, redirect: FetchError?, automatic: Bool) -> Bool {
        guard case .local(let resolved)? = redirect ?? error as? FetchError else { return false }
        return !(resolved && automatic)
    }

    /// Whether a failed download is worth repeating by itself. An answer
    /// that says no (4xx other than a timeout or throttling), a file that
    /// doesn't decrypt, an address the policy refuses or a link that isn't
    /// one will say the same next time; a network error, a timeout or a
    /// 5xx may not.
    static func isFinalDownloadFailure(_ error: Error) -> Bool {
        switch error {
        case let error as HTTPStatusError: (400..<500).contains(error.status) && ![408, 425, 429].contains(error.status)
        case is FileCrypto.Failure, is TooLarge: true
        case let error as FetchError: !error.isRetryable
        case let error as URLError: error.code == .unsupportedURL || error.code == .badURL
        default: false
        }
    }

    /// Whether Low Data Mode stopped the request, which says nothing about
    /// the file: it is tried again when the user leaves that mode.
    static func isHeldBackByLowDataMode(_ error: Error) -> Bool {
        (error as? URLError)?.networkUnavailableReason == .constrained
    }

    private func download(_ attachment: Attachment, limit: Int64, automatic: Bool) {
        let messageId = attachment.messageId
        guard let string = attachment.url, let url = URL(string: string) else { return }
        // A tap on a file already known to be over the limit has nothing to fetch.
        if !automatic, let size = attachment.size, size > limit {
            try? database.setTooLargeToDownload(messageId: messageId, size: size)
            return
        }
        guard beginTransfer(messageId) else { return }
        let transferId = Redacted.id(string)
        Task.detached { [self] in
            defer { endTransfer(messageId) }
            let started = Date()
            let access = (try? database.localNetworkAccess(messageId: messageId)) ?? .reported
            let policy = DownloadPolicy(allowsInsecure: allowsInsecureTransfers, localNetwork: access)
            let progress = ProgressDelegate(limit: limit, policy: policy) { [weak self] progress in self?.setProgress(progress, for: messageId) }
            do {
                var source = url
                var fragment: String?
                if let (https, key) = FileCrypto.split(url, insecure: allowsInsecureTransfers) {
                    source = https
                    fragment = key
                }
                guard ["https", "http"].contains(source.scheme?.lowercased() ?? "") else { throw URLError(.unsupportedURL) }
                try await policy.check(source)

                var request = URLRequest(url: source)
                // A picture nobody asked for isn't worth the user's data in Low Data Mode.
                if automatic { request.allowsConstrainedNetworkAccess = false }
                let (downloaded, http) = try await Self.transferSession.cappedDownload(request, delegate: progress, limit: limit)
                var data = downloaded
                if let fragment { data = try FileCrypto.decrypt(data, fragment: fragment) }

                let localFile = try attachments.save(data, name: attachment.name)
                let mimeType = fragment == nil ? http.mimeType : nil
                let stored = attachments.directory.appending(path: localFile)
                let size = await AttachmentStore.displaySize(of: data, savedAs: stored, name: attachment.name)
                let duration = attachment.isAudio ? AudioWaveform.duration(of: stored) : nil
                guard try recordDownloaded(
                    messageId: messageId, localFile: localFile, size: Int64(data.count),
                    mimeType: mimeType, width: size?.width, height: size?.height, duration: duration,
                ) else { return }
                DiagLog.info(.receive, "Download finished", .id("file", transferId), .int("status", http.statusCode), .size("bytes", data.count), .duration("took", since: started))
            } catch {
                if let size = (error as? TooLarge)?.size {
                    // Over the automatic limit isn't a failure; a tap can still fetch it.
                    // Over the limit of a tap, nothing can, and the user is told.
                    let known = size > 0 ? size : nil
                    if automatic {
                        try? database.setTooLarge(messageId: messageId, size: known)
                    } else {
                        try? database.setTooLargeToDownload(messageId: messageId, size: known)
                    }
                    return
                }
                if automatic, Self.isHeldBackByLowDataMode(error) { return }
                // A refused redirect ends the request with the redirect's own answer, so its reason is kept by the delegate.
                // A name that only resolved to a local address may be a captive portal's: left to the retries of a failure, until a tap.
                if Self.isLocalNetworkRefusal(error, redirect: progress.localRefusal, automatic: automatic) {
                    DiagLog.notice(.receive, "Download refused, local network", .id("file", transferId), .duration("took", since: started))
                    try? database.setLocalNetworkRefused(messageId: messageId)
                    return
                }
                DiagLog.error(.receive, "Download failed", .id("file", transferId), .error(error), .duration("took", since: started))
                try? database.setDownloadFailed(messageId: messageId, automatic: automatic, isFinal: Self.isFinalDownloadFailure(error))
            }
        }
    }

    /// Records a received file that is saved. When the message is gone, or
    /// the write fails, the file is deleted: nothing would ever point to it.
    func recordDownloaded(messageId: Int64, localFile: String, size: Int64, mimeType: String?, width: Int?, height: Int?, duration: TimeInterval?) throws -> Bool {
        do {
            let recorded = try database.setDownloaded(
                messageId: messageId, localFile: localFile, size: size, mimeType: mimeType, width: width, height: height, duration: duration,
            )
            if !recorded { attachments.remove(file: localFile) }
            return recorded
        } catch {
            attachments.remove(file: localFile)
            throw error
        }
    }

    // MARK: Progress

    func beginTransfer(_ messageId: Int64) -> Bool {
        publish(transfers, under: transfersPublishLock) { state in
            guard state.transferProgress[messageId] == nil else { return (false, nil) }
            state.transferProgress[messageId] = 0
            return (true, state.transferProgress)
        }
    }

    func endTransfer(_ messageId: Int64) {
        publish(transfers, under: transfersPublishLock) { state in
            state.transferProgress[messageId] = nil
            return ((), state.transferProgress)
        }
    }

    func setProgress(_ progress: Double, for messageId: Int64) {
        publish(transfers, under: transfersPublishLock) { state in
            guard state.transferProgress[messageId] != nil else { return ((), nil) }
            state.transferProgress[messageId] = progress
            return ((), state.transferProgress)
        }
    }
}

struct TooLarge: Error {
    var size: Int64
}

struct HTTPStatusError: Error {
    var status: Int
}

/// Reports a transfer's progress, and cancels downloads that turn out too big.
final class ProgressDelegate: NSObject, URLSessionTaskDelegate, URLSessionDownloadDelegate, Sendable {
    private let limit: Int64?
    private let policy: DownloadPolicy
    private let report: @Sendable (Double) -> Void
    private let exceeded = OSAllocatedUnfairLock<Int64?>(initialState: nil)
    private let localRefused = OSAllocatedUnfairLock<FetchError?>(initialState: nil)
    private let throttle = OSAllocatedUnfairLock(initialState: ProgressThrottle())

    /// Set once a download was cancelled for being over the limit: its size
    /// if the server said, else 0.
    var exceededSize: Int64? { exceeded.withLock { $0 } }

    /// Set once a redirect was stopped for leading to the local network, which
    /// a chat could allow. The request then ends with the redirect's own answer.
    var localRefusal: FetchError? { localRefused.withLock { $0 } }

    init(limit: Int64? = nil, policy: DownloadPolicy, report: @escaping @Sendable (Double) -> Void) {
        self.limit = limit
        self.policy = policy
        self.report = report
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        publish(Double(totalBytesSent) / Double(totalBytesExpectedToSend))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if let limit, totalBytesWritten > limit || totalBytesExpectedToWrite > limit {
            exceeded.withLock { $0 = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : 0 }
            downloadTask.cancel()
            return
        }
        guard totalBytesExpectedToWrite > 0 else { return }
        publish(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    private func publish(_ value: Double) {
        if let due = throttle.withLock({ $0.admit(value) }) { report(due) }
    }

    /// A redirect is a new request to wherever the server says, so it gets the
    /// same checks as the first.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? {
        guard let url = request.url else { return nil }
        do {
            try await policy.check(url)
            return request
        } catch {
            if case .local? = error as? FetchError { localRefused.withLock { $0 = error as? FetchError } }
            return nil
        }
    }

    // The async download API hands over the file itself.
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}
