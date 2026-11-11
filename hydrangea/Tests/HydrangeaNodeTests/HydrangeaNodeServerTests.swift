import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaCore
import HydrangeaTransfer
import HydrangeaMirror
@testable import HydrangeaNode

@Suite("HydrangeaNode server lifecycle")
struct HydrangeaNodeServerTests {
    @Test("Diagnostics resolves names from the durability data source")
    func diagnosticsProjectName() async {
        let namedID = UUID()
        let unnamedID = UUID()
        let dataSource = NodeTestDurabilityDataSource(projects: [
            .init(
                uuid: namedID,
                displayName: "Hydrangea SDK",
                rootPath: "/projects/sdk",
                defaultBranch: "main"),
            .init(
                uuid: unnamedID,
                displayName: "",
                rootPath: "/projects/lock-only",
                defaultBranch: "main"),
        ])
        let node = NodeTestRuntime(durabilityDataSource: dataSource).makeNode(enabled: [])

        #expect(await node.diagnostics.projectName(for: namedID) == "Hydrangea SDK")
        #expect(await node.diagnostics.projectName(for: unnamedID) == nil)
        #expect(await node.diagnostics.projectName(for: UUID()) == nil)
    }

    @Test("Node lifecycle feeds and clears its diagnostics log")
    func lifecycleDiagnosticsLog() async {
        let node = NodeTestRuntime().makeNode(enabled: [.lan])

        await node.start()
        let started = await node.diagnostics.logSnapshot()
        #expect(started.contains { $0.subsystem == .server && $0.message == "server up" })
        #expect(started.contains { $0.subsystem == .client && $0.message == "client connecting" })

        await node.stop()
        let stopped = await node.diagnostics.logSnapshot()
        #expect(stopped.contains {
            $0.subsystem == .client && $0.message == "client disconnected"
        })
        #expect(stopped.contains { $0.subsystem == .server && $0.message == "server down" })

        await node.diagnostics.clearLog()
        #expect(await node.diagnostics.logSnapshot().isEmpty)
    }

    @Test("A: superseded starts abandon the old generation", arguments: NodeTestSuspension.allCases)
    func supersededStart(suspension: NodeTestSuspension) async {
        let oldMethods: Set<ListenerTransport> = suspension == .tailnetLogin ? [.tailnet] : [.lan]
        let newMethods: Set<ListenerTransport> = suspension == .tailnetLogin ? [.lan] : [.tailnet]
        let runtime = NodeTestRuntime(suspension: suspension)
        let node = runtime.makeNode(enabled: oldMethods)

        let oldStart = Task { await node.start() }
        await runtime.gate.waitUntilReached()
        await node.stop()
        await node.restartTransports(NodeTestRuntime.selection(newMethods))
        await node.start()
        await runtime.gate.release()
        await oldStart.value

        #expect(await nodeTestEventually {
            await node.diagnostics.serverSnapshot().state == .running
        })
        let diagnostics = await node.diagnostics.serverSnapshot()
        let snapshot = runtime.snapshot()
        let abandoned = snapshot.listeners.filter { $0.generation == 1 }
        let committed = snapshot.listeners.filter { $0.generation == 2 }

        #expect(snapshot.hosts.count == 2)
        #expect(snapshot.committedGenerationIDs == [2])
        #expect(snapshot.listeners.filter(\.isLive).count == 1)
        #expect(abandoned.count == 1)
        #expect(abandoned.allSatisfy { !$0.isLive && $0.stopCalls == 1 })
        #expect(committed.count == 1)
        #expect(committed.allSatisfy {
            $0.isLive && $0.startCalls == 1 && $0.stopCalls == 0
                && newMethods.contains($0.transport)
        })
        #expect(snapshot.hosts[1].startCalls == 1)
        #expect(snapshot.hosts[1].stopCalls == 0)
        if suspension == .hostStart {
            #expect(snapshot.hosts[0].startCalls == 1)
            #expect(snapshot.hosts[0].stopCalls == 1)
        } else {
            #expect(snapshot.hosts[0].startCalls == 0)
            #expect(snapshot.hosts[0].stopCalls == 0)
            #expect(snapshot.tailnetStopCalls == 1)
        }
        #expect(diagnostics.state == .running)
        #expect(diagnostics.enabledTransports == newMethods)
        #expect(diagnostics.activeTransports == newMethods)
        #expect(diagnostics.lastError == nil)

        await node.stop()
    }

    @Test("B: one failed child preserves a running healthy listener")
    func partialListenerFailure() async {
        let runtime = NodeTestRuntime(listenerModes: [.tailnet: .fails("login refused")])
        let node = runtime.makeNode(enabled: [.lan, .tailnet])

        await node.start()

        let diagnostics = await node.diagnostics.serverSnapshot()
        let listeners = runtime.snapshot().listeners
        let failedRow = diagnostics.transportRows.first { $0.transport == .tailnet }
        #expect(diagnostics.state == .running)
        #expect(diagnostics.activeTransports == [.lan])
        #expect(diagnostics.lastError == nil)
        #expect(failedRow?.state == .unavailable)
        #expect(failedRow?.message == "Tailscale: login refused")
        #expect(listeners.filter(\.isLive).map(\.transport) == [.lan])
        #expect(listeners.first { $0.transport == .tailnet }?.startCalls == 1)

        await node.stop()
    }

    @Test("B: total listener failure preserves every row and commits nothing")
    func totalListenerFailure() async {
        let runtime = NodeTestRuntime(listenerModes: [
            .lan: .fails("port unavailable"),
            .tailnet: .fails("login refused"),
        ])
        let node = runtime.makeNode(enabled: [.lan, .tailnet])

        await node.start()

        let diagnostics = await node.diagnostics.serverSnapshot()
        let snapshot = runtime.snapshot()
        let rows = Dictionary(uniqueKeysWithValues: diagnostics.transportRows.map {
            ($0.transport, $0)
        })
        #expect(diagnostics.state == .off)
        #expect(diagnostics.activeTransports.isEmpty)
        #expect(diagnostics.lastError?.code == .noViableListener)
        #expect(rows[.lan]?.state == .unavailable)
        #expect(rows[.lan]?.message == "LAN: port unavailable")
        #expect(rows[.tailnet]?.state == .unavailable)
        #expect(rows[.tailnet]?.message == "Tailscale: login refused")
        #expect(snapshot.committedGenerationIDs.isEmpty)
        #expect(snapshot.listeners.allSatisfy { !$0.isLive && $0.stopCalls == 1 })

        await node.stop()
    }

    @Test("B: a retrying relay is viable but degraded")
    func retryingRelayIsDegraded() async {
        let runtime = NodeTestRuntime(
            relayInitialFailure: "Relay: dial failed Retrying…")
        let node = runtime.makeNode(enabled: [.relay])

        await node.start()

        let diagnostics = await node.diagnostics.serverSnapshot()
        let relay = diagnostics.transportRows.first { $0.transport == .relay }
        #expect(diagnostics.state == .running)
        #expect(diagnostics.lastError == nil)
        #expect(diagnostics.activeTransports.isEmpty)
        #expect(relay?.state == .degraded)
        #expect(relay?.message?.contains("Retrying") == true)
        #expect(runtime.snapshot().committedGenerationIDs == [1])

        await node.stop()
    }

    @Test("Committed teardown lets the real SyncHost stop every listener once")
    func realSyncHostOwnsCommittedListenerStop() async {
        let runtime = NodeTestRealSyncHostRuntime()
        let node = runtime.makeNode()

        await node.start()

        let running = await node.diagnostics.serverSnapshot()
        let started = runtime.snapshot()
        #expect(running.state == .running)
        #expect(started.commitCalls == 1)
        #expect(started.lanStartCalls == 1)
        #expect(started.relayStartCalls == 1)
        #expect(started.supplementalStartCalls == 1)

        await node.stop()

        let stopped = runtime.snapshot()
        #expect(stopped.lanStopCalls == 1)
        #expect(stopped.relayStopCalls == 1)
        #expect(stopped.supplementalStopCalls == 1)
        #expect(stopped.relaySocketCloseCalls == 1)
    }

    /// A load that returns after the world moved must not install what it loaded. Here the first
    /// start parks inside the identity load with identity A about to come back; a stop and a new
    /// start (the revision bump an identity reset also makes) mean identity B is what the node
    /// must run as. Before the fix the parked load installed A, cached it, and the generation
    /// committed under it — the deleted identity after a real reset.
    @Test("A parked identity load cannot install a superseded identity")
    func parkedIdentityLoadCannotInstallASupersededIdentity() async throws {
        let identities = IdentityBox(DeviceIdentity())
        let a = identities.current
        let provider = HydrangeaOwnerDeviceIDProvider()
        let durability = await MainActor.run { NodeTestDurabilityRuntime(ownerDeviceID: provider) }
        // Only the FIRST load parks: the second start must run all the way to a committed
        // generation while the stale load is still held, so that the stale load resumes last —
        // the ordering in which the old code overwrote the fresh identity.
        let runtime = NodeTestRuntime(
            suspension: .identityLoad,
            durabilityRuntimeFactory: HydrangeaDurabilityRuntimeFactory { _, _, _ in durability },
            ownerDeviceIDProvider: provider,
            identityOverride: { identities.current },
            identityLoadSuspensionLimit: 1)
        let node = runtime.makeNode(enabled: [.lan])

        let staleStart = Task { await node.start() }
        await runtime.gate.waitUntilReached()
        await node.stop()
        let b = DeviceIdentity()
        identities.current = b
        await node.start()
        await runtime.clientCommitSignal.waitUntilCount()
        #expect(provider.value() == b.hostID)

        await runtime.gate.release()
        await staleStart.value

        #expect(provider.value() == b.hostID)
        #expect(provider.value() != a.hostID)
        await node.stop()
    }
}

