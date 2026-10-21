import Foundation
import HydrangeaCore
import Testing

@testable import HydrangeaPluginClaude
@testable import NucleicCore

/// C3 A6 (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md): a credential a broker serves to one named
/// session is reported through `BrokerCredentialTap` as a label and a consumer, never the value;
/// shared and global reads (no session context) report nothing. The tap is process-wide, so the
/// suite is serial and each test installs and removes its own handler.
@Suite(.serialized) struct BrokerCredentialAttributionTests {
    private let session = SessionID(rawValue: "broker-session")
    private let other = SessionID(rawValue: "broker-other")
    private let at = Date(timeIntervalSince1970: 1_790_000_000)

    final class Heard: @unchecked Sendable {
        struct Delivery: Equatable {
            let session: SessionID
            let label: String
            let consumer: String
        }
        private let lock = NSLock()
        private var items: [Delivery] = []
        func add(_ delivery: Delivery) { lock.withLock { items.append(delivery) } }
        var all: [Delivery] { lock.withLock { items } }
    }

    private func listen() -> Heard {
        let heard = Heard()
        BrokerCredentialTap.install { sessionID, label, consumer, _ in
            heard.add(.init(session: sessionID, label: label, consumer: consumer))
        }
        return heard
    }

    /// Reuses the proxy suite's in-memory transport doubles.
    private func serveOne(_ proxy: ClaudeTokenProxy) async {
        let request = Data("POST /v1/messages HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer stale\r\n\r\n".utf8)
        await proxy.serve(
            reader: ClaudeTokenProxyTests.ScriptedReader([request]),
            writer: ClaudeTokenProxyTests.CollectingWriter())
    }

    private func okUpstream() -> ClaudeTokenProxy.Upstream {
        { _ in
            .init(status: 200, headers: [], body: AsyncThrowingStream { $0.finish() })
        }
    }

    // MARK: The tap

    @Test func theTapDeliversToItsHandlerAndCoalescesRepeats() {
        defer { BrokerCredentialTap.install(nil) }
        BrokerCredentialTap.emit(session, label: "l", consumer: "c", at: at)  // none installed
        let heard = listen()
        BrokerCredentialTap.emit(session, label: "l", consumer: "c", at: at)
        BrokerCredentialTap.emit(
            session, label: "l", consumer: "c", at: at.addingTimeInterval(5))  // coalesced
        BrokerCredentialTap.emit(
            other, label: "l", consumer: "c", at: at.addingTimeInterval(5))  // another session
        BrokerCredentialTap.emit(
            session, label: "l2", consumer: "c", at: at.addingTimeInterval(5))  // another label
        BrokerCredentialTap.emit(
            session, label: "l", consumer: "c",
            at: at.addingTimeInterval(BrokerCredentialTap.coalesceWindow + 1))
        #expect(heard.all.map(\.session) == [session, other, session, session])
        BrokerCredentialTap.install(nil)
        BrokerCredentialTap.emit(session, label: "l", consumer: "c", at: at.addingTimeInterval(500))
        #expect(heard.all.count == 4)
    }

    // MARK: The Claude token proxy

