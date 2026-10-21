import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

/// The host-wide lifecycle requirements (C1 D6, plan §2.4), the `.pin` lease, the shared guest gate
/// transport and the container control-plane bring-up the SDK took over from the app.
@Suite("Workspace host lifecycle, pins, guest gate transport, control plane (C1 D6/X1)")
struct WorkspaceHostLifecycleTests {
    private let owner = SessionID(rawValue: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")

    /// A host with every required member and nothing else, so the lifecycle takes the defaults.
    private struct BareHost: WorkspaceHost {
        var naming: WorkspaceNaming {
            WorkspaceNaming(prefix: "acme", channelSuffix: "", nonReleaseSuffixes: [])
        }
        func currentPolicy() -> WorkspacePolicy { WorkspacePolicy() }
        var delegate: any WorkspaceHostDelegate { NoDelegate() }
        var provisioner: (any WorkspaceProvisioner)? { nil }
        var guestContract: WorkspaceGuestContract {
            WorkspaceGuestContract(relayedSockets: [], controlBridgeGuestPath: "/b.js", vmAgentPort: 1)
        }
        var spawnTimeouts: (any ContainerSpawnTimeoutSource)? { nil }
    }

    /// A host that answers the inventory, so the default environment profile counts its containers.
    private struct InventoryHost: WorkspaceHost {
        let entries: [WorkspaceInventoryEntry]
        var naming: WorkspaceNaming {
            WorkspaceNaming(prefix: "acme", channelSuffix: "", nonReleaseSuffixes: [])
        }
        func currentPolicy() -> WorkspacePolicy { WorkspacePolicy() }
        var delegate: any WorkspaceHostDelegate { NoDelegate() }
        var provisioner: (any WorkspaceProvisioner)? { nil }
        var guestContract: WorkspaceGuestContract {
            WorkspaceGuestContract(relayedSockets: [], controlBridgeGuestPath: "/b.js", vmAgentPort: 1)
        }
        var spawnTimeouts: (any ContainerSpawnTimeoutSource)? { nil }
        func inventory(_ families: WorkspaceFamilies) async -> WorkspaceInventory {
            WorkspaceInventory(containers: families.contains(.containers) ? entries : [])
        }
    }

    private struct NoDelegate: WorkspaceHostDelegate {}

    @Test("Control defaults are empty and the VM change stream terminates")
    func controlDefaults() async throws {
        let host = BareHost()
        #expect(host.storageRoots(.all).isEmpty)
        let status = await host.controlContainerStatus(.containers)
        #expect(!status.exists && !status.running)
        #expect(await host.controlContainers(.containers).isEmpty)
        #expect(await host.controlContainerUsages(.containers, of: nil).isEmpty)
        #expect(await host.controlDownloadProgress(.containers) == nil)
        #expect(await host.checkImageUpdate(.containers) == .idle)
        #expect(await host.pruneUnusedImages(.containers, projectImages: []) == 0)
        #expect(await host.sampleResourceUsage(.vms, name: "guest") == nil)
        #expect(await host.captureScreenData(.vms, name: "guest") == nil)
        #expect(try await host.installApps(.vms, name: "guest", appPaths: []).isEmpty)
        var snapshots = 0
        for await entries in await host.vmChanges(.vms) {
            #expect(entries.isEmpty)
            snapshots += 1
        }
        #expect(snapshots == 1)
        await host.restartShared(.containers)
        await host.recreateShared(.containers)
        await host.teardownShared(.containers)
        await host.reclaimMemoryNow(.containers)
        await host.requestControlPlaneRecovery(.containers, name: "guest")
        await host.suspendIfIdle(.vms, owner: owner)
        await host.scheduleDoneReap(.vms, owner: owner) { true }
    }

    @Test("the defaults do nothing: empty residue and inventory, a pin that holds nothing")
    func defaults() async {
        let host = BareHost()
        await host.reconcile(keep: WorkspaceOwnerKeep(containers: [owner], vms: []))
        await host.stopAllForRelocation(.all)
        await host.reclaim(.all, keep: [], scratchRetention: 60)
        await host.prefetch()
        let residue = await host.teardown(owner: owner, in: .all, waitForActive: true)
        #expect(residue.isEmpty)
        #expect(await host.inventory(.all) == WorkspaceInventory())
        let pin = await host.pin(owner, ownerGeneration: 7)
        #expect(pin.owner == owner)
        #expect(pin.ownerGeneration == 7)
        #expect(pin.kind == .pin)
        await host.release(pin)
        await host.releasePins(of: owner)
    }

    @Test("the default profile counts running containers only when they count, and no VM class")
    func defaultEnvironmentProfile() async {
        func entry(_ name: String, running: Bool) -> WorkspaceInventoryEntry {
            WorkspaceInventoryEntry(logicalName: name, physicalName: name, running: running)
        }
        let host = InventoryHost(entries: [entry("a", running: true), entry("b", running: false)])
        let inputs = WorkspaceEnvironmentInputs(
            servesMacVMs: true, servesLinuxVMs: true, countsContainers: true, nativeArch: "arm64",
            memory: .high, cpuCores: 8)
        let profile = await host.environmentProfile(inputs: inputs)
        #expect(profile.classes == [
            EnvironmentClassCapacity(
                environmentClass: .linuxContainer, nativeArches: ["arm64"], capacity: nil, inUse: 1),
        ])
        #expect(profile.hostPressure == HostPressure(cpuCores: 8, memory: .high))
        var off = inputs
        off.countsContainers = false
        #expect(await host.environmentProfile(inputs: off).classes.isEmpty)
    }

    @Test("families: containers, vms, all")
    func families() {
        #expect(WorkspaceFamilies.all == [.containers, .vms])
        #expect(!WorkspaceFamilies.containers.contains(.vms))
        #expect(WorkspaceOwnerKeep().containers == nil)
    }

    @Test("a pin lease round-trips as JSON and is fenced only by a newer generation of its owner")
    func pinLease() throws {
        let at = Date(timeIntervalSince1970: 1_000)
        let pin = WorkspacePinLease(owner: owner, ownerGeneration: 3, acquiredAt: at)
        let decoded = try JSONDecoder().decode(
            WorkspacePinLease.self, from: JSONEncoder().encode(pin))
        #expect(decoded == pin)
        let newer = WorkspacePinLease(owner: owner, ownerGeneration: 4, acquiredAt: at)
        let local = WorkspacePinLease(owner: owner, ownerGeneration: nil, acquiredAt: at)
        let other = WorkspacePinLease(
            owner: SessionID(rawValue: "ffffffff-bbbb-cccc-dddd-eeeeeeeeeeee"), ownerGeneration: 9,
            acquiredAt: at)
        #expect(pin.isFenced(by: newer))
        #expect(!newer.isFenced(by: pin))
        #expect(!pin.isFenced(by: local))
        #expect(!pin.isFenced(by: other))
    }
}