/// A host bridge witness that still owns one session's transcript. Tiers 1 and 2 stay app-side,
/// so this stands in for "this device answers for that session itself" — the case in which the
/// mirrored copy must never be consulted at all.
private actor NodeTestOwningHostDelegate: HydrangeaHostObservationDelegate {
    private let owned: SessionID
    private let batch: HydrangeaTranscriptBatch

    init(owned: SessionID, batch: HydrangeaTranscriptBatch) {
        self.owned = owned
        self.batch = batch
    }

    func hostSnapshot() async -> HydrangeaHostSnapshot {
        HydrangeaHostSnapshot(
            hostInfo: HostInfo(hostID: "owning-host", hostName: "Owning Host"),
            hostKind: .mac,
            capabilities: WireCapabilities(canModifyToolInput: false, allowAlwaysScopes: []),
            modelCatalog: .empty,
            intelligenceCatalog: .empty)
    }

    func sessionSummaries() async -> [WireSessionSummary] { [] }
    func sessionSnapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot? { nil }
    func dashboardSnapshot() async -> DashboardSnapshot { .empty }
    func sessionDiff(_ id: SessionID) async -> WireSessionDiff? { nil }
    func transcriptBatch(
        _ id: SessionID, afterSeq: UInt64
    ) async -> HydrangeaTranscriptBatch? {
        id == owned ? batch : nil
    }
    func hostEvents() async -> AsyncStream<HydrangeaHostEvent> { AsyncStream { $0.finish() } }
}

/// Node-side transcript mirroring (HYDRANGEA_SDK_DESIGN §5.5). Everything here is reachable only
/// through a borrowed `TranscriptMirrorStore`, and the suite's first duty is the inertness claim:
/// with no store injected — the default — no mirror serving tier is composed, the injected
/// transfer mirror source is left exactly as the caller supplied it, and a fetch answers
/// precisely what the host bridge answered, nil included.
@Suite("HydrangeaNode transcript mirroring")
struct HydrangeaNodeMirrorTests {
    private static let mirrored = SessionID(rawValue: "mirror-s1")

