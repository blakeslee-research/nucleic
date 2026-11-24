import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaVault
import HydrangeaVaultExecutorConformance

@testable import HydrangeaMesh
@testable import HydrangeaNode

#if os(Linux)
/// The fill broker across two real nodes (credential vault plan §6.2.7, `LinuxVaultFillEndToEndTests`) over loopback
/// TCP: the production NIO listener and dialer, the real Noise ceremony, the rooted persistence a daemon uses. Node A
/// (headless) is the broker and a client of node B (a Mac, which hosts the fake executor and advertises
/// `canHostVaultExecutors`). A fill leaves A as a sealed box over the SDK live view `org.hydrangea.vault.fill`, B's
/// registry hands it to the executor, and a signed receipt returns the same way. The executor is the conformance fake;
/// the nodes, the pins, the view, the sealing and the audit chain are real. The conformance fake's keys and page are
/// held here, so the test can open a captured box the way only the executor can.
///
/// Secrets never appear: the entry's secret, username and label are the sentinels of `HydrangeaNodeVaultFillTests`; no
/// test prints one, and every log line, audit payload and wire message is scanned for them.
@Suite("Linux vault fill over loopback TCP", .serialized)
struct LinuxVaultFillEndToEndTests {
    // MARK: The standing fill

    @Test("A standing fill crosses the wire sealed to the executor; the audit, the ledger and the log lines are right")
    func standingFill() async throws {
        let pair = VaultFillPair()
        defer { pair.cleanup() }
        try await withRunning([pair.brokerNode, pair.hostNode]) {
            try await pair.join()
            let setup = try await pair.install(limits: VaultLimits(perHour: 1))
            let session = pair.brokerFixture.session(workspaces: [VaultFillPair.workspace])
            let handle = try #require(await setup.broker.list(origin: nil, in: session).first?.handle)

            // The executors this host serves, through the view: one record, signed by the host's identity.
            let transport = try #require(await pair.brokerNode.vaultFillTransport())
            let listed = await transport.executors(on: pair.hostID, workspaceID: nil)
            #expect(listed == [setup.record])
            #expect(setup.record.verify(hostSigningPublicKey: pair.host.identity.signingPublicKey))

            let outcome = await setup.broker.fill(
                handle: handle, target: pair.target, fields: [.password], submit: false, in: session)
            guard case .filled(let fields, let auditSeq) = outcome else {
                Issue.record("the standing fill was not filled")
                return
            }
            #expect(fields == [.password])
            #expect(auditSeq != nil)
            #expect(await setup.fake.holds(VaultFillSentinel.password, in: .password))

            // The wire: exactly one fill message reached B, and its box opens only with the executor's keys and the
            // §3.4 AAD, never with B's own identity key (it is sealed to the executor, not to the host).
            let fills = pair.tap.inputs().compactMap { input -> VaultFillRequest? in
                if case .fill(let request) = input { return request }
                return nil
            }
            #expect(fills.count == 1)
            let request = try #require(fills.first)
            // The AAD names the fields and `submit` of the request as sent, so a relay cannot change either.
            let aad = VaultFillRequest.additionalData(
                nonce: request.nonce, attestationDigest: request.attestationDigest, entryID: setup.entry.id,
                version: request.entryVersion, fields: request.fields, submit: request.submit)
            let openedByExecutor = setup.keys.open(request.box, additionalData: aad) != nil
            #expect(openedByExecutor)
            let openedByHost = (try? request.box.open(with: pair.host.identity.staticKey, additionalData: aad)) != nil
            #expect(!openedByHost)

            // The audit chain on A: `filled`, with the executor, the site digest and the field, and the devices.
            let filledEvent = try #require(await pair.eventuallyAuditEvent(.filled))
            #expect(filledEvent.entryID == setup.entry.id.uuidString.lowercased())
            #expect(filledEvent.requesterDeviceID == pair.brokerID)
            #expect(filledEvent.executorHostDeviceID == pair.hostID)
            #expect(filledEvent.sessionID == session.sessionID)
            let values = filledEvent.fields ?? []
            #expect(values.contains(VaultFillAuditFields.executor(setup.record.executorID)))
            #expect(values.contains(VaultFillAuditFields.filled(.password)))
            #expect(values.contains { $0.hasPrefix("site:") })
            #expect(!values.contains { $0.contains("login.example.com") })

            // The ledger counted the fill once: with an hourly limit of one, the next fill is refused after the executor
            // attested (B5 to B7 passed) and before anything is released.
            let again = await setup.broker.fill(
                handle: handle, target: pair.target, fields: [.password], submit: false, in: session)
            guard case .refused(let refusal, _) = again else {
                Issue.record("a second fill under an hourly limit of one was not refused")
                return
            }
            #expect(refusal == .rateLimited)
            #expect(pair.tap.fillCount == 1)
            #expect(await setup.fake.fieldsSetCount() == 1)

            // Golden lines: the broker's (L3-4 to L3-6) on A, the view's (L3-13) on B.
            let id8 = String(setup.entry.id.uuidString.lowercased().prefix(8))
            let sess8 = String(session.sessionID.prefix(8))
            let exec8 = String(setup.record.executorID.prefix(8))
            let host8 = String(pair.hostID.prefix(8))
            let broker8 = String(pair.brokerID.prefix(8))
            #expect(await pair.brokerFixture.eventuallyLogs(
                "vault: fill requested entry \(id8) session \(sess8) executor \(exec8) on \(host8)"))
            #expect(await pair.brokerFixture.eventuallyLogs(
                "vault: filled entry \(id8) session \(sess8) executor \(exec8) fields password mode axSet"))
            #expect(await pair.brokerFixture.eventuallyLogs(
                "vault: refused entry \(id8) session \(sess8) reason rateLimited executor \(exec8)"))
            #expect(await pair.hostFixture.eventuallyLogs("vault fill view: opened by \(broker8)"))
            // The host records who asked (L3-18): the broker's shortened id, the executor's, and the workspace.
            let workspace = VaultFillPair.workspace
            #expect(await pair.hostFixture.eventuallyLogs(
                "vault fill view: attest \(broker8) executor \(exec8) workspace \(workspace)"))
            #expect(await pair.hostFixture.eventuallyLogs(
                "vault fill view: fill \(broker8) executor \(exec8) workspace \(workspace)"))

            // Nothing secret anywhere: not in either node's log, not in a published audit payload, not on the wire.
            let brokerLog = await pair.broker.log()
            let hostLog = await pair.host.log()
            #expect(VaultFillSentinel.leakCount(in: brokerLog) == 0, "A's log carried a sentinel")
            #expect(VaultFillSentinel.leakCount(in: hostLog) == 0, "B's log carried a sentinel")
            #expect(VaultFillSentinel.leakCount(inBytes: pair.broker.vault.publishedPayloads) == 0)
            #expect(VaultFillSentinel.leakCount(inBytes: pair.tap.allMessages()) == 0, "a wire message carried a sentinel")
        }
    }

    // MARK: Misfills and the breaker

    @Test("Misfills release nothing and trip the breaker; a new session for the same entry is still refused")
    func misfillsTripTheBreaker() async throws {
        let pair = VaultFillPair()
        defer { pair.cleanup() }
        try await withRunning([pair.brokerNode, pair.hostNode]) {
            try await pair.join()
            // The page is a plain text field: whatever the executor attests, the broker refuses it `fieldNotSecure`.
            let setup = try await pair.install(page: .plainField)
            let session = pair.brokerFixture.session(workspaces: [VaultFillPair.workspace])
            let handle = try #require(await setup.broker.list(origin: nil, in: session).first?.handle)

            // 1. A target in a workspace outside the session: refused first, a misfill, and B is never asked. It
            // counts under its own session's key only (owner decision of 2026-11-14), so it is made from a session
            // of its own: it must not move the entry's count below, nor the session's that is tripped further on.
            let stray = pair.brokerFixture.session(workspaces: [VaultFillPair.workspace])
            let strayHandle = try #require(await setup.broker.list(origin: nil, in: stray).first?.handle)
            let outside = await setup.broker.fill(
                handle: strayHandle, target: VaultFillTarget(workspaceID: "workspace-not-mine", ref: nil),
                fields: [.password], submit: false, in: stray)
            #expect(outside.refusal == .workspaceNotAllowed)
            #expect(pair.tap.inputs().isEmpty)
            #expect(pair.tap.attestCount == 0)

            // 2 to 4. A plain field: attested, refused, nothing released. Were the outside target counted under the
            // entry's key as well, the entry would trip at the second of these and the third would be suspended.
            for _ in 0..<3 {
                let outcome = await setup.broker.fill(
                    handle: handle, target: pair.target, fields: [.password], submit: false, in: session)
                #expect(outcome.refusal == .fieldNotSecure)
            }
            #expect(pair.tap.attestCount == 3)
            #expect(pair.tap.fillCount == 0)
            #expect(await setup.fake.fieldsSetCount() == 0)

            // Three misfills in the window: the session, and the entry too, are suspended.
            let sess8 = String(session.sessionID.prefix(8))
            let id8 = String(setup.entry.id.uuidString.lowercased().prefix(8))
            #expect(await pair.brokerFixture.eventuallyLogs("vault: breaker tripped session \(sess8) after 3 misfills"))
            #expect(await pair.brokerFixture.eventuallyLogs("vault: breaker tripped entry \(id8) after 3 misfills"))
            let suspended = await setup.broker.fill(
                handle: handle, target: pair.target, fields: [.password], submit: false, in: session)
            #expect(suspended.refusal == .vaultSuspended)

            // A new session for the same entry starts with a clean session count and is refused all the same.
            let next = pair.brokerFixture.session(workspaces: [VaultFillPair.workspace])
            #expect(next.sessionID != session.sessionID)
            let nextHandle = try #require(await setup.broker.list(origin: nil, in: next).first?.handle)
            let again = await setup.broker.fill(
                handle: nextHandle, target: pair.target, fields: [.password], submit: false, in: next)
            #expect(again.refusal == .vaultSuspended)
            #expect(pair.tap.attestCount == 3)
            #expect(pair.tap.fillCount == 0)
            let brokerLog = await pair.broker.log()
            #expect(VaultFillSentinel.leakCount(in: brokerLog) == 0, "A's log carried a sentinel")
        }
    }

    // MARK: The executor goes away

    @Test("An executor B unregisters mid-session leaves an empty list and an unreachable executor")
    func executorUnregisteredMidSession() async throws {
        let pair = VaultFillPair()
        defer { pair.cleanup() }
        try await withRunning([pair.brokerNode, pair.hostNode]) {
            try await pair.join()
            let setup = try await pair.install()
            let session = pair.brokerFixture.session(workspaces: [VaultFillPair.workspace])
            let handle = try #require(await setup.broker.list(origin: nil, in: session).first?.handle)
            let transport = try #require(await pair.brokerNode.vaultFillTransport())

            let first = await setup.broker.fill(
                handle: handle, target: pair.target, fields: [.password], submit: false, in: session)
            #expect(first.isFilled)
            #expect(await transport.executors(on: pair.hostID, workspaceID: nil) == [setup.record])

            await pair.hostNode.unregisterVaultExecutor(setup.record.executorID)
            #expect(await transport.executors(on: pair.hostID, workspaceID: nil).isEmpty)
            let second = await setup.broker.fill(
                handle: handle, target: pair.target, fields: [.password], submit: false, in: session)
            #expect(second.refusal == .executorUnreachable)
            #expect(pair.tap.fillCount == 1)
        }
    }

    @Test("A host with the vault off advertises no bit, is never opened, and a fill to it is unreachable")
    func hostWithTheVaultOff() async throws {
        let pair = VaultFillPair()
        defer { pair.cleanup() }
        await pair.hostNode.setAdvertisesCanHoldVaultEntriesForTesting(false)
        try await withRunning([pair.brokerNode, pair.hostNode]) {
            try await pair.join(expectsBit: false)
            let brokerNode = pair.brokerNode
            let hostID = pair.hostID
            #expect(await nodeTestEventually(timeout: .seconds(20)) {
                await brokerNode.pairedDevices().contains { $0.deviceID == hostID }
            })
            // The bit stays absent on the live connection.
            for _ in 0..<10 {
                #expect(await brokerNode.currentCommittedClient()?.runtime.peerHostsVaultExecutors(hostID) != true)
                try await Task.sleep(for: .milliseconds(200))
            }

            await pair.brokerNode.setAllowsFakeVaultExecutorForTesting(true)
            await pair.brokerNode.setVaultBrowsersForTesting(VaultFillPair.fakeBrowsers)
            await pair.brokerNode.setVaultFillHostResolver { _ in hostID }
            let broker = try await pair.brokerNode.buildVaultBroker(approvals: nil, operatorHandoff: nil)
            let entry = try await pair.brokerFixture.author(grantHost: hostID)
            _ = entry
            let session = pair.brokerFixture.session(workspaces: [VaultFillPair.workspace])
            let handle = try #require(await broker.list(origin: nil, in: session).first?.handle)
            let outcome = await broker.fill(
                handle: handle, target: pair.target, fields: [.password], submit: false, in: session)
            #expect(outcome.refusal == .executorUnreachable)
            #expect(await pair.brokerFixture.eventuallyLogs(
                "vault fill: host \(pair.hostID.prefix(8)) unreachable reason noBit"))
            // B never saw a view, a message or a log line about one.
            #expect(pair.tap.allMessages().isEmpty)
            #expect(await !pair.host.log().contains { $0.hasPrefix("vault fill view:") })
        }
    }

    // MARK: Who may open the view

    @Test("A pin demoted to a guest on the host is refused on its open view; nothing more reaches the executor")
    func guestIsRefusedOnTheWire() async throws {
        try await demotedBrokerIsRefused { identity in
            VaultFillFixture.guestPin(id: identity.hostID, scope: .control)
        }
    }

    @Test("A pin demoted below control scope on the host is refused on its open view; nothing more reaches the executor")
    func belowControlIsRefusedOnTheWire() async throws {
        try await demotedBrokerIsRefused { identity in
            VaultNodeEndpoint.memberPin(identity, kind: .headless, scope: .approve)
        }
    }

    /// The broker's first fill goes through (its view is open), then B re-pins the broker's device as `demote` says. The
    /// next fill, on the same view or on a new connection, is refused, and B's executor sees no further message.
    private func demotedBrokerIsRefused(
        _ demote: @Sendable (DeviceIdentity) -> PairedDevice
    ) async throws {
        let pair = VaultFillPair()
        defer { pair.cleanup() }
        try await withRunning([pair.brokerNode, pair.hostNode]) {
            try await pair.join()
            let setup = try await pair.install()
            let session = pair.brokerFixture.session(workspaces: [VaultFillPair.workspace])
            let handle = try #require(await setup.broker.list(origin: nil, in: session).first?.handle)
            let first = await setup.broker.fill(
                handle: handle, target: pair.target, fields: [.password], submit: false, in: session)
            #expect(first.isFilled)
            let attests = pair.tap.attestCount
            let fills = pair.tap.fillCount

            // B's pin of A, as the demotion says. The device ID is A's in both cases.
            let pin = demote(pair.broker.identity)
            #expect(pin.deviceID == pair.brokerID)
            await pair.host.store.upsert(pin)

            let second = await setup.broker.fill(
                handle: handle, target: pair.target, fields: [.password], submit: false, in: session)
            #expect(second.refusal != nil)
            #expect(pair.tap.attestCount == attests)
            #expect(pair.tap.fillCount == fills)
            #expect(await setup.fake.fieldsSetCount() == 1)
            let hostLog = await pair.host.log()
            #expect(VaultFillSentinel.leakCount(in: hostLog) == 0, "B's log carried a sentinel")
        }
    }

    // MARK: Replay, clocks and delay

    @Test("A captured fill message replayed with its used nonce is refused by the executor and sets nothing more")
    func replayedFillIsRefused() async throws {
        let pair = VaultFillPair()
        defer { pair.cleanup() }
        try await withRunning([pair.brokerNode, pair.hostNode]) {
            try await pair.join()
            let setup = try await pair.install()
            let session = pair.brokerFixture.session(workspaces: [VaultFillPair.workspace])
            let handle = try #require(await setup.broker.list(origin: nil, in: session).first?.handle)
            let first = await setup.broker.fill(
                handle: handle, target: pair.target, fields: [.password], submit: false, in: session)
            #expect(first.isFilled)

            let captured = try #require(pair.tap.inputs().compactMap { input -> VaultFillRequest? in
                if case .fill(let request) = input { return request }
                return nil
            }.first)
            let transport = try #require(await pair.brokerNode.vaultFillTransport())
            let replay = await transport.send(.fill(captured), to: pair.hostID)
            guard case .receipt(let receipt)? = replay else {
                Issue.record("the replayed fill got no signed receipt")
                return
            }
            #expect(receipt.outcome != "filled")
            #expect(receipt.filled.isEmpty)
            #expect(receipt.verify(executorSigningKey: setup.record.signingKey))
            #expect(await setup.fake.fieldsSetCount() == 1)
        }
    }

    @Test("A clock ten minutes ahead of the broker's, or behind it, does not matter: age is the broker's own")
    func clockSkewDoesNotMatter() async throws {
        let pair = VaultFillPair()
        defer { pair.cleanup() }
        try await withRunning([pair.brokerNode, pair.hostNode]) {
            try await pair.join()
            let ahead = try await pair.install(clock: { VaultFakeExecutor.wallClock() &+ 600_000 })
            let session = pair.brokerFixture.session(workspaces: [VaultFillPair.workspace])
            let handle = try #require(await ahead.broker.list(origin: nil, in: session).first?.handle)
            let first = await ahead.broker.fill(
                handle: handle, target: pair.target, fields: [.password], submit: false, in: session)
            #expect(first.isFilled)

            // B's executor now stamps ten minutes behind A's wall clock.
            await pair.hostNode.unregisterVaultExecutor(ahead.record.executorID)
            let behind = VaultFakeExecutor(
                hostDeviceID: pair.hostID, workspaceID: VaultFillPair.workspace,
                clock: { VaultFakeExecutor.wallClock() &- 600_000 })
            _ = try await pair.hostNode.registerVaultExecutor(behind)
            let second = await ahead.broker.fill(
                handle: handle, target: pair.target, fields: [.password], submit: false, in: session)
            #expect(second.isFilled)
            #expect(await behind.holds(VaultFillSentinel.password, in: .password))
        }
    }

    /// The broker node's monotonic clock is the pair's (`install`), so it stands still except where the host's view moves
    /// it: every attestation in every test here has age zero, however slow the runner, and this test moves the clock by
    /// the delay in question as the host answers. The production bound (2 s) is not touched.
    @Test("An attestation that arrives 2.5 s after the send is refused whatever its stamp; one at 1.9 s is not")
    func delayedAttestationIsRefused() async throws {
        let pair = VaultFillPair()
        defer { pair.cleanup() }
        try await withRunning([pair.brokerNode, pair.hostNode]) {
            try await pair.join()
            let setup = try await pair.install()
            let session = pair.brokerFixture.session(workspaces: [VaultFillPair.workspace])
            let handle = try #require(await setup.broker.list(origin: nil, in: session).first?.handle)

            let clock = pair.brokerClock
            await pair.hostNode.setVaultFillAfterAttestForTesting { clock.advance(milliseconds: 2_500) }
            let late = await setup.broker.fill(
                handle: handle, target: pair.target, fields: [.password], submit: false, in: session)
            #expect(late.refusal == .attestationInvalid)
            #expect(pair.tap.attestCount == 1)
            #expect(pair.tap.fillCount == 0)
            #expect(await setup.fake.fieldsSetCount() == 0)

            // Inside the bound the same fill goes through (a fresh nonce; a late attestation is not a misfill).
            await pair.hostNode.setVaultFillAfterAttestForTesting { clock.advance(milliseconds: 1_900) }
            let prompt = await setup.broker.fill(
                handle: handle, target: pair.target, fields: [.password], submit: false, in: session)
            #expect(prompt.isFilled)
            #expect(pair.tap.fillCount == 1)
        }
    }

    // MARK: What an admitted caller can ask

    @Test("The list a broker gets for a workspace holds only the executors that serve it, across the wire")
    func listedExecutorsServeTheWorkspace() async throws {
        let pair = VaultFillPair()
        defer { pair.cleanup() }
        try await withRunning([pair.brokerNode, pair.hostNode]) {
            try await pair.join()
            let setup = try await pair.install()
            let other = try await pair.hostNode.registerVaultExecutor(
                VaultFakeExecutor(hostDeviceID: pair.hostID, workspaceID: "workspace-other"))
            let transport = try #require(await pair.brokerNode.vaultFillTransport())

            let forFake = await transport.executors(on: pair.hostID, workspaceID: VaultFillPair.workspace)
            #expect(forFake == [setup.record])
            let forOther = await transport.executors(on: pair.hostID, workspaceID: "workspace-other")
            #expect(forOther == [other])
            let forNobody = await transport.executors(on: pair.hostID, workspaceID: "workspace-nobody")
            #expect(forNobody.isEmpty)
            let everything = await transport.executors(on: pair.hostID, workspaceID: nil)
            #expect(Set(everything.map(\.executorID)) == [setup.record.executorID, other.executorID])
        }
    }

    // MARK: Per-use approval

    @Test("A per-use grant blocks on A's approval port and fills after a grant; allowAlways fills once, then asks again")
    func perUseApproval() async throws {
        let pair = VaultFillPair()
        defer { pair.cleanup() }
        try await withRunning([pair.brokerNode, pair.hostNode]) {
            try await pair.join()
            let approvals = VaultFillApprovals()
            let setup = try await pair.install(
                mode: .perUse, approvals: { request in await approvals.ask(request) })
            let session = pair.brokerFixture.session(workspaces: [VaultFillPair.workspace])
            let handle = try #require(await setup.broker.list(origin: nil, in: session).first?.handle)
            let target = pair.target
            let broker = setup.broker

            // Blocked at the port: the executor attested, nothing was sealed, sent or set.
            let first = Task { await broker.fill(handle: handle, target: target, fields: [.password], submit: false, in: session) }
            #expect(await nodeTestEventually(timeout: .seconds(20)) { await approvals.askedCount == 1 })
            #expect(pair.tap.fillCount == 0)
            #expect(await setup.fake.fieldsSetCount() == 0)
            await approvals.answer(.allow(updatedInput: nil))
            #expect(await first.value.isFilled)
            #expect(pair.tap.fillCount == 1)

            // `allowAlways` is a single allow: it fills, and the next fill asks again.
            let second = Task { await broker.fill(handle: handle, target: target, fields: [.password], submit: false, in: session) }
            #expect(await nodeTestEventually(timeout: .seconds(20)) { await approvals.askedCount == 2 })
            await approvals.answer(.allowAlways(.toolName))
            #expect(await second.value.isFilled)
            let third = Task { await broker.fill(handle: handle, target: target, fields: [.password], submit: false, in: session) }
            #expect(await nodeTestEventually(timeout: .seconds(20)) { await approvals.askedCount == 3 })
            await approvals.answer(.deny(reason: nil))
            #expect(await third.value.refusal == .approvalDenied)
            #expect(pair.tap.fillCount == 2)
        }
    }
}