// MARK: - The shared guest gate transport

private actor RecordingDialer: HydrangeaGateGuestDialer {
    private(set) var policies: [HydrangeaGateWirePolicy] = []
    let batch: [HydrangeaGateRawEvent]

    init(batch: [HydrangeaGateRawEvent]) { self.batch = batch }

    func applyGatePolicy(_ policy: HydrangeaGateWirePolicy) async throws -> HydrangeaGateApplyResult {
        policies.append(policy)
        return HydrangeaGateApplyResult(
            supported: true, registeredSubjects: policy.bindings.count, mode: policy.mode.rawValue)
    }

    func streamGateEvents(onBatch: @Sendable @escaping ([HydrangeaGateRawEvent]) async -> Void)
        async throws
    {
        await onBatch(batch)
    }
}

private actor Batches {
    private(set) var received: [[HydrangeaGateRawEvent]] = []
    func add(_ batch: [HydrangeaGateRawEvent]) { received.append(batch) }
}

@Suite("Guest gate transport (C1 X1: one transport, an engine's dialer)")
struct HydrangeaGateGuestTransportTests {
    @Test("apply pushes the plan's mode, roots, rules and bindings, never its dropped roots")
    func apply() async throws {
        let dialer = RecordingDialer(batch: [])
        let transport = HydrangeaGateGuestTransport(dialer: dialer, generationID: "box-3")
        let rule = HydrangeaGateRule(subjectID: 7, read: false, write: true, enforce: true, path: "/w/a")
        let binding = HydrangeaGateBinding(containerID: "box", execID: "e1", subjectID: 7)
        let plan = HydrangeaGatePlan(
            mode: .enforce, roots: ["/w"], rules: [rule], bindings: [binding], droppedRoots: ["/x"])
        let result = try await transport.apply(plan)
        #expect(transport.generationID == "box-3")
        #expect(result == HydrangeaGateApplyResult(supported: true, registeredSubjects: 1, mode: "enforce"))
        #expect(await dialer.policies == [
            HydrangeaGateWirePolicy(mode: .enforce, roots: ["/w"], rules: [rule], bindings: [binding]),
        ])
    }

    @Test("events arrive as the dialer delivers them")
    func events() async throws {
        let event = HydrangeaGateRawEvent(
            seq: 1, subjectID: 7, pid: 42, kind: .write, action: .wouldDeny, comm: "sh", path: "/w/a")
        let transport = HydrangeaGateGuestTransport(
            dialer: RecordingDialer(batch: [event]), generationID: "g")
        let batches = Batches()
        try await transport.events { await batches.add($0) }
        #expect(await batches.received == [[event]])
    }
}

// MARK: - The container control-plane bring-up