    private static func mirrorRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-node-mirror-\(UUID().uuidString)")
    }

    private static func header(_ id: SessionID, epoch: UInt64?) -> SessionHeader {
        SessionHeader(
            sessionID: id, backend: .claudeCode, worktree: "/tmp/wt",
            createdAt: Date(timeIntervalSince1970: 1_750_000_000), revertEpoch: epoch)
    }

    private static func event(_ id: SessionID, _ seq: UInt64) -> AgentEvent {
        AgentEvent(
            sessionID: id, seq: seq, at: Date(timeIntervalSince1970: 1_750_000_000),
            backend: .claudeCode, nativeType: nil,
            kind: .assistantText(
                TextChunk(messageID: "m\(seq)", text: "hi \(seq)", isPartial: false)))
    }

    /// A store holding seqs 1…3 of `mirrored`, stamped with revert epoch 4.
    private static func mirroredStore(root: URL) async throws -> TranscriptMirrorStore {
        let store = TranscriptMirrorStore(root: root)
        try await store.writeFull(
            mirrored, sourceDeviceID: "peer-a", header: header(mirrored, epoch: 4),
            events: [event(mirrored, 1), event(mirrored, 2), event(mirrored, 3)])
        return store
    }

    private static func dependencies() -> HydrangeaNodeServerDependencies {
        let delegate = NodeTestHostDelegate()
        return .live(hostObservation: delegate, hostControl: delegate)
    }

    @Test("An unmirrored session serves nothing, exactly as an unowned one does")
    func mirrorServingIsNilForAnUnmirroredSession() async {
        let root = Self.mirrorRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let serving = HydrangeaMirrorServing(store: TranscriptMirrorStore(root: root))

        #expect(await serving.transcriptBatch(Self.mirrored, afterSeq: 0) == nil)
        #expect(await serving.transcriptBatch(Self.mirrored, afterSeq: 7) == nil)
    }

    @Test("A mirrored session carries its header only when the fetch starts at the beginning")
    func mirrorServingCarriesTheHeaderOnlyFromTheStart() async throws {
        let root = Self.mirrorRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let serving = HydrangeaMirrorServing(store: try await Self.mirroredStore(root: root))

        let full = await serving.transcriptBatch(Self.mirrored, afterSeq: 0)
        #expect(full?.header?.sessionID == Self.mirrored)
        #expect(full?.revertEpoch == 4)
        #expect(full?.events.map(\.seq) == [1, 2, 3])

        let resumed = await serving.transcriptBatch(Self.mirrored, afterSeq: 2)
        #expect(resumed?.header == nil)
        #expect(resumed?.revertEpoch == 4)
        #expect(resumed?.events.map(\.seq) == [3])
    }

    @Test("The transfer mirror source withholds a mirror short of the requested prefix")
    func transferMirrorSourceWithholdsAnIncompletePrefix() async throws {
        let root = Self.mirrorRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await Self.mirroredStore(root: root)
        let source = HydrangeaNodeTransferMirrorSource(store: store)

        let short = await source.completeMirroredTranscript(
            sessionID: Self.mirrored, from: "peer-a", throughSeq: 4)
        let exact = await source.completeMirroredTranscript(
            sessionID: Self.mirrored, from: "peer-a", throughSeq: 3)
        let absent = await source.completeMirroredTranscript(
            sessionID: SessionID(rawValue: "never-mirrored"), from: "peer-a", throughSeq: 1)
        let mirroredURL = await store.url(Self.mirrored)

        #expect(short == nil)
        #expect(exact == mirroredURL)
        #expect(absent == nil)
    }

    @Test("With no borrowed store the node composes no mirror tier and swaps no transfer source")
    func dependenciesWithoutAStoreAreInert() async {
        let dependencies = Self.dependencies()

        #expect(dependencies.mirrorStore == nil)
        #expect(dependencies.mirrorServing == nil)
        #expect(dependencies.transferMirrorSource is EmptyHydrangeaTransferMirrorSource)

        let normalized = dependencies.withNodeOwnedTransferMirrorSource()
        #expect(normalized.mirrorServing == nil)
        #expect(normalized.transferMirrorSource is EmptyHydrangeaTransferMirrorSource)
    }

    @Test("A borrowed store composes the mirror tier and the store-backed transfer source")
    func dependenciesWithAStoreComposeTheMirrorTier() async {
        let root = Self.mirrorRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var dependencies = Self.dependencies()
        dependencies.mirrorStore = TranscriptMirrorStore(root: root)

        #expect(dependencies.mirrorServing != nil)
        #expect(dependencies.transferMirrorSource is EmptyHydrangeaTransferMirrorSource)

        let normalized = dependencies.withNodeOwnedTransferMirrorSource()
        #expect(normalized.transferMirrorSource is HydrangeaNodeTransferMirrorSource)
    }

    @Test("With no mirror serving a fetch answers exactly what the host bridge answered")
    func adapterWithoutMirrorServingReturnsTheBridgeAnswer() async {
        let owned = SessionID(rawValue: "owned-s1")
        let delegate = NodeTestOwningHostDelegate(
            owned: owned,
            batch: HydrangeaTranscriptBatch(
                header: Self.header(owned, epoch: 9), revertEpoch: 9,
                events: [Self.event(owned, 1)]))
        let node = NodeTestRuntime().makeNode(enabled: [.lan])
        let adapter = HydrangeaServerBridgeAdapter(
            node: node,
            generationID: 1,
            hostBridge: HydrangeaHostDelegateBridge(
                observation: delegate, control: nil),
            transferPayloadsAvailable: false)

        let ownedAnswer = await adapter.transcriptEvents(owned, afterSeq: 0)
        #expect(ownedAnswer?.header?.sessionID == owned)
        #expect(ownedAnswer?.events.map { $0.seq } == [1])
        #expect(await adapter.transcriptEvents(Self.mirrored, afterSeq: 0) == nil)
    }

    /// The app injects itself as the host bridge, so the node's live-view delegate never reaches
    /// `HydrangeaHostDelegateBridge`. The adapter must advertise it anyway, or every viewer hides
    /// its live panels (Screen, Shell, Terminal, Files).
    @Test("A node live-view delegate advertises live views over any host bridge")
    func adapterAdvertisesTheNodeLiveViewDelegate() async {
        struct RefusingLiveViews: HydrangeaLiveViewDelegate {
            func openLiveView(
                _ request: HydrangeaLiveViewRequest, sink: HydrangeaLiveViewSink
            ) async throws -> any HydrangeaLiveViewProducer {
                throw LiveViewTerminated(reason: .unsupported)
            }
        }
        let delegate = NodeTestOwningHostDelegate(
            owned: SessionID(rawValue: "owned-s1"),
            batch: HydrangeaTranscriptBatch(header: nil, revertEpoch: 0, events: []))
        let node = NodeTestRuntime().makeNode(enabled: [.lan])
        func adapter(liveViews: (any HydrangeaLiveViewDelegate)?) -> HydrangeaServerBridgeAdapter {
            HydrangeaServerBridgeAdapter(
                node: node,
                generationID: 1,
                hostBridge: HydrangeaHostDelegateBridge(observation: delegate, control: nil),
                transferPayloadsAvailable: false,
                liveViews: liveViews)
        }

        #expect(await adapter(liveViews: nil).capabilities.canServeLiveViews == false)
        #expect(await adapter(liveViews: RefusingLiveViews()).capabilities.canServeLiveViews)
    }

    @Test("The mirrored copy is consulted only for a session the bridge declines")
    func adapterConsultsTheMirrorOnlyAfterTheBridgeDeclines() async throws {
        let root = Self.mirrorRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let owned = SessionID(rawValue: "owned-s1")
        let delegate = NodeTestOwningHostDelegate(
            owned: owned,
            batch: HydrangeaTranscriptBatch(
                header: Self.header(owned, epoch: 9), revertEpoch: 9,
                events: [Self.event(owned, 1)]))
        let node = NodeTestRuntime().makeNode(enabled: [.lan])
        let adapter = HydrangeaServerBridgeAdapter(
            node: node,
            generationID: 1,
            hostBridge: HydrangeaHostDelegateBridge(
                observation: delegate, control: nil),
            transferPayloadsAvailable: false,
            mirrorServing: HydrangeaMirrorServing(
                store: try await Self.mirroredStore(root: root)))

        let ownedAnswer = await adapter.transcriptEvents(owned, afterSeq: 0)
        #expect(ownedAnswer?.revertEpoch == 9)
        #expect(ownedAnswer?.events.map { $0.seq } == [1])

        let mirroredAnswer = await adapter.transcriptEvents(Self.mirrored, afterSeq: 0)
        #expect(mirroredAnswer?.header?.sessionID == Self.mirrored)
        #expect(mirroredAnswer?.revertEpoch == 4)
        #expect(mirroredAnswer?.events.map { $0.seq } == [1, 2, 3])

        #expect(await adapter.transcriptEvents(SessionID(rawValue: "neither"), afterSeq: 0) == nil)
    }

    @Test("The generation ticker is installed once and dropped on stop")
    func mirrorPolicyTickerIsIdempotent() async {
        let root = Self.mirrorRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let policy = HydrangeaMirrorPolicy(
            store: TranscriptMirrorStore(root: root),
            fetch: { _, _, _ in AsyncStream { $0.finish() } })

        #expect(await policy.isTicking == false)
        await policy.start()
        await policy.start()
        #expect(await policy.isTicking)
        await policy.stop()
        await policy.stop()
        #expect(await policy.isTicking == false)
    }

    @Test("Prioritizing a mirror is a no-op on a route that does not own mirroring")
    func prioritizeMirrorReturnsWithoutAPolicy() async {
        let node = NodeTestRuntime().makeNode(enabled: [.lan])

        await node.prioritizeMirror(HydrangeaMirrorPrioritizeRequest(
            sessionID: Self.mirrored, lastSeq: 3, revertEpoch: 4,
            archived: false, ownerDeviceID: "peer-a"))
    }

    // MARK: - Interactive open (§5.5 "prioritize"): the await, and the relay exclusion

    /// One presence entry. `sessions` is deliberately empty so `reconcile` records the snapshot
    /// the candidate list is derived from without also starting a speculative fetch — leaving
    /// `prioritize` as the only thing that can issue one.
    private static func mirrorPeer(
        _ deviceID: String, transport: SyncTransportHint?, connected: Bool = true
    ) -> MeshPeer {
        MeshPeer(
            deviceID: deviceID, label: deviceID, kind: .mac, connected: connected,
            transport: transport)
    }

    private static func mirrorSnapshot(_ peers: [MeshPeer]) -> HydrangeaPeerSnapshot {
        HydrangeaPeerSnapshot(generationID: 1, sequence: 1, peers: peers)
    }

    /// The open the interactive path asks for: `mirrored` at the owner's tip, nothing held yet.
    private static func mirrorRef() -> TranscriptSyncCoordinator.SessionRef {
        TranscriptSyncCoordinator.SessionRef(
            sessionID: mirrored, lastSeq: 3, revertEpoch: 4, archived: false,
            ownerDeviceID: "peer-a")
    }

    /// A policy whose holder serves `mirrored`'s full history — but not until the gate is
    /// released, so the caller's await can be observed as an await instead of inferred from the
    /// result it eventually returns.
    private static func gatedPolicy(
        store: TranscriptMirrorStore, fetch gate: NodeTestGatedMirrorFetch
    ) -> HydrangeaMirrorPolicy {
        HydrangeaMirrorPolicy(store: store, fetch: { sessionID, _, _ in
            AsyncStream { continuation in
                Task {
                    await gate.enter()
                    continuation.yield(.chunk(TranscriptChunk(
                        requestID: "r1", sessionID: sessionID, batchIndex: 0,
                        events: [
                            Self.event(sessionID, 1), Self.event(sessionID, 2),
                            Self.event(sessionID, 3),
                        ])))
                    continuation.yield(.complete(TranscriptFetchComplete(
                        requestID: "r1", sessionID: sessionID, throughSeq: 3,
                        headerJSON: try? Self.header(sessionID, epoch: 4).encodedForWire(),
                        revertEpoch: 4)))
                    continuation.finish()
                }
            }
        })
    }

    /// The interactive-open contract the pane depends on: `prioritize` returns only once the
    /// fetch it started has settled. Returning early would render the pane against a mirror that
    /// is still empty (the "empty flash"); never returning would hang the open. The gate holds
    /// the fetch open so both failure modes are distinguishable from success.
    @Test("An interactive open returns only once the fetch it started has settled")
    func prioritizeAwaitsTheFetchItStarted() async {
        let root = Self.mirrorRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TranscriptMirrorStore(root: root)
        let gate = NodeTestGatedMirrorFetch()
        let settled = NodeTestCompletionFlag()
        let policy = Self.gatedPolicy(store: store, fetch: gate)
        await policy.reconcile(from: Self.mirrorSnapshot([
            Self.mirrorPeer("peer-a", transport: .lan),
        ]))

        let open = Task {
            await policy.prioritize(Self.mirrorRef())
            await settled.set()
        }
        // The open reaches the holder — so its suspension below is a real await on this fetch,
        // not merely a task that has yet to be scheduled.
        #expect(await nodeTestEventually { await gate.calls == 1 })
        for _ in 0..<50 { await Task.yield() }
        #expect(await settled.isSet == false)
        #expect(await store.heldSeq(Self.mirrored) == 0)

        await gate.release()
        await open.value

        #expect(await settled.isSet)
        #expect(await gate.calls == 1)
        #expect(await store.heldSeq(Self.mirrored) == 3)
    }

    /// The one rule the node arm enforces in its own code rather than sharing the app's: proactive
    /// mirroring — interactive opens included — talks only to a connected holder with a direct
    /// transport. With no such holder the open returns at once (no completion waiter registered,
    /// so it cannot hang) and issues no fetch; the gate is never released here, so a fetch that
    /// did get issued would show up as a hang rather than pass silently.
    @Test("With no direct holder an interactive open returns at once and fetches nothing")
    func prioritizeSkipsHoldersWithoutADirectPath() async {
        let root = Self.mirrorRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TranscriptMirrorStore(root: root)
        let gate = NodeTestGatedMirrorFetch()
        let policy = Self.gatedPolicy(store: store, fetch: gate)

        // Before any presence has arrived there is nothing to derive candidates from.
        await policy.prioritize(Self.mirrorRef())

        // Relay-only, transport-less and disconnected holders are all excluded.
        await policy.reconcile(from: Self.mirrorSnapshot([
            Self.mirrorPeer("peer-a", transport: .relay),
            Self.mirrorPeer("peer-b", transport: nil),
            Self.mirrorPeer("peer-c", transport: .lan, connected: false),
        ]))
        await policy.prioritize(Self.mirrorRef())

        // And a stop drops the retained presence, so a later open is back to the no-presence case.
        await policy.stop()
        await policy.prioritize(Self.mirrorRef())

        #expect(await gate.calls == 0)
        #expect(await store.heldSeq(Self.mirrored) == 0)
    }
}

