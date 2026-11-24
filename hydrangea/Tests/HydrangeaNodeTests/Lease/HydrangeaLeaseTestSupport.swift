import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaWorkspaces

@testable import HydrangeaNode

// The C5 P3 fake mesh: a grantor node behind its real server bridge adapter and a real `SyncHost`,
// a borrower `SyncClient` over an in-memory Noise + CBOR pipe, the real `LiveViewMux` between
// them, and a `FakeLeaseServing` standing in for P6's `WorkspaceLeaseServer`.

enum LeaseNodeFixtures {
    static let grantorID = "grantor-mac"
    static let borrowerID = "borrower-mac"
    static let session = SessionID(rawValue: "lease-chat")
    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    static func spec(_ workspaceClass: WorkspaceClass = .linuxVM) -> WorkspaceLeaseSpec {
        WorkspaceLeaseSpec(
            workspaceClass: workspaceClass, architectures: ["arm64"], logicalName: "session-vm")
    }

    static func offer(
        _ leaseID: UUID = UUID(), generation: UInt64? = 1,
        spec: WorkspaceLeaseSpec = spec()
    ) -> WorkspaceLeaseOffer {
        WorkspaceLeaseOffer(
            leaseID: leaseID, sessionID: session, ownerGeneration: generation, spec: spec)
    }

    static func exec(_ leaseID: UUID, _ execID: UUID = UUID()) -> LeaseExecRequest {
        LeaseExecRequest(leaseID: leaseID, execID: execID, argv: ["make"], workdir: "/work")
    }
}

/// A command the test drives: it writes lines, exits, and records stdin and signals.
final class FakeLeaseProcess: ProcessHandle, @unchecked Sendable {
    let exec: WorkspaceExec
    let hold: WorkspaceLease
    /// Byte-native (C5 §8.19): the process writes raw bytes (`writeRaw`) and takes raw stdin
    /// (`receivedBytes`); the line port is the adapter. Off: lines only, as before the port.
    let byteStreams: Bool
    private let lineOut: AsyncThrowingStream<Data, Error>
    private let lineErr: AsyncThrowingStream<Data, Error>
    private let rawOut: AsyncThrowingStream<Data, Error>
    private let rawErr: AsyncThrowingStream<Data, Error>
    private let outView: ProcessLineAdapter
    private let errView: ProcessLineAdapter
    private let stdout: AsyncThrowingStream<Data, Error>.Continuation
    private let stderr: AsyncThrowingStream<Data, Error>.Continuation
    private let rawStdout: AsyncThrowingStream<Data, Error>.Continuation
    private let rawStderr: AsyncThrowingStream<Data, Error>.Continuation
    private let lock = NSLock()
    private var code: Int32?
    private var waiters: [CheckedContinuation<Int32, Never>] = []
    private var stdinLines: [Data] = []
    private var stdinRaw = Data()
    private var stdinClosed = false
    private var signals: [Int32] = []

    init(exec: WorkspaceExec, hold: WorkspaceLease, byteStreams: Bool = false) {
        self.exec = exec
        self.hold = hold
        self.byteStreams = byteStreams
        (lineOut, stdout) = AsyncThrowingStream<Data, Error>.makeStream()
        (lineErr, stderr) = AsyncThrowingStream<Data, Error>.makeStream()
        (rawOut, rawStdout) = AsyncThrowingStream<Data, Error>.makeStream()
        (rawErr, rawStderr) = AsyncThrowingStream<Data, Error>.makeStream()
        outView = ProcessLineAdapter(rawOut)
        errView = ProcessLineAdapter(rawErr)
    }

    var stdoutLines: AsyncThrowingStream<Data, Error> { byteStreams ? outView.lines : lineOut }
    var stderrLines: AsyncThrowingStream<Data, Error> { byteStreams ? errView.lines : lineErr }
    var hasByteStreams: Bool { byteStreams }
    var stdoutBytes: AsyncThrowingStream<Data, Error> {
        byteStreams ? rawOut : lineOut.terminatingEachLine()
    }
    var stderrBytes: AsyncThrowingStream<Data, Error> {
        byteStreams ? rawErr : lineErr.terminatingEachLine()
    }