    @Test func aServedTokenIsReportedWithItsConsumerAndNeverTheToken() async {
        final class Consumers: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [String] = []
            func add(_ item: String) { lock.withLock { items.append(item) } }
            var all: [String] { lock.withLock { items } }
        }
        let consumers = Consumers()
        let proxy = ClaudeTokenProxy(tokenProvider: { "sk-ant-oat-SECRET" }, upstream: okUpstream())
        await proxy.setCredentialServedObserver { consumers.add($0) }
        await serveOne(proxy)
        await serveOne(proxy)
        #expect(consumers.all == ["claude-token-proxy", "claude-token-proxy"])
        #expect(!consumers.all.contains { $0.contains("SECRET") })
    }

    @Test func noTokenOrNoObserverReportsNothing() async {
        final class Count: @unchecked Sendable {
            private let lock = NSLock()
            private var n = 0
            func bump() { lock.withLock { n += 1 } }
            var value: Int { lock.withLock { n } }
        }
        let count = Count()
        // API-key mode: the broker supplied nothing, so nothing was served.
        let keyMode = ClaudeTokenProxy(tokenProvider: { nil }, upstream: okUpstream())
        await keyMode.setCredentialServedObserver { _ in count.bump() }
        await serveOne(keyMode)
        let empty = ClaudeTokenProxy(tokenProvider: { "" }, upstream: okUpstream())
        await empty.setCredentialServedObserver { _ in count.bump() }
        await serveOne(empty)
        #expect(count.value == 0)
        // A proxy nobody bound (the shared/global shape) serves without reporting.
        let heard = listen()
        defer { BrokerCredentialTap.install(nil) }
        let unbound = ClaudeTokenProxy(tokenProvider: { "t" }, upstream: okUpstream())
        await serveOne(unbound)
        #expect(heard.all.isEmpty)
    }

    @Test func aSessionBoundHostProxyAttributesItsServesToThatSession() async {
        let heard = listen()
        defer { BrokerCredentialTap.install(nil) }
        let proxy = ClaudeTokenProxy(tokenProvider: { "sk-ant-oat-SECRET" }, upstream: okUpstream())
        await proxy.setCredentialServedObserver(ClaudeCodeBackend.brokerObserver(session: session))
        await serveOne(proxy)
        #expect(heard.all == [.init(
            session: session, label: ClaudeCodeBackend.brokerCredentialLabel,
            consumer: ClaudeTokenProxy.credentialConsumer)])
        #expect(!heard.all.contains { $0.label.contains("SECRET") || $0.consumer.contains("SECRET") })
    }

    @Test func theContainerPathsFirstLesseeIsAttributedAndATokenlessReadIsNot() async {
        let heard = listen()
        defer { BrokerCredentialTap.install(nil) }
        let first = ClaudeCodeBackend.brokerAttributed({ "tok" }, session: session)
        #expect(await first() == "tok")
        #expect(heard.all == [.init(
            session: session, label: ClaudeCodeBackend.brokerCredentialLabel,
            consumer: ClaudeTokenProxy.credentialConsumer)])
        let tokenless = ClaudeCodeBackend.brokerAttributed({ nil }, session: other)
        #expect(await tokenless() == nil)
        let unbound = ClaudeCodeBackend.brokerAttributed({ "tok" }, session: nil)
        #expect(await unbound() == "tok")
        #expect(heard.all.count == 1)
    }

    /// A2 P11b closes A6's limitation: the container's shared listener reports what it serves to each
    /// session leasing it, so a second lessee is attributed to its own session (not only the first),
    /// and a session that released its lease is no longer attributed.
    @Test func eachContainerLesseeIsAttributedToItsOwnSession() {
        let heard = listen()
        defer { BrokerCredentialTap.install(nil) }
        let lessees = TokenProxyLessees()
        lessees.add(session)
        lessees.add(other)
        lessees.add(nil)  // a lease with no session is never attributed
        lessees.observer()(ClaudeTokenProxy.credentialConsumer)
        #expect(Set(heard.all.map(\.session)) == [session, other])
        #expect(heard.all.allSatisfy {
            $0.label == ClaudeCodeBackend.brokerCredentialLabel
                && $0.consumer == ClaudeTokenProxy.credentialConsumer
        })
        // Leases are counted: one of two releases keeps the session attributed.
        lessees.add(other)
        lessees.remove(other)
        #expect(lessees.sessions == [session, other])
        lessees.remove(other)
        #expect(lessees.sessions == [session])
    }

    #if canImport(Network)
    /// The registry's shared container listener keeps one lessee entry per leasing session: the
    /// second session to lease the box's proxy is attributed to itself, and releasing its lease
    /// removes it while the first stays.
    @Test func theRegistryAttributesASecondLesseeToItsOwnSession() async throws {
        let registry = ApprovalServerRegistry()
        // Short, like the other socket tests: macOS caps a unix socket path at 104 bytes.
        let socket = "/tmp/a2p11b-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: socket) }
        #expect(await registry.acquireTokenProxy(
            for: "box", socketPath: socket, session: session, tokenProvider: { "tok" }))
        #expect(await registry.acquireTokenProxy(
            for: "box", socketPath: socket, session: other, tokenProvider: { "tok" }))
        #expect(await registry.tokenProxyLessees(for: "box") == [session, other])
        await registry.releaseTokenProxy(for: "box", session: other)
        #expect(await registry.tokenProxyLessees(for: "box") == [session])
        await registry.releaseTokenProxy(for: "box", session: session)
        #expect(await registry.tokenProxyLessees(for: "box").isEmpty)
        #expect(!(await registry.tokenProxyIsActive(for: "box")))
    }
    #endif

    // MARK: The GitHub credential helper

    @Test func aSessionScopedHostProvisionReportsTheKindOfCredentialNeverItsValue() {
        let heard = listen()
        defer { BrokerCredentialTap.install(nil) }
        let token = GitHubCredentialConfig(mode: .token, token: "ghp_SECRETVALUE")
        let (tokenEnv, tokenCleanup) = GitHubCredentialProvisioner.provisionHost(token, session: session)
        tokenCleanup()
        #expect(tokenEnv["GH_TOKEN"] == "ghp_SECRETVALUE")  // the env carries it; the report must not
        let key = GitHubCredentialConfig(mode: .ssh, sshPrivateKey: "KEYMATERIAL")
        let (keyEnv, keyCleanup) = GitHubCredentialProvisioner.provisionHost(key, session: other)
        keyCleanup()
        #expect(keyEnv["GIT_SSH_COMMAND"] != nil)
        #expect(heard.all == [
            .init(session: session, label: "github-token", consumer: "host_exec"),
            .init(session: other, label: "github-ssh-key", consumer: "host_exec"),
        ])
        let flat = heard.all.map { "\($0.label) \($0.consumer)" }.joined()
        #expect(!flat.contains("SECRETVALUE") && !flat.contains("KEYMATERIAL"))
    }

    @Test func globalAndUnconfiguredGitHubReadsProduceNoSessionEvent() {
        let heard = listen()
        defer { BrokerCredentialTap.install(nil) }
        // The app's own host git (clone, push, UI) passes no session: nothing is reported.
        let token = GitHubCredentialConfig(mode: .token, token: "ghp_SECRETVALUE")
        let (env, cleanup) = GitHubCredentialProvisioner.provisionHost(token)
        cleanup()
        #expect(env["GH_TOKEN"] != nil)
        // A session with no credential configured received nothing to report.
        let (none, noneCleanup) = GitHubCredentialProvisioner.provisionHost(
            GitHubCredentialConfig(mode: .none), session: session)
        noneCleanup()
        #expect(none.isEmpty)
        let (missing, missingCleanup) = GitHubCredentialProvisioner.provisionHost(
            GitHubCredentialConfig(mode: .token, token: nil), session: session)
        missingCleanup()
        #expect(missing.isEmpty)
        #expect(heard.all.isEmpty)
    }
}