/// Holds a mirror fetch open until the test releases it, and counts the fetches issued. Lets the
/// node-side interactive-open path be observed as an await rather than inferred from its result.
private actor NodeTestGatedMirrorFetch {
    private(set) var calls = 0
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func enter() async {
        calls += 1
        guard !released else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        released = true
        let pending = waiters
        waiters = []
        for waiter in pending { waiter.resume() }
    }
}

/// One-bit completion record: written from inside the task under test, read from outside it.
private actor NodeTestCompletionFlag {
    private(set) var isSet = false

    func set() { isSet = true }
}

// MARK: - Retained-restore-roots fleet gate (stage 2a)

/// Pure aggregation, no node and no I/O — these pin the *policy* of the third fleet gate, which is
/// the part a refactor could quietly widen or narrow while the readout still looked plausible.
///
/// The denominator is the thing under test here. It is deliberately not `cryptoFloor`'s, and the
/// difference only shows up on the two rows an allowlist would drop: an offline shard holder and a
/// device whose `kind` this build has never heard of.
@Suite("Hydrangea retained-restore-roots gate")
struct HydrangeaRetainedRestoreRootsGateTests {
    private let instant = Date(timeIntervalSince1970: 1_704_164_645)

    /// Every non-phone device attested — including one that has been offline since it attested,
    /// because the sticky date is what the gate reads.
    @Test func retainedRestoreRootsPassesWhenEveryNonPhoneDeviceAttested() {
        let mac = device("mac", kind: .mac, observation: attested())
        // No `observedAt`/live re-advertisement beyond the sticky date: a long-offline holder.
        let cloud = device("cloud", kind: .cloud, observation: PeerWireObservation(
            canRestoreHydrangeaRetainedRootsV1At: instant.addingTimeInterval(-3600),
            lastAdvertisedCanRestoreHydrangeaRetainedRootsV1: true))

        let gate = HydrangeaFleetGateSummary(pairedDevices: [mac, cloud]).retainedRestoreRoots
        #expect(gate.applicable == 2)
        #expect(gate.confirmed == 2)
        #expect(gate.unattested.isEmpty)
        #expect(gate.regressed.isEmpty)
        #expect(gate.status == .passing)
        #expect(gate.passes)
        // The oldest evidence is the offline holder's, so a stale attestation stays visible.
        #expect(gate.oldestConfirmation == instant.addingTimeInterval(-3600))
    }