    var processID: Int32 { 4242 }
    var received: [Data] { lock.withLock { stdinLines } }
    /// Every byte written to stdin through the byte port, in order (byte-native only).
    var receivedBytes: Data { lock.withLock { stdinRaw } }
    var receivedEOF: Bool { lock.withLock { stdinClosed } }
    var receivedSignals: [Int32] { lock.withLock { signals } }
    var exitCode: Int32? { lock.withLock { code } }

    func write(_ line: String, stream: LeaseExecStream = .stdout) {
        (stream == .stderr ? stderr : stdout).yield(Data(line.utf8))
    }

    /// Raw output bytes (byte-native only).
    func writeRaw(_ data: Data, stream: LeaseExecStream = .stdout) {
        (stream == .stderr ? rawStderr : rawStdout).yield(data)
    }

    func finish(_ exitCode: Int32) {
        let waiting = lock.withLock { () -> [CheckedContinuation<Int32, Never>]? in
            guard code == nil else { return nil }
            code = exitCode
            defer { waiters = [] }
            return waiters
        }
        guard let waiting else { return }
        stdout.finish()
        stderr.finish()
        rawStdout.finish()
        rawStderr.finish()
        for waiter in waiting { waiter.resume(returning: exitCode) }
    }

    func writeLine(_ data: Data) throws {
        lock.withLock {
            stdinLines.append(data)
            stdinRaw.append(data)
            stdinRaw.append(0x0A)
        }
    }
    func writeBytes(_ data: Data) throws {
        guard byteStreams else { return try writeBytesAsLines(data) }
        lock.withLock { stdinRaw.append(data) }
    }
    private func writeBytesAsLines(_ data: Data) throws {
        var lines = ProcessLineStdin()
        try lines.write(data, to: self)
        try lines.finish(to: self)
    }
    func closeStdin() { lock.withLock { stdinClosed = true } }
    func sendSignal(_ sig: Int32) {
        lock.withLock { signals.append(sig) }
        if sig == SIGKILL || sig == SIGTERM { finish(128 + sig) }
    }

    func wait() async -> Int32 {
        await withCheckedContinuation { continuation in
            let done = lock.withLock { () -> Int32? in
                if let code { return code }
                waiters.append(continuation)
                return nil
            }
            if let done { continuation.resume(returning: done) }
        }
    }
}

/// The grantor host's serving port (P6's `WorkspaceLeaseServer` in production).
final class FakeLeaseServing: WorkspaceLeaseServing, @unchecked Sendable {
    private let lock = NSLock()
    private let classes: Set<WorkspaceClass>
    private var refusal: WorkspaceLeaseRefusalError?
    private var acquiredHolds: [WorkspaceLease] = []
    private var releasedHolds: [WorkspaceLease] = []
    private var started: [FakeLeaseProcess] = []
    private var adoptedHolds: [WorkspaceLease] = []

    /// Whether the commands it starts are byte-native (C5 §8.19); lines only otherwise.
    let byteStreams: Bool

    init(classes: Set<WorkspaceClass> = [.linuxVM, .sessionContainer], byteStreams: Bool = false) {
        self.classes = classes
        self.byteStreams = byteStreams
    }

    /// The prior holds the grantor asked this port to adopt (C5 P9), in order.
    var adopted: [WorkspaceLease] { lock.withLock { adoptedHolds } }

    var acquired: [WorkspaceLease] { lock.withLock { acquiredHolds } }
    var released: [WorkspaceLease] { lock.withLock { releasedHolds } }
    var processes: [FakeLeaseProcess] { lock.withLock { started } }
    func refuseNext(_ refusal: WorkspaceLeaseRefusalError) { lock.withLock { self.refusal = refusal } }

    var leasableClasses: Set<WorkspaceClass> { get async { classes } }

