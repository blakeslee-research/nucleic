import Foundation
import HydrangeaProtocol
import HydrangeaTailnet
import HydrangeaMesh

private struct HydrangeaTransportUnavailable: LocalizedError {
    let errorDescription: String?
}

struct HydrangeaLANListenerCandidate: Sendable {
    let listener: any SyncListener
    let assignedPort: @Sendable () -> UInt16?
    let localHost: @Sendable () -> String?
    let injectedCandidates: (@Sendable (UInt16) -> [WireLANEndpoint])?

    init(
        listener: any SyncListener,
        assignedPort: @escaping @Sendable () -> UInt16?,
        localHost: @escaping @Sendable () -> String?,
        injectedCandidates: (@Sendable (UInt16) -> [WireLANEndpoint])? = nil
    ) {
        self.listener = listener
        self.assignedPort = assignedPort
        self.localHost = localHost
        self.injectedCandidates = injectedCandidates
    }
}

struct HydrangeaTailnetListenerCandidate: Sendable {
    let listener: any SyncListener
    let port: UInt16
}

public struct HydrangeaTailnetFactory: Sendable {
    struct Status: Sendable {
        let state: HydrangeaTransportState
        let message: String?
        let loginURL: URL?
    }

    var statusStream: @Sendable () async -> AsyncStream<Status>
    var makeListener: @Sendable (String) async throws -> HydrangeaTailnetListenerCandidate
    var addresses: @Sendable () async -> (ip4: String?, ip6: String?)?
    var stop: @Sendable () async -> Void