    /// One Mac that never advertised the capability blocks the gate and is named, not counted.
    @Test func retainedRestoreRootsBlocksOnAnUnattestedMac() {
        let attestedMac = device("mac-a", kind: .mac, observation: attested())
        let silent = device("mac-b", kind: .mac, observation: nil)
        // Present but never affirmative: still never-seen, not a claim that it cannot.
        let quiet = device("mac-c", kind: .mac, observation: PeerWireObservation(
            maxDecodableWireDialect: 2, observedAt: instant))

        let gate = HydrangeaFleetGateSummary(pairedDevices: [attestedMac, silent, quiet])
            .retainedRestoreRoots
        #expect(gate.applicable == 3)
        #expect(gate.confirmed == 1)
        #expect(gate.unattested == ["mac-b", "mac-c"])
        #expect(gate.regressed.isEmpty)
        #expect(gate.status == .failing)
        #expect(gate.passes == false)
    }

    /// Confirmed-then-stopped is a rollback: the sticky date keeps it out of `unattested`, so
    /// `passes` has to consult `regressed` or a fleet visibly moving backwards reads as ready.
    @Test func retainedRestoreRootsListsRegressedDevicesAndBlocks() {
        let rolledBack = device("mac-rolled-back", kind: .mac, observation: PeerWireObservation(
            canRestoreHydrangeaRetainedRootsV1At: instant,
            lastAdvertisedCanRestoreHydrangeaRetainedRootsV1: false,
            observedAt: instant.addingTimeInterval(60)))
        let gate = HydrangeaFleetGateSummary(pairedDevices: [rolledBack]).retainedRestoreRoots

        #expect(gate.confirmed == 1)
        #expect(gate.unattested.isEmpty)
        #expect(gate.regressed == ["mac-rolled-back"])
        #expect(gate.status == .failing)
        #expect(gate.passes == false)
    }

    /// The denominator is a *denylist*, not `cryptoFloor`'s `canOwnSessions` allowlist. A phone
    /// holds no shards and advertises `false` truthfully forever, so counting it would make the
    /// gate unpassable; a device of an unknown future kind might well be an old shard holder, and
    /// dropping it would let the gate read green over exactly the device most at risk.
    @Test func retainedRestoreRootsExcludesPhonesButIncludesUnknownKinds() {
        let attestedMac = device("mac", kind: .mac, observation: attested())
        let phone = device("phone", kind: .iphone, observation: PeerWireObservation(
            maxDecodableWireDialect: 2, observedAt: instant))
        let future = device("mystery", kind: PeerKind(rawValue: "vision"), observation: nil)

        let withPhone = HydrangeaFleetGateSummary(pairedDevices: [attestedMac, phone])
        #expect(withPhone.retainedRestoreRoots.applicable == 1)
        #expect(withPhone.retainedRestoreRoots.unattested.isEmpty)
        #expect(withPhone.retainedRestoreRoots.passes)

        let withFuture = HydrangeaFleetGateSummary(pairedDevices: [attestedMac, phone, future])
        // The unknown kind is in — conservatively — even though `canOwnSessions` is false for it.
        #expect(future.kind.canOwnSessions == false)
        #expect(withFuture.retainedRestoreRoots.applicable == 2)
        #expect(withFuture.retainedRestoreRoots.unattested == ["mystery"])
        #expect(withFuture.retainedRestoreRoots.passes == false)
        // …and `cryptoFloor` keeps its narrower denominator, unchanged by any of this.
        #expect(withFuture.cryptoFloor.applicable == 1)
    }

    /// An empty denominator must not vacuously pass — a host with nothing paired has proven
    /// nothing — while a per-channel row with nothing to prove reads as `.notApplicable` rather
    /// than as a standing failure nobody can act on.
    @Test func retainedRestoreRootsNeverPassesVacuouslyAndKeepsPerChannelNotApplicable() {
        let empty = HydrangeaFleetGateSummary(pairedDevices: []).retainedRestoreRoots
        #expect(empty.applicable == 0)
        #expect(empty.status == .notApplicable)
        #expect(empty.passes == false)

        let phone = device("beta-phone", kind: .iphone, observation: PeerWireObservation(
            maxDecodableWireDialect: 2, channel: .beta, observedAt: instant))
        let mac = device("release-mac", kind: .mac, observation: PeerWireObservation(
            canRestoreHydrangeaRetainedRootsV1At: instant,
            lastAdvertisedCanRestoreHydrangeaRetainedRootsV1: true,
            maxDecodableWireDialect: 2, channel: .release, observedAt: instant))
        let gate = HydrangeaFleetGateSummary(pairedDevices: [phone, mac])

        let beta = gate.byChannel.first { $0.channel == .beta }
        #expect(beta?.retainedRestoreRoots.applicable == 0)
        #expect(beta?.retainedRestoreRoots.status == .notApplicable)
        let release = gate.byChannel.first { $0.channel == .release }
        #expect(release?.retainedRestoreRoots.status == .passing)
        // Fleet-wide the phone is out of the denominator, so the Mac alone carries the gate.
        #expect(gate.retainedRestoreRoots.applicable == 1)
        #expect(gate.retainedRestoreRoots.passes)
    }

