import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaVault
import HydrangeaVaultExecutorConformance

@testable import HydrangeaMesh
@testable import HydrangeaNode

/// Credential vault plan §6.2.5 P6, §6.2.7: the node's half of the fill broker, on both platforms. A started node with
/// the vault on (the routing suite's `VaultNodeEndpoint`, an idle listener) serves the fill view through the production
/// path a connection uses: a `LiveViewMux` whose opener is the node's real `HydrangeaServerBridgeAdapter`, exactly as
/// `ConnectionHandler` wires it. The executor is the fake of the conformance target, registered through
/// `registerVaultExecutor`, so a record is signed by the node's identity and a fill goes through the registry.
///
/// Secrets never appear: every test that touches a secret uses the sentinels below, and no test prints, logs or names a
/// secret. A failed check names a count or a line, never a value.
@Suite("Vault fill: the node's registry, bit and fill view", .serialized)
struct HydrangeaNodeVaultFillTests {
    // MARK: The bit

    // MARK: Admission (table V)

    @Test("Through the production routing: served to a member at control; forbidden to a guest and below control; each logged")
    func admissionThroughTheRouter() async throws {
        let fixture = try await VaultFillFixture.start()
        let pins = try await fixture.pins()
        let adapter = try await fixture.adapter()
        let member8 = String(pins.memberControl.deviceID.prefix(8))

        let member = VaultFillMuxSession(adapter: adapter, pin: pins.memberControl)
        member.open()
        #expect(await fixture.eventuallyLogs("vault fill view: opened by \(member8)"))
        #expect(await member.closeReason() == nil)
        member.shutdown()

        let guest = VaultFillMuxSession(adapter: adapter, pin: pins.guestControl)
        guest.open()
        #expect(await guest.eventuallyClosed() == .forbidden)
        #expect(await fixture.eventuallyLogs(
            "mesh: guest \(pins.guestControl.deviceID.prefix(8)) refused view \(VaultFillChannel.namespace): "
                + "no live view is served to guests on this build"))
        guest.shutdown()

        let below = VaultFillMuxSession(adapter: adapter, pin: pins.memberApprove)
        below.open()
        #expect(await below.eventuallyClosed() == .forbidden)
        below.shutdown()

        // A member whose connection did not advertise the vault bit: refused by the view's own rule, with its line.
        await fixture.node.setVaultFillOpenerHoldsEntriesForTesting { _ in false }
        let noBit = VaultFillMuxSession(adapter: adapter, pin: pins.memberControl)
        noBit.open()
        #expect(await noBit.eventuallyClosed() == .forbidden)
        #expect(await fixture.eventuallyLogs("vault fill view: refused \(member8) reason forbidden"))
        noBit.shutdown()

        // None of the refused three was ever served.
        let served = await fixture.endpoint.log().filter { $0.hasPrefix("vault fill view: opened by") }
        #expect(served.count == 1)
        await fixture.finish()

        // A node that does not host executors: `.unsupported`, with its line.
        let plain = try await VaultFillFixture.start(servesView: false)
        let plainPins = try await plain.pins()
        let unsupported = VaultFillMuxSession(adapter: try await plain.adapter(), pin: plainPins.memberControl)
        unsupported.open()
        #expect(await unsupported.eventuallyClosed() == .unsupported)
        #expect(await plain.eventuallyLogs(
            "vault fill view: refused \(plainPins.memberControl.deviceID.prefix(8)) reason unsupported"))
        unsupported.shutdown()
        await plain.finish()
    }

    /// The fill view makes a node advertise `canServeLiveViews` even with no live-view delegate and no leases (a daemon
    /// that hosts executors). Every other view kind must be refused as it is on a node that serves live views without a
    /// delegate: through `openSDKLiveView` for `org.hydrangea.*` (each producer's own refusal, `.unsupported` without its
    /// environment, `.error` for the retained-roots view without params) and, for any other namespace, through
    /// `HydrangeaServerBridgeAdapter.openLiveView` to the host bridge, whose default (and the delegate bridge's, with no
    /// `HydrangeaLiveViewDelegate`) throws `.unsupported`. A guest is refused first by `GuestServingPolicy.admitsLiveView`.
    @Test("A node that serves live views only for the fill view refuses every other view kind exactly as before")
    func otherViewKindsStayRefused() async throws {
        let namespaces = [
            WorkspaceLeaseChannel.namespace, HydrangeaRetentionRootsChannel.namespace,
            SharedProjectSettingsChannel.namespace, SharedPreferencesChannel.namespace,
            "org.hydrangea.not-a-view", "com.example.app.view",
        ]
        let expectedForMember: [LiveViewCloseReason?] =
            [.unsupported, .error, .unsupported, .unsupported, .unsupported, .unsupported]
        for vaultOn in [true, false] {
            let fixture = try await VaultFillFixture.start(vaultOn: vaultOn)
            let adapter = try await fixture.adapter()
            // With the vault on this node serves live views for the fill view alone; with it off, it serves none.
            #expect(await adapter.capabilities.canServeLiveViews == vaultOn)
            let pins = try await fixture.pins()
            for (pin, expected) in [
                (pins.memberControl, expectedForMember),
                (pins.guestControl, [LiveViewCloseReason?](repeating: .forbidden, count: namespaces.count)),
            ] {
                var reasons: [LiveViewCloseReason?] = []
                for namespace in namespaces {
                    let session = VaultFillMuxSession(adapter: adapter, pin: pin)
                    session.open(namespace: namespace)
                    reasons.append(await session.eventuallyClosed())
                    session.shutdown()
                }
                #expect(reasons == expected, "vault \(vaultOn ? "on" : "off")")
            }
            // Nothing was served to anybody.
            let served = await fixture.endpoint.log().filter { $0.hasPrefix("vault fill view: opened by") }
            #expect(served.isEmpty)
            await fixture.finish()
        }
    }

    // MARK: Malformed and oversized messages

    // MARK: listExecutors

    // MARK: A fill through the registry

    @Test("A fill is routed to a local executor through the registry and refused for a workspace outside the session")
    func fillRoutedToALocalExecutor() async throws {
        let fixture = try await VaultFillFixture.start()
        let selfID = fixture.selfID
        let fake = VaultFakeExecutor(hostDeviceID: selfID, workspaceID: VaultFillFixture.workspace)
        let record = try await fixture.node.registerVaultExecutor(fake)
        let resolved = VaultFillCounter()
        await fixture.node.setVaultFillHostResolver { _ in
            resolved.increment()
            return selfID
        }
        let broker = try await fixture.node.buildVaultBroker(approvals: nil, operatorHandoff: nil)
        // One broker per committed identity: the accessor returns it, and a second build is refused (N1).
        #expect(await fixture.node.vaultBroker() === broker)
        await #expect(throws: HydrangeaVaultFillError.brokerExists) {
            _ = try await fixture.node.buildVaultBroker(approvals: nil, operatorHandoff: nil)
        }
        #expect(await fixture.node.vaultBroker() === broker)

        let entry = try await fixture.author(grantHost: selfID)
        let session = fixture.session(workspaces: [VaultFillFixture.workspace])
        let handle = try #require(await broker.list(origin: nil, in: session).first?.handle)

        // A target in a workspace outside the session: refused first, a misfill, and nothing was asked of the resolver
        // or the executor.
        let before = resolved.count
        let outside = await broker.fill(
            handle: handle, target: VaultFillTarget(workspaceID: "workspace-not-mine", ref: nil),
            fields: [.password], submit: false, in: session)
        guard case .refused(let refusal, _) = outside else {
            Issue.record("a fill outside the session was not refused")
            return
        }
        #expect(refusal == .workspaceNotAllowed)
        #expect(resolved.count == before)
        #expect(await fake.fieldsSetCount() == 0)

        // The session's own workspace: filled, through the registry, into the executor's page.
        let target = VaultFillTarget(workspaceID: VaultFillFixture.workspace, ref: nil)
        let filled = await broker.fill(
            handle: handle, target: target, fields: [.password], submit: false, in: session)
        guard case .filled(let fields, _) = filled else {
            Issue.record("a fill in the session's workspace was not filled")
            return
        }
        #expect(fields == [.password])
        #expect(await fake.holds(VaultFillSentinel.password, in: .password))
        #expect(await fake.fieldsSetCount() == 1)
        #expect(resolved.count > before)

        // The golden lines of the broker and the registry, with their 8-character prefixes.
        let id8 = String(entry.id.uuidString.lowercased().prefix(8))
        let sess8 = String(session.sessionID.prefix(8))
        let exec8 = String(record.executorID.prefix(8))
        let log = await fixture.endpoint.log()
        #expect(log.contains("vault: refused entry \(id8) session \(sess8) reason workspaceNotAllowed"))
        #expect(log.contains {
            $0.hasPrefix("vault: filled entry \(id8) session \(sess8) executor \(exec8) fields password")
        })

        // Nothing secret in any log line, or in what the outcome and the record print.
        #expect(VaultFillSentinel.leakCount(in: log) == 0, "a log line carried a sentinel")
        #expect(VaultFillSentinel.leakCount(in: [String(describing: filled), String(describing: outside)]) == 0)
        #expect(VaultFillSentinel.leakCount(in: [String(describing: record), String(describing: fake)]) == 0)
        var dumped = ""
        dump(record, to: &dumped)
        dump(fake, to: &dumped)
        #expect(VaultFillSentinel.leakCount(in: [dumped]) == 0)
        await fixture.finish()
    }

    // MARK: N1: the broker's ports are never kept silently

    // MARK: N2: the host records who asked

    // MARK: N3: what an admitted caller cannot do

    // MARK: N4: the attestation bound, asserted without racing real time

}

