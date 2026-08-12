import Foundation
import NucleicProtocol
import Testing

@testable import NucleicCore

@MainActor
struct AppStoreHydrangeaFixture {
    let repo: GitTestRepo
    let store: AppStore

    init(rollout: HydrangeaNodeRollout) async throws {
        let repo = try await GitTestRepo()
        let database = try GRDBMetadataStore(path: nil)
        let worktrees = GitWorktreeManager(now: {
            Date(timeIntervalSince1970: 1_700_000_000)
        })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        self.repo = repo
        self.store = AppStore.$hydrangeaNodeRolloutOverride.withValue(rollout) {
            AppStore(
                database: database,
                worktrees: worktrees,
                transcriptsDir: transcriptsDir,
                now: { Date(timeIntervalSince1970: 1_700_000_000) }
            ) { _ in
                ScriptedBackend { events, _ in
                    events.emit(.runFinished(RunFinished(outcome: .completed)))
                }
            }
        }
    }

    func cleanup() { repo.cleanup() }
}

private struct AppLifecycleFailure: LocalizedError, Sendable {
    let errorDescription: String?
}

final class AppLifecycleListener: SyncListener, @unchecked Sendable {
    enum Mode: Sendable {
        case succeeds
        case fails(String)
    }

    struct Snapshot: Sendable, Equatable {
        let startCalls: Int
        let stopCalls: Int
        let stopEntered: Bool
        let isLive: Bool
    }

    private let mode: Mode
    private let blockOnStop: Bool
    private let lock = NSLock()
    private let stopRelease = DispatchSemaphore(value: 0)
    private var continuation: AsyncStream<any FrameChannel>.Continuation?
    private var startCalls = 0
    private var stopCalls = 0
    private var stopEntered = false
    private var isLive = false

    init(mode: Mode = .succeeds, blockOnStop: Bool = false) {
        self.mode = mode
        self.blockOnStop = blockOnStop
    }

    func start() throws -> AsyncStream<any FrameChannel> {
        lock.withLock { startCalls += 1 }
        if case .fails(let message) = mode {
            throw AppLifecycleFailure(errorDescription: message)
        }
        lock.withLock { isLive = true }
        return AsyncStream { continuation in
            self.lock.withLock { self.continuation = continuation }
        }
    }

    func stop() {
        let stream = lock.withLock { () -> AsyncStream<any FrameChannel>.Continuation? in
            stopCalls += 1
            stopEntered = true
            isLive = false
            defer { continuation = nil }
            return continuation
        }
        stream?.finish()
        if blockOnStop { stopRelease.wait() }
    }

    func releaseStop() { stopRelease.signal() }

    func snapshot() -> Snapshot {
        lock.withLock {
            Snapshot(
                startCalls: startCalls,
                stopCalls: stopCalls,
                stopEntered: stopEntered,
                isLive: isLive)
        }
    }
}

final class AppStoreMigrationHookProbe: HydrangeaNode2aMigrationHook, @unchecked Sendable {
    struct LeaseSnapshot: Sendable, Equatable {
        let generationID: UInt64
        let identityHostID: String
        let hostMatches: Bool
        let storeMatches: Bool
    }

    private let forwarding: any HydrangeaNode2aMigrationHook
    private weak var runtime: AppHydrangeaNodeRuntime?
    private let lock = NSLock()
    private var commits: [LeaseSnapshot] = []
    private var stopCalls: [UInt64] = []

    init(
        forwarding: any HydrangeaNode2aMigrationHook,
        runtime: AppHydrangeaNodeRuntime
    ) {
        self.forwarding = forwarding
        self.runtime = runtime
    }

    func nodeServerDidCommit(_ lease: HydrangeaNodeServerLease) async {
        let matches = runtime?.leaseMatches(lease) ?? (false, false)
        lock.withLock {
            commits.append(LeaseSnapshot(
                generationID: lease.generationID,
                identityHostID: lease.identity.hostID,
                hostMatches: matches.0,
                storeMatches: matches.1))
        }
        runtime?.record("migration.didCommit")
        await forwarding.nodeServerDidCommit(lease)
        runtime?.record("migration.didCommit.forwarded")
    }

    func nodeServerWillStop(generationID: UInt64) async {
        lock.withLock { stopCalls.append(generationID) }
        runtime?.record("migration.willStop")
        await forwarding.nodeServerWillStop(generationID: generationID)
        runtime?.record("migration.clientSliceStopped")
    }

    func nodePairedDevicesChanged(_ devices: [HydrangeaPairedDevice]) async {
        await forwarding.nodePairedDevicesChanged(devices)
    }

    func commitSnapshots() -> [LeaseSnapshot] { lock.withLock { commits } }
    func recordedStopCalls() -> [UInt64] { lock.withLock { stopCalls } }
}

