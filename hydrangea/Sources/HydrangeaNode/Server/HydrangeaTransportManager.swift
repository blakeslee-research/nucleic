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
}

struct HydrangeaTailnetListenerCandidate: Sendable {
    let listener: any SyncListener
    let port: UInt16
}

struct HydrangeaTailnetFactory: Sendable {
    struct Status: Sendable {
        let state: HydrangeaTransportState
        let message: String?
        let loginURL: URL?
    }

    var statusStream: @Sendable () async -> AsyncStream<Status>
    var makeListener: @Sendable (String) async throws -> HydrangeaTailnetListenerCandidate
    var addresses: @Sendable () async -> (ip4: String?, ip6: String?)?
    var stop: @Sendable () async -> Void

    static let live = HydrangeaTailnetFactory(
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
}

struct HydrangeaRelayFactory: Sendable {
    var makeRelay: @Sendable (
        DeviceIdentity,
        URL?,
        @escaping @Sendable (String?) -> Void
    ) async -> HydrangeaRelayCandidate

    static func live(secretStore: any VerifiedSecretStore) -> HydrangeaRelayFactory {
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

struct HydrangeaListenerFactory: Sendable {
    var makeLANListener: @Sendable (DeviceIdentity) throws -> HydrangeaLANListenerCandidate
    var makeComposite: @Sendable (
        [any SyncListener],
        @escaping CompositeSyncListener.ChildStartFailureHandler
    ) -> any SyncListener

    static let live = HydrangeaListenerFactory(
        makeLANListener: { identity in
            #if canImport(Network)
            let raw = UserDefaults.standard.integer(forKey: "nucleic.sync.lanPort")
            let preferred = (raw > 0 && raw <= 65_535) ? UInt16(raw) : nil
            let listener = LANListener(
                preferredPort: preferred,
                identityFingerprint: identity.fingerprint)
            return HydrangeaLANListenerCandidate(
                listener: listener,
                assignedPort: { [weak listener] in listener?.assignedPort },
                localHost: { LANAddress.primaryIPv4() })
            #else
            throw HydrangeaTransportUnavailable(
                errorDescription: "LAN transport is unavailable in this build.")
            #endif
        },
        makeComposite: { listeners, failure in
            CompositeSyncListener(listeners, onChildStartFailure: failure)
        })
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
    private let relayAccess: RelayAccess?
    private let relayListener: RelayListener?
    private let lanCandidate: HydrangeaLANListenerCandidate?
    private let tailnetCandidate: HydrangeaTailnetListenerCandidate?
    private let tailnetFactory: HydrangeaTailnetFactory
    private let tailnetStatusTask: Task<Void, Never>?
    private let retirementLock = NSLock()
    private var retired = false

    private init(
        listener: any SyncListener,
        hasViableListener: Bool,
        noViableListenerMessage: String,
        selectedTransports: [ListenerTransport],
        listenerCount: Int,
        transportIndex: [Int: ListenerTransport],
        failureBox: HydrangeaTransportFailureBox,
        runtimeState: HydrangeaTransportRuntimeState,
        relayAccess: RelayAccess?,
        relayListener: RelayListener?,
        lanCandidate: HydrangeaLANListenerCandidate?,
        tailnetCandidate: HydrangeaTailnetListenerCandidate?,
        tailnetFactory: HydrangeaTailnetFactory,
        tailnetStatusTask: Task<Void, Never>?
    ) {
        self.listener = listener
        self.hasViableListener = hasViableListener
        self.noViableListenerMessage = noViableListenerMessage
        self.selectedTransports = selectedTransports
        self.listenerCount = listenerCount
        self.transportIndex = transportIndex
        self.failureBox = failureBox
        self.runtimeState = runtimeState
        self.relayAccess = relayAccess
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
                let candidate = try dependencies.listenerFactory.makeLANListener(identity)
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
        let listener: any SyncListener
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
            relayAccess: relayCandidate?.access,
            relayListener: relayCandidate?.listener,
            lanCandidate: lanCandidate,
            tailnetCandidate: tailnetCandidate,
            tailnetFactory: dependencies.tailnetFactory,
            tailnetStatusTask: tailnetStatusTask)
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

    func networkPathChanged() {
        relayListener?.networkPathChanged()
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

    func localAddresses(identityHostID: String) async -> PeerAddresses? {
        let active = activeTransportsAfterStart
        let lanHint: String?
        if active.contains(.lan),
           let host = lanCandidate?.localHost(),
           let port = lanCandidate?.assignedPort() {
            lanHint = "\(host):\(port)"
            UserDefaults.standard.set(Int(port), forKey: "nucleic.sync.lanPort")
        } else {
            lanHint = nil
        }
        let tailnet = active.contains(.tailnet)
            ? await tailnetFactory.addresses().map { $0.ip4 ?? $0.ip6 } ?? nil
            : nil
        let relayRoomID = active.contains(.relay) ? identityHostID : nil
        let addresses = PeerAddresses(
            lanHint: lanHint,
            tailnet: tailnet,
            relayRoomID: relayRoomID,
            updatedAt: Date())
        return addresses.isEmpty ? nil : addresses
    }

    func pairingHints(identityHostID: String) async -> HydrangeaPairingHints {
        let active = activeTransportsAfterStart
        let tailnetAddresses = active.contains(.tailnet)
            ? await tailnetFactory.addresses()
            : nil
        return HydrangeaPairingHints(
            lanHost: active.contains(.lan) ? lanCandidate?.localHost() : nil,
            lanPort: active.contains(.lan) ? lanCandidate?.assignedPort() : nil,
            transport: active.contains(.tailnet) ? .tailnet : .lan,
            tailnetHost: tailnetAddresses?.ip4 ?? tailnetAddresses?.ip6,
            tailnetPort: active.contains(.tailnet) ? tailnetCandidate?.port : nil,
            relay: active.contains(.relay)
                ? await mintRelayMembership(
                    deviceID: "pair-" + UUID().uuidString.prefix(8).lowercased())
                : nil)
    }

    func mintRelayMembership(deviceID: String) async -> WireRelayMembership? {
        guard let relayAccess else { return nil }
        return try? await relayAccess.mintMembership(deviceID: deviceID)
    }

    // With no started host, abandon owns exactly one stop of every child listener.
    func abandon() async { await retire(stopListener: true) }
    // SyncHost.stop() already stopped the committed composite; this is housekeeping only.
    // Stopping it here would recreate the double-stop defect fixed 2026-08-12.
    func retireCommitted() async { await retire(stopListener: false) }

    private func retire(stopListener: Bool) async {
        guard claimRetirement() else { return }
        tailnetStatusTask?.cancel()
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
