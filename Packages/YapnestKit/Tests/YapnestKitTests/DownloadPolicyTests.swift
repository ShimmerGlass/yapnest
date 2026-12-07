import Foundation
import Testing
@testable import YapnestKit

/// Where a received file may be fetched from without being asked to.
struct DownloadPolicyTests {
    private func policy(insecure: Bool = false, dns: [String: [IPAddress]] = [:]) -> DownloadPolicy {
        let transport = FakeTransport()
        transport.dns = dns
        return DownloadPolicy(allowsInsecure: insecure, transport: transport)
    }

    private let publicAddress = IPAddress(literal: "93.184.216.34")!

    private func refused(_ policy: DownloadPolicy, _ url: String) async -> Bool {
        do { try await policy.check(URL(string: url)!); return false } catch { return true }
    }

    @Test func publicHttpsIsAllowed() async {
        let policy = policy(dns: ["up.example.com": [publicAddress]])
        #expect(await !refused(policy, "https://up.example.com/a/cat.png"))
        #expect(await !refused(policy, "https://93.184.216.34/a/cat.png"))
    }

    @Test func plainHttpIsRefused() async {
        let policy = policy(dns: ["up.example.com": [publicAddress]])
        #expect(await refused(policy, "http://up.example.com/a/cat.png"))
    }

    @Test(arguments: [
        "https://localhost/a.png", "https://printer.local/a.jpg", "https://nas/a.jpg", "https://router.lan/a.jpg",
        "https://127.0.0.1/a.jpg", "https://192.168.1.1/a.jpg", "https://10.0.0.5/a.jpg", "https://169.254.1.1/a.jpg",
        "https://[::1]/a.jpg", "https://[fe80::1]/a.jpg", "https://user:pw@up.example.com/a.jpg",
    ])
    func localHostsAreRefused(url: String) async {
        let policy = policy(dns: ["up.example.com": [publicAddress]])
        #expect(await refused(policy, url))
    }

    // MARK: A chat that allows the local network

    private func chatPolicy(allowing: Bool, dns: [String: [IPAddress]] = [:], prefixes: [AddressPrefix] = []) -> DownloadPolicy {
        let transport = FakeTransport()
        transport.dns = dns
        transport.prefixes = prefixes
        return DownloadPolicy(allowsInsecure: false, localNetwork: allowing ? .allowed : .reported, transport: transport)
    }

    private func isLocal(_ error: FetchError?) -> Bool {
        if case .local? = error { true } else { false }
    }

    private func failure(_ policy: DownloadPolicy, _ url: String) async -> FetchError? {
        do { try await policy.check(URL(string: url)!); return nil } catch { return error as? FetchError }
    }

    @Test(arguments: [
        "https://printer.local/a.jpg", "https://nas.example.lan/a.jpg", "https://192.168.1.10/a.jpg", "https://[fd00::1]/a.jpg",
        "https://100.100.1.1/a.jpg", "https://10.0.0.5:8443/a.jpg", "https://[fe80::1]/a.jpg", "https://box.home.arpa/a.jpg",
        "https://tail.ts.net/a.jpg", "https://lan.example.com/a.jpg",
    ])
    func aChatThatAllowsItFetchesFromTheLocalNetwork(url: String) async {
        let lan = IPAddress(literal: "192.168.2.2")!
        let dns = [
            "tail.ts.net": [IPAddress(literal: "100.64.3.4")!], "lan.example.com": [lan],
            "printer.local": [lan], "nas.example.lan": [lan], "box.home.arpa": [lan],
        ]
        #expect(await failure(chatPolicy(allowing: true, dns: dns), url) == nil)
        // Where the chat doesn't allow it, the refusal says it was local.
        let strict = chatPolicy(allowing: false, dns: dns)
        // A name that only answered with a local address may be a resolver's doing.
        let resolved = url.contains("tail.ts.net") || url.contains("lan.example.com")
        #expect(await failure(strict, url) == .local(resolved: resolved))
    }