// MARK: - Shared with the two-node suite

/// A recognisable fake secret, a username and a label. Nothing may carry one outside the entry's own record, the
/// executor's page and the sealed box.
enum VaultFillSentinel {
    static let password = "SENTINEL-PASSWORD-7f3a"
    static let username = "sentinel-user-7f3a@example.com"
    static let label = "SENTINEL-LABEL-7f3a"

    /// The three values in the forms a careless writer could leave behind: as they are, in hex, and in base64.
    static var needles: [String] {
        [password, username, label].flatMap { value -> [String] in
            let bytes = Data(value.utf8)
            return [value, bytes.map { String(format: "%02x", $0) }.joined(), bytes.base64EncodedString()]
        }
    }

    /// How many of `texts` carry a sentinel in any form. A count, never the text, so a failure shows no value.
    static func leakCount(in texts: [String]) -> Int {
        let needles = needles
        return texts.filter { text in needles.contains { text.contains($0) } }.count
    }

    /// How many of `blobs` carry a sentinel's bytes, as they are or as their hex or base64 text.
    static func leakCount(inBytes blobs: [Data]) -> Int {
        let needles = needles.map { Data($0.utf8) }
        return blobs.filter { blob in needles.contains { blob.range(of: $0) != nil } }.count
    }
}