    private func attested() -> PeerWireObservation {
        PeerWireObservation(
            canOpenSealedV2At: instant, lastAdvertisedCanOpenSealedV2: true,
            canRestoreHydrangeaRetainedRootsV1At: instant,
            lastAdvertisedCanRestoreHydrangeaRetainedRootsV1: true,
            maxDecodableWireDialect: 2, observedAt: instant)
    }

    private func device(
        _ id: String, kind: PeerKind, observation: PeerWireObservation?
    ) -> HydrangeaPairedDevice {
        HydrangeaPairedDevice(
            deviceID: id, label: id, staticPublicKey: Data([1]), scope: .control,
            pairedAt: instant, kind: kind, capabilities: .hostAndAgents,
            wireObservation: observation)
    }
}

/// The Stage-2b `.full` capability, built from a fleet reading and a lifecycle row.
///
/// These pin the *fail-closed* half of the design, which is the half that has no safe default: a
/// policy is a complete claim, and every path that cannot make one has to hand the store nil rather
/// than something partial. A bug here does not look like a crash — it looks like a `.full` pass
/// quietly deleting on a fleet that never proved it could restore what was deleted.
@Suite("Hydrangea full-mode GC authorization")
struct HydrangeaFullModeAuthorizationTests {
    private let instant = Date(timeIntervalSince1970: 1_704_164_645)

    /// A single never-attested Mac is enough. Nothing about "most of the fleet is ready" is a
    /// weaker form of authorization — there is no weaker form.
    @Test func fullModeAuthorizationDeclinesOnAnUnattestedFleet() {
        let authorization = HydrangeaNode.garbageCollectionFullModeAuthorization(
            pairedDevices: [
                device("mac-a", kind: .mac, observation: attested()),
                device("mac-b", kind: .mac, observation: nil),
            ],
            localDeviceID: "local-mac",
            row: row(),
            now: instant)

        #expect(authorization.policy == nil)
        #expect(authorization.gate.passes == false)
        // Named, so the diagnostics built from this can say which device to go look at.
        #expect(authorization.gate.unattested == ["mac-b"])
    }

    /// Attested-then-stopped. The sticky date keeps this device out of `unattested`, so an
    /// authorization that only consulted that list would read a fleet moving backwards as ready.
    @Test func fullModeAuthorizationDeclinesOnARegressedDevice() {
        let authorization = HydrangeaNode.garbageCollectionFullModeAuthorization(
            pairedDevices: [
                device("mac-a", kind: .mac, observation: attested()),
                device("mac-rolled-back", kind: .mac, observation: PeerWireObservation(
                    canRestoreHydrangeaRetainedRootsV1At: instant,
                    lastAdvertisedCanRestoreHydrangeaRetainedRootsV1: false,
                    observedAt: instant.addingTimeInterval(60))),
            ],
            localDeviceID: "local-mac",
            row: row(),
            now: instant)

        #expect(authorization.policy == nil)
        #expect(authorization.gate.unattested.isEmpty)
        #expect(authorization.gate.regressed == ["mac-rolled-back"])
    }

    /// Nobody paired proves nothing, so it must not authorize. This is the case a "no failures
    /// found" reading of the gate would get exactly backwards.
    @Test func fullModeAuthorizationDeclinesOnAnEmptyDenominator() {
        let empty = HydrangeaNode.garbageCollectionFullModeAuthorization(
            pairedDevices: [], localDeviceID: "local-mac", row: row(), now: instant)
        #expect(empty.policy == nil)
        #expect(empty.gate.applicable == 0)
        #expect(empty.gate.status == .notApplicable)

        // A fleet of nothing but phones is the same emptiness wearing a disguise: every one of
        // them is out of the denominator, so there is still no device standing behind the claim.
        let phonesOnly = HydrangeaNode.garbageCollectionFullModeAuthorization(
            pairedDevices: [
                device("phone-a", kind: .iphone, observation: nil),
                device("phone-b", kind: .iphone, observation: nil),
            ],
            localDeviceID: "local-mac",
            row: row(),
            now: instant)
        #expect(phonesOnly.policy == nil)
        #expect(phonesOnly.gate.applicable == 0)
    }

    /// The roster follows the gate's denominator exactly — a denylist, not `cryptoFloor`'s
    /// allowlist. The phone is out because it truthfully advertises `false` forever; the device of
    /// a kind this build has never heard of is in, because it might be an old shard holder and
    /// dropping it would authorize deletion over precisely the device most at risk.
    @Test func fullModeAuthorizationConstructsOverAnAttestedFleetExcludingPhones() throws {
        let mac = device("mac", kind: .mac, observation: attested())
        let phone = device("phone", kind: .iphone, observation: PeerWireObservation(
            maxDecodableWireDialect: 2, observedAt: instant))
        let future = device("mystery", kind: PeerKind(rawValue: "vision"), observation: attested())

        let authorization = HydrangeaNode.garbageCollectionFullModeAuthorization(
            pairedDevices: [mac, phone, future], localDeviceID: "local-mac",
            row: row(), now: instant)
        let policy = try #require(authorization.policy)

        #expect(authorization.gate.passes)
        #expect(future.kind.canOwnSessions == false)
        #expect(policy.applicableDeviceIDs == ["mac", "mystery"])
        #expect(policy.localDeviceID == "local-mac")
        #expect(policy.fleetSnapshotAt == instant)
        #expect(policy.projectLifecycle == .active)
        #expect(policy.retainedRootFormatVersion == HydrangeaHeadRetention.version)
        // K comes from `HydrangeaRetention`'s default rather than a second constant here, so
        // raising the shipped floor cannot leave the authorization quoting the old one.
        #expect(policy.snapshotManifestsPerChain == HydrangeaRetention().snapshotManifestsPerChain)
    }