    @Test func theDevicesOwnNetworksAreAllowedToo() async {
        let own = AddressPrefix(IPAddress(literal: "93.184.216.0")!, length: 24)
        let policy = chatPolicy(allowing: true, dns: ["up.example.com": [publicAddress]], prefixes: [own])
        #expect(await failure(policy, "https://up.example.com/a.jpg") == nil)
        let strict = chatPolicy(allowing: false, dns: ["up.example.com": [publicAddress]], prefixes: [own])
        #expect(await failure(strict, "https://up.example.com/a.jpg") == .local(resolved: true))
    }

    @Test(arguments: [
        "https://localhost/a.jpg", "https://cat.localhost/a.jpg", "https://127.0.0.1/a.jpg", "https://[::1]/a.jpg", "https://nas/a.jpg",
        "https://0.0.0.0/a.jpg", "https://224.0.0.1/a.jpg", "https://[ff02::1]/a.jpg", "https://255.255.255.255/a.jpg", "https://203.0.113.9/a.jpg",
        "https://[::ffff:127.0.0.1]/a.jpg",
        "http://192.168.1.10/a.jpg", "https://user:pw@192.168.1.10/a.jpg", "https://[fe80::1%25en0]/a.jpg",
    ])
    func whatNoChatCanAllowStaysRefused(url: String) async {
        let failed = await failure(chatPolicy(allowing: true), url)
        #expect(failed != nil && !isLocal(failed))
        // Nothing a chat could allow, so never reported as that.
        #expect(await !isLocal(failure(chatPolicy(allowing: false), url)))
    }

    @Test func aMappedPrivateAddressIsAsLocalAsTheAddressInside() async {
        #expect(await failure(chatPolicy(allowing: true), "https://[::ffff:192.168.1.1]/b.jpg") == nil)
        #expect(await failure(chatPolicy(allowing: false), "https://[::ffff:192.168.1.1]/b.jpg") == .local(resolved: false))
    }

    @Test func aNameThatResolvesToLoopbackStaysRefusedWhereLocalIsAllowed() async {
        let policy = chatPolicy(allowing: true, dns: ["rebind.example.com": [IPAddress(literal: "127.0.0.1")!]])
        #expect(await failure(policy, "https://rebind.example.com/a.jpg") == .unreachable("address is local"))
    }

    @Test func aLocalNameIsRetriedButALocalLiteralIsNot() {
        #expect(FetchError.local(resolved: true).isRetryable)
        #expect(!FetchError.local(resolved: false).isRetryable)
        #expect(!XMPPSession.isFinalDownloadFailure(FetchError.local(resolved: true)))
    }

    @Test func whatAFileWaitsOnTheChatFor() {
        let literal = FetchError.local(resolved: false), name = FetchError.local(resolved: true)
        #expect(XMPPSession.isLocalNetworkRefusal(literal, redirect: nil, automatic: true))
        #expect(XMPPSession.isLocalNetworkRefusal(name, redirect: nil, automatic: false))
        // An automatic download leaves a name that merely resolved there to its retries.
        #expect(!XMPPSession.isLocalNetworkRefusal(name, redirect: nil, automatic: true))
        #expect(XMPPSession.isLocalNetworkRefusal(HTTPStatusError(status: 302), redirect: literal, automatic: true))
        #expect(!XMPPSession.isLocalNetworkRefusal(HTTPStatusError(status: 302), redirect: name, automatic: true))
        #expect(!XMPPSession.isLocalNetworkRefusal(FetchError.refused("host"), redirect: nil, automatic: false))
    }

    @Test func onlyDownloadsThatAskGetTheLocalError() async {
        let policy = policy()
        #expect(await failure(policy, "https://printer.local/a.jpg") == .refused("host"))
        #expect(await failure(policy, "https://192.168.1.1/a.jpg") == .refused("address is local"))
    }

    @Test func thePortRuleIsTheCallers() async throws {
        let policy = policy(dns: ["up.example.com": [publicAddress]])
        let url = URL(string: "https://up.example.com:8443/a.jpg")!
        #expect(await !refused(policy, url.absoluteString))
        #expect(throws: FetchError.refused("port")) { _ = try FetchTarget(url) }
    }