/// A started node with the vault on and an idle listener, with the pins the admission rows need.
struct VaultFillFixture: Sendable {
    static let workspace = "workspace-fake"

    let endpoint: VaultNodeEndpoint
    let node: HydrangeaNode

    var selfID: String { endpoint.identity.hostID }

    struct Pins: Sendable {
        let memberControl: PairedDevice
        let memberApprove: PairedDevice
        let guestControl: PairedDevice
    }

    static func start(
        kind: PeerKind = .mac, vaultOn: Bool = true, servesView: Bool = true, openerHoldsEntries: Bool = true,
        allowsFake: Bool = true
    ) async throws -> VaultFillFixture {
        let endpoint = VaultNodeEndpoint(name: "Fill Mac", kind: kind, listener: .idle)
        let node = endpoint.makeNode()
        if !vaultOn { await node.setAdvertisesCanHoldVaultEntriesForTesting(false) }
        await node.setServesVaultFillViewForTesting(servesView)
        await node.setAllowsFakeVaultExecutorForTesting(allowsFake)
        if allowsFake {
            // B6 (Q22): the fake's page is in a browser production does not allow; the broker's harness adds it the same way.
            await node.setVaultBrowsersForTesting(
                VaultBrowserAllowlist.production.adding(
                    .macOS(bundleID: "com.example.fakebrowser", teamID: "FAKETEAM01")))
        }
        await node.setVaultFillOpenerHoldsEntriesForTesting { _ in openerHoldsEntries }
        await node.start()
        let ready = await nodeTestEventually(timeout: .seconds(10)) {
            let hasServer = await node.currentCommittedServer() != nil
            let hasClient = await node.currentCommittedClient() != nil
            return hasServer && hasClient
        }
        #expect(ready, "the node did not commit a server and a client")
        return VaultFillFixture(endpoint: endpoint, node: node)
    }