    /// Archived rows are carried, not filtered. The store reads an absent session as `unknown` and
    /// retires nothing for it, which is only a safe reading because the batch it was given is
    /// complete — dropping archived rows here would turn a deliberate refusal into a silent one.
    @Test func fullModeAuthorizationCarriesLifecycleRowsIncludingArchived() throws {
        let authorization = HydrangeaNode.garbageCollectionFullModeAuthorization(
            pairedDevices: [device("mac", kind: .mac, observation: attested())],
            localDeviceID: "local-mac",
            row: HydrangeaRetentionProjectInventory(
                projectUUID: UUID(uuidString: "44444444-4444-4444-4444-444444444444")!,
                lifecycle: .archived,
                sessions: [
                    .init(sessionID: "session-b", lifecycle: .archived),
                    .init(sessionID: "session-a", lifecycle: .active),
                ]),
            now: instant)
        let policy = try #require(authorization.policy)

        #expect(policy.projectLifecycle == .archived)
        #expect(policy.sessionLifecycles == [
            .init(sessionID: "session-a", lifecycle: .active),
            .init(sessionID: "session-b", lifecycle: .archived),
        ])
        #expect(policy.lifecycle(ofSession: "session-b") == .archived)
        #expect(policy.lifecycle(ofSession: "never-heard-of-it") == .unknown)
    }

    /// The digest names a roster, so it has to be a function of the set and nothing else — two
    /// hosts that observed the same fleet in a different order have to agree — and it has to be
    /// unable to confuse two different rosters, which is what the length prefix buys.
    @Test func fullModeAuthorizationRosterDigestIsDeterministicAndOrderIndependent() throws {
        let alpha = device("mac-a", kind: .mac, observation: attested())
        let beta = device("mac-b", kind: .mac, observation: attested())
        let ordered = try #require(HydrangeaNode.garbageCollectionFullModeAuthorization(
            pairedDevices: [alpha, beta], localDeviceID: "local-mac",
            row: row(), now: instant).policy)
        let reversed = try #require(HydrangeaNode.garbageCollectionFullModeAuthorization(
            pairedDevices: [beta, alpha], localDeviceID: "local-mac",
            row: row(), now: instant).policy)

        #expect(ordered.applicableDeviceIDs == ["mac-a", "mac-b"])
        #expect(ordered.applicableDeviceIDs == reversed.applicableDeviceIDs)
        #expect(ordered.rosterDigest == reversed.rosterDigest)

        // The recipe itself, pinned: length-prefixed IDs concatenated, then SHA-256 hex.
        #expect(ordered.rosterDigest
            == HydrangeaCrypto.blobID(Data("5:mac-a5:mac-b".utf8)))
        // …and the reason for the prefix. A plain separator would digest these two identically,
        // and a digest that cannot tell two rosters apart is worse than none: it would vouch,
        // confidently, for a fleet that was never consulted.
        #expect(HydrangeaGCFullModePolicy.rosterDigest(for: ["a\nb"])
            != HydrangeaGCFullModePolicy.rosterDigest(for: ["a", "b"]))
        #expect(HydrangeaGCFullModePolicy.rosterDigest(for: ["b", "a", "a"])
            == HydrangeaGCFullModePolicy.rosterDigest(for: ["a", "b"]))
        // Different rosters, different digests — including the subset case, where a shrinking
        // fleet must not keep quoting the digest it had when it was larger.
        #expect(HydrangeaGCFullModePolicy.rosterDigest(for: ["mac-a"]) != ordered.rosterDigest)
    }

    /// Nothing survives a pass. The scheduler rebuilds this per due project precisely so that a
    /// device which dropped out of the gate since the last pass is noticed on the next one, and the
    /// only way to keep that true is for the authorization to hold no state at all.
    @Test func fullModeAuthorizationIsRecomputedRatherThanCarried() throws {
        let fleet = [device("mac", kind: .mac, observation: attested())]
        let early = try #require(HydrangeaNode.garbageCollectionFullModeAuthorization(
            pairedDevices: fleet, localDeviceID: "local-mac", row: row(), now: instant).policy)
        let later = try #require(HydrangeaNode.garbageCollectionFullModeAuthorization(
            pairedDevices: fleet, localDeviceID: "local-mac", row: row(),
            now: instant.addingTimeInterval(3_600)).policy)

        // Same fleet, so the same roster — but each pass quotes its own `now`, never an older one.
        #expect(early.fleetSnapshotAt == instant)
        #expect(later.fleetSnapshotAt == instant.addingTimeInterval(3_600))
        #expect(early.rosterDigest == later.rosterDigest)

        // A newcomer that has not attested flips the very next authorization to nil. No part of
        // the passing read above carries into it.
        let joined = HydrangeaNode.garbageCollectionFullModeAuthorization(
            pairedDevices: fleet + [device("newcomer", kind: .mac, observation: nil)],
            localDeviceID: "local-mac",
            row: row(),
            now: instant)
        #expect(joined.policy == nil)
        #expect(joined.gate.unattested == ["newcomer"])
    }

    /// End to end on the due path, with nothing paired: the scheduler builds an authorization for
    /// each due project, forwards it — nil here, because an empty denominator never passes — and
    /// republishes the status against the project the pass actually covered.
    @Test("GC scheduler threads a per-project authorization, fail-closed on an unproven fleet")
    func garbageCollectionThreadsAnAuthorizationPerDueProject() async throws {
        let first = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        let second = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
        let date = FullModeAuthorizationDateProbe(Date(timeIntervalSince1970: 1_800_000_000))
        let clock = NodeTestClockProbe()
        let provider = HydrangeaOwnerDeviceIDProvider()
        let dataSource = NodeTestDurabilityDataSource(retentionRows: [
            .init(projectUUID: second, lifecycle: .archived, sessions: [
                .init(sessionID: "archived", lifecycle: .archived)
            ]),
            .init(projectUUID: first, lifecycle: .active, sessions: []),
        ])
        let durability = await MainActor.run {
            NodeTestDurabilityRuntime(ownerDeviceID: provider)
        }
        let runtime = NodeTestRuntime(
            durabilityDataSource: dataSource,
            durabilityRuntimeFactory: NodeTestDurabilityFactoryProbe(runtime: durability).factory,
            garbageCollectionMode: .orphanOnly,
            now: { date.now() },
            ownerDeviceIDProvider: provider,
            timeoutClock: clock)
        let node = runtime.makeNode(enabled: [])
        await node.start()
        await clock.waitUntilSleeping(duration: .seconds(10))
        let deviceID = try #require(provider.value())
        date.set(Date(timeIntervalSince1970: 1_800_000_000).addingTimeInterval(
            HydrangeaNode.garbageCollectionInitialDelay
                + HydrangeaNode.garbageCollectionJitter(deviceID: deviceID)))

        await releaseFullModeAuthorizationProducerTurn(clock)
        await durability.garbageCollectionOutcomeRecorded.waitUntilCount(1)
        while await node.diagnostics.garbageCollectionSnapshot().projects.count != 1 {
            await Task.yield()
        }
        let afterFirst = try #require(
            await node.diagnostics.garbageCollectionSnapshot().lastFullModePolicy)
        #expect(afterFirst.projectUUID == first)
        #expect(afterFirst.constructible == false)
        #expect(afterFirst.applicableDeviceCount == 0)
        #expect(afterFirst.unattestedDeviceIDs.isEmpty)
        #expect(afterFirst.regressedDeviceIDs.isEmpty)

        await releaseFullModeAuthorizationProducerTurn(clock)
        await durability.garbageCollectionOutcomeRecorded.waitUntilCount(2)
        while await node.diagnostics.garbageCollectionSnapshot().projects.count != 2 {
            await Task.yield()
        }
        // Rebuilt, not reused: the status names the project *this* pass collected, which a value
        // carried over from the first pass could not do.
        let afterSecond = try #require(
            await node.diagnostics.garbageCollectionSnapshot().lastFullModePolicy)
        #expect(afterSecond.projectUUID == second)
        #expect(afterSecond.constructible == false)

        let calls = await durability.garbageCollectionCalls()
        #expect(calls.map(\.projectUUID) == [first, second])
        // The argument reached the runtime on every pass, nil — the shape the store refuses on —
        // rather than being dropped somewhere in the forwarding.
        #expect(calls.allSatisfy { $0.fullModePolicy == nil })

        await node.stop()
    }

    /// Positive end to end: an attested paired fleet produces a complete non-nil policy inside
    /// the producing-runtime admission and the runtime stub observes every authorization field.
    @Test("GC scheduler threads a complete policy for an attested fleet")
    func garbageCollectionThreadsACompletePolicyForAnAttestedFleet() async throws {
        let project = UUID(uuidString: "55555555-5555-5555-5555-555555555555")!
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let date = FullModeAuthorizationDateProbe(start)
        let clock = NodeTestClockProbe()
        let provider = HydrangeaOwnerDeviceIDProvider()
        let pairedRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
            "hydrangea-full-mode-paired-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: pairedRoot) }
        try FileManager.default.createDirectory(at: pairedRoot, withIntermediateDirectories: true)
        let pairedStoreURL = pairedRoot.appendingPathComponent("paired-devices.json")
        let peerID = "attested-peer"
        await FilePairedDeviceStore(url: pairedStoreURL).upsert(PairedDevice(
            deviceID: peerID, label: peerID, staticPublicKey: Data([1]), scope: .control,
            pairedAt: instant, kind: .mac, capabilities: .hostAndAgents,
            wireObservation: attested()))
        let dataSource = NodeTestDurabilityDataSource(retentionRows: [
            .init(projectUUID: project, lifecycle: .active, sessions: [
                .init(sessionID: "live-session", lifecycle: .active)
            ])
        ])
        let durability = await MainActor.run {
            NodeTestDurabilityRuntime(ownerDeviceID: provider)
        }
        let runtime = NodeTestRuntime(
            pairedStoreURL: pairedStoreURL,
            durabilityDataSource: dataSource,
            durabilityRuntimeFactory: NodeTestDurabilityFactoryProbe(runtime: durability).factory,
            garbageCollectionMode: .full,
            now: { date.now() },
            ownerDeviceIDProvider: provider,
            timeoutClock: clock)
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        await clock.waitUntilSleeping(duration: .seconds(10))
        let localDeviceID = try #require(provider.value())
        let passNow = start.addingTimeInterval(
            HydrangeaNode.garbageCollectionInitialDelay
                + HydrangeaNode.garbageCollectionJitter(deviceID: localDeviceID))
        date.set(passNow)

        await releaseFullModeAuthorizationProducerTurn(clock)
        await durability.garbageCollectionOutcomeRecorded.waitUntilCount(1)
        let calls = await durability.garbageCollectionCalls()
        let call = try #require(calls.first)
        let policy = try #require(call.fullModePolicy)
        #expect(call.projectUUID == project)
        #expect(call.mode == .full)
        #expect(policy.localDeviceID == localDeviceID)
        #expect(policy.applicableDeviceIDs == [peerID])
        #expect(policy.rosterDigest
            == HydrangeaGCFullModePolicy.rosterDigest(for: [peerID]))
        #expect(policy.fleetSnapshotAt == passNow)
        #expect(policy.projectLifecycle == .active)
        #expect(policy.lifecycle(ofSession: "live-session") == .active)
        #expect(policy.snapshotManifestsPerChain
            == HydrangeaRetention.defaultSnapshotManifestsPerChain)

        await node.stop()
    }

    private func row(
        lifecycle: HydrangeaRetentionProjectInventory.Lifecycle = .active
    ) -> HydrangeaRetentionProjectInventory {
        HydrangeaRetentionProjectInventory(
            projectUUID: UUID(uuidString: "33333333-3333-3333-3333-333333333333")!,
            lifecycle: lifecycle,
            sessions: [])
    }

    private func attested() -> PeerWireObservation {
        PeerWireObservation(
            canOpenSealedV2At: instant, lastAdvertisedCanOpenSealedV2: true,
            canRestoreHydrangeaRetainedRootsV1At: instant,
            lastAdvertisedCanRestoreHydrangeaRetainedRootsV1: true,
            maxDecodableWireDialect: 2, observedAt: instant)
    }

    private func device(
        _ id: String, kind: PeerKind, observation: PeerWireObservation?
    ) -> HydrangeaPairedDevice {
        HydrangeaPairedDevice(
            deviceID: id, label: id, staticPublicKey: Data([1]), scope: .control,
            pairedAt: instant, kind: kind, capabilities: .hostAndAgents,
            wireObservation: observation)
    }
}