    func acquire(
        _ offer: WorkspaceLeaseOffer, adopting: WorkspaceLease?
    ) async throws -> (lease: WorkspaceLease, resolution: WorkspaceLeaseResolution) {
        if let refusal = lock.withLock({ () -> WorkspaceLeaseRefusalError? in
            defer { self.refusal = nil }
            return self.refusal
        }) { throw refusal }
        if let adopting { lock.withLock { adoptedHolds.append(adopting) } }
        // A provider mints its own lease id (§8.3): never the borrower's.
        let hold = WorkspaceLease(
            workspace: WorkspaceID(
                name: offer.spec.logicalName,
                workspaceClass: offer.spec.requestedClass ?? .linuxVM),
            physicalName: "vm-\(acquired.count + 1)", generation: 1, owner: offer.sessionID,
            ownerGeneration: offer.ownerGeneration, kind: .run, acquiredAt: LeaseNodeFixtures.t0)
        lock.withLock { acquiredHolds.append(hold) }
        return (hold, WorkspaceLeaseResolution(spec: .host, architecture: "arm64"))
    }

    func exec(_ exec: WorkspaceExec, in lease: WorkspaceLease) async throws -> any ProcessHandle {
        let process = FakeLeaseProcess(exec: exec, hold: lease, byteStreams: byteStreams)
        lock.withLock { started.append(process) }
        return process
    }

    func release(_ lease: WorkspaceLease) async { lock.withLock { releasedHolds.append(lease) } }

    private var preparedHolds: [WorkspaceLease] = []
    /// The holds the grantor asked to prepare (C5 P8), in order.
    var prepared: [WorkspaceLease] { lock.withLock { preparedHolds } }

    func prepare(_ lease: WorkspaceLease) async { lock.withLock { preparedHolds.append(lease) } }
}

/// Records every `openLiveView` the host side is asked for (to prove SDK views never reach it).
final class LeaseRecordingLiveViews: HydrangeaLiveViewDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var opened: [String] = []
    var namespaces: [String] { lock.withLock { opened } }

    func openLiveView(
        _ request: HydrangeaLiveViewRequest, sink: HydrangeaLiveViewSink
    ) async throws -> any HydrangeaLiveViewProducer {
        lock.withLock { opened.append(request.namespace) }
        throw LiveViewTerminated(reason: .unsupported)
    }
}

/// An in-memory frame pipe (the HydrangeaTestSupport `MemoryChannel`, which node tests do not
/// link).
final class LeaseTestChannel: FrameChannel, @unchecked Sendable {
    let peerDescription: String
    let transport: SyncTransportHint?
    private let stream: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private var peer: LeaseTestChannel?

    private init(name: String, transport: SyncTransportHint) {
        peerDescription = name
        self.transport = transport
        (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
    }

    func frames() -> AsyncStream<Data> { stream }
    func send(_ frame: Data) { peer?.continuation.yield(frame) }
    func close() {
        continuation.finish()
        peer?.continuation.finish()
    }

    static func pair(transport: SyncTransportHint = .lan) -> (client: LeaseTestChannel, server: LeaseTestChannel) {
        let client = LeaseTestChannel(name: "client", transport: transport)
        let server = LeaseTestChannel(name: "server", transport: transport)
        client.peer = server
        server.peer = client
        return (client, server)
    }
}

final class LeaseTestListener: SyncListener, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<any FrameChannel>.Continuation?

    func start() throws -> AsyncStream<any FrameChannel> {
        AsyncStream { continuation in lock.withLock { self.continuation = continuation } }
    }
    func push(_ channel: any FrameChannel) { lock.withLock { continuation }?.yield(channel) }
    func stop() { lock.withLock { continuation }?.finish() }
}

/// The client a borrower's lease views open on, swappable between connections; it records every
/// `resume` the borrower passed.
final class LeaseClientBox: @unchecked Sendable {
    private let lock = NSLock()
    private var current: SyncClient
    private var resumeLog: [LiveViewResume?] = []

    init(_ client: SyncClient) { current = client }