    func finish() async {
        await node.stop()
        endpoint.removePersistenceRoot()
    }

    func adapter() async throws -> HydrangeaServerBridgeAdapter {
        let server = try #require(await node.currentCommittedServer())
        return server.bridge
    }

    /// Pins a member at control, a member below it and a guest at control in the committed store.
    func pins() async throws -> Pins {
        let server = try #require(await node.currentCommittedServer())
        let pins = Pins(
            memberControl: VaultNodeEndpoint.memberPin(DeviceIdentity(), kind: .mac, scope: .control),
            memberApprove: VaultNodeEndpoint.memberPin(DeviceIdentity(), kind: .iphone, scope: .approve),
            guestControl: Self.guestPin(id: "guestpin-0000-fill", scope: .control))
        for pin in [pins.memberControl, pins.memberApprove, pins.guestControl] { await server.store.upsert(pin) }
        return pins
    }

    static func guestPin(id: String, scope: DeviceScope) -> PairedDevice {
        PairedDevice(
            deviceID: id, label: id, staticPublicKey: Data(repeating: 9, count: 32), scope: scope,
            pairedAt: Date(timeIntervalSince1970: 1_704_164_645), kind: .headless, capabilities: .hostAndAgents,
            trust: .guest)
    }

    func peer(_ pin: PairedDevice) -> SyncAppMessagePeer {
        SyncAppMessagePeer(deviceID: pin.deviceID, deviceName: pin.label, grantedScope: pin.scope)
    }

    func eventuallyLogs(_ line: String) async -> Bool {
        let endpoint = self.endpoint
        return await nodeTestEventually(timeout: .seconds(10)) { await endpoint.log().contains(line) }
    }

    /// Authors an entry on this node (active here, delivered here) whose grant admits the fake executor on `grantHost`.
    @discardableResult
    func author(
        grantHost: String, mode: VaultGrant.Mode = .standing, limits: VaultLimits = VaultLimits()
    ) async throws -> VaultEntry {
        let authoring = try #require(await node.vaultAuthoring())
        let replicator = try #require(await node.vaultReplicator())
        let entry = try authoring.create(VaultFillEntries.draft(
            selfID: selfID, grantHost: grantHost, mode: mode, limits: limits))
        try await replicator.commitAuthored(entry)
        return entry
    }

    func session(workspaces: Set<String>, id: String = UUID().uuidString.lowercased()) -> VaultSessionContext {
        VaultSessionContext(
            sessionID: id, requesterDeviceID: selfID, product: nil, leaseToken: "lease-" + id,
            workspaceIDs: workspaces)
    }
}

enum VaultFillEntries {
    /// An unsigned draft whose sentinel secret fills into the fake executor (class `hydrangea.fake`, tier B) hosted by
    /// `grantHost`, on https://login.example.com (the fake's default page).
    static func draft(
        selfID: String, grantHost: String, mode: VaultGrant.Mode, limits: VaultLimits, id: UUID = UUID()
    ) -> VaultEntry {
        VaultEntry(
            id: id,
            clock: VaultEntryClock(ms: 0, deviceID: "draft"),
            lineage: Date(timeIntervalSince1970: 0),
            label: VaultFillSentinel.label,
            kind: .webLogin,
            username: VaultFillSentinel.username,
            secret: .password(VaultFillSentinel.password),
            bindings: [.web(VaultWebBinding(host: "login.example.com"))],
            delivery: [VaultDelivery(deviceID: selfID)],
            grant: VaultGrant(mode: mode, devices: [grantHost], executors: [VaultExecutorRegistry.fakeClass], minTier: .B),
            limits: limits,
            // Renewed by another member device: a lease only the broker's own device renewed is `grantLeaseExpired`
            // (V1's evaluator, step 3; §3.3: the requesting broker never renews its own grant).
            grantLease: VaultGrantLease(
                expiresAt: Date().addingTimeInterval(7 * 86_400), renewedBy: "lease-renewer-fill-mac"))
    }
}

final class VaultFillCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

