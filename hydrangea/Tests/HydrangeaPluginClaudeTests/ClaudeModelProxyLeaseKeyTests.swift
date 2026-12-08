import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaTestSupport
import Testing

@testable import HydrangeaPluginClaude

// The lease key's delivery to the agent: a container spawn carries `X-Hydrangea-Proxy-Lease: <key>`
// in `ANTHROPIC_CUSTOM_HEADERS` (merged, never overwritten) when its lease has a key, keeps the key
// across turns and across a listener repair, takes a new one with a new lease, and carries nothing
// when the host issues none.

/// A host's container leases that issue a key per (route, session) from a ``ClaudeProxyLeaseKeys``,
/// the way the app's registry does: a new lease adds a holder, a holder repairing its lease after
/// `isActive` said no gets the same key back without adding one.
private actor KeyedLeases: ClaudeContainerModelProxyLeasing {
    nonisolated let keys = ClaudeProxyLeaseKeys()
    private var active = true
    /// On a repair, answer with no key (the holder keeps its own) instead of the held one.
    private var withholdKeyOnRepair = false
    private var held: [String: Int] = [:]
    private(set) var acquisitions = 0
    private(set) var releases = 0

    nonisolated static func lessee(target: TranslationTarget?, session: SessionID?) -> String {
        "\(target?.requestedSKU ?? "anthropic")|\(session?.rawValue ?? "-")"
    }

    func setActive(_ value: Bool) { active = value }
    func setWithholdKeyOnRepair(_ value: Bool) { withholdKeyOnRepair = value }

    func acquire(
        container: String, socketPath: String, target: TranslationTarget?, session: SessionID?,
        tokenProvider: @escaping ClaudeTokenProxy.TokenProvider
    ) async -> Bool {
        Issue.record("a keyed host is acquired through acquireKeyed")
        return false
    }

    func acquireKeyed(
        container: String, socketPath: String, target: TranslationTarget?, session: SessionID?,
        tokenProvider: @escaping ClaudeTokenProxy.TokenProvider
    ) async -> ClaudeContainerModelProxyGrant {
        acquisitions += 1
        let lessee = Self.lessee(target: target, session: session)
        let repairing = !active && (held[lessee] ?? 0) > 0
        active = true
        if repairing {
            return ClaudeContainerModelProxyGrant(
                listening: true, leaseKey: withholdKeyOnRepair ? nil : keys.key(for: lessee))
        }
        held[lessee, default: 0] += 1
        return ClaudeContainerModelProxyGrant(listening: true, leaseKey: keys.issue(lessee: lessee))
    }

    func isActive(container: String, target: TranslationTarget?) async -> Bool { active }

    func release(container: String, target: TranslationTarget?, session: SessionID?) async {
        releases += 1
        let lessee = Self.lessee(target: target, session: session)
        guard let count = held[lessee] else { return }
        held[lessee] = count > 1 ? count - 1 : nil
        keys.revoke(lessee: lessee)
    }
}

private let translatedTarget = TranslationTarget(
    provider: .openAI, baseURL: URL(string: "https://api.openai.com/v1")!,
    requestedSKU: "gpt-lease-test", upstreamModelID: "gpt-lease-test",
    backgroundModelID: "gpt-lease-test-mini")

private let containerBaseURL = "http://127.0.0.1:9098"

private func modelProxy(leases: any ClaudeContainerModelProxyLeasing) -> ClaudeModelProxy {
    ClaudeModelProxy(
        host: ClaudeModelProxyHost(
            oauthTokenProvider: { "oauth-fresh" },
            tokenProxyEnabled: { true },
            resolveTarget: { $0 == translatedTarget.requestedSKU ? translatedTarget : nil },
            translationCredentials: FakeCredentialPort(),
            translatedAPIKeyPlaceholder: "translated-placeholder",
            containerBaseURL: containerBaseURL,
            containerLeases: leases,
            log: HydrangeaDiscardingLogSink()))
}

private let spec = ContainerSpec(
    name: "lease-key-container", image: "image", mounts: [], workdir: "/work", env: [:],
    idleTimeout: 60, agentHomeStaging: "/staging", agentHomeWritable: "/home",
    relayedSockets: [
        ContainerSpec.RelayedSocket(
            name: WorkspaceGuestContract.proxySocketName, hostPath: "/tmp/nuc-lk-model.sock")
    ])

private let session = SessionID(rawValue: "session-lease-key")
private let stagedEnvironment = ["CLAUDE_CODE_OAUTH_TOKEN": "staged-oauth"]

private func spawn(
    _ proxy: ClaudeModelProxy, model: String? = nil,
    environment: [String: String] = stagedEnvironment
) async throws -> [String: String] {
    try await proxy.containerSpawnEnvironment(
        environment, session: session, model: model, container: spec.name, spec: spec)
}

private func leaseKey(in environment: [String: String]) -> String? {
    let prefix = "\(ClaudeTokenProxy.leaseKeyHeader): "
    return environment["ANTHROPIC_CUSTOM_HEADERS"]?
        .split(separator: "\n").map(String.init)
        .first { $0.hasPrefix(prefix) }
        .map { String($0.dropFirst(prefix.count)) }
}

struct ClaudeModelProxyLeaseKeyTests {
    /// The proxy holds its lease, key included, in actor state: a dump, a description or a debug
    /// description of the proxy must not print the key.
    @Test func theHeldLeaseNeverPrintsItsKey() async throws {
        let leases = KeyedLeases()
        let proxy = modelProxy(leases: leases)
        let key = try #require(leaseKey(in: try await spawn(proxy)))
        let body = String(key.dropFirst(ClaudeProxyLeaseKeys.keyPrefix.count))

        var dumped = ""
        dump(proxy, to: &dumped)
        for rendering in [dumped, String(describing: proxy), String(reflecting: proxy)] {
            #expect(!rendering.contains(key))
            #expect(!rendering.contains(body))
        }
        #expect(dumped.contains("hasLeaseKey"), "the lease is shown by whether it holds a key")
        await proxy.shutdown()
    }

}