// MARK: - Harness

/// What the host side of the view read and wrote: the bytes of every message, decoded on demand.
final class VaultFillTap: @unchecked Sendable {
    private let lock = NSLock()
    private var read: [Data] = []
    private var written: [Data] = []

    func record(inbound: Bool, _ message: Data) {
        lock.withLock {
            if inbound { read.append(message) } else { written.append(message) }
        }
    }

    func allMessages() -> [Data] { lock.withLock { read + written } }

    /// The messages B's view read, as `VaultFillInput`s.
    func inputs() -> [VaultFillInput] {
        lock.withLock { read }.compactMap { VaultFillInput.decode(message: $0) }
    }

    var attestCount: Int {
        inputs().filter { if case .attest = $0 { true } else { false } }.count
    }

    var fillCount: Int {
        inputs().filter { if case .fill = $0 { true } else { false } }.count
    }
}

/// A broker node (headless, a client of the host) and a host node (a Mac, with the fake executor).
struct VaultFillPair {
    static let workspace = VaultFillFixture.workspace
    /// B6 (Q22): production plus the conformance fake's browser, which production never allows.
    static let fakeBrowsers = VaultBrowserAllowlist.production.adding(
        .macOS(bundleID: "com.example.fakebrowser", teamID: "FAKETEAM01"))