final class AppHydrangeaNodeRuntime: @unchecked Sendable {
    struct Snapshot: Sendable {
        let identityLoads: Int
        let storeCreations: Int
        let hostCreations: Int
        let hostStarts: Int
        let hostStops: Int
        let clientSliceWasStoppedBeforeHost: Bool?
        let events: [String]
    }

    let identity = DeviceIdentity()
    let pairedStore = InMemoryPairedDeviceStore()
    let lanListener = AppLifecycleListener(mode: .fails("port unavailable"))

    private let lock = NSLock()
    private var identityLoads = 0
    private var storeCreations = 0
    private var hostCreations = 0
    private var hostStarts = 0
    private var hostStops = 0
    private var clientSliceWasStoppedBeforeHost: Bool?
    private var events: [String] = []
    private var host: SyncHost?
    private var bridge: HydrangeaServerBridgeAdapter?
    private var probe: AppStoreMigrationHookProbe?

    @MainActor
    func replaceDependencies(
        appStore: AppStore,
        live: HydrangeaNodeServerDependencies
    ) -> HydrangeaNodeServerDependencies {
        let probe = AppStoreMigrationHookProbe(
            forwarding: live.migrationHook,
            runtime: self)
        lock.withLock { self.probe = probe }

        var dependencies = live
        dependencies.identityLoader = HydrangeaNodeIdentityLoader(
            load: { [self] in
                lock.withLock { identityLoads += 1 }
                return identity
            },
            reset: {})
        dependencies.pairedStoreFactory = HydrangeaPairedStoreFactory(
            makeStore: { [self] _ in
                lock.withLock { storeCreations += 1 }
                return pairedStore
            },
            resetStore: { _, _ in })
        dependencies.listenerFactory = HydrangeaListenerFactory(
            makeLANListener: { [lanListener] _ in
                HydrangeaLANListenerCandidate(
                    listener: lanListener,
                    assignedPort: { nil },
                    localHost: { nil })
            },
            makeComposite: live.listenerFactory.makeComposite)

        let liveHostFactory = live.hostFactory
        dependencies.hostFactory = HydrangeaHostFactory(
            makeHost: { [self] identity, bridge, store, pushRelay, direct, membership in
                let made = liveHostFactory.makeHost(
                    identity, bridge, store, pushRelay, direct, membership)
                lock.withLock {
                    hostCreations += 1
                    host = made
                    self.bridge = bridge as? HydrangeaServerBridgeAdapter
                }
                return made
            },
            startHost: { [self] host, listener in
                lock.withLock {
                    hostStarts += 1
                    events.append("host.start")
                }
                try await liveHostFactory.startHost(host, listener)
            },
            stopHost: { [self, weak appStore] host in
                let clientStopped = await MainActor.run {
                    appStore?.hydrangeaService.coordinator == nil
                }
                lock.withLock {
                    hostStops += 1
                    clientSliceWasStoppedBeforeHost = clientStopped
                    events.append("host.stop")
                }
                await liveHostFactory.stopHost(host)
            })
        dependencies.clock = HydrangeaNodeClock(
            now: { Date(timeIntervalSince1970: 1_704_164_645) },
            sleep: { try await Task.sleep(for: $0) })
        dependencies.migrationHook = probe
        return dependencies
    }

    func requestInboundPairing(deviceID: String, label: String) async -> Bool {
        let bridge = lock.withLock { self.bridge }
        return await bridge?.approveMacPairing(deviceID: deviceID, label: label) ?? false
    }

    func leaseMatches(_ lease: HydrangeaNodeServerLease) -> (Bool, Bool) {
        lock.withLock {
            (
                host.map { lease.host === $0 } ?? false,
                (lease.store as? InMemoryPairedDeviceStore) === pairedStore
            )
        }
    }

    func record(_ event: String) { lock.withLock { events.append(event) } }

    func snapshot() -> Snapshot {
        lock.withLock {
            Snapshot(
                identityLoads: identityLoads,
                storeCreations: storeCreations,
                hostCreations: hostCreations,
                hostStarts: hostStarts,
                hostStops: hostStops,
                clientSliceWasStoppedBeforeHost: clientSliceWasStoppedBeforeHost,
                events: events)
        }
    }

    func commitSnapshots() -> [AppStoreMigrationHookProbe.LeaseSnapshot] {
        lock.withLock { probe }?.commitSnapshots() ?? []
    }

    func recordedStopCalls() -> [UInt64] {
        lock.withLock { probe }?.recordedStopCalls() ?? []
    }
}

func hydrangeaEventually(
    timeout: Duration = .seconds(3),
    _ predicate: @Sendable () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        if await predicate() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await predicate()
}