    public static let live = HydrangeaTailnetFactory(
        statusStream: {
            let upstream = await TailnetNode.shared.statusStream()
            return AsyncStream { continuation in
                let task = Task {
                    for await status in upstream {
                        let mapped: Status
                        switch status {
                        case .stopped:
                            mapped = Status(state: .unavailable, message: "Off", loginURL: nil)
                        case .starting:
                            mapped = Status(state: .starting, message: "Starting…", loginURL: nil)
                        case .needsLogin(let value):
                            mapped = Status(
                                state: .starting,
                                message: "Waiting for browser login…",
                                loginURL: URL(string: value))
                        case .running(let ip4, let ip6):
                            mapped = Status(
                                state: .active,
                                message: "Connected · \(ip4 ?? ip6 ?? "no address")",
                                loginURL: nil)
                        case .failed(let message):
                            mapped = Status(state: .unavailable, message: message, loginURL: nil)
                        }
                        continuation.yield(mapped)
                    }
                    continuation.finish()
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        },
        makeListener: { hostName in
            guard TailnetSupport.isBuiltIn else { throw TailnetError.notBuiltIn }
            try await TailnetNode.shared.ensureRunning(
                config: SyncTransportSetting.nodeConfig(hostName: hostName))
            let listener = try await TailnetNode.shared.makeListener(
                port: SyncTransportSetting.tailnetPort)
            return HydrangeaTailnetListenerCandidate(
                listener: listener, port: listener.port)
        },
        addresses: { await TailnetNode.shared.addresses },
        stop: { await TailnetNode.shared.stop() })
}

struct HydrangeaRelayCandidate: Sendable {
    let access: RelayAccess
    let listener: RelayListener
    let initialFailure: String?
    let mintMembership: @Sendable (String) async throws -> WireRelayMembership
    let mintPairingMembership: @Sendable (String) async throws -> WireRelayMembership

    init(
        access: RelayAccess,
        listener: RelayListener,
        initialFailure: String?,
        mintMembership: (@Sendable (String) async throws -> WireRelayMembership)? = nil,
        mintPairingMembership: (@Sendable (String) async throws -> WireRelayMembership)? = nil
    ) {
        self.access = access
        self.listener = listener
        self.initialFailure = initialFailure
        self.mintMembership = mintMembership ?? { deviceID in
            try await access.mintMembership(deviceID: deviceID)
        }
        if let mintPairingMembership {
            self.mintPairingMembership = mintPairingMembership
        } else if let mintMembership {
            // Existing test seams that replace minting continue to cover pairing without making
            // a network call; production passes neither closure and therefore sends `purpose=pair`.
            self.mintPairingMembership = mintMembership
        } else {
            self.mintPairingMembership = { deviceID in
                try await access.mintMembership(deviceID: deviceID, purpose: .pair)
            }
        }
    }
}

public struct HydrangeaRelayFactory: Sendable {
    var makeRelay: @Sendable (
        DeviceIdentity,
        URL?,
        @escaping @Sendable (String?) -> Void
    ) async -> HydrangeaRelayCandidate

    public static func live(secretStore: any VerifiedSecretStore) -> HydrangeaRelayFactory {
        HydrangeaRelayFactory { identity, baseURL, statusChanged in
        let access = RelayAccess(
            identity: identity, baseURL: baseURL, secretStore: secretStore)
        let hostDeviceID = identity.hostID
        let listener = RelayListener(dial: {
            let membership = try await access.mintMembership(
                deviceID: hostDeviceID, role: "host")
            let base = RelayAPI.baseURL(membership.url)
            let token = try await RelayAPI.connectionToken(
                base: base, membershipToken: membership.token)
            return try await RelayWebSocket.connect(
                url: RelayAPI.webSocketURL(base: base, connectionToken: token))
        })
        listener.statusChanged = statusChanged
        do {
            try await listener.connect()
            return HydrangeaRelayCandidate(
                access: access, listener: listener, initialFailure: nil)
        } catch {
            return HydrangeaRelayCandidate(
                access: access,
                listener: listener,
                initialFailure: "Relay: \(error.localizedDescription) Retrying…")
        }
        }
    }
}

/// Where the LAN listener remembers the port it last bound, so a restart prefers it. The app keeps
/// it in the user defaults; a rooted node (a daemon) keeps it in a file below its state directory
/// (`HydrangeaPersistenceRuntime.lanPortStore(root:)`).
public struct HydrangeaLANPortStore: Sendable {
    public var load: @Sendable () -> UInt16?
    public var save: @Sendable (UInt16) -> Void

    public init(
        load: @escaping @Sendable () -> UInt16?, save: @escaping @Sendable (UInt16) -> Void
    ) {
        self.load = load
        self.save = save
    }

    /// `UserDefaults.standard["nucleic.sync.lanPort"]`: the app's store, unchanged.
    public static let userDefaults = HydrangeaLANPortStore(
        load: {
            let raw = UserDefaults.standard.integer(forKey: "nucleic.sync.lanPort")
            return (raw > 0 && raw <= 65_535) ? UInt16(raw) : nil
        },
        save: { UserDefaults.standard.set(Int($0), forKey: "nucleic.sync.lanPort") })
}

public struct HydrangeaListenerFactory: Sendable {
    var makeLANListener: @Sendable (DeviceIdentity) throws -> HydrangeaLANListenerCandidate
    var makeComposite: @Sendable (
        [any SyncListener],
        @escaping CompositeSyncListener.ChildStartFailureHandler
    ) -> any SyncListener
    /// The LAN listener for a selection that carries a `LANListenerConfiguration`. Nil (every
    /// injected test factory) falls back to `makeLANListener`, so a configured selection never
    /// bypasses an injected listener.
    var makeConfiguredLANListener: (@Sendable (
        DeviceIdentity, LANListenerConfiguration
    ) throws -> HydrangeaLANListenerCandidate)? = nil
    /// Where the bound LAN port is remembered (the user defaults unless a node is rooted).
    var lanPortStore: HydrangeaLANPortStore = .userDefaults

    public static let live = live(lanPortStore: .userDefaults)

    public static func live(lanPortStore: HydrangeaLANPortStore) -> HydrangeaListenerFactory {
        HydrangeaListenerFactory(
            makeLANListener: { identity in
                try liveLANListener(identity, configuration: nil, portStore: lanPortStore)
            },
            makeComposite: { listeners, failure in
                CompositeSyncListener(listeners, onChildStartFailure: failure)
            },
            makeConfiguredLANListener: { identity, configuration in
                try liveLANListener(identity, configuration: configuration, portStore: lanPortStore)
            },
            lanPortStore: lanPortStore)
    }

    func lanListener(
        _ identity: DeviceIdentity, configuration: LANListenerConfiguration?
    ) throws -> HydrangeaLANListenerCandidate {
        if let configuration, let makeConfiguredLANListener {
            return try makeConfiguredLANListener(identity, configuration)
        }
        return try makeLANListener(identity)
    }

    /// Network.framework's listener on Apple platforms, NIO's elsewhere (2026-10-16, D1): both
    /// serve the same framed wire, so only discovery differs (no Bonjour advertisement off Darwin).
    private static func liveLANListener(
        _ identity: DeviceIdentity, configuration: LANListenerConfiguration?,
        portStore: HydrangeaLANPortStore
    ) throws -> HydrangeaLANListenerCandidate {
        let persisted = portStore.load()
        let ladder = [LANListenerPort.channelPreferred] + (persisted.map { [$0] } ?? [])
        let advertised = (configuration?.advertisedHosts ?? []).filter { !$0.isEmpty }
        let injectedCandidates: (@Sendable (UInt16) -> [WireLANEndpoint])? = advertised.isEmpty
            ? nil
            : { @Sendable port in advertised.map { WireLANEndpoint(host: $0, port: port) } }
        #if canImport(Network)
        let listener: LANListener
        let serviceName = configuration?.serviceName
        if let port = configuration?.port {
            // Strict, as `LANListenerConfiguration.port` documents (node tenancy T0): a busy port
            // fails the LAN transport, which the host's supervision rebinds, instead of falling to
            // the app's channel port or an ephemeral one. Zero is an ephemeral port.
            listener = LANListener(
                preferredPorts: port == 0 ? [] : [port], identityFingerprint: identity.fingerprint,
                serviceName: serviceName, strict: port != 0)
        } else {
            // The same ladder as `LANListener(preferredPort:identityFingerprint:)`.
            listener = LANListener(
                preferredPorts: ladder, identityFingerprint: identity.fingerprint,
                serviceName: serviceName)
        }
        return HydrangeaLANListenerCandidate(
            listener: listener,
            assignedPort: { [weak listener] in listener?.assignedPort },
            localHost: { LANAddress.primaryIPv4() },
            injectedCandidates: injectedCandidates)
        #elseif canImport(NIOCore) && canImport(NIOPosix) && (canImport(Glibc) || canImport(Musl))
        _ = identity
        let listener: NIOLANListener
        if let port = configuration?.port {
            listener = NIOLANListener(
                preferredPorts: [port], bindHost: configuration?.bindHost,
                allowsEphemeralFallback: false)
        } else {
            listener = NIOLANListener(
                preferredPorts: ladder, bindHost: configuration?.bindHost)
        }
        return HydrangeaLANListenerCandidate(
            listener: listener,
            assignedPort: { [weak listener] in listener?.assignedPort },
            localHost: { LANAddress.primaryIPv4() },
            injectedCandidates: injectedCandidates)
        #else
        _ = (identity, ladder, injectedCandidates)
        throw HydrangeaTransportUnavailable(
            errorDescription: "LAN transport is unavailable in this build.")
        #endif
    }
}

private final class HydrangeaTransportFailureBox: @unchecked Sendable {
    private let lock = NSLock()
    private var failures: [Int: String] = [:]

    func record(index: Int, message: String) {
        lock.lock()
        failures[index] = message
        lock.unlock()
    }

    func snapshot() -> [Int: String] {
        lock.lock()
        defer { lock.unlock() }
        return failures
    }
}

private final class HydrangeaFailureRecordingListener: SyncListener, @unchecked Sendable {
    private let listener: any SyncListener
    private let failure: @Sendable (any Error) -> Void

    init(
        listener: any SyncListener,
        failure: @escaping @Sendable (any Error) -> Void
    ) {
        self.listener = listener
        self.failure = failure
    }

    func start() throws -> AsyncStream<any FrameChannel> {
        do { return try listener.start() }
        catch {
            failure(error)
            throw error
        }
    }

    func stop() { listener.stop() }

    /// Passed through unchanged. This wrapper only records why the server's first start failed
    /// (the commit-time health rows and `allListenersFailed`); a rebind that throws is logged and
    /// retried by `SyncHost`, and recording it here would mark LAN unavailable with nothing to
    /// mark it active again once the rebind succeeds.
    var supervisedLeaves: [SupervisedListenerRoute] { listener.supervisedLeaves }
}

/// The `blackout(seconds)` fault point (docs/AGENT_EVACUATION.md R19.3), on the connections this
/// node accepts. While a blackout is armed the host is a vanished host to its peers: every
/// accepted connection is closed at once, on the channel itself, so no goodbye frame is sent,
/// and any connection a peer tries before the blackout's deadline is closed the moment it
/// arrives and never reaches the host. The deadline is read from the drill controller, which
/// reads the node's injected clock. Once it passes nothing more is done: peers redial through
/// their own reconnect backoff and are accepted again.
///
/// Only a node built with drills gets this wrapper. Dialing out is the client leg, which does
/// not run through the transport manager and is not gated here.
private final class HydrangeaBlackoutListener: SyncListener, @unchecked Sendable {
    private struct Accepted {
        weak var channel: (any FrameChannel)?
    }

    private let inner: any SyncListener
    private let drills: HydrangeaDrillController
    private let lock = NSLock()
    private var accepted: [Accepted] = []
    /// One forwarding per upstream: the stream `start` filters, plus one per supervised leaf the
    /// host rebound, so a drill sees the rebound listener's connections too. Each removes itself
    /// when its upstream ends.
    private var forwardings: [UUID: (Task<Void, Never>, AsyncStream<any FrameChannel>.Continuation)] = [:]
    private var stopObserving: (@Sendable () -> Void)?

    init(wrapping inner: any SyncListener, drills: HydrangeaDrillController) {
        self.inner = inner
        self.drills = drills
    }

    func start() throws -> AsyncStream<any FrameChannel> {
        let upstream = try inner.start()
        let observation = drills.observeFaults { [weak self] fault in
            if case .blackout = fault { self?.dropAll() }
        }
        lock.withLock { stopObserving = observation }
        return filtered(upstream)
    }

    func stop() {
        let (forwarding, observation) = lock.withLock {
            defer { forwardings = [:]; stopObserving = nil; accepted = [] }
            return (Array(forwardings.values), stopObserving)
        }
        observation?()
        inner.stop()
        for (task, continuation) in forwarding {
            task.cancel()
            continuation.finish()
        }
    }

    /// A rebound leaf's fresh stream goes through the same blackout filter as the original.
    var supervisedLeaves: [SupervisedListenerRoute] {
        inner.supervisedLeaves.map { route in
            SupervisedListenerRoute(leaf: route.leaf) { [weak self] in
                let upstream = try route.restart()
                return self?.filtered(upstream) ?? upstream
            }
        }
    }

    private func filtered(
        _ upstream: AsyncStream<any FrameChannel>
    ) -> AsyncStream<any FrameChannel> {
        let (stream, continuation) = AsyncStream<any FrameChannel>.makeStream()
        let id = UUID()
        let task = Task { [weak self] in
            for await channel in upstream {
                guard let self else { break }
                if drills.isBlackedOut {
                    channel.close()
                } else {
                    track(channel)
                    continuation.yield(channel)
                }
            }
            continuation.finish()
            self?.lock.withLock { _ = self?.forwardings.removeValue(forKey: id) }
        }
        lock.withLock { forwardings[id] = (task, continuation) }
        return stream
    }

    private func track(_ channel: any FrameChannel) {
        lock.withLock {
            accepted.removeAll { $0.channel == nil }
            accepted.append(Accepted(channel: channel))
        }
    }

    private func dropAll() {
        let channels = lock.withLock {
            defer { accepted = [] }
            return accepted.compactMap(\.channel)
        }
        for channel in channels { channel.close() }
    }
}

private final class HydrangeaEmptyListener: SyncListener, @unchecked Sendable {
    func start() throws -> AsyncStream<any FrameChannel> {
        AsyncStream { $0.finish() }
    }
    func stop() {}
}

private final class HydrangeaTransportRuntimeState: @unchecked Sendable {
    struct Value: Sendable {
        var state: HydrangeaTransportState
        var message: String?
        var loginURL: URL?
    }

    private let lock = NSLock()
    private var values: [ListenerTransport: Value]

    init(enabled: Set<ListenerTransport>) {
        values = Dictionary(uniqueKeysWithValues: enabled.map {
            ($0, Value(state: .starting, message: nil, loginURL: nil))
        })
    }

    func set(
        _ transport: ListenerTransport,
        state: HydrangeaTransportState,
        message: String?,
        loginURL: URL?
    ) {
        lock.lock()
        values[transport] = Value(state: state, message: message, loginURL: loginURL)
        lock.unlock()
    }

    func snapshot() -> [ListenerTransport: Value] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}

final class HydrangeaTransportManager: @unchecked Sendable {
    /// Pairing candidates are embedded in a QR code, so keep only the most preferred addresses.
    /// Four covers common Wi-Fi/Ethernet dual-stack combinations without making the code dense.
    static let pairingLANCandidateLimit = 4

    /// Authenticated Hello/Welcome/addressUpdate messages are not constrained by QR density.
    /// Match the rendezvous endpoint ceiling while still bounding persisted roster growth.
    static let exchangedLANCandidateLimit = 16

    typealias StatusChanged = @Sendable (
        ListenerTransport,
        HydrangeaTransportState,
        String?,
        URL?
    ) async -> Void

    let listener: any SyncListener
    let hasViableListener: Bool
    let noViableListenerMessage: String

    private let selectedTransports: [ListenerTransport]
    private let listenerCount: Int
    private let transportIndex: [Int: ListenerTransport]
    private let failureBox: HydrangeaTransportFailureBox
    private let runtimeState: HydrangeaTransportRuntimeState
    private let relayMembershipMinter:
        (@Sendable (String) async throws -> WireRelayMembership)?
    private let relayPairingMembershipMinter:
        (@Sendable (String) async throws -> WireRelayMembership)?
    private let identity: DeviceIdentity
    private let relayAccess: RelayAccess?
    private let relayListener: RelayListener?
    private let lanCandidate: HydrangeaLANListenerCandidate?
    private let tailnetCandidate: HydrangeaTailnetListenerCandidate?
    private let tailnetFactory: HydrangeaTailnetFactory
    private let tailnetStatusTask: Task<Void, Never>?
    private let clock: HydrangeaNodeClock
    private let lanPortStore: HydrangeaLANPortStore
    private let retirementLock = NSLock()
    private var retired = false
    private var rendezvousPublisher: HydrangeaRendezvousPublisher?
    /// Per-path heartbeat samples (platform plan B4). `PeerClient.setPathHeartbeat` fills it from
    /// live pong timing on LAN connections; the low-latency tier reads it through
    /// `pathEvidence(localPower:peerPower:)`.
    let pathHeartbeats = PathHeartbeatHub()

    private init(
        listener: any SyncListener,
        hasViableListener: Bool,
        noViableListenerMessage: String,
        selectedTransports: [ListenerTransport],
        listenerCount: Int,
        transportIndex: [Int: ListenerTransport],
        failureBox: HydrangeaTransportFailureBox,
        runtimeState: HydrangeaTransportRuntimeState,
        identity: DeviceIdentity,
        relayAccess: RelayAccess?,
        relayMembershipMinter: (@Sendable (String) async throws -> WireRelayMembership)?,
        relayPairingMembershipMinter:
            (@Sendable (String) async throws -> WireRelayMembership)?,
        relayListener: RelayListener?,
        lanCandidate: HydrangeaLANListenerCandidate?,
        tailnetCandidate: HydrangeaTailnetListenerCandidate?,
        tailnetFactory: HydrangeaTailnetFactory,
        tailnetStatusTask: Task<Void, Never>?,
        clock: HydrangeaNodeClock,
        lanPortStore: HydrangeaLANPortStore
    ) {
        self.clock = clock
        self.lanPortStore = lanPortStore
        self.listener = listener
        self.hasViableListener = hasViableListener
        self.noViableListenerMessage = noViableListenerMessage
        self.selectedTransports = selectedTransports
        self.listenerCount = listenerCount
        self.transportIndex = transportIndex
        self.failureBox = failureBox
        self.runtimeState = runtimeState
        self.identity = identity
        self.relayAccess = relayAccess
        self.relayMembershipMinter = relayMembershipMinter
        self.relayPairingMembershipMinter = relayPairingMembershipMinter
        self.relayListener = relayListener
        self.lanCandidate = lanCandidate
        self.tailnetCandidate = tailnetCandidate
        self.tailnetFactory = tailnetFactory
        self.tailnetStatusTask = tailnetStatusTask
    }

    static func prepare(
        selection: TransportSelection,
        hostName: String,
        identity: DeviceIdentity,
        generationID: UInt64,
        dependencies: HydrangeaNodeServerDependencies,
        drills: HydrangeaDrillController? = nil,
        statusChanged: @escaping StatusChanged
    ) async -> HydrangeaTransportManager {
        let runtimeState = HydrangeaTransportRuntimeState(enabled: selection.enabled)
        let failureBox = HydrangeaTransportFailureBox()
        var children: [(ListenerTransport, any SyncListener)] = []
        var lanCandidate: HydrangeaLANListenerCandidate?
        var tailnetCandidate: HydrangeaTailnetListenerCandidate?
        var relayCandidate: HydrangeaRelayCandidate?

        let relayTask: Task<HydrangeaRelayCandidate, Never>? = selection.enabled.contains(.relay)
            ? Task.detached {
                await dependencies.relayFactory.makeRelay(
                    identity,
                    selection.relayBaseURL,
                    { failure in
                        let state: HydrangeaTransportState = failure == nil ? .active : .degraded
                        let message = failure.map { "Relay: \($0) Retrying…" }
                        runtimeState.set(
                            .relay, state: state, message: message, loginURL: nil)
                        Task { await statusChanged(.relay, state, message, nil) }
                    })
            }
            : nil

        var tailnetStatusTask: Task<Void, Never>?
        if selection.enabled.contains(.tailnet) {
            tailnetStatusTask = Task {
                for await status in await dependencies.tailnetFactory.statusStream() {
                    guard !Task.isCancelled else { return }
                    runtimeState.set(
                        .tailnet,
                        state: status.state,
                        message: status.message,
                        loginURL: status.loginURL)
                    await statusChanged(
                        .tailnet, status.state, status.message, status.loginURL)
                }
            }
            do {
                let candidate = try await dependencies.tailnetFactory.makeListener(hostName)
                tailnetCandidate = candidate
                children.append((.tailnet, candidate.listener))
                runtimeState.set(.tailnet, state: .active, message: nil, loginURL: nil)
            } catch {
                await dependencies.tailnetFactory.stop()
                tailnetStatusTask?.cancel()
                tailnetStatusTask = nil
                let message = "Tailscale: \(error.localizedDescription)"
                runtimeState.set(
                    .tailnet, state: .unavailable, message: message, loginURL: nil)
            }
        }

        if selection.enabled.contains(.lan) {
            do {
                let candidate = try dependencies.listenerFactory.lanListener(
                    identity, configuration: selection.lanListener)
                lanCandidate = candidate
                children.append((.lan, candidate.listener))
                runtimeState.set(.lan, state: .active, message: nil, loginURL: nil)
            } catch {
                runtimeState.set(
                    .lan,
                    state: .unavailable,
                    message: "LAN: \(error.localizedDescription)",
                    loginURL: nil)
            }
        }

        if let relayTask {
            let candidate = await relayTask.value
            relayCandidate = candidate
            children.append((.relay, candidate.listener))
            if let initialFailure = candidate.initialFailure {
                runtimeState.set(
                    .relay,
                    state: .degraded,
                    message: initialFailure,
                    loginURL: nil)
            } else {
                runtimeState.set(.relay, state: .active, message: nil, loginURL: nil)
            }
        }

        let selectedTransports = children.map(\.0)
        let selectableListeners = children.map(\.1)
        let listeners = selectableListeners + dependencies.supplementalListeners
        let transportIndex = Dictionary(uniqueKeysWithValues: selectedTransports.enumerated().map {
            ($0.offset, $0.element)
        })
        let recordStartFailure: @Sendable (Int, any Error) -> Void = { index, error in
            failureBox.record(index: index, message: error.localizedDescription)
            guard let transport = transportIndex[index] else { return }
            let message = "\(transport.healthLabel): \(error.localizedDescription)"
            runtimeState.set(
                transport, state: .unavailable, message: message, loginURL: nil)
            Task { await statusChanged(transport, .unavailable, message, nil) }
        }
        var listener: any SyncListener
        if listeners.isEmpty {
            listener = HydrangeaEmptyListener()
        } else if listeners.count == 1 {
            listener = HydrangeaFailureRecordingListener(listener: listeners[0]) { error in
                recordStartFailure(0, error)
            }
        } else {
            listener = dependencies.listenerFactory.makeComposite(
                listeners, recordStartFailure)
        }
        // The `blackout` fault point (R19.3) sits between the transports and the host, and only
        // on a node built with drills.
        if let drills, !listeners.isEmpty {
            listener = HydrangeaBlackoutListener(wrapping: listener, drills: drills)
        }

        let rows = runtimeState.snapshot()
        let firstFailure = ListenerTransport.allCases.compactMap { rows[$0]?.message }.first
        return HydrangeaTransportManager(
            listener: listener,
            hasViableListener: !listeners.isEmpty,
            noViableListenerMessage: "Couldn't start remote access: "
                + (firstFailure ?? "no connection methods are enabled."),
            selectedTransports: selectedTransports,
            listenerCount: listeners.count,
            transportIndex: transportIndex,
            failureBox: failureBox,
            runtimeState: runtimeState,
            identity: identity,
            relayAccess: relayCandidate?.access,
            relayMembershipMinter: relayCandidate?.mintMembership,
            relayPairingMembershipMinter: relayCandidate?.mintPairingMembership,
            relayListener: relayCandidate?.listener,
            lanCandidate: lanCandidate,
            tailnetCandidate: tailnetCandidate,
            tailnetFactory: dependencies.tailnetFactory,
            tailnetStatusTask: tailnetStatusTask,
            clock: dependencies.clock,
            lanPortStore: dependencies.listenerFactory.lanPortStore)
    }

    var allListenersFailed: Bool {
        listenerCount > 0 && failureBox.snapshot().count == listenerCount
    }

    var activeTransportsAfterStart: Set<ListenerTransport> {
        let values = runtimeState.snapshot()
        return Set(selectedTransports.filter { values[$0]?.state == .active })
    }

    func committedTransportIsActive(_ transport: ListenerTransport) -> Bool {
        activeTransportsAfterStart.contains(transport)
    }

    var committedLANPort: UInt16? { lanCandidate?.assignedPort() }

    private func localLANCandidates(port: UInt16) -> [WireLANEndpoint] {
        if let injectedCandidates = lanCandidate?.injectedCandidates {
            return injectedCandidates(port)
        }
        // getifaddrs-based, so the interface scan runs on Linux too (it was Darwin-only before D1).
        let collected = LANAddress.candidates(port: port)
        return collected.isEmpty
            ? lanCandidate?.localHost().map { [WireLANEndpoint(host: $0, port: port)] } ?? []
            : collected
    }

    func networkPathChanged() {
        relayListener?.networkPathChanged()
    }

    /// Drains the heartbeat samples into per-path evidence. AC status comes from the two ends'
    /// presence `powerSource`; nil from either closure means that end is not known to be on AC.
    func pathEvidence(
        localPower: HydrangeaPowerSource?,
        peerPower: (String) -> HydrangeaPowerSource?
    ) -> [HydrangeaPathEvidence] {
        HydrangeaPathEvidence.drain(
            pathHeartbeats, localPower: localPower, peerPower: peerPower)
    }

    func healthRows(now: Date) -> [HydrangeaTransportHealthRow] {
        rows(now: now, includeStartFailures: false)
    }

    func healthRowsAfterStart(now: Date) -> [HydrangeaTransportHealthRow] {
        if relayListener?.isConnected == true {
            runtimeState.set(.relay, state: .active, message: nil, loginURL: nil)
        }
        return rows(now: now, includeStartFailures: true)
    }

    private func rows(now: Date, includeStartFailures: Bool) -> [HydrangeaTransportHealthRow] {
        if includeStartFailures {
            for (index, message) in failureBox.snapshot() {
                guard let transport = transportIndex[index] else { continue }
                runtimeState.set(
                    transport,
                    state: .unavailable,
                    message: "\(transport.healthLabel): \(message)",
                    loginURL: nil)
            }
        }
        let values = runtimeState.snapshot()
        return ListenerTransport.allCases.compactMap { transport in
            guard let value = values[transport] else { return nil }
            return HydrangeaTransportHealthRow(
                transport: transport,
                state: value.state,
                message: value.message,
                loginURL: value.loginURL,
                changedAt: now)
        }
    }

    /// The host rebound a dead LAN listener (SyncHost supervision, atlas 2026-10-28). It may hold
    /// a different port now, so every subscriber republishes `localAddresses` and the rendezvous
    /// record; this also marks LAN active again, so the republished set includes it.
    func lanListenerRestarted(port: UInt16?) {
        if selectedTransports.contains(.lan) {
            runtimeState.set(.lan, state: .active, message: nil, loginURL: nil)
        }
        listenerRestartSubscribers.yield(port)
    }

    /// One stream per subscriber: each yields the rebound port (nil while a Network.framework
    /// `.any` bind is not ready yet) after every listener restart.
    var listenerRestarts: AsyncStream<UInt16?> { listenerRestartSubscribers.subscribe() }

    private let listenerRestartSubscribers = ListenerRestartSubscribers()

    private final class ListenerRestartSubscribers: @unchecked Sendable {
        private let lock = NSLock()
        private var continuations: [UUID: AsyncStream<UInt16?>.Continuation] = [:]

        func subscribe() -> AsyncStream<UInt16?> {
            let (stream, continuation) = AsyncStream<UInt16?>.makeStream(
                bufferingPolicy: .bufferingNewest(1))
            let id = UUID()
            continuation.onTermination = { [weak self] _ in
                self?.lock.withLock { _ = self?.continuations.removeValue(forKey: id) }
            }
            lock.withLock { continuations[id] = continuation }
            return stream
        }

        func yield(_ port: UInt16?) {
            for continuation in lock.withLock({ Array(continuations.values) }) {
                continuation.yield(port)
            }
        }
    }

    func localAddresses(identityHostID: String) async -> PeerAddresses? {
        let active = activeTransportsAfterStart
        let lanHint: String?
        let lanCandidates: [WireLANEndpoint]?
        if active.contains(.lan),
           let port = lanCandidate?.assignedPort() {
            let candidates = Array(localLANCandidates(port: port)
                .prefix(Self.exchangedLANCandidateLimit))
            lanCandidates = candidates.isEmpty ? nil : candidates
            lanHint = candidates.first?.legacyHint
            lanPortStore.save(port)
        } else {
            lanHint = nil
            lanCandidates = nil
        }
        let tailnet = active.contains(.tailnet)
            ? await tailnetFactory.addresses().map { $0.ip4 ?? $0.ip6 } ?? nil
            : nil
        let relayRoomID = active.contains(.relay) ? identityHostID : nil
        let addresses = PeerAddresses(
            lanHint: lanHint,
            lanCandidates: lanCandidates,
            tailnet: tailnet,
            relayRoomID: relayRoomID,
            updatedAt: clock.now())
        return addresses.isEmpty ? nil : addresses
    }

    func pairingHints(identityHostID: String) async -> HydrangeaPairingHints {
        let active = activeTransportsAfterStart
        let states = runtimeState.snapshot()
        let attempted = Set(states.keys)
        var failures: [HydrangeaPairingHints.Failure] = []

        let lanPort = active.contains(.lan) ? lanCandidate?.assignedPort() : nil
        let lanCandidates = lanPort.map { port -> [WireLANEndpoint] in
            // Preserve LANAddress's deterministic preference order and bound the QR payload.
            Array(localLANCandidates(port: port).prefix(Self.pairingLANCandidateLimit))
        }.flatMap { candidates in
            let complete = candidates.filter { !$0.host.isEmpty && $0.port > 0 }
            return complete.isEmpty ? nil : complete
        }
        if attempted.contains(.lan), lanCandidates == nil {
            failures.append(.init(
                transport: .lan,
                reason: .absentLAN,
                message: states[.lan]?.message ?? "no LAN address and port are available"))
        }
        let tailnetAddresses = active.contains(.tailnet)
            ? await tailnetFactory.addresses()
            : nil
        let tailnetHost = (tailnetAddresses?.ip4 ?? tailnetAddresses?.ip6)
            .flatMap { $0.isEmpty ? nil : $0 }
        let tailnetPort = active.contains(.tailnet) ? tailnetCandidate?.port : nil
        if attempted.contains(.tailnet), tailnetHost == nil || tailnetPort == nil {
            failures.append(.init(
                transport: .tailnet,
                reason: .absentTailnet,
                message: states[.tailnet]?.message
                    ?? "no Tailnet address and port are available"))
        }

        var relay: WireRelayMembership?
        if attempted.contains(.relay) {
            if let relayPairingMembershipMinter {
                do {
                    let minted = try await relayPairingMembershipMinter(
                        "pair-" + UUID().uuidString.prefix(8).lowercased())
                    if minted.roomID.isEmpty || minted.token.isEmpty {
                        failures.append(.init(
                            transport: .relay,
                            reason: .incompleteRelay,
                            message: "minted Relay membership is incomplete"))
                    } else {
                        relay = minted
                    }
                } catch {
                    failures.append(.init(
                        transport: .relay,
                        reason: .relayMintFailed,
                        message: error.localizedDescription))
                }
            } else {
                failures.append(.init(
                    transport: .relay,
                    reason: .relayMintFailed,
                    message: "relay membership minting is unavailable"))
            }
        }
        return HydrangeaPairingHints(
            attemptedTransports: attempted,
            lanHost: lanCandidates?.first?.host,
            lanPort: lanCandidates?.first?.port,
            lanCandidates: lanCandidates,
            transport: tailnetHost != nil && tailnetPort != nil
                ? .tailnet
                : (lanCandidates == nil ? nil : .lan),
            tailnetHost: tailnetHost,
            tailnetPort: tailnetPort,
            relay: relay,
            failures: failures)
    }

    func mintRelayMembership(deviceID: String) async -> WireRelayMembership? {
        guard let relayMembershipMinter else { return nil }
        return try? await relayMembershipMinter(deviceID)
    }

    /// Start publication only after the owning node has committed this server generation.
    func startRendezvousPublisher(
        diagnostic: @escaping HydrangeaRendezvousPublisher.Diagnostic
    ) async {
        guard rendezvousPublisher == nil, let relayAccess else { return }
        let publisher = HydrangeaRendezvousPublisher(
            identity: identity,
            endpointProvider: { [weak self] in
                await self?.rendezvousEndpoints() ?? []
            },
            publish: { envelope in
                try await relayAccess.publishRendezvous(envelope)
            },
            delete: {
                try await relayAccess.deleteRendezvous()
            },
            diagnostic: diagnostic)
        rendezvousPublisher = publisher
        await publisher.start()
    }

    func publishRendezvousNow() async {
        await rendezvousPublisher?.publishNow()
    }

    func revokeRelayMembership(deviceID: String) async throws {
        try await relayAccess?.revokeMembership(deviceID: deviceID)
    }

    private func rendezvousEndpoints() async -> [HydrangeaRendezvousEndpoint] {
        let active = activeTransportsAfterStart
        var result: [HydrangeaRendezvousEndpoint] = []
        if active.contains(.lan), let port = lanCandidate?.assignedPort() {
            // The same published set as pairing and `PeerAddresses`, configured hosts included.
            result.append(contentsOf: localLANCandidates(port: port).map {
                HydrangeaRendezvousEndpoint(kind: "lan", host: $0.host, port: $0.port)
            })
        }
        if active.contains(.tailnet), let port = tailnetCandidate?.port,
           let addresses = await tailnetFactory.addresses()
        {
            for host in [addresses.ip4, addresses.ip6].compactMap({ $0 }) where !host.isEmpty {
                result.append(HydrangeaRendezvousEndpoint(
                    kind: "tailnet", host: host, port: port))
            }
        }
        return HydrangeaRendezvousRecord.normalizedEndpoints(result)
    }

    // With no started host, abandon owns exactly one stop of every child listener.
    func abandon() async { await retire(stopListener: true) }
    // SyncHost.stop() already stopped the committed composite; this is housekeeping only.
    // Stopping it here would recreate the double-stop defect fixed 2026-08-12.
    func retireCommitted() async { await retire(stopListener: false) }

    private func retire(stopListener: Bool) async {
        guard claimRetirement() else { return }
        tailnetStatusTask?.cancel()
        await rendezvousPublisher?.stopAndDelete()
        rendezvousPublisher = nil
        if stopListener { listener.stop() }
        if tailnetCandidate != nil { await tailnetFactory.stop() }
    }

    private func claimRetirement() -> Bool {
        retirementLock.lock()
        defer { retirementLock.unlock() }
        if retired {
            return false
        }
        retired = true
        return true
    }
}

private extension ListenerTransport {
    var healthLabel: String {
        switch self {
        case .lan: "LAN"
        case .tailnet: "Tailscale"
        case .relay: "Relay"
        }
    }
}