private actor Binder: WorkspaceEndpointBinder {
    private(set) var binds: [WorkspaceControlChannel] = []
    let served: Bool
    let listening: Bool
    let tcpPort: UInt16

    init(served: Bool = true, listening: Bool = true, tcpPort: UInt16 = 4242) {
        self.served = served
        self.listening = listening
        self.tcpPort = tcpPort
    }

    func serves(_ endpoint: WorkspaceEndpointRef) async -> Bool { served }

    func bind(_ endpoint: WorkspaceEndpointRef, to channel: WorkspaceControlChannel) async throws
        -> WorkspaceControlChannel
    {
        binds.append(channel)
        if case .tcp(let host, 0) = channel { return .tcp(host: host, port: tcpPort) }
        return channel
    }

    func isListening(_ endpoint: WorkspaceEndpointRef, on channel: WorkspaceControlChannel) async
        -> Bool
    { listening }

    func noteHostShellSocket(_ endpoint: WorkspaceEndpointRef, path: String?) async {}
}

private actor Started {
    private(set) var specs: [ContainerSpec] = []
    func add(_ spec: ContainerSpec) { specs.append(spec) }
}

@Suite("Container control-plane bring-up (C1 X1: ContainerControlPlane in the SDK)")
struct WorkspaceControlPlaneBringUpTests {
    private let endpoint = WorkspaceEndpointRef(token: "t")

    private func spec(control: String? = "/tmp/ctl.sock") -> ContainerSpec {
        ContainerSpec(
            name: "box", image: "img", mounts: [], workdir: "/w", env: ["A": "1"], idleTimeout: 60,
            agentHomeStaging: "/s", agentHomeWritable: "/h",
            relayedSockets: control.map {
                [ContainerSpec.RelayedSocket(name: WorkspaceGuestContract.controlSocketName, hostPath: $0)]
            } ?? [])
    }

    private func bringUp(
        _ spec: ContainerSpec, _ order: WorkspaceControlChannelOrder, _ binder: Binder?,
        gateway: String? = "10.0.0.1", started: Started
    ) async throws -> WorkspaceControlPlane.Ready {
        try await WorkspaceControlPlane.bringUp(
            spec, order: order,
            binding: binder.map { WorkspaceEndpointBinding(binder: $0, endpoint: endpoint) },
            gatewayEnvironment: { host, port in ["CTL_HOST": host, "CTL_PORT": String(port)] },
            ensureRunning: { await started.add($0); return $0.name },
            sessionHostGateway: { gateway })
    }

    @Test("relay order: start first, then bind the relayed socket and check it listens")
    func relay() async throws {
        let binder = Binder()
        let started = Started()
        let ready = try await bringUp(spec(), .relayAfterStart, binder, started: started)
        #expect(ready.containerName == "box")
        #expect(ready.hostShellSocketPath == "/tmp/ctl.sock")
        #expect(await binder.binds == [.unixSocket(hostPath: "/tmp/ctl.sock")])
        #expect(await started.specs.map(\.env) == [["A": "1"]])
    }

    @Test("bind-first order: bind the gateway, bake its endpoint into the env, then start")
    func bindFirst() async throws {
        let binder = Binder()
        let started = Started()
        let ready = try await bringUp(spec(control: nil), .bindBeforeStart, binder, started: started)
        #expect(ready.hostShellSocketPath == nil)
        #expect(await binder.binds == [.tcp(host: "10.0.0.1", port: 0)])
        #expect(await started.specs.map(\.env) == [
            ["A": "1", "CTL_HOST": "10.0.0.1", "CTL_PORT": "4242"],
        ])
    }

    @Test("no binding, or an unserved one, only starts the container")
    func noBinding() async throws {
        for order in [WorkspaceControlChannelOrder.relayAfterStart, .bindBeforeStart] {
            let started = Started()
            let ready = try await bringUp(spec(), order, nil, started: started)
            #expect(ready.hostShellSocketPath == nil)
            let unserved = Binder(served: false)
            _ = try await bringUp(spec(), order, unserved, started: started)
            #expect(await unserved.binds.isEmpty)
            #expect(await started.specs.count == 2)
        }
    }

    @Test("an unreachable control plane fails loudly, with the spawn-failure wording")
    func failures() async {
        await #expect(throws: WorkspaceControlPlane.BringUpFailure.noControlSocket) {
            try await bringUp(spec(control: nil), .relayAfterStart, Binder(), started: Started())
        }
        await #expect(throws: WorkspaceControlPlane.BringUpFailure.notListening(path: "/tmp/ctl.sock")) {
            try await bringUp(spec(), .relayAfterStart, Binder(listening: false), started: Started())
        }
        await #expect(throws: WorkspaceControlPlane.BringUpFailure.noGateway) {
            try await bringUp(spec(), .bindBeforeStart, Binder(), gateway: nil, started: Started())
        }
        await #expect(throws: WorkspaceControlPlane.BringUpFailure.unboundPort) {
            try await bringUp(spec(), .bindBeforeStart, Binder(tcpPort: 0), started: Started())
        }
        #expect(WorkspaceControlPlane.BringUpFailure.notListening(path: "/p").message
            == "approval control socket /p is not listening (control endpoint unreachable)")
        #expect(WorkspaceControlPlane.BringUpFailure.noControlSocket.message
            == "containerized run has no control socket — the vsock control plane is mandatory")
    }
}