/// A clock the test moves: it stands still until `advance`, so a rule about elapsed time is asserted by moving the clock
/// by the amount in question, never by waiting. `nanoseconds` stands for the broker's monotonic clock (B5's age) and
/// `date` for a wall clock (the log windows).
final class VaultFillTestClock: @unchecked Sendable {
    private static let base: UInt64 = 10_000_000_000
    private let lock = NSLock()
    private let origin = Date()
    private var elapsedNanoseconds: UInt64 = 0

    var date: Date { lock.withLock { origin.addingTimeInterval(Double(elapsedNanoseconds) / 1_000_000_000) } }
    var nanoseconds: UInt64 { lock.withLock { Self.base + elapsedNanoseconds } }

    func advance(milliseconds: Int) {
        lock.withLock { elapsedNanoseconds += UInt64(max(0, milliseconds)) * 1_000_000 }
    }
}

/// One view on a node, opened through a `LiveViewMux` whose opener is the node's real server adapter, as a connection
/// opens it. Inputs are `VaultFillInput` messages (or raw bytes), and answers are the `re`-tagged event frames the view
/// emits.
final class VaultFillMuxSession: @unchecked Sendable {
    private let mux: LiveViewMux
    private let replies: VaultFillReplies
    private let viewID = "view-" + UUID().uuidString.prefix(8).lowercased()
    private let lock = NSLock()
    private var inputSeq: UInt64 = 0

    init(adapter: HydrangeaServerBridgeAdapter, pin: PairedDevice) {
        let replies = VaultFillReplies()
        self.replies = replies
        self.mux = LiveViewMux(
            peer: SyncAppMessagePeer(deviceID: pin.deviceID, deviceName: pin.label, grantedScope: pin.scope),
            transport: { nil },
            opener: { request, sink in try await adapter.openLiveView(request, sink: sink) },
            send: { message in await replies.record(message) })
    }

    func open(namespace: String = VaultFillChannel.namespace) {
        mux.open(LiveViewOpen(viewID: viewID, namespace: namespace))
    }

    @discardableResult
    func send(_ input: VaultFillInput) throws -> UInt64 {
        sendRaw(try input.encodedMessage())
    }

    /// An input whose bytes are whatever the test says (nil: no blob at all).
    @discardableResult
    func sendRaw(_ blob: Data?) -> UInt64 {
        let seq = lock.withLock { () -> UInt64 in
            inputSeq += 1
            return inputSeq
        }
        mux.input(LiveViewInput(viewID: viewID, inputSeq: seq, body: .null, blob: blob))
        return seq
    }

    func closeReason() async -> LiveViewCloseReason? {
        await replies.closeReason(viewID)
    }

    /// The close reason, once the view has closed; nil when it stayed open for ten seconds.
    func eventuallyClosed() async -> LiveViewCloseReason? {
        let replies = self.replies
        let viewID = self.viewID
        _ = await nodeTestEventually(timeout: .seconds(10)) { await replies.closeReason(viewID) != nil }
        return await replies.closeReason(viewID)
    }

    /// The answer to input `seq`, or nil when none came in ten seconds.
    func eventuallyAnswer(_ seq: UInt64) async -> VaultFillOutput? {
        let replies = self.replies
        let viewID = self.viewID
        _ = await nodeTestEventually(timeout: .seconds(10)) { await replies.output(re: seq, viewID: viewID) != nil }
        return await replies.output(re: seq, viewID: viewID)
    }

    func shutdown() { mux.shutdown() }
}

actor VaultFillReplies {
    private var messages: [HostMsg] = []

    func record(_ message: HostMsg) { messages.append(message) }

    func closeReason(_ viewID: String) -> LiveViewCloseReason? {
        for message in messages {
            if case .viewClosed(let closed) = message, closed.viewID == viewID { return closed.reason }
        }
        return nil
    }

    func output(re seq: UInt64, viewID: String) -> VaultFillOutput? {
        for message in messages {
            guard case .viewFrames(let batch) = message else { continue }
            for frame in batch.frames where frame.viewID == viewID {
                guard case .object(let body) = frame.body, case .number(let number)? = body["re"],
                      UInt64(number) == seq, let blob = frame.blob
                else { continue }
                return VaultFillOutput.decode(message: blob)
            }
        }
        return nil
    }
}