    func set(_ client: SyncClient) { lock.withLock { current = client } }
    var client: SyncClient { lock.withLock { current } }
    /// Every open so far: nil for the first, the resume point for each re-open.
    var resumes: [LiveViewResume?] { lock.withLock { resumeLog } }

    func open(resume: LiveViewResume?) async throws -> LiveView {
        let client = lock.withLock { () -> SyncClient in
            resumeLog.append(resume)
            return current
        }
        return try await client.openView(
            namespace: WorkspaceLeaseChannel.namespace, params: .object([
                "channelVersion": .number(Double(WorkspaceLeaseChannel.currentVersion)),
            ]), resume: resume)
    }
}

/// How each paired device connects again: its identity and the host's pinned key.
final class LeaseConnectionLedger: @unchecked Sendable {
    typealias Maker = @Sendable (LeaseTestChannel) -> SyncClient
    private let lock = NSLock()
    private var makers: [String: Maker] = [:]

    func remember(_ deviceID: String, _ maker: @escaping Maker) {
        lock.withLock { makers[deviceID] = maker }
    }
    func maker(for deviceID: String) -> Maker? { lock.withLock { makers[deviceID] } }
}

/// The convergence delegate's `standbyAssignmentsChanged`, which is also the lease re-stamp
/// callback: records the sessions the node asked the host to republish.
final class LeaseRestampRecorder: HydrangeaConvergenceHostDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [[SessionID]] = []
    var republished: [[SessionID]] { lock.withLock { calls } }

    func convergenceProjects() async -> [HydrangeaConvergenceProject] { [] }
    func standbyAssignmentsChanged(_ sessions: [SessionID]) async {
        lock.withLock { calls.append(sessions) }
    }
}

/// Scripted relay presence answers for the borrower's probe: the n-th probe gets the n-th result,
/// the last one repeating.
actor LeaseProbeScript {
    private var results: [HydrangeaRelayPresenceProbeResult]
    private(set) var grantors: [String] = []

    init(_ results: [HydrangeaRelayPresenceProbeResult]) { self.results = results }

    func answer(for grantor: String) -> HydrangeaRelayPresenceProbeResult {
        grantors.append(grantor)
        return results[min(grantors.count, results.count) - 1]
    }

    var count: Int { grantors.count }
    func replace(_ next: [HydrangeaRelayPresenceProbeResult]) { results = next }
}

extension HydrangeaNode {
    /// The grantor service, as the SDK routing builds it.
    func leaseGrantorForTesting() -> HydrangeaLeaseGrantor? { workspaceLeaseGrantor() }

    /// Stand in the lane service the node would build, so the grantor's lane closures reach a
    /// service the test drives on its virtual clock.
    func installLaneServiceForTesting(_ service: HydrangeaNodeLanes?) { laneService = service }
}

/// A grantor node served over a real `SyncHost`, and borrower connections into it.
struct LeaseTestMesh {
    let clock: HydrangeaDrillVirtualClock
    let serving: FakeLeaseServing
    let node: HydrangeaNode
    let adapter: HydrangeaServerBridgeAdapter
    let host: SyncHost
    let listener: LeaseTestListener
    let hostLiveViews: LeaseRecordingLiveViews
    /// The host's pin store; `connect` seeds each borrower's pin here (T3-7, owner decision u).
    let pairedStore: InMemoryPairedDeviceStore
    let ledger = LeaseConnectionLedger()