    let broker = VaultNodeEndpoint(name: "Broker Daemon", kind: .headless, listener: .loopback)
    let host = VaultNodeEndpoint(name: "Executor Mac", kind: .mac, listener: .loopback)
    let brokerNode: HydrangeaNode
    let hostNode: HydrangeaNode
    let tap = VaultFillTap()
    /// The broker node's monotonic clock (B5's attestation age): still unless a test moves it. A loaded runner cannot
    /// make a legitimate attestation too old, and a late one is made by moving this clock, not by waiting.
    let brokerClock = VaultFillTestClock()

    init() {
        brokerNode = broker.makeNode()
        hostNode = host.makeNode()
    }

    var brokerID: String { broker.identity.hostID }
    var hostID: String { host.identity.hostID }
    var target: VaultFillTarget { VaultFillTarget(workspaceID: Self.workspace, ref: nil) }
    var brokerFixture: VaultFillFixture { VaultFillFixture(endpoint: broker, node: brokerNode) }
    var hostFixture: VaultFillFixture { VaultFillFixture(endpoint: host, node: hostNode) }

    func cleanup() {
        broker.removePersistenceRoot()
        host.removePersistenceRoot()
    }

    /// The broker joins the host as a member, and waits until its live connection shows the executor bit (unless the
    /// host is meant not to advertise it).
    func join(expectsBit: Bool = true) async throws {
        // Before the first connection: the tap sees every message the host's view reads or writes.
        let tap = self.tap
        await hostNode.setVaultFillTapForTesting { inbound, message in tap.record(inbound: inbound, message) }
        try await vaultJoin(brokerNode, to: hostNode, hostEndpoint: host)
        guard expectsBit else { return }
        let brokerNode = self.brokerNode
        let hostID = self.hostID
        #expect(await nodeTestEventually(timeout: .seconds(20)) {
            await brokerNode.currentCommittedClient()?.runtime.peerHostsVaultExecutors(hostID) == true
        })
    }

    struct Setup: Sendable {
        let broker: VaultBroker
        let fake: VaultFakeExecutor
        let keys: VaultExecutorKeys
        let record: VaultExecutorRecord
        let entry: VaultEntry
    }

    /// The fake executor registered on the host, the broker built on the broker node (admitting the fake, resolving the
    /// workspace to the host), and an entry authored on the broker node whose grant admits the fake on the host.
    func install(
        page: VaultConformancePage = .secureLogin, mode: VaultGrant.Mode = .standing,
        limits: VaultLimits = VaultLimits(), clock: (@Sendable () -> UInt64)? = nil,
        approvals: VaultApprovalPort? = nil
    ) async throws -> Setup {
        let keys = VaultExecutorKeys()
        let fake = VaultFakeExecutor(
            hostDeviceID: hostID, workspaceID: Self.workspace, page: page, keys: keys,
            clock: clock ?? { VaultFakeExecutor.wallClock() })
        let record = try await hostNode.registerVaultExecutor(fake)
        await brokerNode.setAllowsFakeVaultExecutorForTesting(true)
        await brokerNode.setVaultBrowsersForTesting(VaultFillPair.fakeBrowsers)
        // Before the broker is built: it reads the clock once, then.
        let brokerClock = self.brokerClock
        await brokerNode.setVaultMonotonicClockForTesting { brokerClock.nanoseconds }
        let hostID = self.hostID
        await brokerNode.setVaultFillHostResolver { workspace in workspace == VaultFillPair.workspace ? hostID : nil }
        let brokerFill = try await brokerNode.buildVaultBroker(approvals: approvals, operatorHandoff: nil)
        let entry = try await brokerFixture.author(grantHost: hostID, mode: mode, limits: limits)
        return Setup(broker: brokerFill, fake: fake, keys: keys, record: record, entry: entry)
    }

    /// The first event of `kind` published on the broker node's audit chain.
    func eventuallyAuditEvent(_ kind: VaultAuditKind) async -> VaultAuditEvent? {
        let broker = self.broker
        _ = await nodeTestEventually(timeout: .seconds(20)) {
            broker.vault.publishedPayloads.contains { VaultAuditEvent.decode(payload: $0)?.kind == kind }
        }
        return broker.vault.publishedPayloads.compactMap { VaultAuditEvent.decode(payload: $0) }
            .first { $0.kind == kind }
    }
}

extension VaultFillOutcome {
    var refusal: VaultFillRefusal? {
        if case .refused(let code, _) = self { return code }
        return nil
    }

    var isFilled: Bool {
        if case .filled = self { return true }
        return false
    }
}

/// B9's port in the test: every request waits until the test answers it, and is counted.
actor VaultFillApprovals {
    private var waiting: [CheckedContinuation<Decision, Never>] = []
    private var asked = 0

    var askedCount: Int { asked }

    func ask(_ request: ApprovalRequest) async -> Decision {
        asked += 1
        return await withCheckedContinuation { waiting.append($0) }
    }

    func answer(_ decision: Decision) {
        guard !waiting.isEmpty else { return }
        waiting.removeFirst().resume(returning: decision)
    }
}
#endif