private func releaseFullModeAuthorizationProducerTurn(_ clock: NodeTestClockProbe) async {
    await clock.waitUntilSleeping(duration: .seconds(10))
    await clock.releaseOne(duration: .seconds(10))
}

private final class FullModeAuthorizationDateProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ value: Date) { self.value = value }

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ value: Date) {
        lock.lock()
        self.value = value
        lock.unlock()
    }
}

/// A mutable identity a test can swap while a load is parked, read by the harness at call time.
private final class IdentityBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: DeviceIdentity
    init(_ value: DeviceIdentity) { self.value = value }
    var current: DeviceIdentity {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

@Suite("HydrangeaNode always-on advertisement", .serialized)
struct HydrangeaNodeAlwaysOnAdvertisementTests {
    /// The node's client builds one `PeerClient.Config` per generation; `alwaysOn` in it is what
    /// every dial's `Hello` advertises. A `headless` daemon (a configured always-on hint, the way
    /// `hydrangead` builds its node) must keep advertising it, as `.cloud` always has.
    @Test("A headless node with the always-on hint still advertises always-on")
    func headlessNodeStillAdvertisesAlwaysOn() async throws {
        let headless = try await startedClientConfig { configuration in
            configuration.selfKind = .headless
            configuration.alwaysOnHint = true
        }
        #expect(headless.selfKind == .headless)
        #expect(headless.alwaysOn)

        let cloud = try await startedClientConfig { $0.selfKind = .cloud }
        #expect(cloud.alwaysOn)

        let plainHeadless = try await startedClientConfig { $0.selfKind = .headless }
        #expect(!plainHeadless.alwaysOn)

        let mac = try await startedClientConfig { $0.selfKind = .mac }
        #expect(!mac.alwaysOn)
    }

    @Test("Every node of this build advertises canHoldGuests on its dials")
    func clientConfigAdvertisesCanHoldGuests() async throws {
        let config = try await startedClientConfig { _ in }
        #expect(config.advertisesCanHoldGuests)
    }

    private func startedClientConfig(
        _ configure: @escaping (inout HydrangeaNode.Configuration) -> Void
    ) async throws -> PeerClient.Config {
        let runtime = NodeTestRuntime()
        let node = runtime.makeNode(enabled: [.lan], configure: configure)
        await node.start()
        guard await nodeTestEventually(timeout: .seconds(10), {
            !runtime.peerClientConfigs().isEmpty
        }) else {
            await node.stop()
            throw AlwaysOnAdvertisementError.clientNeverStarted
        }
        let config = try #require(runtime.peerClientConfigs().first)
        await node.stop()
        return config
    }
}

private enum AlwaysOnAdvertisementError: Error { case clientNeverStarted }