    /// `leaseServing` and `serving` decide the node's lease role; `hostLiveViews` makes the host
    /// side serve live views of its own, so a non-SDK namespace reaches it.
    static func make(
        leaseServing: Set<WorkspaceClass> = [.linuxVM, .sessionContainer],
        serving: FakeLeaseServing? = FakeLeaseServing(), hostServesLiveViews: Bool = true,
        convergence: (any HydrangeaConvergenceHostDelegate)? = nil,
        presenceProbe: (@Sendable (String) async -> HydrangeaRelayPresenceProbeResult)? = nil,
        runServing: (any WorkspaceLeaseServing)? = nil
    ) async throws -> LeaseTestMesh {
        let clock = HydrangeaDrillVirtualClock(start: LeaseNodeFixtures.t0)
        let host = NodeTestHostDelegate()
        let liveViews = LeaseRecordingLiveViews()
        var dependencies = HydrangeaNodeServerDependencies.live(
            hostObservation: host, hostControl: nil)
        dependencies.clock = clock.nodeClock
        let owner = HydrangeaOwnerDeviceIDProvider()
        owner.install(LeaseNodeFixtures.grantorID)
        dependencies.ownerDeviceIDProvider = owner
        var delegates = HydrangeaNode.Delegates(
            hostObservation: host, durability: NodeTestEmptyDurabilityDataSource(), dispatch: nil)
        delegates.workspaceLeases = runServing ?? serving
        delegates.convergence = convergence
        delegates.leasePresenceProbe = presenceProbe
        var config = HydrangeaNode.Configuration(
            hostName: "Lease Grantor", selfKind: .mac,
            transports: TransportSelection(enabled: [], directPathEnabled: false),
            inboundPairingPolicy: .requireApproval,
            durabilityStoreRoot: FileManager.default.temporaryDirectory
                .appendingPathComponent("hydrangea-lease-tests-\(UUID().uuidString)"),
            profile: .headless)
        config.leaseServing = leaseServing
        let node = HydrangeaNode(
            uncheckedForTesting: config, delegates: delegates, serverDependencies: dependencies)
        let adapter = HydrangeaServerBridgeAdapter(
            node: node, generationID: 1,
            hostBridge: HydrangeaHostDelegateBridge(observation: host, control: nil),
            transferPayloadsAvailable: false, liveViews: hostServesLiveViews ? liveViews : nil)
        let pairedStore = InMemoryPairedDeviceStore()
        let syncHost = SyncHost(identity: DeviceIdentity(), bridge: adapter, store: pairedStore)
        let listener = LeaseTestListener()
        try await syncHost.start(listener: listener)
        return LeaseTestMesh(
            clock: clock, serving: serving ?? FakeLeaseServing(), node: node, adapter: adapter,
            host: syncHost, listener: listener, hostLiveViews: liveViews, pairedStore: pairedStore)
    }

    /// Pin and connect a client; its `openView` reaches the adapter's routing.
    ///
    /// T3-7 (owner decision u): a first pairing of any declared kind, a kind-less `Hello` (read as
    /// `iphone`) included, now waits for the bridge's answer, and this fixture's node is never
    /// started, so `requestInboundPairing` declines it. These tests are about leases, not pairing,
    /// so the borrower's member pin is seeded in the host's store and it connects in reconnect
    /// mode, as a paired device would.
    func connect(
        deviceID: String = LeaseNodeFixtures.borrowerID, scope: DeviceScope = .control,
        transport: SyncTransportHint = .lan
    ) async throws -> SyncClient {
        let payload = await host.beginPairing()
        let (clientEnd, serverEnd) = LeaseTestChannel.pair(transport: transport)
        let identity = DeviceIdentity()
        await pairedStore.upsert(PairedDevice(
            deviceID: deviceID, label: "Device \(deviceID)",
            staticPublicKey: identity.staticPublicKey, scope: scope, pairedAt: Date(),
            kind: .iphone))
        listener.push(serverEnd)
        let hostStaticKey = payload.hostStaticKey
        let make: LeaseConnectionLedger.Maker = { channel in
            SyncClient(
                channel: channel, identity: identity, hostStaticKey: hostStaticKey,
                mode: .reconnect, deviceID: deviceID, deviceLabel: "Device \(deviceID)",
                scopeClaim: scope, clientCaps: WireClientCapabilities(canReceiveLiveViews: true))
        }
        ledger.remember(deviceID, make)
        return try await ready(make(clientEnd))
    }