    @Test func sharedStepNamesTheReason() async throws {
        let transport = FakeTransport()
        transport.dns = ["rebind.example.com": [IPAddress(literal: "192.168.1.1")!]]
        let components = URLComponents(string: "https://user@up.example.com/")!
        #expect(throws: FetchError.refused("credentials in URL")) { _ = try AddressVetting.hostKind(of: components) { _ in true } }
        // A name's local answer may be a resolver's, so it is tried again later; a literal is final.
        await #expect(throws: FetchError.unreachable("address is local")) {
            try await AddressVetting.addresses(for: .name("rebind.example.com"), transport: transport, timeout: 1)
        }
        await #expect(throws: FetchError.refused("address is local")) {
            try await AddressVetting.addresses(for: .literal(IPAddress(literal: "192.168.1.1")!), transport: transport, timeout: 1)
        }
    }

    @Test func aNameThatResolvesIntoTheLanIsRefused() async {
        let policy = policy(dns: [
            "evil.example.com": [publicAddress, IPAddress(literal: "192.168.0.10")!],
            "rebind.example.com": [IPAddress(literal: "127.0.0.1")!],
        ])
        #expect(await refused(policy, "https://evil.example.com/a.jpg"))
        #expect(await refused(policy, "https://rebind.example.com/a.jpg"))
        // Nothing resolves.
        #expect(await refused(policy, "https://missing.example.com/a.jpg"))
    }

    @Test func redirectsAreCheckedLikeTheFirstRequest() async {
        let policy = policy(dns: ["up.example.com": [publicAddress]])
        // What the redirect delegate asks of each hop.
        #expect(await refused(policy, "http://up.example.com/next"))
        #expect(await refused(policy, "https://192.168.1.1/admin.jpg"))
        #expect(await !refused(policy, "https://up.example.com/next"))
    }

    @Test func developmentServersAreNotChecked() async {
        let policy = policy(insecure: true)
        #expect(await !refused(policy, "http://localhost:5280/upload/a.jpg"))
        #expect(await !refused(policy, "http://192.168.1.1/a.jpg"))
    }

    private func slot(put: String, get: String = "https://up.example.com/get/a.jpg") -> UploadSlot {
        UploadSlot(getURL: URL(string: get)!, putURL: URL(string: put)!, putHeaders: ["Authorization": "Basic x"])
    }

    /// A server could point the PUT, and its headers, at this device's network.
    @Test(arguments: ["https://192.168.1.1/put", "https://127.0.0.1:5280/put", "https://router.lan/put", "http://up.example.com/put"])
    func anUploadToALocalOrPlainAddressIsRefusedForGood(put: String) async {
        let policy = policy(dns: ["up.example.com": [publicAddress]])
        await #expect(throws: XMPPSession.AttachmentError.self) { try await XMPPSession.check(slot(put: put), policy: policy) }
    }

    @Test func anUploadToAPublicHostWithAnHttpsGetGoes() async throws {
        try await XMPPSession.check(slot(put: "https://up.example.com/put"), policy: policy(dns: ["up.example.com": [publicAddress]]))
    }

    @Test func aGetURLThatIsntHttpsIsRefused() async {
        let policy = policy(dns: ["up.example.com": [publicAddress]])
        await #expect(throws: XMPPSession.AttachmentError.self) {
            try await XMPPSession.check(slot(put: "https://up.example.com/put", get: "http://up.example.com/get/a.jpg"), policy: policy)
        }
    }

    @Test func aNameThatDoesntResolveMayPass() async {
        await #expect {
            try await XMPPSession.check(slot(put: "https://gone.example.com/put"), policy: policy())
        } throws: { ServerRetry.isPassing($0) }
    }

    @Test func anInsecureAccountUploadsToItsLocalServer() async throws {
        try await XMPPSession.check(slot(put: "http://localhost:5280/put", get: "http://localhost:5280/get"), policy: policy(insecure: true))
    }
}