    /// A paired device connecting again (a new connection, the same identity), as after a drop.
    func reconnect(deviceID: String = LeaseNodeFixtures.borrowerID) async throws -> SyncClient {
        guard let make = ledger.maker(for: deviceID) else {
            throw LeaseTestFailure("\(deviceID) never paired")
        }
        let (clientEnd, serverEnd) = LeaseTestChannel.pair()
        listener.push(serverEnd)
        return try await ready(make(clientEnd))
    }

    private func ready(_ client: SyncClient) async throws -> SyncClient {
        let events = await client.start()
        let ready = Task {
            for await event in events { if case .ready = event { return true } }
            return false
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(10))
            ready.cancel()
        }
        defer { timeout.cancel() }
        guard await ready.value else { throw LeaseTestFailure("client never became ready") }
        return client
    }

    /// A borrower client whose channel to the grantor is a view on `client`.
    func borrower(
        over client: SyncClient, probe: @escaping HydrangeaLeaseBorrower.Probe = HydrangeaLeaseBorrower.noProbe,
        configuration: WorkspaceLeaseConfiguration = .default,
        stamps: HydrangeaLeaseGrantorStamps = HydrangeaLeaseGrantorStamps(),
        traceIngest: @escaping HydrangeaLeaseBorrower.TraceIngest = HydrangeaLeaseBorrower.noTrace
    ) -> HydrangeaLeaseBorrower {
        borrower(
            via: LeaseClientBox(client), probe: probe, configuration: configuration, stamps: stamps,
            traceIngest: traceIngest)
    }

    /// A borrower whose channel opens on whichever client `box` holds, so a test can drop the
    /// connection and re-open the lease view on a new one.
    func borrower(
        via box: LeaseClientBox, probe: @escaping HydrangeaLeaseBorrower.Probe = HydrangeaLeaseBorrower.noProbe,
        configuration: WorkspaceLeaseConfiguration = .default,
        stamps: HydrangeaLeaseGrantorStamps = HydrangeaLeaseGrantorStamps(),
        parkedPaths: @escaping HydrangeaLeaseBorrower.ParkedPaths = { _, _, _ in [] },
        traceIngest: @escaping HydrangeaLeaseBorrower.TraceIngest = HydrangeaLeaseBorrower.noTrace
    ) -> HydrangeaLeaseBorrower {
        HydrangeaLeaseBorrower(
            deviceID: LeaseNodeFixtures.borrowerID,
            opener: { _, resume in try await box.open(resume: resume) },
            clock: clock.nodeClock, configuration: configuration, stamps: stamps, probe: probe,
            parkedPaths: parkedPaths, traceIngest: traceIngest)
    }

    func grantor() async throws -> HydrangeaLeaseGrantor {
        guard let grantor = await node.leaseGrantorForTesting() else {
            throw LeaseTestFailure("no grantor")
        }
        return grantor
    }

    /// Advance virtual time once `armed` lease timers are sleeping on it, so none computes its
    /// deadline from a clock that already moved past it.
    func advance(by seconds: Int, armed: Int) async {
        _ = await leaseEventually { clock.pendingSleepers >= armed }
        try? await Task.sleep(for: .milliseconds(20))
        clock.advance(by: .seconds(seconds))
    }

    func stop() async {
        await node.stopWorkspaceLeases()
        await host.stop()
    }
}

struct LeaseTestFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Poll `condition` on real time (the mux and the tasks are real; only the lease timers are
/// virtual) until it holds or `timeout` passes.
func leaseEventually(
    timeout: Duration = .seconds(10), _ condition: @Sendable () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

/// Read a process handle's lines until both streams end.
func leaseCollect(_ handle: any ProcessHandle) async -> (stdout: [String], stderr: [String]) {
    async let out: [String] = {
        var lines: [String] = []
        do { for try await line in handle.stdoutLines { lines.append(String(decoding: line, as: UTF8.self)) } } catch {}
        return lines
    }()
    async let err: [String] = {
        var lines: [String] = []
        do { for try await line in handle.stderrLines { lines.append(String(decoding: line, as: UTF8.self)) } } catch {}
        return lines
    }()
    return await (out, err)
}
