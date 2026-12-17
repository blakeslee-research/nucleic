import Foundation
import HydrangeaToolServer
import HydrangeaWorkspaceRuntime
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaMesh
import HydrangeaContinuity
import HydrangeaHostSensing
import HydrangeaNode
#if canImport(os)
import os
#endif

/// Why remote access is off while the app still wants it on: the node reports it down now (a
/// live persistence-gate failure it is recovering from, a start that failed, or a stop it did not
/// take on its own) or `startSyncServer` bailed out before starting it. Published on
/// `AppStore.hydrangeaMeshOffState`; nil while the server runs, starts, or was stopped by choice
/// (`stopSyncServer`, which clears it).
public struct HydrangeaMeshOffState: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// A persistence gate failed live; the node is re-verifying it and will restart the server.
        case recovering
        /// The node is off for a reason it did not choose (and is not retrying a gate for).
        case stopped
        /// `startSyncServer` returned early without starting the node.
        case startFailed
    }

    public var kind: Kind
    /// The node's off-reason (or the start bail-out text), without the node's "; recovering" tail.
    public var reason: String
    /// The node's `lastTeardownReason`, as logged.
    public var teardownReason: String?
    /// The persistence gates recovery is waiting to verify.
    public var recoveringSources: [String]
    public var recoveryAttempts: Int
    /// The red-bubble text the failure set on `lastError`, so recovery can clear exactly that.
    public var failureMessage: String?

    public init(
        kind: Kind, reason: String, teardownReason: String? = nil,
        recoveringSources: [String] = [], recoveryAttempts: Int = 0, failureMessage: String? = nil
    ) {
        self.kind = kind
        self.reason = reason
        self.teardownReason = teardownReason
        self.recoveringSources = recoveringSources
        self.recoveryAttempts = recoveryAttempts
        self.failureMessage = failureMessage
    }

    /// `Persistence gate <src> failed: <message>` split into its source and message.
    static func gateFailure(in text: String) -> (source: String, message: String)? {
        let prefix = "Persistence gate "
        guard text.hasPrefix(prefix) else { return nil }
        let rest = text.dropFirst(prefix.count)
        guard let range = rest.range(of: " failed: ") else { return nil }
        return (String(rest[..<range.lowerBound]), String(rest[range.upperBound...]))
    }

    /// How the node words `offReason` when the snapshot is just the teardown it took on purpose.
    static let teardownNotePrefix = "torn down reason="

    /// Teardowns the node follows with its own restart, so an off that follows one is a start that
    /// failed. Labels the failure only; whether one is shown never depends on the teardown history.
    static func isSelfHealing(teardownReason: String?) -> Bool {
        guard let teardownReason else { return false }
        return teardownReason == "stop" || teardownReason == "identityReset"
            || teardownReason.hasPrefix("restartTransports")
    }

    /// One line for the Remote Access status row.
    public var summary: String {
        switch kind {
        case .recovering:
            let retry = recoveryAttempts > 0
                ? "retrying (attempt \(recoveryAttempts + 1))" : "retrying shortly"
            return "Remote access stopped: \(reason) — \(retry)"
        case .stopped:
            return "Remote access stopped: \(reason)"
        case .startFailed:
            return "Remote access couldn't start: \(reason)"
        }
    }
}

enum MeshLifecycleLogLevel: Sendable { case notice, error }

private let appMeshLifecycleLog = Logger(subsystem: "com.nucleic", category: "mesh-lifecycle")

/// Narrow node-owned settings facade. It exists so app consumers cannot accidentally regain a
/// direct UserDefaults authority while the legacy mirror remains writable for rollback.
public struct HydrangeaSettingsNodeStore: Sendable {
    private let loadSnapshot: @Sendable () async throws -> HydrangeaSettingsSnapshot
    private let applyPatch:
        @Sendable (HydrangeaSettingsPatch) async throws -> HydrangeaSettingsSnapshot

    init(node: HydrangeaNode) {
        self.init(
            loadSnapshot: { try await node.settings() },
            applyPatch: { try await node.applySettings($0) })
    }

    init(
        loadSnapshot: @escaping @Sendable () async throws -> HydrangeaSettingsSnapshot,
        applyPatch: @escaping @Sendable (HydrangeaSettingsPatch) async throws
            -> HydrangeaSettingsSnapshot
    ) {
        self.loadSnapshot = loadSnapshot
        self.applyPatch = applyPatch
    }

    public func load() async throws -> HydrangeaSettingsSnapshot {
        try await loadSnapshot()
    }

    public func apply(
        _ patch: HydrangeaSettingsPatch
    ) async throws -> HydrangeaSettingsSnapshot {
        try await applyPatch(patch)
    }
}

@MainActor
extension AppStore {
    // Test seam: lifecycle matrix tests replace real node factories while production stays live.
    static var hydrangeaNodeServerDependenciesOverride:
        ((AppStore, HydrangeaNodeServerDependencies) -> HydrangeaNodeServerDependencies)?

    // Test seam: the host-condition source the node reads. Nil leaves the platform source in
    // production, and no source when the node's dependencies are faked (below).
    static var hydrangeaHostConditionSourceOverride:
        ((AppStore) -> (any HydrangeaHostConditionSource)?)?

    /// The user's "Location group", persisted under the node settings key and handed to the node
    /// as its failure-domain hint (platform plan E-a). Nil when unset. Never derived from a
    /// network name or a location (AGENT_EVACUATION R17).
    public var hydrangeaFailureDomain: String? {
        HydrangeaFailureDomain.normalized(
            UserDefaults.standard.string(forKey: HydrangeaNodeSettings.failureDomainKey))
    }

    /// Stores the Location group and tells the running node, which republishes presence.
    public func setHydrangeaFailureDomain(_ value: String?) {
        let normalized = HydrangeaFailureDomain.normalized(value)
        if let normalized {
            UserDefaults.standard.set(normalized, forKey: HydrangeaNodeSettings.failureDomainKey)
        } else {
            UserDefaults.standard.removeObject(forKey: HydrangeaNodeSettings.failureDomainKey)
        }
        guard let node = hydrangeaNode else { return }
        Task { await node.setFailureDomain(normalized) }
    }

    /// Where the "Standby Mac" setting is persisted (B5 §5.4).
    static let hydrangeaStandbyDeviceDefaultsKey = "nucleic.hydrangea.standbyDeviceID"

    /// The "Standby Mac": since B6 a pin on the node's per-session standby election — the device
    /// it names stands by for this Mac's chats whenever it qualifies, else the election picks one.
    /// Nil — the default — pins nothing, and the election alone decides.
    public var hydrangeaStandbyDeviceID: String? {
        let value = UserDefaults.standard.string(forKey: Self.hydrangeaStandbyDeviceDefaultsKey)
        return value?.isEmpty == false ? value : nil
    }

    /// Stores the Standby Mac and tells the running node, which republishes coverage when this
    /// Mac starts or stops being the standby.
    public func setHydrangeaStandbyDevice(_ deviceID: String?) {
        if let deviceID, !deviceID.isEmpty {
            UserDefaults.standard.set(deviceID, forKey: Self.hydrangeaStandbyDeviceDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.hydrangeaStandbyDeviceDefaultsKey)
        }
        guard let node = hydrangeaNode else { return }
        let value = hydrangeaStandbyDeviceID
        Task { await node.setStandbyDevice(value) }
    }

    /// The Settings ▸ Standby Mac picker's model (B6): every peer that could stand by, judged by the
    /// election's hard filters on its connection and presence card, this Mac's projects with their
    /// resuscitation opt-out, the pin, and how many chats each Mac stands by for now.
    public func standbyPickerModel() async -> StandbyPickerModel {
        let pickerProjects = projects.filter { $0.archivedAt == nil }.map {
            StandbyPickerProject(
                id: $0.id, name: $0.name, descriptor: descriptor(for: $0),
                optedOut: $0.resuscitationOptOut)
        }
        // T3 (tenancy plan §7.1.2 table F): the picker's row building leaves guests out.
        let guestIDs = pairedGuestDeviceIDs
        var peers: [StandbyPeerFacts] = meshPeers.map { peer in
            StandbyPeerFacts.make(
                deviceID: peer.deviceID,
                label: peer.label.isEmpty ? meshHostLabel(peer.deviceID) : peer.label,
                kind: peer.kind, connected: peer.connected, transport: peer.transport,
                presence: runnerPresenceByHost[peer.deviceID], projects: pickerProjects,
                isGuest: guestIDs.contains(peer.deviceID))
        }
        // A runner that only a presence card names: its liveness is not known here, so it is
        // listed as not connected until it also shows up as a peer.
        let seen = Set(peers.map(\.deviceID))
        for (hostID, presence) in runnerPresenceByHost.sorted(by: { $0.key < $1.key })
        where hostID != castOriginID && !seen.contains(hostID) {
            peers.append(StandbyPeerFacts.make(
                deviceID: hostID, label: meshHostLabel(hostID), kind: presence.kind,
                connected: false, transport: nil, presence: presence, projects: pickerProjects,
                isGuest: guestIDs.contains(hostID)))
        }
        var standingBy: [String: Int] = [:]
        if let node = hydrangeaNode {
            for session in await standbySessions() {
                if let device = node.electedStandby(for: session.sessionID), !device.isEmpty {
                    standingBy[device, default: 0] += 1
                }
            }
        }
        return StandbyPickerModel.make(
            peers: peers, projects: pickerProjects, pin: hydrangeaStandbyDeviceID,
            standingBy: standingBy,
            knownLabels: Dictionary(
                pairedDevices.map { ($0.deviceID, $0.label) }, uniquingKeysWith: { first, _ in first }))
    }

    /// The chats this Mac owns with no standby, with every peer's reasons from the node's
    /// election, plus live chats with no controller (B9 W0). Chats whose reasons are identical
    /// share one row. Empty while every chat has a standby, so the Mesh Viewer shows nothing.
    public func standbyNoneRows() -> [StandbyNoneRow] {
        guard let node = hydrangeaNode else { return [] }
        let misses = node.standbyMisses
        let unattended = hydrangeaOwnedSessionsWithoutController()
        guard !misses.isEmpty || !unattended.isEmpty else { return [] }
        let titles = Dictionary(
            summaries.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        func chat(_ id: SessionID) -> StandbyNoneRow.Chat {
            let title = titles[id] ?? ""
            return .init(sessionID: id.rawValue, title: title.isEmpty ? "Untitled chat" : title)
        }
        var groups: [String: StandbyNoneRow] = [:]
        for (sessionID, peerMisses) in misses {
            let peers = peerMisses.compactMap { device, reasons -> StandbyNoneRow.Peer? in
                let texts = reasons.map(Self.standbyMissText)
                guard !texts.isEmpty else { return nil }
                return StandbyNoneRow.Peer(
                    deviceID: device, label: meshHostLabel(device), reasons: texts)
            }.sorted {
                let order = $0.label.localizedCaseInsensitiveCompare($1.label)
                return order == .orderedSame ? $0.deviceID < $1.deviceID : order == .orderedAscending
            }
            let row = StandbyNoneRow(chats: [chat(sessionID)], peers: peers)
            groups[row.why, default: StandbyNoneRow(chats: [], peers: peers)].chats += row.chats
        }
        // A chat with no controller is never offered to the election, so it has no peer reasons.
        for summary in unattended where misses[summary.id] == nil {
            groups["no controller", default: StandbyNoneRow(
                chats: [], peers: [], note: "no controller")].chats.append(chat(summary.id))
        }
        return groups.values.map { row in
            var row = row
            row.chats.sort { ($0.title, $0.sessionID) < ($1.title, $1.sessionID) }
            return row
        }.sorted { ($0.chats[0].title, $0.chats[0].sessionID) < ($1.chats[0].title, $1.chats[0].sessionID) }
    }

    /// One election miss as a sentence about the peer, in the picker's wording where it has one.
    private static func standbyMissText(_ miss: HydrangeaStandbyElection.Miss) -> String {
        switch miss {
        case .owner: "is this Mac"
        case .noDirectPath: "has no direct connection"
        case .cannotOwnSessions: StandbyPickerMiss.cannotOwnSessions.text
        case .departing: StandbyPickerMiss.departing.text
        case .notOnSteadyPower: StandbyPickerMiss.notOnSteadyPower.text
        case .strained: StandbyPickerMiss.strained.text
        case .projectNotHeld: "doesn't hold this project"
        case .projectKeyNotHeld: "doesn't hold this project's key"
        case .setAside: "was set aside after not covering in time"
        }
    }

    /// The question a takeover is waiting on in `sessionID`'s chat, if any (B7). The chat's
    /// transcript card and Settings ▸ Remote ▸ Interrupted steps read the same prompt.
    public func resuscitationRedoPrompt(for sessionID: SessionID) -> ResuscitationRedoPrompt? {
        pendingResuscitationRedos.first { $0.sessionID == sessionID }
    }

    /// The platform source for this host's power, lid, heat and disk (R2, R3). Tests that fake the
    /// node's dependencies do not read the machine they run on, so they get no source unless they
    /// install one. Neither does a store built inside an `AppStoreTestScope`: the Darwin source owns
    /// an IOKit thread, a path monitor and a disk timer that only its deinit stops, and a test store
    /// is never released (`stopForTesting` leaves the node alone), so each one leaked them for the
    /// rest of the test process.
    func hydrangeaHostConditionSource() -> (any HydrangeaHostConditionSource)? {
        if let override = Self.hydrangeaHostConditionSourceOverride { return override(self) }
        guard Self.hydrangeaNodeServerDependenciesOverride == nil else { return nil }
        guard AppStoreTestScope.current == nil else { return nil }
        return HydrangeaHostSensing.makeDefaultSource(dataRoot: hydrangeaDurabilityStoreRoot)
    }

    /// A Mac with no battery and no lid never goes away on its own (a mini, Studio or Pro), so
    /// presence says `alwaysOn` (R8). A laptop, and any host the source cannot read, is not.
    func hydrangeaAlwaysOnHint(for source: (any HydrangeaHostConditionSource)?) -> Bool {
        guard meshSelfKind == .mac,
              let source = source as? any HydrangeaRereadableHostConditionSource
        else { return false }
        return HydrangeaLocalHostCondition.isDesktop(source.refresh())
    }

    func resolvedHydrangeaTransportSelection() -> TransportSelection {
        var enabled = SyncTransportSetting.resolveEnabled()
        if UserDefaults.standard.bool(forKey: SyncedSettings.resolveApprovalsViaCloudKey) {
            enabled.insert(.relay)
        }
        let pushRelay = PushRelayConfig.resolve()
        return TransportSelection(
            enabled: Set(enabled.compactMap(\.hydrangeaListenerTransport)),
            directPathEnabled: DirectPathSetting.enabled(),
            relayBaseURL: RelayAccess.resolveBaseURL(),
            pushRelay: pushRelay.map {
                PushRelayConfiguration(baseURL: $0.baseURL, apnsEnvironment: $0.apnsEnv)
            })
    }

    /// App-supplied client wiring. The peer-runtime, LAN-discovery and path-monitor factories
    /// stay on their live defaults (they already wrap `PeerClient`, `LANBrowser` and
    /// `MeshPathMonitor`); what only the app can provide is this device's intelligence profile
    /// and the cast/revert ports whose storage stays app-owned through 2b.
    func hydrangeaNodeClientDependencies() -> HydrangeaNodeClientDependencies {
        var dependencies = HydrangeaNodeClientDependencies.live
        dependencies.intelligenceProfile = meshIntelligenceProfile
        dependencies.castMigrationPort = HydrangeaAppStoreCastMigrationPort(
            store: self, castStore: database as? any CastPersisting)
        dependencies.revertMigrationPort = HydrangeaAppStoreRevertMigrationPort(store: self)
        // The app keeps constructing and owning the one `TranscriptMirrorStore`; the node borrows
        // that same actor instance for the generation it starts.
        dependencies.mirrorStore = mirrorStore
        return dependencies
    }

    // MARK: Store-root claim (node tenancy plan §3.11, wave T0)

    /// Test seam: nil decides from the process (the real app only); true or false forces the claim
    /// on or off. The app's tests build many stores over temp roots and a developer's running
    /// Nucleic must never collide with `swift test`, so they claim nothing unless a test asks.
    static var hydrangeaStoreRootClaimOverride: Bool?

    /// How long a refused claim waits before it tries again. A test shortens it.
    static var hydrangeaStoreRootRetryInterval: Duration = .seconds(30)

    private static var hydrangeaStoreRootRetryTasks: [String: Task<Void, Never>] = [:]
    /// The refusal text last surfaced for a root, so a retry that finds the same holder neither
    /// logs nor re-publishes it.
    private static var hydrangeaStoreRootRefusalTexts: [String: String] = [:]

    /// The same test-host check the proxy health log uses (`swift test` runs under `xctest` or
    /// `swiftpm-testing-helper`).
    private static var isRunningUnderTestHost: Bool {
        let environment = ProcessInfo.processInfo.environment
        let processName = ProcessInfo.processInfo.processName
        return environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
            || processName.hasSuffix("xctest") || processName.contains("swiftpm-testing-helper")
    }

    /// Whether this store takes the store-root claim: only the real app. Not under tests (an
    /// `AppStoreTestScope`, a faked node, a test host process).
    var hydrangeaStoreRootClaimEnabled: Bool {
        if let forced = Self.hydrangeaStoreRootClaimOverride { return forced }
        guard AppStoreTestScope.current == nil,
              Self.hydrangeaNodeServerDependenciesOverride == nil,
              !Self.isRunningUnderTestHost
        else { return false }
        return true
    }

    private var hydrangeaStoreRootKey: String {
        hydrangeaDurabilityStoreRoot.standardizedFileURL.path
    }

    /// Take (or keep) this process's claim on the Hydrangea store root, then record this Mac's host
    /// id under it the way the daemon does. Nil when claimed (or when the claim is off); otherwise
    /// the refusal. A root last claimed under another host id is refused and its claim given back,
    /// so a refused app never keeps the lock from the node that owns the root.
    func claimHydrangeaStoreRoot() -> HydrangeaStoreRootLockError? {
        guard hydrangeaStoreRootClaimEnabled else { return nil }
        let root = hydrangeaDurabilityStoreRoot
        let claim: HydrangeaStoreRootLock
        do {
            claim = try HydrangeaStoreRootLock.claimForProcess(
                storeRoot: root, holder: .current(program: "Nucleic"))
        } catch let error as HydrangeaStoreRootLockError {
            return error
        } catch {
            return .unavailable(root: root.path, reason: String(describing: error))
        }
        // A first launch has no identity yet: the node records it once it resolves one
        // (`recordHydrangeaStoreRootHostID`). Reading never creates one.
        guard let identity = try? HostIdentityStore.load(
            from: hydrangeaPersistenceRuntime.identitySecretStore)
        else { return nil }
        do {
            try claim.recordHostID(identity.hostID)
        } catch let error as HydrangeaStoreRootLockError {
            // The app's own earlier identity (a deliberate identity reset) is not another node.
            if case .foreignHost = error, claim.previousHolder?.program == "Nucleic" {
                logMeshLifecycle(.notice,
                    "mesh: store root last claimed by this app under another host id; keeping it")
                return nil
            }
            HydrangeaStoreRootLock.releaseProcessClaim(storeRoot: root)
            return error
        } catch {
            return nil
        }
        return nil
    }

    /// The user-facing sentence for a refusal, and the one log line for it.
    static func hydrangeaStoreRootRefusalMessage(
        _ error: HydrangeaStoreRootLockError
    ) -> (text: String, logLine: String) {
        switch error {
        case .held(_, let holder?):
            let since = Date(timeIntervalSince1970: holder.acquiredAt)
                .formatted(date: .abbreviated, time: .shortened)
            return (
                "Hydrangea store in use by \(holder.program) (pid \(holder.pid)) since \(since); "
                    + "the mesh is off until it exits",
                "mesh: store root held by \(holder.program) pid=\(holder.pid); node not started")
        case .held(_, nil):
            return (
                "Hydrangea store in use by another process; the mesh is off until it exits",
                "mesh: store root held by an unknown holder; node not started")
        case .foreignHost(_, let recorded, _):
            return (
                "Hydrangea store belongs to another node (host \(recorded)); the mesh is off. "
                    + "Remove hydrangea/owner.json from the store if this Mac's identity was "
                    + "reset on purpose",
                "mesh: store root recorded for host=\(recorded); node not started")
        case .unavailable(_, let reason):
            return (
                "Hydrangea store can't be claimed (\(reason)); the mesh is off",
                "mesh: store root claim unavailable (\(reason)); node not started")
        }
    }

    /// Surface a refused claim where the app already shows a node that cannot start: the
    /// `startFailed` off state (the Peers status row, with its restart button), the red `lastError`
    /// bubble and the mesh log. The log line and diagnostic go out once per distinct refusal.
    func noteHydrangeaStoreRootRefusal(_ error: HydrangeaStoreRootLockError) {
        let key = hydrangeaStoreRootKey
        let (text, logLine) = Self.hydrangeaStoreRootRefusalMessage(error)
        if Self.hydrangeaStoreRootRefusalTexts[key] != text {
            Self.hydrangeaStoreRootRefusalTexts[key] = text
            logMeshLifecycle(.error, logLine)
            meshDiag(.peer, level: .error, "mesh service did not start", detail: text)
        }
        if hydrangeaMeshOffState?.failureMessage != text {
            hydrangeaMeshOffState = HydrangeaMeshOffState(
                kind: .startFailed, reason: text, failureMessage: text)
            lastError = text
        }
    }

    /// The claim succeeded: take back the refusal this root had published.
    private func clearHydrangeaStoreRootRefusal() {
        guard let text = Self.hydrangeaStoreRootRefusalTexts.removeValue(forKey: hydrangeaStoreRootKey)
        else { return }
        if hydrangeaMeshOffState?.failureMessage == text { hydrangeaMeshOffState = nil }
        if lastError == text { lastError = nil }
    }

    /// The claim check `startSyncServer` makes before it touches the node: true means the store
    /// root is not ours, the refusal is surfaced, and the caller must return without starting.
    /// A retry is armed, so the node starts by itself once the holder exits.
    func hydrangeaStoreRootRefusedAtStart() -> Bool {
        if let refusal = claimHydrangeaStoreRoot() {
            noteHydrangeaStoreRootRefusal(refusal)
            scheduleHydrangeaStoreRootRetry()
            return true
        }
        clearHydrangeaStoreRootRefusal()
        return false
    }

    /// Retry a refused claim every ``hydrangeaStoreRootRetryInterval`` and start the node when it
    /// succeeds. Single-flight per root. It gives up once the refusal is no longer published (the
    /// user stopped remote access, or a start already cleared it), so a deliberate stop stays
    /// stopped.
    private func scheduleHydrangeaStoreRootRetry() {
        let key = hydrangeaStoreRootKey
        guard Self.hydrangeaStoreRootRetryTasks[key] == nil else { return }
        let interval = Self.hydrangeaStoreRootRetryInterval
        Self.hydrangeaStoreRootRetryTasks[key] = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                guard let text = Self.hydrangeaStoreRootRefusalTexts[key],
                      self.hydrangeaMeshOffState?.failureMessage == text
                else {
                    Self.hydrangeaStoreRootRetryTasks[key] = nil
                    return
                }
                if let refusal = self.claimHydrangeaStoreRoot() {
                    self.noteHydrangeaStoreRootRefusal(refusal)
                    continue
                }
                Self.hydrangeaStoreRootRetryTasks[key] = nil
                self.clearHydrangeaStoreRootRefusal()
                await self.startSyncServer()
                return
            }
        }
    }

    /// Record this Mac's host id under the claim once the node resolves its identity (a first
    /// launch had none when the claim was taken). Best effort: the node is already running here.
    func recordHydrangeaStoreRootHostID(_ hostID: String) {
        guard hydrangeaStoreRootClaimEnabled,
              let claim = HydrangeaStoreRootLock.processClaim(storeRoot: hydrangeaDurabilityStoreRoot)
        else { return }
        do {
            try claim.recordHostID(hostID)
        } catch {
            logMeshLifecycle(.notice, "mesh: store root host id not recorded: \(error)")
        }
    }

    /// Give the claim back for good (a handover, a test). A node restart does not call this, and
    /// neither does quitting: the kernel drops the lock with the process. Leaving the mesh keeps
    /// the node running over this store, so it keeps the claim too.
    func releaseHydrangeaStoreRootClaim() {
        let key = hydrangeaStoreRootKey
        Self.hydrangeaStoreRootRetryTasks.removeValue(forKey: key)?.cancel()
        Self.hydrangeaStoreRootRefusalTexts[key] = nil
        HydrangeaStoreRootLock.releaseProcessClaim(storeRoot: hydrangeaDurabilityStoreRoot)
    }

    func hydrangeaNodeForStart(
        additionalListeners: [any SyncListener]
    ) -> HydrangeaNode {
        if let hydrangeaNode { return hydrangeaNode }
        if syncHostName == "Mac" { syncHostName = Host.current().localizedName ?? "Mac" }
        // The store-root claim (node tenancy §3.11), before the node reads the store. A root
        // another process holds is surfaced and retried; the node is still built (callers need
        // one) but `startSyncServer` will not start it until the claim succeeds.
        _ = hydrangeaStoreRootRefusedAtStart()

        let hostConditions = hydrangeaHostConditionSource()
        var configuration = HydrangeaNode.Configuration(
            hostName: syncHostName,
            selfKind: meshSelfKind,
            releaseChannel: releaseChannel,
            transports: resolvedHydrangeaTransportSelection(),
            inboundPairingPolicy: meshAutoApprovePairing ? .autoApprove : .requireApproval,
            durabilityStoreRoot: hydrangeaDurabilityStoreRoot,
            failureDomainHint: hydrangeaFailureDomain,
            alwaysOnHint: hydrangeaAlwaysOnHint(for: hostConditions),
            evacuation: Self.hydrangeaEvacuationPolicy())
        configuration.standbyDeviceID = hydrangeaStandbyDeviceID
        // The classes this Mac lends to other devices (C5 §8.20): none until Settings turns one on.
        configuration.leaseServing = leaseServedClasses()
        // The credential/intelligence delegates the node routes every credential and intelligence
        // call to once its generation commits.
        var delegates = HydrangeaNode.Delegates(
            host: self,
            durability: self,
            dispatch: self,
            appMessages: self,
            credentials: self,
            intelligence: HydrangeaAppStoreIntelligenceExecutor(store: self),
            transferPayloads: self,
            liveViews: NucleicLiveViewService(store: self))
        // The node reads the host's condition through this and overlays it on every presence card.
        delegates.hostConditions = hostConditions
        // The sessions this Mac would move away: "Evacuate this Mac…" and the bulk hand-off.
        delegates.evacuation = self
        // Live project convergence: the checkouts this Mac holds, its file watcher, and the peer
        // sessions it could stand by for. The node runs the follow loop and capture itself.
        delegates.convergence = self
        // A lease borrower's silent grantor (C5): the relay presence answer of the same
        // `confirmOwnerGone` the resuscitation monitor uses, for a node without one (automatic
        // failover is opt-in), so it need not wait out the grace to learn a grantor is gone.
        delegates.leasePresenceProbe = { [weak self] deviceID in
            await self?.confirmOwnerGone(deviceID) ?? .unreachable("the app is shutting down")
        }
        // The grantor side of cross-host leases: serves the classes above out of this Mac's own
        // container and VM providers, under the live Settings (C5 §8.20).
        delegates.workspaceLeases = leaseServingDelegate()
        // The credential vault (V2): this Mac's sealing key, store and audit cast. Nil on a
        // `nucleicd` runner, whose sealing key is its runner vault key and which holds no entries.
        delegates.vault = NucleicVaultHostDelegate.forHost(self)
        // The trace (C3): off unless opted in; when on, the node imports `nash_event`'s session rows
        // once through this read-only source, and the table keeps its dual-writes.
        configuration.traceEnabled = Self.hydrangeaTraceEnabled()
        delegates.traceLegacySource = (database as? GRDBMetadataStore).map {
            HydrangeaGRDBTraceLegacySource(store: $0, launchID: hydrashellEvents.launchID)
        }
        let durabilityRuntimeFactory = HydrangeaDurabilityRuntimeFactory.live
        // A runner has no Keychain to escrow to and mints nothing: the keys it can read arrived
        // over the credential mesh, so the recover half of its seam reads the vault and the escrow
        // half stays nil (slice-4 §4.2). A cockpit Mac has no vault and keeps `HydrangeaKeyEscrow`.
        let projectKeyVault = runnerCredentialVault
        let runnerRecoverGeneration = projectKeyVault?.custodyRecoveryGeneration
        let durabilityEscrow = HydrangeaDurabilityEscrowSeam.makeLive(
            projectKeyServiceActivated: HydrangeaProjectKeyServiceMigration.newServiceActivated,
            runnerRecoverGeneration: runnerRecoverGeneration,
            startLatched: true)
        let transfer = hydrangeaNodeTransferDependencies()
        let liveDependencies = HydrangeaNodeServerDependencies(
            identityLoader: .live(
                secretStore: hydrangeaPersistenceRuntime.identitySecretStore),
            pairedStoreFactory: .live,
            pairedStoreURL: hydrangeaPersistenceRuntime.pairedDevicesURL,
            listenerFactory: .live,
            tailnetFactory: .live,
            relayFactory: .live(
                secretStore: hydrangeaPersistenceRuntime.identitySecretStore),
            hostFactory: .live,
            clock: .continuous,
            persistenceRuntime: hydrangeaPersistenceRuntime,
            hostBridge: self,
            migrationHook: self,
            supplementalListeners: additionalListeners,
            clientDependencies: hydrangeaNodeClientDependencies(),
            durabilityRuntimeFactory: durabilityRuntimeFactory,
            durabilityEscrow: durabilityEscrow,
            ownerDeviceIDProvider: hydrangeaOwnerDeviceIDProvider,
            transferPersistence: transfer.persistence,
            transferRepository: transfer.repository,
            transferMirrorSource: transfer.mirrorSource,
            transferClaimProjection: self,
            transferTransport: HydrangeaNodeTransferTransport(),
            transferStagingRoot: transfer.stagingRoot,
            // Borrowed on the same terms as `lockEngine` below: one `TranscriptMirrorStore` per
            // process, constructed by the app, handed to the node for the generation it starts.
            mirrorStore: mirrorStore,
            // BORROWED, never constructed (HYDRANGEA_SDK_DESIGN §3.2): the app's single
            // `HydrangeaLockManager` is what makes LOCKING §11 `reservedBySession` re-entrancy work
            // across two Orchestra siblings, so the node must arbitrate on the very same table the
            // ~35 app-side call sites drive. `lockEngine` is deliberately undefaulted upstream, so
            // dropping this line is a compile error rather than a silent second lock table.
            lockEngine: lockManager)
        let dependencies = Self.hydrangeaNodeServerDependenciesOverride?(
            self, liveDependencies) ?? liveDependencies
        let node: HydrangeaNode
        do {
            try HydrangeaNode.validate(configuration: configuration, delegates: delegates)
            node = try HydrangeaNode(
                configuration: configuration,
                delegates: delegates,
                serverDependencies: dependencies)
        } catch {
            // Unreachable: the full app always installs itself as the dispatch delegate. A throw
            // means the required construction ledger regressed during a merge.
            preconditionFailure("Hydrangea node configuration rejected: \(error)")
        }
        hydrangeaNode = node
        configureLeasedWorkspaces(node: node)
        installHydrangeaTraceShellFeed(node.trace)
        installHydrangeaTraceAgentFeed(node.trace)
        installHydrangeaTraceEngineSink(node.trace)
        installHydrangeaTraceHydration(node.trace)
        hydrangeaSettingsNodeStore = HydrangeaSettingsNodeStore(node: node)
        hydrangeaDurabilityPort = node.durabilityPort
        hydrangeaNodeEventsTask = Task { [weak self, events = node.events] in
            for await event in events {
                guard let self, !Task.isCancelled else { return }
                self.observeNetworkActivity(event)
                switch event {
                case .inboundPairingRequested, .inboundPairingClosed:
                    // These arrive through HydrangeaHostDelegate too. The delegate is the single
                    // UI/broadcast publisher so one request cannot be presented twice.
                    continue
                default:
                    await self.foldHydrangeaNode(event: event)
                }
            }
        }
        return node
    }

    /// Fold the node's event/snapshot/lease vocabulary into the existing AppStore observables so
    /// RemoteAccessView and both headless hosts remain unaware of the selected owner.
    func foldHydrangeaNode(
        event: HydrangeaNode.Event? = nil,
        snapshot explicitSnapshot: HydrangeaServerDiagnostics? = nil,
        lease: HydrangeaNodeServerLease? = nil
    ) async {
        let couldMaterializeBeforeFold = canMaterializeProjectsHere
        if let lease {
            syncHostID = lease.identity.hostID
            syncHost = lease.host
            syncPairedStore = lease.store
            syncStopRequested = false
        }

        var snapshot = explicitSnapshot
        if let event {
            switch event {
            case .serverDiagnosticsChanged(let diagnostics):
                snapshot = diagnostics
            case .pairingWindowChanged(let window):
                hydrangeaNodePairingWindowID = window?.id
                pairingQR = window?.qrString
            case .inboundPairingRequested(let request):
                guard !retiredMacPairRequestIDs.contains(request.requestID) else { break }
                if macPairApprovalState.request?.requestID == request.requestID { break }
                guard case .closed = macPairApprovalState else { break }
                let projected = MacPairRequest(
                    requestID: request.requestID,
                    deviceID: request.deviceID,
                    label: request.label,
                    staticPublicKey: request.staticPublicKey,
                    // T3 (tenancy plan §7.1, T3-7): every declared kind reaches the Mac's sheet,
                    // `iphone` and unknown kinds included, with what it asked for.
                    kind: request.kind,
                    requestedGrants: request.requestedGrants)
                macPairApprovalState = .awaiting(projected)
                pendingMacPairRequest = projected
                // Phones are asked only about a Mac that requests no rights: their answer for
                // anything else is ignored by the node (G7), and a guest-capable ask is the
                // user's to answer on a Mac. An `iphone` joiner reaches the Mac's sheet alone.
                if request.kind == .mac && request.requestedGrants.isEmpty {
                    broadcast(.macPairRequested(WireMacPairRequest(
                        deviceID: request.deviceID,
                        label: request.label,
                        requestID: request.requestID)))
                }
            case .inboundPairingClosed(let requestID, let reason):
                retireMacPairRequestID(requestID)
                guard let request = macPairApprovalState.request,
                      request.requestID == requestID
                else { break }
                // Phones hear of a resolution only for a request they were told about: the same
                // test the requested arm applies (the held request carries kind and grants).
                if request.kind == .mac && request.requestedGrants.isEmpty {
                    broadcast(.macPairResolved(
                        deviceID: request.deviceID,
                        approved: reason == .approved))
                }
                macPairApprovalState = .closed
                pendingMacPairRequest = nil
            case .pairedDevicesChanged(let devices):
                pairedDevices = devices.map(PairedDevice.init)
            case .clientDiagnosticsChanged(let diagnostics):
                foldHydrangeaClientDiagnostics(diagnostics)
            case .peersChanged(let peers):
                await foldHydrangeaPeerSnapshot(peers)
            case .runnerPresenceChanged(let hostID, let presence):
                await foldHydrangeaRunnerPresence(hostID: hostID, presence: presence)
            case .runnerPresenceRemoved(let hostID):
                await foldHydrangeaRunnerPresenceRemoval(hostID: hostID)
            case .dispatchOutcome(let outcome):
                // Diagnostics only: a matched outcome has already resumed the node-internal
                // waiter that `startDispatchedChat`/`createRemoteProject` is suspended on, so
                // the app must not re-deliver it (that would double-settle the request).
                foldHydrangeaDispatchOutcome(outcome)
            case .appEvent(let peerDeviceID, let message):
                // Layer 1 still retains the opaque body, while the product router gets the same
                // event for accepted/terminal correlation and projection invalidation handling.
                await projectionReceiveAppEvent(message, from: peerDeviceID)
            case .durabilityDiagnosticsChanged(let diagnostics):
                foldHydrangeaDurabilityDiagnostics(diagnostics)
            case .headAdvanced, .lockLedgerAdvanced:
                // Both local production and a completed generation-scoped peer observe can
                // satisfy a release fence. Wire fan-out remains wholly inside the node. The
                // check runs beside the pump, so it never delays the next event.
                requestHydrangeaLockFenceRecheck()
                if case .lockLedgerAdvanced = event { requestMeshLockIndicatorRefresh() }
                // A *locally produced* head is also the coarse half of project-key trigger 3
                // (slice-4 §3.3): it is the one signal that arrives even on the very first
                // enrollment, before any runner manifest has armed the precise inventory
                // observer. Debounced there, and only for a head — a lock-ledger append changes
                // no key material.
                if case .headAdvanced = event { noteHydrangeaHeadAdvancedForCredentialSync() }
            case .transferClaimsChanged:
                // The synchronous projection port installed the snapshot before this diagnostic
                // event was yielded. There is deliberately no second asynchronous state write.
                break
            case .settingsChanged(let settings):
                foldHydrangeaSettings(settings)
            case .hostConditionChanged(let condition):
                // The node owns the reading; the UI's synchronous power and battery reads mirror it.
                HydrangeaLocalHostCondition.shared.update(condition)
            case .identityResolved(let hostID):
                recordHydrangeaStoreRootHostID(hostID)
                verifiedHydrangeaIdentityMemo.hostID = hostID
                verifiedHydrangeaIdentityMemo.checked = true
                verifiedHydrangeaIdentityMemo.fingerprintChecked = false
                // The memo is `@ObservationIgnored`, so no didSet sees this change of local id.
                rememberLocalHostID()
                projectionRebindLocalIfIdentityMoved()
                // The activation port and the monitor need this Mac's device ID; install them
                // when any project has opted in to automatic failover.
                Task { [weak self] in await self?.applyHydrangeaAutomaticFailover() }
            case .evacuation(let progress):
                // The sheet subscribes to `evacuationEvents` itself; this is the feed and
                // mesh-activity trail of the same run.
                foldHydrangeaEvacuation(progress)
            }
        }

        if let snapshot {
            let wasRunning = syncRunning
            syncRunning = snapshot.state == .running
            syncStartInFlight = snapshot.state == .starting
            syncActiveTransports = Set(snapshot.activeTransports.map(\.syncTransportHint))
            syncTransportHealth = Dictionary(uniqueKeysWithValues: snapshot.transportRows.compactMap {
                guard $0.state != .active, let message = $0.message else { return nil }
                return ($0.transport.syncTransportHint, message)
            })

            if let tailnet = snapshot.transportRows.first(where: { $0.transport == .tailnet }) {
                switch tailnet.state {
                case .starting:
                    tailnetStatus = tailnet.message ?? "Starting…"
                case .active:
                    tailnetStatus = tailnet.message ?? "Connected"
                case .degraded:
                    tailnetStatus = tailnet.message ?? "Degraded"
                case .unavailable:
                    tailnetStatus = tailnet.message ?? "Off"
                }
                tailnetLoginURL = tailnet.loginURL
            } else {
                tailnetStatus = nil
                tailnetLoginURL = nil
            }

            hydrangeaNodePairingWindowID = snapshot.pairingWindow?.id
            pairingQR = snapshot.pairingWindow?.qrString
            pairedDevices = snapshot.pairedDevices.map(PairedDevice.init)
            if let failure = snapshot.lastError { lastError = failure.message }

            if snapshot.state != .running, lease == nil, syncStopRequested {
                syncHost = nil
                syncPairedStore = nil
            }
            if !wasRunning, snapshot.state == .running {
                // The soak's install-to-mesh figure: once per process, not once per restart.
                LaunchClock.shared.noteOnce(.meshStarted)
                noteNetworkActivity(kind: .link, direction: .both, summary: "Mesh service started")
                meshDiag(.peer, "mesh service started",
                    detail: syncActiveTransports.map(\.label).sorted().joined(separator: ", "))
            } else if wasRunning, snapshot.state == .off {
                noteNetworkActivity(kind: .link, direction: .both, summary: "Mesh service stopped", state: .idle)
                noteHydrangeaMeshServiceStopped(snapshot)
            }
            foldHydrangeaMeshOffState(snapshot)
        }

        if lease != nil || event?.containsPairedDevices == true {
            let previousInbound = inboundConnectedDeviceIDs
            if let syncHost {
                inboundConnectedDeviceIDs = await syncHost.connectedDeviceIDs()
                recordInboundDeviceChanges(from: previousInbound, to: inboundConnectedDeviceIDs)
            }
        }
        if couldMaterializeBeforeFold != canMaterializeProjectsHere {
            publishRunnerPresence()
        }
    }

    /// Load after startup reconciliation, when the mutable legacy representation has already won
    /// any downgrade conflict and the settings gate is verified.
    func refreshHydrangeaSettings() async {
        guard let hydrangeaSettingsNodeStore,
              let snapshot = try? await hydrangeaSettingsNodeStore.load()
        else { return }
        foldHydrangeaSettings(snapshot)
    }

    public func applyHydrangeaSettings(
        _ patch: HydrangeaSettingsPatch
    ) async throws -> HydrangeaSettingsSnapshot {
        let node = hydrangeaNode ?? hydrangeaNodeForStart(additionalListeners: [])
        await node.start()
        guard let hydrangeaSettingsNodeStore else {
            throw HydrangeaPersistenceError.notPrepared([.settings])
        }
        let snapshot = try await hydrangeaSettingsNodeStore.apply(patch)
        foldHydrangeaSettings(snapshot)
        return snapshot
    }

    private func foldHydrangeaSettings(_ snapshot: HydrangeaSettingsSnapshot) {
        guard snapshot.revision >= hydrangeaSettings.revision else { return }
        guard snapshot != hydrangeaSettings else { return }
        hydrangeaSettings = snapshot
        hydrangeaFullStorageEnabled = snapshot.storageMode == .all
        hydrangeaSettingsChangedHook?(snapshot)
    }
}

// MARK: - Automatic evacuation setting (platform plan B3)

extension AppStore {
    static let automaticEvacuationDefaultsKey = "nucleic.evacuation.auto"

    /// R16's single `auto` switch is a per-Mac policy on the node (`Configuration.evacuation`),
    /// not a project field, so the setting is global to this Mac. Off unless the user turned it on.
    public static func automaticEvacuationSetting(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: automaticEvacuationDefaultsKey)
    }

    /// The node's evacuation policy at construction: the defaults with `auto` from the setting.
    static func hydrangeaEvacuationPolicy(
        defaults: UserDefaults = .standard
    ) -> HydrangeaEvacuationPolicy {
        HydrangeaEvacuationPolicy(auto: automaticEvacuationSetting(in: defaults))
    }

    public var automaticEvacuationEnabled: Bool { Self.automaticEvacuationSetting() }

    /// Persists the choice, then applies it to the running node without touching its thresholds.
    public func setAutomaticEvacuationEnabled(_ enabled: Bool) async {
        UserDefaults.standard.set(enabled, forKey: Self.automaticEvacuationDefaultsKey)
        await setAutomaticEvacuation(enabled)
    }
}

// MARK: - Lease grantors on the summary (C5 P4)

extension AppStore {
    /// `SessionSummary.leaseGrantorIDs`: the devices lending this chat a workspace (the node's
    /// borrower stamps), so each learns it may follow the chat's lane as `.lease`. Nil, and so
    /// not encoded, whenever the chat borrows nothing, which is every summary today. The node
    /// republishes the row through `standbyAssignmentsChanged` when the answer moves.
    func publishedLeaseGrantorIDs(for session: Session) -> [String]? {
        let grantors = hydrangeaNode?.leaseGrantorIDs(for: session.id) ?? []
        return grantors.isEmpty ? nil : grantors
    }
}

// MARK: - Leased workspaces, the borrower side (C5 P10)

extension AppStore {
    /// The borrower's kill switch (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §3.3): on unless the
    /// user turned it off, read per decision. Serving other devices is a separate, grantor-side
    /// setting that arrives with the Settings pane.
    static let leaseBorrowingDefaultsKey = "nucleic.leases.borrow"

    static func leaseBorrowingEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: leaseBorrowingDefaultsKey) == nil
            ? true : defaults.bool(forKey: leaseBorrowingDefaultsKey)
    }

    /// Wires this Mac's borrower side to the tool endpoint: a session's `linux_container exec`
    /// that this Mac should not run goes to another device's workspace, through the SDK's
    /// ``MeshWorkspaceExecProvider`` over the node's lease client. The node chooses the grantor
    /// among the peers that qualify (P7's placement over their presence cards, falling to the next
    /// on a refusal), the session's checkout is the leased workspace's worktree (the grantor
    /// follows its lane, and the guest's writes come back through the write-back lane), and the
    /// lease shows on the session's summary (`leaseGrantorIDs`) and, when a write-back parks, in
    /// Parked Edits with its provenance. Called once the node exists.
    func configureLeasedWorkspaces(node: HydrangeaNode) {
        runtimeHost.workspaceExecAdapter.leased.configure(.init(
            // The node knows its own device (and so has a client) only once it has started.
            client: { await node.workspaceLeaseClient() },
            offer: { [weak self] spec, session, generation in
                guard let self else { throw WorkspaceLeaseRefusalError(.servingDisabled) }
                return try await self.leaseOffer(
                    for: spec, session: session, ownerGeneration: generation)
            },
            candidates: { [weak self] offer in await self?.leaseCandidates(for: offer) ?? [] },
            laneCursor: { session in await node.leaseExecCursor(for: session) },
            ownerGeneration: { [weak self] session in
                await self?.sessionWorktree(session)?.ownerGeneration
            },
            shouldLease: { [weak self] exec in
                await self?.shouldLeaseContainerExec(exec) ?? false
            },
            shouldLeaseVM: { [weak self] exec in
                await self?.shouldLeaseVMExec(exec) ?? false
            }))
    }

    /// A portable request for a workspace the session wants run elsewhere: no host path crosses,
    /// the checkout is named by session and project, and the guest mounts it at the owner's own
    /// worktree path. Every guest class is leasable (a Linux container, a Linux or a macOS VM),
    /// and only the ones the borrow settings allow are offered (``WorkspaceLeaseOfferBuilder``).
    func leaseOffer(
        for spec: WorkspaceSpec, session: SessionID, ownerGeneration: UInt64?
    ) async throws -> WorkspaceLeaseOffer {
        guard let worktree = await sessionWorktree(session) else {
            throw WorkspaceLeaseRefusalError(.unsupportedClass)
        }
        guard leaseProjectBorrows(projectUUID: worktree.projectUUID) else {
            throw WorkspaceLeaseRefusalError(.servingDisabled)
        }
        return try WorkspaceLeaseOfferBuilder(
            borrow: WorkspaceLeaseSettings.borrowPolicy(), architecture: Self.hostArch
        ).offer(
            for: spec, session: session, ownerGeneration: ownerGeneration,
            worktree: WorkspaceLeaseWorktree(
                sessionID: session, projectUUID: worktree.projectUUID, guestPath: worktree.path))
    }

    /// The grantors an offer may go to, best first: the node's placement over the peers' presence.
    /// A session whose project leaves resuscitation out borrows nothing (kept alongside the
    /// project's own borrow switch, `leaseProjectBorrows`).
    func leaseCandidates(for offer: WorkspaceLeaseOffer) async -> [String] {
        guard let node = hydrangeaNode,
            let session = await standbySessions().first(where: { $0.sessionID == offer.sessionID })
        else { return [] }
        return await node.leaseGrantorCandidates(for: offer.spec, session: session)
    }

    /// Whether the project owning the Hydrangea namespace `projectUUID` lets its chats borrow
    /// (`WorkspaceLeaseSettings.projectBorrows`). A namespace no local project owns has no
    /// override, so it borrows by default.
    func leaseProjectBorrows(projectUUID: UUID, in defaults: UserDefaults = .standard) -> Bool {
        guard let project = projects.first(where: {
            convergenceProject($0, bindings: []).projectUUID == projectUUID
        }) else { return true }
        return WorkspaceLeaseSettings.projectBorrows(project.id, in: defaults)
    }

    func leaseProjectBorrows(session: SessionID, in defaults: UserDefaults = .standard) async -> Bool {
        guard let worktree = await sessionWorktree(session) else { return true }
        return leaseProjectBorrows(projectUUID: worktree.projectUUID, in: defaults)
    }

    /// Spill-over (§3.1): a command runs on a leased workspace when this Mac cannot run it, or is
    /// under memory pressure. Between turns the session moves instead; this is the mid-turn answer.
    func shouldLeaseContainerExec(_ exec: LeasedContainerExec) async -> Bool {
        guard WorkspaceLeaseSettings.borrows(exec.spec.role), hydrangeaNode != nil else {
            return false
        }
        guard await leaseProjectBorrows(session: exec.session) else { return false }
        if !runtimeHost.workspaceExecAdapter.servesContainers { return true }
        return (HostMemoryPressure.shared.level ?? .low) >= .high
    }

    /// The same decision for a VM command (C5 §8.20): the class is borrowable, and this Mac either
    /// has been turned away for capacity (`localRefused`: the VM cap), is under memory pressure, or
    /// cannot run the VM at all.
    func shouldLeaseVMExec(_ exec: LeasedVMExec) async -> Bool {
        guard WorkspaceLeaseSettings.borrows(exec.guestOS.workspaceClass), hydrangeaNode != nil else {
            return false
        }
        guard await leaseProjectBorrows(session: exec.session) else { return false }
        if exec.localRefused || !MacVMManager.isSupported { return true }
        return (HostMemoryPressure.shared.level ?? .low) >= .high
    }
}

// MARK: - Leased workspaces, the grantor side (C5 §8.20)

extension AppStore {
    /// The classes this Mac lends, read when the node is built (it publishes them as `leasable`
    /// and advertises `canServeWorkspaceLeases`): the ones Settings turned on that this Mac can
    /// actually run. Turning a class on takes effect at the next launch; turning one off refuses
    /// the next offer at once, because the resolver reads the setting per offer.
    func leaseServedClasses(defaults: UserDefaults = .standard) -> Set<WorkspaceClass> {
        let wanted = WorkspaceLeaseSettings.servePolicy(in: defaults).leasable
        return wanted.filter { leaseProvider(for: $0) != nil }
    }

    /// The exec provider that runs a leased workspace of `workspaceClass` here: the container
    /// manager's for a Linux container, the workspace host's VM provider for a guest.
    func leaseProvider(for workspaceClass: WorkspaceClass) -> (any WorkspaceExecProvider)? {
        if workspaceClass.isContainer {
            return containerManager.map { NucleicContainerExecProvider(manager: $0) }
        }
        guard workspaceClass.isVM, MacVMManager.isSupported else { return nil }
        return workspaceHost.vmExecProvider()
    }

    /// The grantor's serving delegate: a ``WorkspaceLeaseServer`` over this Mac's providers and the
    /// session checkouts the node's lane follower keeps, resolving each portable request under the
    /// live serve policy. Nil when this Mac lends nothing, which leaves the node a plain borrower.
    func leaseServingDelegate() -> (any WorkspaceLeaseServing)? {
        let classes = leaseServedClasses()
        guard !classes.isEmpty else { return nil }
        let providers = Dictionary(uniqueKeysWithValues: classes.compactMap { kind in
            leaseProvider(for: kind).map { (kind, $0) }
        })
        let resolver = HydrangeaHostedLeaseResolver(
            base: PolicyWorkspaceLeaseSpecResolver(
                policy: { WorkspaceLeaseSettings.servePolicy() }, hostArchitecture: Self.hostArch,
                defaults: .init(
                    containerImage: ProjectSandbox.defaultImage,
                    containerIdleTimeout: TimeInterval(ProjectSandbox.defaultIdleTimeoutSeconds),
                    vmCPUs: MacVMSettings.vmCPUs, vmMemoryGiB: MacVMSettings.vmMemoryGiB,
                    vmGuestUser: MacVMSettings.sshUser)),
            tap: leaseGuestTraceTap())
        return WorkspaceLeaseServer(
            leasableClasses: classes, resolver: resolver, provider: { providers[$0] },
            // H3 round 6d (delta review 9 F3): the checkout the server mounts read-write into a leased container or
            // VM is checked link-free from its anchor and its containing folder remembered as agent-writable (the
            // snapshot before this returns, the data root's file after); a refused checkout is nil, which the server
            // reports as `checkoutUnavailable` and mounts nothing.
            checkout: { [weak self] session in
                guard let self, let tree = await self.hydrangeaNode?.leaseCheckout(of: session) else { return nil }
                return await self.hostGitCheckedLeaseCheckout(tree)
            },
            observe: { guest, observations in
                HydrangeaLeaseGuestTaps.shared.tap?.ingest(observations: observations, forGuest: guest)
            })
    }
}

extension AppStore {
    /// The leases this Mac holds and lends, for the Mesh Viewer (C5 §8.20). Empty before the node
    /// exists.
    public func leaseDiagnostics() async -> HydrangeaLeaseDiagnostics {
        await hydrangeaNode?.leaseDiagnostics() ?? HydrangeaLeaseDiagnostics()
    }

    /// The root lanes this Mac follows that hold deletes and overwrites back as pending reconcile
    /// (the D4-D6 pause: root-lane followers are non-destructive by default), for the Mesh Viewer.
    /// Empty before the node exists and when nothing is parked.
    public func rootLanePendingReconciles() async -> [HydrangeaRootLanePendingReconcile] {
        await hydrangeaNode?.rootLanePendingReconciles() ?? []
    }
}

/// The grantor's resolver: the policy's, plus the note of which of this Mac's guests now serves
/// whose lease, so the gate's events for it go to the lease's owner (`LeaseGuestTraceTap`).
struct HydrangeaHostedLeaseResolver: WorkspaceLeaseSpecResolver {
    let base: PolicyWorkspaceLeaseSpecResolver
    let tap: LeaseGuestTraceTap

    func resolve(_ spec: WorkspaceLeaseSpec, for offer: WorkspaceLeaseOffer) async throws
        -> WorkspaceLeaseResolution
    {
        let resolution = try await base.resolve(spec, for: offer)
        if let name = resolution.spec.logicalName {
            // A container is named by its gate; a VM has none, so the tap also declares the
            // shell-only environment its launcher can vouch for (B7 still asks about the rest).
            tap.host(guest: name, as: LeaseHostedWorkspace(
                leaseID: offer.leaseID, owner: offer.sessionID,
                workspaceClass: resolution.spec.workspaceClass,
                guestWorktree: resolution.guestWorktreePath))
        }
        return resolution
    }
}

extension AppStore {
    public func hydrangeaHeads(projectUUID: UUID?) async -> [HydrangeaHead] { [] }

    /// The applied-pin markers this Mac can prove at reply time (§7.1).
    ///
    /// Unlike the head and blob answers above — which the node adapter serves from the shard store
    /// — this one is genuinely the host's, and the node adapter forwards to it: proof is a
    /// statement about a *checkout* and the metadata database that records it, and the node has
    /// neither. Mirrored ciphertext is never an input here, by construction: the only candidates
    /// are durable `hydrangea_applied_project_pin` rows, and each is re-probed against the
    /// project's live object database before it may be attached to a reply.
    ///
    /// A record whose probe fails is retired in the background. It is *not* retired synchronously:
    /// the reply already omits it, and blocking a peer's heads fetch on a local write would make
    /// serving slower in exactly the case that is already going wrong.
    public func hydrangeaAppliedProjectPins(
        projectUUID: UUID?
    ) async -> [HydrangeaAppliedProjectPin] {
        guard let records = try? await database.hydrangeaAppliedProjectPins(),
              !records.isEmpty
        else { return [] }
        func identity(_ pin: HydrangeaAppliedProjectPin) -> String {
            [
                pin.projectID.rawValue, pin.sourceProjectUUID.uuidString, pin.writerDeviceID,
                pin.historyManifestID, pin.rootCheckoutManifestID,
            ].joined(separator: "\u{1}")
        }
        var candidates: [HydrangeaAppliedPinProofCandidate] = []
        var byPin: [String: HydrangeaAppliedProjectPinRecord] = [:]
        for record in records {
            // The repository path comes from the project's *current* row, never from the record:
            // a project the user moved has objects somewhere else now, and resolving from the
            // record would prove a stale location still holds them.
            guard let project = projects.first(where: { $0.id == record.localProjectID })
                ?? archivedProjects.first(where: { $0.id == record.localProjectID })
            else { continue }
            candidates.append(HydrangeaAppliedPinProofCandidate(
                pin: record.appliedPin,
                repositoryPath: project.rootPath,
                commonGitDirectory: record.commonGitDirectory,
                promisedCommitSHAs: record.promisedCommitSHAs,
                promisedTreeSHAs: record.promisedTreeSHAs))
            byPin[identity(record.appliedPin)] = record
        }
        guard !candidates.isEmpty else { return [] }
        let result = await HydrangeaAppliedPinProver.shared.proofs(
            candidates, projectUUID: projectUUID)
        if !result.stale.isEmpty {
            let stale = result.stale.compactMap { byPin[identity($0)] }
            let database = self.database
            Task.detached {
                for record in stale {
                    try? await database.deleteHydrangeaAppliedProjectPin(
                        localProjectID: record.localProjectID,
                        sourceProjectUUID: record.sourceProjectUUID,
                        sourceDeviceID: record.sourceDeviceID,
                        historyManifestID: record.historyManifestID,
                        rootCheckoutManifestID: record.rootCheckoutManifestID)
                }
            }
        }
        return result.pins
    }
    public func hydrangeaManifestBlob(id: String, projectUUID: UUID) async -> Data? { nil }
    public func hydrangeaShardBlob(id: String, projectUUID: UUID) async -> Data? { nil }
    public func hydrangeaLockWouldBlock(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> Bool { false }
    public func hydrangeaLockAcquire(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> HydrangeaLockDecisionMsg.Outcome { .cancelled }
    public func hydrangeaLockRelease(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> Bool { false }
}

// MARK: - Phase 6 dispatch host boundary

extension AppStore: HydrangeaDispatchDelegate, HydrangeaSessionDiagnosticsProviding {
    public func runDispatchedChat(
        _ request: StartChatRequest,
        requestID: String,
        from sourceDeviceID: String
    ) async -> WireChatStarted {
        await startChatAcknowledged(request, requestID: requestID, from: sourceDeviceID)
    }

    public func canMaterializeProjectsNow() async -> Bool {
        canMaterializeProjectsHere
    }

    /// Reproduce the sender's project here from pinned Hydrangea content (§5), or say why not.
    ///
    /// Only the materialization shape is handled: a request carrying `materialize` describes
    /// content, not a remote to clone, and its `gitURL` must be exactly empty. A request that
    /// carries both is malformed rather than ambiguous — honoring one of them would be this host
    /// deciding which project the dispatcher meant, which is not its call. A plain clone request
    /// is still refused, so a dispatcher that picks this host as a materializer and sends the
    /// wrong shape reranks immediately instead of burning its budget.
    ///
    /// `requestID` must equal `materialize.acquisitionRequestID`: they are the same idempotency
    /// key seen from the wire and from the journal, and a mismatch would let one retry be
    /// deduplicated on one of them and not the other.
    ///
    /// The pin's own `sourceDeviceID` must be the device on the other end of this connection,
    /// mirroring the dispatched-start check. Everything downstream — the namespace binding this
    /// writes, the fetch candidates, the applied-pin marker — names a device, and a pin is
    /// payload: without this, any paired peer could present a third device's pin and have this
    /// host bind its namespace to a device that never sent anything.
    public func materializeProject(
        _ request: WireCreateProjectRequest,
        from sourceDeviceID: String
    ) async throws -> WireProjectCreated {
        // T3 backstop (tenancy plan §7.1.2 table F, G2): materialization binds a namespace to the
        // sender and fetches content from it, so a guest never reaches it. The gate is
        // `ConnectionHandler` (and the node adapter's own check); this repeats it where the sender
        // is a plain device ID. The one sender rule (`refusesGuestSender`): the pin is read from
        // the authoritative store, which the projection trails by a fold, and a sender with no pin
        // is refused too (logged as unknown), since materialization only ever arrives on a pinned
        // connection.
        if await refusesGuestSender(sourceDeviceID, verb: "createProject") {
            throw WireError(
                code: .unauthorized,
                message: "Guest devices can't start projects on this build.")
        }
        guard let materialize = request.materialize else {
            throw WireError(
                code: .unsupported,
                message: "This host only accepts materialization requests, not clones.")
        }
        guard request.gitURL.isEmpty else {
            throw WireError(
                code: .malformed,
                message: "A materialization request can't also name a git URL.")
        }
        guard let requestID = request.requestID,
            requestID == materialize.acquisitionRequestID
        else {
            throw WireError(
                code: .malformed,
                message: "A materialization request's ID must match its acquisition ID.")
        }
        guard materialize.pin.sourceDeviceID == sourceDeviceID else {
            throw WireError(
                code: .unauthorized,
                message: "That dispatch claims an origin device it isn't sending from.")
        }
        guard let lease = beginProjectMaterializationLease() else {
            throw Self.transientMaterializationRefusal(
                "This host is temporarily unavailable for project materialization.")
        }
        defer { finishProjectMaterializationLease(lease) }
        let outcome = try await materializeHydrangeaProject(
            materialize, from: sourceDeviceID, lease: lease.token)
        return WireProjectCreated(
            requestID: requestID, projectID: outcome.projectID, name: outcome.name,
            acquisition: outcome.acquisition)
    }

    /// The host-observed half of the ranking snapshot (§3.1), built by the *same* function the
    /// cockpit's preview uses, so the composer and the engine can never join different facts onto
    /// the same presence cards.
    ///
    /// `pin` scopes the receiver-authored applied-pin proof to this dispatch snapshot. The node
    /// probes hosts whose per-generation evidence is unknown or expired within one three-second
    /// deadline; complete evidence promotes an exact holder, while an incomplete proof remains a
    /// proved mismatch and absence remains unknown.
    ///
    /// Key supply (§5.1) is the paired Macs this Mac may seal the pin's keys to, confirmed against
    /// custody here; when nothing else could take the dispatch without it, this may ask the user
    /// once about sharing the key with one more Mac.
    public func placementFacts(pin: HydrangeaMaterializationPin?) async -> HydrangeaPlacementFacts {
        let observed = meshDispatchPlacementFacts(pin: pin)
        guard let pin, let hydrangeaNode else { return observed }
        let hostIDs = Set(meshDispatchCandidates(facts: observed).map(\.hostID))
        let evidence = await hydrangeaNode.pinPlacementEvidence(for: pin, hostIDs: hostIDs)
        hydrangeaPlacementPreview[pin.projectUUID] = HydrangeaPlacementPreview(
            pin: pin, evidence: evidence, observedAt: Date())
        let keySupply = await projectKeySupplyHostIDs(
            for: pin, observed: observed, evidence: evidence)
        return HydrangeaPlacementFacts(
            readyHostIDs: observed.readyHostIDs,
            materializeCapableHostIDs: observed.materializeCapableHostIDs,
            heldPinnedStateByHost: evidence.held,
            keySupplyHostIDs: keySupply,
            shardResidencyByHost: evidence.residency)
    }

    /// Rerun the §4.1 capture barrier before a parked row is reranked. A pin captured at park time
    /// describes a checkout the user has very likely moved on from, so it is never reused: the
    /// drain either gets a fresh pin, gives up the materialization claim in favour of the clone
    /// route, or leaves the row parked.
    public func recaptureForDispatch(
        _ chat: HydrangeaChatDispatch
    ) async -> HydrangeaDispatchRecapture {
        guard let project = resolvedProject(chat.projectID) else {
            // Nothing to capture and nothing to clone *from* — the local project this chat was
            // issued against is gone, so no later drain can improve on this.
            return .terminal(reason: "This project is no longer on this Mac.")
        }
        switch await captureProjectPinForDispatch(project) {
        case .pinned(let pin):
            return .recaptured(Self.chatDispatch(chat, pin: pin))
        case .unpinned(let reason):
            // The clone route is unaffected by a failed capture, so a cloneable project simply
            // drops its materialization claim and ranks exactly as it did before slice 3.
            if chat.cloneURL != nil { return .recaptured(Self.chatDispatch(chat, pin: nil)) }
            if reason == .unenrolledWithoutClone {
                return .terminal(reason: "This project isn't enrolled in Hydrangea.")
            }
            // Busy, mid-mutation, or excluded by a content policy the user may yet widen: stay
            // parked rather than destroy the chat. Never route on the stale parked pin.
            return .retryLater
        }
    }

    /// `chat` with its materialization claim replaced wholesale. All four claim fields move
    /// together so a recaptured request can never carry a pin from one capture and a head branch
    /// from another.
    static func chatDispatch(
        _ chat: HydrangeaChatDispatch,
        pin: HydrangeaMaterializationPin?
    ) -> HydrangeaChatDispatch {
        HydrangeaChatDispatch(
            projectID: chat.projectID,
            projectName: chat.projectName,
            project: chat.project,
            cloneURL: chat.cloneURL,
            cloneBranch: chat.cloneBranch,
            message: chat.message,
            model: chat.model,
            effort: chat.effort,
            auto: chat.auto,
            reveal: chat.reveal,
            sshOverCloudflared: chat.sshOverCloudflared,
            context: chat.context,
            projectUUID: pin?.projectUUID,
            headBranch: pin?.headBranch,
            materializationPin: pin,
            hasDurableHeads: pin != nil,
            // Not part of the claim: the placement hint rides along unchanged.
            environmentDemand: chat.environmentDemand)
    }

    /// This host's advertised capability card, including the §9 materialization bit. Built by
    /// `localRunnerPresence()`, which derives that bit from the same predicate the Welcome uses.
    public func presenceCard() async -> RunnerPresence {
        if let hydrangeaDurabilityPort {
            for project in projects
            where !project.isArchived && project.id != Self.ephemeralProjectID
                && hydrangeaDispatchPinCache[project.id] == nil
                && !hydrangeaDispatchPinReadinessChecked.contains(project.id)
            {
                let projectUUID = UUID(uuidString: project.id.rawValue)
                    ?? HydrangeaService.derivedUUID(fromLegacyID: project.id.rawValue)
                let input = HydrangeaService.ProjectInput(
                    uuid: projectUUID, displayName: project.name, rootPath: project.rootPath,
                    defaultBranch: project.defaultBranch.value)
                guard let result = await hydrangeaDurabilityPort.existingDurablePin(for: input)
                else { continue }
                switch result {
                case .success(let pin?):
                    hydrangeaDispatchPinCache[project.id] = pin
                    hydrangeaDispatchPinReadinessChecked.remove(project.id)
                case .success(nil):
                    hydrangeaDispatchPinReadinessChecked.insert(project.id)
                case .failure:
                    hydrangeaDispatchPinReadinessChecked.insert(project.id)
                }
            }
        }
        guard let card = await localRunnerPresence() else {
            preconditionFailure("The AppStore presence builder unexpectedly returned no card")
        }
        return card
    }

    public nonisolated var dispatchStore: any MeshDispatchPersisting {
        hydrangeaDispatchStore
    }

    public func rebalanceCandidates() async -> [HydrangeaRebalanceCandidate] {
        await nodeRebalanceCandidates()
    }

    public func didRebalanceSession(
        _ id: SessionID,
        to hostID: String,
        ackPending: Bool
    ) async {
        await recordNodeRebalance(id, to: hostID, ackPending: ackPending)
    }

    public func hydrangeaSessionDiagnosticsSnapshot() async -> [HydrangeaSessionDiagnostic] {
        await hydrangeaSessionDiagnosticsSnapshotForNode()
    }
}

// MARK: - Mesh stop visibility

@MainActor
extension AppStore {
    /// Test seam: receives every line `logMeshLifecycle` writes, so tests assert on what reached
    /// the persisted `mesh-lifecycle` category without reading the unified log.
    static var meshLifecycleLogSink: ((MeshLifecycleLogLevel, String) -> Void)?

    /// The app's persisted mesh-lifecycle trail (`com.nucleic` / `mesh-lifecycle`, the node's
    /// category). `.notice` and `.error` both persist; the diagnostics ring alone does not.
    func logMeshLifecycle(_ level: MeshLifecycleLogLevel, _ message: String) {
        switch level {
        case .notice: appMeshLifecycleLog.notice("\(message, privacy: .public)")
        case .error: appMeshLifecycleLog.error("\(message, privacy: .public)")
        }
        Self.meshLifecycleLogSink?(level, message)
    }

    /// `startSyncServer` returned without starting the node. The `lastError` it just set is the
    /// only other trace, and it is overwritten by the next error; this one persists, and the
    /// state lets Settings offer a restart.
    func noteSyncServerBailout(_ message: String) {
        logMeshLifecycle(.error, "startSyncServer bailed out: \(message)")
        meshDiag(.peer, level: .error, "mesh service did not start", detail: message)
        hydrangeaMeshOffState = HydrangeaMeshOffState(
            kind: .startFailed, reason: message, failureMessage: message)
    }

    /// The running → off transition. Persisted at `.notice` with the node's teardown reason (the
    /// ring entry alone was `.info`, so an unattended stop left no trace). An unexpected stop is a
    /// ring warning; the stops the node follows with its own restart stay `.info`.
    func noteHydrangeaMeshServiceStopped(_ snapshot: HydrangeaServerDiagnostics) {
        let selfHealing = !snapshot.desiredRunning
            || HydrangeaMeshOffState.isSelfHealing(teardownReason: snapshot.lastTeardownReason)
        let detail = [
            snapshot.lastTeardownReason.map { "reason=\($0)" },
            snapshot.offReason.map { "off=\($0)" },
        ].compactMap { $0 }.joined(separator: " ")
        meshDiag(.peer, level: selfHealing ? .info : .warning, "mesh service stopped",
            detail: detail.isEmpty ? nil : detail)
        logMeshLifecycle(.notice,
            "mesh service stopped reason=\(snapshot.lastTeardownReason ?? "unknown") "
            + "offReason=\(snapshot.offReason ?? "none") "
            + "recovering=\(snapshot.recoveringSources.map(\.rawValue).joined(separator: ",")) "
            + "attempts=\(snapshot.recoveryAttempts)")
    }

    /// Project the node's off-reason and recovery state into `hydrangeaMeshOffState`, log the
    /// failure once per change (the node republishes diagnostics on every presence update), and
    /// clear the red bubble the failure raised once the server runs again.
    func foldHydrangeaMeshOffState(_ snapshot: HydrangeaServerDiagnostics) {
        let previous = hydrangeaMeshOffState
        let next: HydrangeaMeshOffState?
        switch snapshot.state {
        case .starting:
            return
        case .running:
            next = nil
        case .off:
            // Derived from the node's own run intent (`desiredRunning`, which every start path
            // sets and `stop()` clears) and the current failure; `lastTeardownReason` is history
            // (it stays set once the server runs again) and only labels the failure.
            let sources = snapshot.recoveringSources.map(\.rawValue)
            let reason = (snapshot.offReason ?? snapshot.lastError?.message).map {
                $0.hasSuffix("; recovering") ? String($0.dropLast("; recovering".count)) : $0
            }
            // The node's own note for a deliberate teardown, with no error beside it, is the
            // stop itself and not a failure to run.
            let isTeardownNote = snapshot.lastError == nil
                && snapshot.offReason?.hasPrefix(HydrangeaMeshOffState.teardownNotePrefix) == true
            if !snapshot.desiredRunning {
                // Remote access is off by choice: nothing is wanted, so whatever reason or
                // recovery state the snapshot still carries is not a failure to run. The bail-out
                // `startSyncServer` took is the exception: it stopped the node before returning,
                // and that stop is not a choice to leave remote access off.
                if previous?.kind == .startFailed { return }
                next = nil
            } else if !sources.isEmpty || snapshot.offReason?.hasSuffix("; recovering") == true {
                // A recovery is in flight now. The node's first publication of a live failure
                // names it in `offReason` ("; recovering") before the recovery has begun and the
                // sources are filled in, so the tail counts even with none listed.
                next = HydrangeaMeshOffState(
                    kind: .recovering, reason: reason ?? "unknown",
                    teardownReason: snapshot.lastTeardownReason, recoveringSources: sources,
                    recoveryAttempts: snapshot.recoveryAttempts,
                    failureMessage: snapshot.lastError?.message)
            } else if let reason, !isTeardownNote {
                // The node is off with a reason now. After a deliberate teardown that is the
                // replacement start failing; otherwise the server stopped on its own.
                next = HydrangeaMeshOffState(
                    kind: HydrangeaMeshOffState.isSelfHealing(
                        teardownReason: snapshot.lastTeardownReason) ? .startFailed : .stopped,
                    reason: reason, teardownReason: snapshot.lastTeardownReason,
                    recoveryAttempts: snapshot.recoveryAttempts,
                    failureMessage: snapshot.lastError?.message)
            } else if previous?.kind == .startFailed {
                // The node reports the stop `startSyncServer` took before bailing out; that is not
                // a choice to leave remote access off.
                return
            } else {
                next = nil
            }
        }
        guard next != previous else { return }
        hydrangeaMeshOffState = next

        if let next {
            let changed = previous == nil || previous?.kind != next.kind
                || previous?.reason != next.reason
                || previous?.failureMessage != next.failureMessage
            guard changed else { return }
            if let gate = next.failureMessage.flatMap(HydrangeaMeshOffState.gateFailure(in:)) {
                logMeshLifecycle(.error,
                    "persistence gate failed source=\(gate.source) message=\(gate.message) "
                    + "teardown=\(next.teardownReason ?? "none") "
                    + (next.kind == .recovering
                        ? "recovering=\((next.recoveringSources.isEmpty ? [gate.source] : next.recoveringSources).joined(separator: ","))"
                        : "not recovering"))
            } else {
                logMeshLifecycle(.error,
                    "mesh service off: \(next.reason) teardown=\(next.teardownReason ?? "none")")
            }
        } else if let previous, snapshot.state == .running {
            let after: String
            switch previous.kind {
            case .recovering: after = "persistence failure"
            case .stopped: after = "unexpected stop"
            case .startFailed: after = "failed start"
            }
            logMeshLifecycle(.notice,
                "mesh service recovered after \(after) "
                + "reason=\(previous.reason) attempts=\(previous.recoveryAttempts)")
            meshDiag(.peer, "mesh service recovered", detail: previous.reason)
            if let failureMessage = previous.failureMessage, lastError == failureMessage {
                lastError = nil
            }
        }
    }
}

// MARK: - Checkpoint 2b client folding

@MainActor
extension AppStore {
    /// Fold the node's outbound-client state. The client has no observable of its own yet, so a
    /// failure surfaces on `lastError` and running/off transitions land in mesh diagnostics —
    /// deduped, because the node republishes diagnostics on every presence update.
    func foldHydrangeaClientDiagnostics(_ diagnostics: HydrangeaClientDiagnostics) {
        if let failure = diagnostics.lastError { lastError = failure.message }
        guard diagnostics.state != hydrangeaNodeClientState else { return }
        hydrangeaNodeClientState = diagnostics.state
        switch diagnostics.state {
        case .running:
            noteNetworkActivity(kind: .link, direction: .both, summary: "Mesh client started")
            meshDiag(.peer, "mesh client started", detail: "\(diagnostics.peerCount) peers")
        case .off:
            noteNetworkActivity(kind: .link, direction: .both, summary: "Mesh client stopped", state: .idle)
            meshDiag(.peer, "mesh client stopped")
        case .starting:
            break
        }
    }

    func foldHydrangeaDurabilityDiagnostics(_ diagnostics: HydrangeaDurabilityDiagnostics) {
        if let failure = diagnostics.lastError { lastError = failure.message }
        guard diagnostics != hydrangeaDurabilityDiagnostics else { return }
        let couldMaterializeBeforeFold = canMaterializeProjectsHere
        let previousState = hydrangeaDurabilityDiagnostics.state
        let previousTick = hydrangeaDurabilityDiagnostics.lastTickAt
        hydrangeaDurabilityDiagnostics = diagnostics
        let readinessMayHaveChanged = previousTick != diagnostics.lastTickAt
        if readinessMayHaveChanged {
            hydrangeaDispatchPinReadinessChecked.removeAll()
        }
        if previousState != diagnostics.state {
            switch diagnostics.state {
            case .running:
                LaunchClock.shared.noteOnce(.durabilityStarted)
                noteNetworkActivity(kind: .durability, direction: .both, summary: "Durability started")
                meshDiag(.peer, "Hydrangea durability started",
                    detail: diagnostics.producerGenerationID.map(String.init))
            case .off:
                noteNetworkActivity(kind: .durability, direction: .both, summary: "Durability stopped", state: .idle)
                meshDiag(.peer, "Hydrangea durability stopped")
            }
        }
        if readinessMayHaveChanged || couldMaterializeBeforeFold != canMaterializeProjectsHere {
            publishRunnerPresence()
        }
    }

    /// Replace the app's peer table from a node snapshot. `meshPeers` remains the one surface
    /// every existing reader (sidebar, dispatcher, transfer pickers, Settings) looks at, so this
    /// runs exactly the consumer body the app has always run on a presence change — the app
    /// stays the event consumer while the node owns the presence stream.
    func foldHydrangeaPeerSnapshot(_ snapshot: HydrangeaPeerSnapshot) async {
        let peers = snapshot.peers.map(PeerClient.PeerPresence.init)
        logDeferredResuscitationRemovals(from: meshPeers, to: peers)
        recordMeshPeerChanges(from: meshPeers, to: peers)
        meshPeers = peers
        // Unified projection (design §10.12): every peer's rows, dashboard, capabilities and
        // opaque facets are applied to the one schema-blind store the viewer folds from.
        // `meshPeers` stays populated for its remaining readers, but no surface derives a
        // session row from it any more.
        await projectionFoldPeers(peers, transportGeneration: snapshot.generationID)
        // The session fence: a peer that now outranks this Mac for one of its sessions makes it
        // step down here, before the session can write again (AGENT_RESUSCITATION §4.2).
        await observeSessionOwnership(in: peers)
        await reconcileResuscitationCandidates(in: peers)
        await refreshHydrangeaMirrors()
        trackCloudRunnerDisconnects(peers)
        // No transcript-sync reconcile here: the node's mirror policy is reconciled from this very
        // snapshot inside the client runtime, so folding it here too would run the reconcile twice
        // over one store. The cloud-runner mirror refresh two lines above is an unrelated concept.
    }

    /// One line per connection and peer while the resuscitation ledger defers removals because
    /// the peer's session list has not arrived (`HydrangeaResuscitationLedger.removalsDeferred`).
    /// Edge-triggered against the previous table, so a long list does not log on every fold.
    private func logDeferredResuscitationRemovals(
        from previous: [PeerClient.PeerPresence], to peers: [PeerClient.PeerPresence]
    ) {
        let deferred = HydrangeaResuscitationLedger.removalsDeferred(
            peers: peers.map(HydrangeaResuscitationPeerView.init(presence:)))
        for deviceID in deferred {
            let before = previous.first { $0.deviceID == deviceID }
            if let before, before.connected, !before.sessionListReceived { continue }
            meshDiag(.peer,
                "ledger: \(deviceID.prefix(8)) connected, session list not received; removals deferred")
        }
    }

    /// Idempotent UI projection of node-owned runner cards. The app remains the rendering mirror;
    /// scheduler side effects stay entirely in the node on this route.
    func foldHydrangeaRunnerPresence(hostID: String, presence: RunnerPresence) async {
        noteNetworkPresence(hostID: hostID, presence: presence)
        let previous = runnerPresenceByHost[hostID]
        guard previous != presence else { return }
        runnerPresenceByHost[hostID] = presence
        let cap = presence.maxConcurrent.map(String.init) ?? "∞"
        meshDiag(.presence,
            "presence: \(meshHostLabel(hostID)) \(presence.activeSessionCount)/\(cap) active",
            detail: "dispatch \(presence.acceptsMeshDispatch ? "on" : "off")"
                + " · \(presence.projects.count) project(s)"
                + (presence.canCreateProjects ? " · can clone" : "")
                + Self.environmentDiagnostic(presence.environmentProfile))
        await refreshHydrangeaMirrors()
    }

    func foldHydrangeaRunnerPresenceRemoval(hostID: String) async {
        noteNetworkPresence(hostID: hostID, presence: nil)
        guard runnerPresenceByHost.removeValue(forKey: hostID) != nil else { return }
        await refreshHydrangeaMirrors()
    }

    /// Diagnostics only. The node emits this *after* resuming the waiter the corresponding
    /// `startDispatchedChat`/`createRemoteProject` call is suspended on, so the app must not
    /// deliver it anywhere — the app keeps no waiter maps at all.
    func foldHydrangeaDispatchOutcome(_ outcome: HydrangeaDispatchOutcome) {
        switch outcome {
        case .chatStarted(_, let peerDeviceID, let started):
            noteNetworkActivity(kind: .dispatch, peerID: peerDeviceID, direction: .inbound, summary: "Chat start acknowledged")
            meshDiag(.dispatch, "node correlated chatStarted",
                detail: "peer \(peerDeviceID.prefix(8)) request \(started.requestID)")
        case .projectCreated(_, let peerDeviceID, let created):
            noteNetworkActivity(kind: .dispatch, peerID: peerDeviceID, direction: .inbound, summary: "Project creation acknowledged")
            meshDiag(.dispatch, "node correlated projectCreated",
                detail: "peer \(peerDeviceID.prefix(8)) request \(created.requestID ?? "-")")
        }
    }

    /// The node owns `PeerClient`, LAN discovery, path monitoring and the presence/address
    /// tasks for this generation, so the app tears down only what it installed in
    /// `nodeClientDidCommit` plus its own cloud-prune bookkeeping. `meshPeers` is cleared by the
    /// node's closing empty peer snapshot.
    func stopHydrangeaNodeOwnedClientSlice() async {
        syncStopRequested = true
        transcriptSyncTicker?.cancel()
        transcriptSyncTicker = nil
        transcriptSyncCoordinator = nil
        cloudTombstonePruneTask?.cancel()
        cloudTombstonePruneTask = nil
        cloudPeerDisconnectedSince = [:]
        hydrangeaNodeClientLease = nil
        lastGossipedRoster = nil
    }
}

extension AppStore: HydrangeaNodeMigrationHook {
    /// The node commits a fresh generation on every transport restart, so this — not
    /// `startSyncServer` — is what keeps `syncHostID`/`syncHost`/`syncPairedStore` current.
    public func nodeServerDidCommit(_ lease: HydrangeaNodeServerLease) async {
        let snapshot = await hydrangeaNode?.diagnostics.serverSnapshot()
        await foldHydrangeaNode(snapshot: snapshot, lease: lease)
    }

    /// Retains the leased client surface for this generation. Hydrangea replication, its head
    /// observer, its reconcile task and the transcript mirror slice (with its 90 s cadence) all
    /// live inside the node, over the store it borrows from the app.
    public func nodeClientDidCommit(_ lease: HydrangeaNodeClientLease) async {
        hydrangeaNodeClientLease = lease
        syncStopRequested = false
        // Mesh dispatch: (re)announce this host's presence card now the mesh is up.
        publishRunnerPresence()
    }

    public func nodeGenerationWillStop(_ notice: HydrangeaNodeGenerationStopNotice) async {
        await stopHydrangeaNodeOwnedClientSlice()
    }

    public func nodePairedDevicesChanged(_ devices: [HydrangeaPairedDevice]) async {
        await foldHydrangeaNode(event: .pairedDevicesChanged(devices))
    }
}

extension AppStore: HydrangeaDurabilityDataSource {
    public func capturableSessions() async -> [HydrangeaService.SessionInput] {
        await hydrangeaCapturableSessionInputs()
    }

    public func projectInputs() async -> [HydrangeaService.ProjectInput] {
        hydrangeaDurabilityProjectInputs()
    }

    public func storageInventory() async -> HydrangeaStorageInventorySnapshot? {
        let capturedAt = Date()
        guard let rows = await hydrangeaStorageInventoryRows() else {
            return HydrangeaStorageInventorySnapshot(
                capturedAt: capturedAt,
                isComplete: false,
                ownedProjectUUIDs: [],
                openProjectUUIDs: [],
                sessions: [])
        }
        func projectUUID(_ projectID: ProjectID) -> UUID {
            UUID(uuidString: projectID.rawValue)
                ?? HydrangeaService.derivedUUID(fromLegacyID: projectID.rawValue)
        }

        // A deleted chat's retire obligation keeps its project's store as owned as a live row
        // would: eviction must wait until its tombstone heads exist to reach peers, or their
        // copies of the chain stay rooted for good. Unreadable obligations are not "none".
        guard let retiring = try? await database.pendingHydrangeaRetirements() else {
            return HydrangeaStorageInventorySnapshot(
                capturedAt: capturedAt,
                isComplete: false,
                ownedProjectUUIDs: [],
                openProjectUUIDs: [],
                sessions: [])
        }
        let owned = Set(rows.projects.map { projectUUID($0.id) })
            .union(retiring.map(\.project.uuid))
        let tenancy = await hydrangeaTenantedProjectUUIDs(
            liveProjects: rows.projects, projectUUID: projectUUID)
        var sessions = rows.sessions.map { session in
            HydrangeaStorageInventorySnapshot.Session(
                sessionID: session.id.rawValue,
                projectUUID: projectUUID(session.projectID),
                isOpen: session.id == openSessionID,
                lastActiveAt: session.updatedAt)
        }
        var openProjects = Set(sessions.filter(\.isOpen).map(\.projectUUID))
        // A viewed remote session is absent from the local database inventory. Add its view-state
        // projection explicitly so the project stays protected on the viewing Mac too.
        if let openSessionID, let openSession,
           !sessions.contains(where: { $0.sessionID == openSessionID.rawValue })
        {
            let project = projectUUID(openSession.projectID)
            sessions.append(.init(
                sessionID: openSessionID.rawValue,
                projectUUID: project,
                isOpen: true,
                lastActiveAt: openSession.updatedAt))
            openProjects.insert(project)
        }
        return HydrangeaStorageInventorySnapshot(
            capturedAt: capturedAt,
            // Completeness now spans the tenancy reads too (§7.2). A projects/sessions read that
            // succeeded while the binding, journal, or applied-pin read failed describes a device
            // whose user data is only partly accounted for, and an eviction planner told that
            // inventory is complete would treat the unread tenancy as absent.
            isComplete: tenancy.isComplete,
            ownedProjectUUIDs: owned,
            openProjectUUIDs: openProjects,
            sessions: sessions.sorted { $0.sessionID < $1.sessionID },
            tenantedProjectUUIDs: tenancy.projectUUIDs)
    }

    /// Every project UUID this device tenants, from the four durable sources §7.2 names: live
    /// Project rows, materialized namespace bindings, nonterminal acquisition journals, and
    /// registered applied-pin markers.
    ///
    /// Bindings, journals, and markers all contribute *two* UUIDs: the source namespace the
    /// content actually lives under, and the local project's own namespace. A materialized project
    /// keeps writing under its own identity once it has a local writer lane, and protecting only
    /// the source namespace would leave that new lane's shards collectable.
    ///
    /// Every read is independent and every failure only clears `isComplete` — never the set. An
    /// orphan binding (no matching live Project row) still contributes: a binding whose row is
    /// missing is a materialization that half-landed, and refusing to protect it would collect the
    /// content the repair would need.
    private func hydrangeaTenantedProjectUUIDs(
        liveProjects: [Project],
        projectUUID: (ProjectID) -> UUID
    ) async -> (projectUUIDs: Set<UUID>, isComplete: Bool) {
        var tenanted = Set(liveProjects.map { projectUUID($0.id) })
        var isComplete = true

        if let bindings = try? await database.hydrangeaNamespaceBindings() {
            for binding in bindings {
                tenanted.insert(binding.sourceProjectUUID)
                tenanted.insert(projectUUID(binding.localProjectID))
            }
        } else {
            isComplete = false
        }

        if let acquisitions = try? await database.unfinishedHydrangeaAcquisitions() {
            for acquisition in acquisitions {
                tenanted.insert(acquisition.sourceProjectUUID)
                if let local = acquisition.localProjectID {
                    tenanted.insert(projectUUID(local))
                }
            }
        } else {
            isComplete = false
        }

        if let pins = try? await database.hydrangeaAppliedProjectPins() {
            for pin in pins {
                tenanted.insert(pin.sourceProjectUUID)
                tenanted.insert(projectUUID(pin.localProjectID))
            }
        } else {
            isComplete = false
        }

        return (tenanted, isComplete)
    }

    public func retentionInventory() async -> [HydrangeaRetentionProjectInventory] {
        let persistedProjects = (projects + archivedProjects).sorted {
            $0.id.rawValue < $1.id.rawValue
        }
        var rows: [HydrangeaRetentionProjectInventory] = []
        rows.reserveCapacity(persistedProjects.count)
        for project in persistedProjects {
            let projectUUID = UUID(uuidString: project.id.rawValue)
                ?? HydrangeaService.derivedUUID(fromLegacyID: project.id.rawValue)
            let projectLifecycle: HydrangeaRetentionProjectInventory.Lifecycle =
                project.isArchived ? .archived : .active
            let persistedSessions = await sessions(for: project.id)
            rows.append(.init(
                projectUUID: projectUUID,
                lifecycle: projectLifecycle,
                sessions: persistedSessions.map {
                    .init(
                        sessionID: $0.id.rawValue,
                        lifecycle: ($0.archived || project.isArchived) ? .archived : .active)
                }))
        }
        return rows.sorted { $0.projectUUID.uuidString < $1.projectUUID.uuidString }
    }

    public func lockContexts() async -> [HydrangeaLockContext] {
        await hydrangeaLockContextBatch()
    }

    public func prepareWorktreesForLockGrant(
        _ batch: HydrangeaLockPreparationBatch
    ) async -> HydrangeaLockPreparationBatchResult {
        await runHydrangeaLockGrantPreparation(batch)
    }
}

extension AppStore: HydrangeaHostDelegate {
    public func inboundPairingConfirmationRequested(
        _ request: HydrangeaInboundPairingRequest
    ) async {
        await foldHydrangeaNode(event: .inboundPairingRequested(request))
    }

    public func inboundPairingConfirmationClosed(
        requestID: UUID,
        reason: HydrangeaInboundPairingCloseReason
    ) async {
        await foldHydrangeaNode(event: .inboundPairingClosed(
            requestID: requestID, reason: reason))
    }

    public func hostSnapshot() async -> HydrangeaHostSnapshot {
        HydrangeaHostSnapshot(
            hostInfo: hostInfo,
            hostKind: hostKind,
            capabilities: capabilities,
            modelCatalog: modelCatalog,
            intelligenceCatalog: intelligenceCatalog,
            releaseChannel: releaseChannel)
    }

    public func sessionSnapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot? {
        await snapshot(id, sinceSeq: sinceSeq)
    }

    public func transcriptBatch(
        _ id: SessionID,
        afterSeq: UInt64
    ) async -> HydrangeaTranscriptBatch? {
        guard let batch = await transcriptEvents(id, afterSeq: afterSeq) else { return nil }
        return HydrangeaTranscriptBatch(
            header: batch.header, revertEpoch: batch.revertEpoch, events: batch.events)
    }

    public func beginAgentLogin(
        _ request: WireAgentLoginBegin,
        from deviceID: String
    ) async -> AsyncStream<HydrangeaAgentLoginEvent> {
        // T3 backstop (tenancy plan §7.1.2 table F, G2): a provider login runs a browser flow on
        // this Mac and, on success, converges the mesh's accounts. `ConnectionHandler` refuses a
        // guest's `agentLoginBegin` first; this repeats the check where the sender is a plain
        // device ID, so a later routing change cannot open it. The one sender rule
        // (`refusesGuestSender`): only a sender the authoritative store pins as a member may start
        // a login; a guest is logged as one (G2), a sender with no pin as unknown.
        if await refusesGuestSender(deviceID, verb: "agentLoginBegin") {
            return AsyncStream { continuation in
                continuation.yield(.result(WireAgentLoginResult(
                    requestID: request.requestID,
                    error: "Sign-in from a guest device is not available.")))
                continuation.finish()
            }
        }
        return AsyncStream { continuation in
            Task { [weak self] in
                await self?.beginAgentLogin(request, from: deviceID) { message in
                    switch message {
                    case .agentLoginChallenge(let challenge):
                        continuation.yield(.challenge(challenge))
                    case .agentLoginResult(let result):
                        continuation.yield(.result(result))
                        continuation.finish()
                    default:
                        break
                    }
                }
            }
            continuation.onTermination = { [weak self] _ in
                Task { await self?.cancelAgentLogin(requestID: request.requestID) }
            }
        }
    }

    public func hostEvents() async -> AsyncStream<HydrangeaHostEvent> {
        let upstream: AsyncStream<HostBroadcast> = await (self as any SyncHostBridge).broadcasts()
        return AsyncStream { continuation in
            let task = Task {
                for await event in upstream {
                    if let projected = event.hydrangeaHostEvent {
                        continuation.yield(projected)
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private extension SyncTransportHint {
    var hydrangeaListenerTransport: ListenerTransport? {
        switch self {
        case .lan: .lan
        case .tailnet: .tailnet
        case .relay: .relay
        case .direct: nil
        }
    }
}

private extension ListenerTransport {
    var syncTransportHint: SyncTransportHint {
        switch self {
        case .lan: .lan
        case .tailnet: .tailnet
        case .relay: .relay
        }
    }
}

private extension PairedDevice {
    init(_ device: HydrangeaPairedDevice) {
        self.init(
            deviceID: device.deviceID,
            label: device.label,
            staticPublicKey: device.staticPublicKey,
            scope: device.scope,
            pushToken: device.pushToken,
            pairedAt: device.pairedAt,
            lastSeenAt: device.lastSeenAt,
            kind: device.kind,
            capabilities: device.capabilities,
            addresses: device.addresses,
            relayMembershipToken: device.relayMembershipToken,
            relayURL: device.relayURL,
            // The fleet-gate evidence the Mesh Viewer reads (`store.pairedDevices`). The memberwise
            // default is nil, so omitting this line compiles clean and reports "no evidence".
            wireObservation: device.wireObservation,
            // T3 (tenancy plan §7.1, F1): the pin's trust and signed grant. Both default to nil, so
            // omitting them compiles clean and reads every guest as a member, which turns off every
            // `isGuest` check in the app. `AppStoreGuestFoldTests` fails if any field is dropped here.
            trust: device.trust,
            grant: device.grant)
    }
}

private extension HydrangeaNode.Event {
    var containsPairedDevices: Bool {
        if case .pairedDevicesChanged = self { return true }
        return false
    }
}

private extension HostBroadcast {
    var hydrangeaHostEvent: HydrangeaHostEvent? {
        switch self {
        case .events(let sessionID, let events): .events(sessionID: sessionID, events: events)
        case .approvalRequested(let request): .approvalRequested(request)
        case .approvalResolved(let resolution): .approvalResolved(resolution)
        case .sessionUpdated(let summary): .sessionUpdated(summary)
        case .sessionList(let summaries): .sessionListChanged(summaries)
        case .dashboard(let snapshot): .dashboardChanged(snapshot)
        case .toolSummaries(let sessionID, let summaries):
            .toolSummariesChanged(sessionID: sessionID, summaries: summaries)
        case .transcriptReverted(let sessionID, let throughSeq, let revertEpoch):
            .transcriptReverted(
                sessionID: sessionID, throughSeq: throughSeq, revertEpoch: revertEpoch)
        case .intelligenceCatalog(let catalog): .intelligenceCatalogChanged(catalog)
        default: nil
        }
    }
}

// MARK: - Node delegates (checkpoint 2b)

private extension PeerClient.PeerPresence {
    /// The inverse of `MeshPeer.init(_:)` — the node projects presence out, the app folds it
    /// back so `meshPeers` (and every one of its readers) keeps its existing element type.
    init(_ peer: MeshPeer) {
        self.init(
            deviceID: peer.deviceID,
            label: peer.label,
            kind: peer.kind,
            connected: peer.connected,
            transport: peer.transport,
            grantedScope: peer.grantedScope,
            remotePeers: peer.remotePeers,
            sessions: peer.sessions,
            dashboard: peer.dashboard,
            // The opaque application facets (`com.nucleic.projection` among them) are the product
            // half of unified-projection readiness (§10.7). Dropping them here read as "no peer
            // has ever advertised the facet", which hard-blocks every peer's rows.
            appFacets: peer.appFacets,
            canReceiveSessionTransfer: peer.canReceiveSessionTransfer,
            canAcknowledgeDispatch: peer.canAcknowledgeDispatch,
            canTransferOnRequest: peer.canTransferOnRequest,
            // Both of these had to be folded back too: with the node owning the client, this is
            // the *only* path `meshPeers` is written by, so a capability dropped here reads as
            // "the peer can't do it" everywhere — which is what silently pushed every remote
            // start onto the legacy `startChat` arm even against a peer that answers directly.
            canStartChatDirect: peer.canStartChatDirect,
            canStartChatOnRequestingDevice: peer.canStartChatOnRequestingDevice,
            canResolveProcessStall: peer.canResolveProcessStall,
            // Same argument, one capability at a time: each of these gates a verb the viewer
            // offers on a peer-owned chat, and `canServeUnifiedProjection` is the generic half of
            // the projection readiness gate — an unforwarded `false` there hides the peer's whole
            // sidebar behind an "Update Nucleic" row.
            canSkipToolCall: peer.canSkipToolCall,
            canRevertSession: peer.canRevertSession,
            canStopBackgroundWatches: peer.canStopBackgroundWatches,
            canReleaseLocks: peer.canReleaseLocks,
            canServeTreeApprovals: peer.canServeTreeApprovals,
            canRouteAppMessages: peer.canRouteAppMessages,
            canServeUnifiedProjection: peer.canServeUnifiedProjection,
            canMaterializeProjects: peer.canMaterializeProjects,
            canRouteIntelligence: peer.canRouteIntelligence,
            hydrangeaStorage: peer.hydrangeaStorage,
            lastError: peer.lastError,
            dialFailure: peer.dialFailure,
            // The Mesh Viewer's "why still on the relay" line (bridged-direct plan D1).
            directOutcome: peer.directOutcome,
            // Canary 1042: without it every folded peer read as "list not received", and the
            // resuscitation ledger never added, updated or removed a candidate.
            sessionListReceived: peer.sessionListReceived)
    }
}

/// The app-owned half of the credential mesh. The node owns
/// tombstone merge/record/gossip; this delegate only reads, seals,
/// lands and deletes *material*. `runnerPoolCredential`, `mergeRunnerPoolCredential`,
/// `providerAuthStatuses`, `beginAgentLogin`, `deliverAgentLoginCallback` and `cancelAgentLogin`
/// are satisfied by AppStore's existing bridge implementations.
extension AppStore: HydrangeaCredentialDelegate {
    /// What this device holds. The node filters suppressed records and attaches its own
    /// tombstones, so the app returns its raw manifest.
    public func credentialManifest(
        tombstones: [CredentialTombstone]
    ) async -> CredentialManifest? {
        let deviceID = credentialProviderDeviceID
        // Both reads happen here, on the actor, because the provider is built inside a detached
        // task that must not reach back across actors (slice-4 §3.2): the producer inventory
        // lives behind the node's durability actor, and the vault is actor-isolated state.
        let projectKeyBundle = await hydrangeaProducerProjectKeyBundle()
        let vault = runnerCredentialVault
        return await Task.detached(priority: .userInitiated) {
            // Keychain reads stay off the main actor (the Settings beach-ball lesson).
            let manifest = CredentialProvider(
                deviceID: deviceID, tombstones: tombstones,
                projectKeyBundle: projectKeyBundle).manifest()
            guard let vault else { return manifest }
            // A runner advertises the key it can actually *open* with. `CredentialProvider`'s key
            // is the device sealing key (`com.nucleic.device.credential-sealing`) — the recipient
            // key for a `credentialUpdate` mirrored back to a Mac, which only ever flows
            // runner → Mac. Everything that lands *here* opens with the vault's own key
            // (`com.nucleic.runner.credential-sealing`), so advertising the provider's key would
            // have peers seal to a key this runner cannot read. It is also the key a Mac learns
            // for this device, and therefore the one its authenticated seal authorizes a project
            // bundle against (slice-4 §3.3) — nil rather than a fallback if the vault key is
            // unreadable, so a peer skips this recipient instead of sealing into the void.
            let sealingPublicKey = vault.sealingPublicKey
            // A runner's project keys live in its own vault file, which the provider cannot read
            // (and must not: the provider's copy is the *producer* bundle, and a runner has none).
            // The held descriptor remains ordinary availability metadata. Delivery acknowledgement
            // is separate and producer-specific: `landedProjectKeyRevisions` below reports the
            // durable merge clocks, so another producer advancing this aggregate timestamp cannot
            // acknowledge this producer's push. Neither projection carries project IDs, generations,
            // or key bytes.
            let descriptor = vault.projectKeyDescriptor(deviceID: deviceID).flatMap { held in
                (tombstones.first { $0.kind == held.kind }?
                    .suppresses(recordUpdatedAt: held.updatedAt) ?? false) ? nil : held
            }
            return CredentialManifest(
                records: manifest.records + (descriptor.map { [$0] } ?? []),
                leases: manifest.leases,
                sealingPublicKey: sealingPublicKey.isEmpty ? nil : sealingPublicKey,
                tombstones: manifest.tombstones,
                landedProjectKeyRevisions: vault.landedProjectKeyRevisions())
        }.value
    }

    /// Answers a need whose requester this device cannot identify. Every field of `need` is
    /// peer-supplied — including the key the material would be sealed to — so the project-key
    /// bundle is neither injected nor sealed here: its audience is one class of recipient, and
    /// this path cannot tell who is asking (slice-4 §3.3). Other kinds are unchanged.
    public func sealCredentials(
        for need: WireCredentialNeed,
        tombstones: [CredentialTombstone]
    ) async -> SealedCredentialEnvelope? {
        await sealCredentials(for: need, tombstones: tombstones, recipient: nil)
    }

    /// Answers a need that arrived on an authenticated connection. `deviceID` is the pin-verified
    /// peer and `kind` the kind *this* device pinned for it; neither is read out of the need. Only
    /// an authorized recipient — still paired, exactly `.cloud`, asking to be sealed to the key
    /// this device learned from that peer's own manifest — can draw the project-key bundle, and
    /// the bundle is not even read out of durability for anyone else (slice-4 §3.3).
    public func sealCredentials(
        for need: WireCredentialNeed,
        requestedBy deviceID: String,
        kind: PeerKind,
        tombstones: [CredentialTombstone]
    ) async -> SealedCredentialEnvelope? {
        // T3 (Track S, G8): nothing is sealed to a requester that does not resolve to a member pin
        // (`senderPinStanding`, the authoritative store while the server runs). Without this, a
        // requester `projectKeyRecipient` cannot find (its pin not folded yet, or a kind mismatch)
        // reaches `sealedEnvelope` with no recipient, which skips its guest test and seals every
        // kind but project keys.
        switch await senderPinStanding(deviceID) {
        case .member:
            break
        case .guest:
            meshDiag(.peer, "credentials: no seal to guest \(deviceID.prefix(8))")
            return nil
        case .unknown:
            meshDiag(.peer, level: .warning,
                "credentials: no seal to unknown requester \(deviceID.prefix(8)): no pin for it")
            return nil
        }
        return await sealCredentials(
            for: need, tombstones: tombstones,
            recipient: projectKeyRecipient(for: deviceID, authenticatedAs: kind))
    }

    private func sealCredentials(
        for need: WireCredentialNeed,
        tombstones: [CredentialTombstone],
        recipient: CredentialProvider.ProjectKeyRecipient?
    ) async -> SealedCredentialEnvelope? {
        let deviceID = credentialProviderDeviceID
        // Authorize before reading: an unauthorized requester never causes the producer bundle to
        // be materialized at all, so the only defence that matters is not the last one.
        let authorized = recipient?.authorizesProjectKeys(sealingTo: need.sealingPublicKey) ?? false
        let distributionEpoch = authorized ? captureProjectKeyDistributionEpoch() : nil
        // Same reason as `credentialManifest`: read the inventory on the actor, then seal off it.
        // `sealedEnvelope` still seals only the kinds the need names, so a bundle is never
        // opportunistically appended to an unrelated need (slice-4 §3.2).
        let projectKeyBundle = authorized
            ? await hydrangeaProducerProjectKeyBundle(
                distributionEpoch: distributionEpoch)
            : nil
        if let distributionEpoch, projectKeyBundle != nil,
           let reason = projectKeyDistributionRefusalReason(distributionEpoch)
        {
            noteProjectKeyDistributionRefusal(reason, at: "seal-preflight")
            rescheduleProjectKeyDistribution()
            return nil
        }
        let envelope = await Task.detached(priority: .userInitiated) {
            CredentialProvider(
                deviceID: deviceID, tombstones: tombstones,
                projectKeyBundle: projectKeyBundle)
                .sealedEnvelope(answering: need, requestedBy: recipient)
        }.value
        // Sealing runs detached. A revoke can therefore advance distribution authority while the
        // ciphertext is being made; discard it rather than returning a pre-revoke bundle.
        if let distributionEpoch, projectKeyBundle != nil,
           let reason = projectKeyDistributionRefusalReason(distributionEpoch)
        {
            noteProjectKeyDistributionRefusal(reason, at: "seal-postflight")
            rescheduleProjectKeyDistribution()
            return nil
        }
        // An authorized recipient that drew no bundle at all is the other silent nil: the need
        // named the project-key kind, the recipient was authorized for it, and nothing came back.
        // Record why, so a fenced-off or empty export is distinguishable in the log from a seal
        // failure. Reason code only — nothing here touches the bundle's contents.
        if authorized, projectKeyBundle == nil,
           need.kinds.contains(.hydrangeaProjectKeyBundle)
        {
            noteProjectKeyDistributionRefusal(
                "no-producer-bundle", at: "seal-authorized-empty")
        }
        return envelope
    }

    /// A runner mirrored a rotated credential back (`credentialUpdate`), with no way to tell which
    /// peer sent it. Opens against this device's own sealing key and lands into the Keychain stores
    /// the Settings UI reads; `CredentialProvider.landUpdate` has no project-key arm, so nothing
    /// recipient- or producer-restricted can arrive this way.
    public func landCredentialUpdate(
        _ envelope: SealedCredentialEnvelope,
        tombstones: [CredentialTombstone]
    ) async -> HydrangeaCredentialLandingResult {
        let deviceID = credentialProviderDeviceID
        let landed = await Task.detached(priority: .userInitiated) {
            // An update always comes from a host — a peer Mac's push or a runner's mirror-back,
            // never a phone — so an unstamped key here is an offer, not the user setting it.
            CredentialProvider(deviceID: deviceID, tombstones: tombstones)
                .landUpdate(envelope, unstampedKeysAreDeliberate: false)
        }.value
        if !landed.isEmpty {
            noteCredentialUpdateLanded(landed)
            await providerCredentialsLanded(landed)
        }
        return HydrangeaCredentialLandingResult(landedKinds: landed)
    }

    /// The same verb from an **authenticated** sender: `deviceID` is the pin-verified pusher and
    /// `kind` the kind this device pinned for it, neither read from the envelope.
    ///
    /// On a runner this is the only landing that works at all. A runner advertises its *vault's*
    /// sealing key (slice-4 §3.3), so a pushed envelope is sealed to the vault and the device-key
    /// path above cannot open it — and a project-key record has to merge against the producer that
    /// sealed it, which only an authenticated identity supplies. Anywhere else (a cockpit Mac with
    /// no vault) the identity adds nothing and the identity-free landing answers.
    public func landCredentialUpdate(
        _ envelope: SealedCredentialEnvelope,
        from deviceID: String,
        kind: PeerKind,
        tombstones: [CredentialTombstone]
    ) async -> HydrangeaCredentialLandingResult {
        // T3 backstop (Track S): a guest sender lands nothing, whatever kind it declares or was
        // pinned with. `kind` is the pinned kind, so the Managed Git test below would let a guest
        // pinned as `mac` push a bundle an inactive Mac adopts whatever its timestamps; the trust
        // is read from the authoritative store (`isGuestSender`), not the projection.
        if await isGuestSender(deviceID) {
            noteGuestCredentialsDropped(envelope.records.count, from: deviceID)
            return HydrangeaCredentialLandingResult(landedKinds: [])
        }
        // The Managed Git bundle converges Mac ↔ Mac only: an inactive Mac adopts it regardless of
        // timestamps, so a runner (or any non-Mac) must not be able to push one.
        var envelope = envelope
        if kind != .mac, envelope.records.contains(where: { $0.kind == .gitCredentialBundle }) {
            envelope = SealedCredentialEnvelope(
                records: envelope.records.filter { $0.kind != .gitCredentialBundle })
            appMeshLifecycleLog.notice(
                "Dropped a Managed Git bundle pushed by a non-Mac peer (kind \(kind.rawValue, privacy: .public))")
        }
        guard let vault = runnerCredentialVault else {
            return await landCredentialUpdate(envelope, tombstones: tombstones)
        }
        // `kind` is the transport's pinned kind for this peer. It is deliberately *not* the
        // authority check: `landCredentialUpdateIntoVault` re-reads the pairing for the project-key
        // record, so a device unpaired between the welcome and this envelope lands nothing.
        let landed = await landCredentialUpdateIntoVault(
            envelope, from: deviceID, vault: vault, tombstones: tombstones)
        return HydrangeaCredentialLandingResult(landedKinds: landed)
    }

    /// Freshness of what this device actually holds, so the node can absorb it into a deletion
    /// before recording — the app-side equivalent of `applyTombstones`' absorption step.
    ///
    /// A runner's project keys live in the vault aggregate, not in any `CredentialProvider` store,
    /// so the provider reports *nothing held* for that kind and a whole-kind deletion would be
    /// recorded at its minted instant — leaving every bundle revision the runner had already landed
    /// strictly newer than the stone, and therefore free to be replayed back in (slice-4 §17). The
    /// aggregate's own durable revision is folded in here so the recorded stone covers what this
    /// device actually holds, exactly as absorption does for every file-backed kind.
    public func credentialRevisionStamps(
        for kinds: [CredentialKind]
    ) async -> [HydrangeaCredentialRevisionStamp] {
        let deviceID = credentialProviderDeviceID
        let vault = runnerCredentialVault
        return await Task.detached(priority: .userInitiated) {
            let provider = CredentialProvider(deviceID: deviceID)
            return kinds.compactMap { kind in
                var stamp = provider.heldFreshness(of: kind)
                if kind == .hydrangeaProjectKeyBundle,
                   let aggregate = vault?.projectKeyDescriptor(deviceID: deviceID)?.updatedAt
                {
                    stamp = max(stamp ?? aggregate, aggregate)
                }
                return stamp.map {
                    HydrangeaCredentialRevisionStamp(kind: kind, updatedAt: $0)
                }
            }
        }.value
    }

    /// Delete only. The node has already merged, absorbed and recorded these tombstones and
    /// will gossip them itself, so this is `applyCredentialRevocation`'s material half: clear
    /// the provider's stores plus (on a runner) the landed files, forget the mirror digests,
    /// and re-push auth status so every device's Agent Accounts view converges.
    public func deleteCredentialMaterial(
        _ batch: HydrangeaCredentialDeletionBatch
    ) async {
        let tombstones = batch.tombstones
        guard !tombstones.isEmpty else { return }
        let includesProjectKeys = tombstones.contains {
            $0.kind == .hydrangeaProjectKeyBundle
        }
        var lifecycleOwner = includesProjectKeys
            ? beginProjectKeyLifecycleTransaction()
            : nil
        defer {
            if let lifecycleOwner {
                finishProjectKeyLifecycleTransaction(lifecycleOwner)
            }
        }
        let deviceID = credentialProviderDeviceID
        let vault = runnerCredentialVault
        // Same fail-safe as `applyCredentialRevocation`: nothing in this build mints a whole-kind
        // stone for project keys, so one can only arrive from an older or hostile peer. Erase the
        // aggregate rather than fail open, and capture the slots first so the presence/redrain
        // step still runs and the runner stops advertising what it no longer holds (§5.1).
        var completedTombstones = tombstones
        var purgedProjectSlots: [HydrangeaDecryptableProjectKey] = []
        if includesProjectKeys {
            var capturedSlots = Set(vault?.projectKeyGenerations() ?? [])
            if let custody = await localHydrangeaKeyCustody() {
                capturedSlots.formUnion(custody.suppressedSlots())
                do {
                    let held = try custody.heldKeySlots()
                    capturedSlots.formUnion(held)
                } catch {
                    deferProjectKeyDeletionAfterUndurableQuarantine(tombstones)
                    lastError = "Credential deletion could not inventory project-key custody: "
                        + "\(error). The node remains ineligible and deletion will retry."
                    return
                }
            }
            purgedProjectSlots = capturedSlots.sorted {
                let left = $0.projectUUID.uuidString.uppercased()
                let right = $1.projectUUID.uuidString.uppercased()
                return left == right ? $0.generation < $1.generation : left < right
            }
            await hydrangeaNode?.publishPresenceNow()
            guard await drainProjectMaterializationLeases() else {
                deferProjectKeyDeletionAfterUndurableQuarantine(tombstones)
                lastError = "Credential deletion timed out waiting for in-flight project "
                    + "materialization; retrying."
                return
            }
            _ = await suppressProjectKeySlotsBeforePurge(purgedProjectSlots)
            do {
                let purged = try await purgeAllProjectKeyMaterial(reopenGate: false)
                purgedProjectSlots = Array(Set(purgedProjectSlots).union(purged)).sorted {
                    let left = $0.projectUUID.uuidString.uppercased()
                    let right = $1.projectUUID.uuidString.uppercased()
                    return left == right ? $0.generation < $1.generation : left < right
                }
            } catch {
                if !(await quarantineProjectKeysAfterPurgeFailure(
                    error, context: "Credential deletion could not verify project-key purge"))
                {
                    // The node ledger authenticated and recorded this batch before invoking its
                    // material delegate. Keep a local retry obligation and do not report the
                    // project-key material half complete when neither deletion nor restart-safe
                    // quarantine was established.
                    deferProjectKeyDeletionAfterUndurableQuarantine(tombstones)
                    completedTombstones.removeAll {
                        $0.kind == .hydrangeaProjectKeyBundle
                    }
                    purgedProjectSlots = []
                }
            }
        }
        let deletionsToComplete = completedTombstones
        await Task.detached(priority: .userInitiated) {
            CredentialProvider(deviceID: deviceID).deleteLocalMaterial(for: deletionsToComplete)
            if let vault {
                for stone in deletionsToComplete where stone.kind != .hydrangeaProjectKeyBundle {
                    _ = try? vault.remove(stone.kind)
                }
            }
        }.value
        if let owner = lifecycleOwner {
            finishProjectKeyLifecycleTransaction(owner)
            lifecycleOwner = nil
        }
        if !purgedProjectSlots.isEmpty {
            await hydrangeaProjectKeysDidLand(HydrangeaProjectKeyMergeOutcome(
                changed: true, added: [], removed: purgedProjectSlots,
                available: [], aggregateRevisedAt: nil))
        } else if includesProjectKeys {
            await retryProjectKeyQuarantineAtStartup()
        }
        // A deleted kind must not be "mirrored back" from a digest ghost.
        for stone in completedTombstones { credentialMirrorDigests[stone.kind] = nil }
        if !completedTombstones.isEmpty {
            print("nucleic: credential deleted mesh-wide: "
                + Set(completedTombstones.map(\.kind.rawValue)).sorted().joined(separator: ", "))
        }
        await rebroadcastAgentAuthStatus()
    }

    public func credentialNeed(
        tombstones: [CredentialTombstone]
    ) async -> WireCredentialNeed? {
        await credentialNeed()
    }

    /// A device sealed credentials to this host (`ClientMsg.credentialProvision`). The app's
    /// landing path reports per-record outcomes only in its log — and the node discards this
    /// result — so the envelope's kinds are the honest summary of what was attempted.
    public func landCredentialProvision(
        _ envelope: SealedCredentialEnvelope,
        from deviceID: String,
        tombstones: [CredentialTombstone]
    ) async -> HydrangeaCredentialLandingResult {
        await receiveCredentialProvision(envelope, from: deviceID)
        return HydrangeaCredentialLandingResult(landedKinds: envelope.records.map(\.kind))
    }

    /// Provenance for every credential read/write: the sync host identity when it has been
    /// resolved, else this device's durable host identity.
    private var credentialProviderDeviceID: String {
        syncHostID ?? syncHostName
    }
}

/// `HydrangeaRequestOptions` carries a wire-friendly `Double`, so the app's existing
/// `Duration` timeouts (180s clone, 10s dispatch) cross the boundary without being restated.
extension Duration {
    var hydrangeaSeconds: Double {
        let parts = components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}

/// Renders a delegated intelligence job on this Mac's provider (HYDRANGEA_RUNNER §5). The
/// heuristic fallback answers with an error result, so a runner falls back immediately.
struct HydrangeaAppStoreIntelligenceExecutor: HydrangeaIntelligenceExecutor {
    weak var store: AppStore?

    func execute(_ request: WireIntelligenceRequest) async -> WireIntelligenceResult {
        let provider: any IntelligenceProviding = await store?.intelligence ?? HeuristicIntelligence()
        return await IntelligenceDelegateExecutor.execute(request, provider: provider)
    }
}

/// Mesh casting stays app-owned during 2b: the node subscribes dialed peers with the app's
/// cursors and routes what arrives into the app's single ingest path.
struct HydrangeaAppStoreCastMigrationPort: HydrangeaNodeCastMigrationPort {
    weak var store: AppStore?
    /// The durable cast store (`database as? CastPersisting`, a `let` of the app), captured at
    /// construction so the pre-serving presence seed reads it without a main-actor hop.
    let castStore: (any CastPersisting)?

    func subscriptionCursors() async -> [CastCursor] {
        await store?.castSubscribeCursors() ?? []
    }

    func runnerPresenceSnapshot() async -> [String: RunnerPresence] {
        await AppStore.nodeRunnerPresenceSnapshot(castStore: castStore)
    }

    func runnerPresenceSnapshotTimed() async -> HydrangeaRunnerPresenceSeedRead {
        let read = await AppStore.nodeRunnerPresenceSnapshotTimed(castStore: castStore)
        return HydrangeaRunnerPresenceSeedRead(
            presence: read.presence, sqlMilliseconds: read.sqlMilliseconds,
            enteredAt: read.enteredAt, deliveredAt: read.deliveredAt)
    }

    /// Forwards to the store's `asyncRead` path; synchronous, so the launch seed's read starts at
    /// the call, never behind the cooperative pool.
    func runnerPresenceSnapshotOnReaderQueue(
        deliver: @escaping @Sendable (HydrangeaRunnerPresenceSeedRead) -> Void
    ) {
        AppStore.nodeRunnerPresenceSnapshotOnReaderQueue(castStore: castStore, deliver: deliver)
    }

    func publishRunnerPresence(_ presence: RunnerPresence) async {
        await store?.publishNodeRunnerPresence(presence)
    }

    func queuedDispatchContexts() async -> [HydrangeaQueuedDispatchContext] {
        await store?.nodeQueuedDispatchContexts() ?? []
    }

    func didResolveQueuedDispatches(
        _ resolutions: [HydrangeaQueuedDispatchResolution]
    ) async {
        await store?.foldNodeQueuedDispatchResolutions(resolutions)
    }

    func ingest(_ event: PeerClient.PeerCastEvent, from deviceID: String) async {
        await store?.ingestPeerCasts(event, from: deviceID)
    }
}

/// Transcript revert/undo stays app-owned during 2b: a peer's revert drops the reverted tail
/// from any mirror this Mac holds for it.
struct HydrangeaAppStoreRevertMigrationPort: HydrangeaNodeRevertMigrationPort {
    weak var store: AppStore?

    func apply(
        sessionID: SessionID,
        throughSeq: UInt64,
        revertEpoch: UInt64?,
        from deviceID: String
    ) async {
        await store?.applyPeerRevert(
            sessionID, throughSeq: throughSeq, revertEpoch: revertEpoch, from: deviceID)
    }
}

// MARK: - Trace (C3, hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §3.7–3.8)

extension AppStore {
    /// Opt-in for the node trace (`defaults write … hydrangeaTraceEnabled -bool YES`). Off by default
    /// until the trace has a viewer (A4) and its first consumer (B7).
    static let hydrangeaTraceEnabledKey = "hydrangeaTraceEnabled"

    static func hydrangeaTraceEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: hydrangeaTraceEnabledKey)
    }

    /// Every session shell batch the log records also goes to the node's trace ingest, as the wire
    /// events the runtime port carries. App-scoped origins (Build & Run) have no session trace.
    func installHydrangeaTraceShellFeed(_ trace: HydrangeaNodeTrace) {
        guard trace.configuration.enabled else { return }
        hydrashellEvents.shellBatchObserver = { [trace] sessionID, calls, environment, at in
            guard let observation = Self.hydrangeaTraceShellObservation(
                sessionID: sessionID, calls: calls, environment: environment, at: at,
                agentContainer: HydrangeaGateTraceFeed.liveAgents[sessionID]?.container)
            else { return }
            trace.ingest([observation])
        }
    }

    /// One shell batch as a trace observation; nil for an app-scoped origin or an empty batch.
    ///
    /// `agentContainer` is the logical name of the container the session's agent CLI runs in right
    /// now, when the port reported it (``AgentExecTap``). The agent's own shell reports itself as
    /// the environment `agent`, which no `environment` event declares; the gate declares the
    /// container under its logical name. So the agent's shell events are filed under that name, and
    /// the summary reads them against the coverage the container declared. With no live agent (a
    /// host-run session, a batch after the run ended) the id stays `agent`: undeclared, so the step
    /// reads `unknown` (the safe side). Any other environment (a scratch box's `container:<name>`, a
    /// VM, the host) is untouched. (The viewer's restore tells the two id shapes apart:
    /// ``HydrangeaTraceHydration``.)
    nonisolated static func hydrangeaTraceShellObservation(
        sessionID: SessionID, calls: [MCPApprovalServer.ShellReportCall],
        environment: HydrashellEnvironment?, at: Date, agentContainer: String? = nil
    ) -> HydrangeaTraceObservation? {
        let batchEnvironment = environment ?? calls.first?.environment ?? .agent
        func filed(_ environment: HydrashellEnvironment) -> HydrashellEnvironment {
            guard environment.kind == .agent, let agentContainer else { return environment }
            return HydrashellEnvironment(
                kind: .container, id: agentContainer, label: environment.label)
        }
        guard batchEnvironment.kind != .app, !calls.isEmpty,
            let reference = hydrangeaTraceEnvironment(filed(batchEnvironment))
        else { return nil }
        let events = calls.map { call -> JSONValue in
            var wire = call.wireEvent()
            // The batch's environment is the one the ring files the call under; the decoder reads
            // it from each event, so a call that did not carry its own gets the batch's.
            if case .object(var fields) = wire {
                let effective = filed(call.environment ?? batchEnvironment)
                if fields["environmentKind"] == nil
                    || (call.environment.map { $0 != effective } ?? false)
                {
                    fields["environmentKind"] = .string(effective.kind.rawValue)
                    fields["environmentId"] = .string(effective.id)
                    fields["environmentLabel"] = .string(effective.label)
                    wire = .object(fields)
                }
            }
            return wire
        }
        return .shell(
            sessionID: sessionID, environment: reference, events: events,
            atMs: hydrangeaTraceMs(at))
    }

    /// The viewer's emitter for a trace event it restores. THE ONE PLACE that tells the agent's own
    /// shell from a scratch box's, and it does so by the SHAPE of the id: the agent's shell is filed
    /// under its container's bare logical name (new traces; see
    /// ``hydrangeaTraceShellObservation(sessionID:calls:environment:at:agentContainer:)``) or under
    /// `agent` (traces recorded before), a scratch box's under `container:<name>`. Do not strip that
    /// prefix, or add a shell producer with another id shape, without giving the viewer an explicit
    /// emitter field first: the two would come back as one.
    nonisolated static func hydrashellEmitter(of event: HydrangeaTraceEvent) -> HydrashellEnvironment {
        let ref = event.attribution.environment
        // The shell's rows: a command, an activity, and the gap a dropped batch leaves (it carries
        // the same environment as the batch it stands for).
        let isShellRow: Bool
        switch event.body {
        case .shellCommand, .shellActivity: isShellRow = true
        case .gap(let gap): isShellRow = gap.reason == .shellDropped
        default: isShellRow = false
        }
        if isShellRow, ref.kind.known == .container, ref.id != HydrashellEnvironment.agent.id,
            !ref.id.hasPrefix("container:")
        {
            return .agent
        }
        return HydrangeaTraceHydration.hydrashellEnvironment(ref)
    }

    /// The shell's environment kinds as the trace spells them (the agent's own environment is its
    /// container).
    nonisolated static func hydrangeaTraceEnvironment(
        _ environment: HydrashellEnvironment
    ) -> HydrangeaTraceEnvironmentRef? {
        switch environment.kind {
        case .agent, .container: HydrangeaTraceEnvironmentRef(.container, id: environment.id)
        case .linuxVM: HydrangeaTraceEnvironmentRef(.linuxVM, id: environment.id)
        case .macVM: HydrangeaTraceEnvironmentRef(.macVM, id: environment.id)
        case .host: HydrangeaTraceEnvironmentRef(.host, id: environment.id)
        case .app: nil
        }
    }
}

/// `nash_event` as the trace import's legacy source: read-only, watermarked by row id.
struct HydrangeaGRDBTraceLegacySource: HydrangeaTraceLegacyShellSource {
    let store: GRDBMetadataStore
    let launchID: String

    func fingerprint() async throws -> String { store.hydrashellLegacyFingerprint() }

    func maxRowID() async throws -> Int64 { try await store.hydrashellLegacyMaxRowID() }

    func sessions() async throws -> [String] { try await store.hydrashellLegacySessionIDs() }

    func rows(
        session: String, afterRowID: Int64, limit: Int
    ) async throws -> [HydrangeaTraceLegacyRow] {
        try await store.hydrashellLegacyRows(
            sessionID: session, afterRowID: afterRowID, limit: limit)
    }
}

// MARK: - Trace: the viewer's read-only source (C3 A4)

extension AppStore {
    /// The node's trace as the trace viewer reads it; nil until the node has started.
    public var traceViewerSource: (any TraceViewerSource)? {
        hydrangeaNode.map { HydrangeaNodeTraceViewerSource(trace: $0.trace) }
    }
}

/// ``TraceViewerSource`` over `node.trace`: read-only (N5), nothing here writes to the node.
struct HydrangeaNodeTraceViewerSource: TraceViewerSource {
    let trace: HydrangeaNodeTrace

    var traceEnabled: Bool { trace.configuration.enabled }

    func overview(sessionID: SessionID) async throws -> TraceViewerOverview {
        do {
            let overview = try await trace.overview(sessionID: sessionID)
            return TraceViewerOverview(
                steps: overview.steps, coverage: overview.coverage,
                completeness: overview.completeness, eventCount: overview.eventCount,
                gapCount: overview.gapCount, unreadableSegments: overview.unreadableSegments,
                legacyImportComplete: overview.legacyImportComplete, live: overview.live)
        } catch let HydrangeaTraceQueryError.keyMissing(project) {
            throw TraceViewerSourceError.keyMissing(projectUUID: project.uuidString)
        }
    }

    func query(_ query: HydrangeaTraceQuery) async throws -> HydrangeaTracePage {
        do {
            return try await trace.query(query)
        } catch let HydrangeaTraceQueryError.keyMissing(project) {
            throw TraceViewerSourceError.keyMissing(projectUUID: project.uuidString)
        }
    }

    func liveEvents(sessionID: SessionID) async -> AsyncStream<[HydrangeaTraceEvent]> {
        await trace.liveEvents(sessionID: sessionID)
    }
}

// MARK: - Trace: agent events and the viewer's dual-read (C3 A1, A2)

extension AppStore {
    /// Every session controller's step-relevant agent events go to the node's trace ingest, through
    /// the process-wide ``SessionTraceTap``. A nonisolated yield: nothing here waits on the node.
    func installHydrangeaTraceAgentFeed(
        _ trace: HydrangeaNodeTrace,
        agentExecDelivery: @escaping AgentExecTap.Delivery = AgentExecTap.orderedDelivery
    ) {
        guard trace.configuration.enabled else { return }
        SessionTraceTap.install { [trace] sessionID, signal, at in
            // Only a tool call start reads the target, and it is always stated: a call this build
            // cannot classify is the unresolved value, never an omitted argument.
            var target: HydrangeaTraceEnvironmentRef?
            if case .toolCallStarted(_, let toolName) = signal {
                target = Self.hydrangeaTraceToolTarget(toolName: toolName, sessionID: sessionID)
            }
            trace.ingest([.agent(
                sessionID: sessionID, signal: signal, atMs: Self.hydrangeaTraceMs(at),
                environment: target)])
        }
        // The agent CLI's start and end in its container (the port reports both): the marker on the
        // container's declaration, and the identity the agent's own shell is filed under. Weak: the
        // tap outlives any store, and holds no handle. The notices reach the main actor through ONE
        // consumer, in the order the ledger issued them (`agentExecDelivery`, the real one by
        // default; a test passes its own to force an interleaving), never through a task per
        // notice: two such tasks have no order, and an `ended` applied before its `started` would
        // leave the session's live agent and marker standing for ever.
        AgentExecTap.installDelivered(delivery: agentExecDelivery) { [weak self] event in
            guard let self else { return }
            switch event {
            case .started(let launch): self.feedHydrangeaTrace(agentStarted: launch)
            case .ended(let launch): self.feedHydrangeaTrace(agentEnded: launch)
            }
        }
    }

    /// The environment a tool call runs in, as the trace names it, decided by the tool's name and
    /// the session (the call's arguments are not known when it starts). The references are the ones
    /// the environments' own events use, so the summary finds the coverage each one declared. A
    /// name this build does not know is never taken for a built-in: only a name on an allow-list
    /// is "own", so a new or renamed tool lands on the safe side (`unknown`) by construction.
    /// The answer is always stated (never nil): a producer that passes nothing makes the node
    /// record the call as unresolved.
    /// - the "own" value (built in one place below, through the public initialiser; the package
    ///   reads it as the agent's own environment): only the built-in tools of the backends (the
    ///   names in `builtIns` below, which the plugins report) and the app tools that only ask.
    ///   Whether the agent runs in the session's container (declared) or on the host is not known
    ///   here, in a nonisolated function: the summary decides, by whether a container was
    ///   declared;
    /// - the host: every app tool that changes something outside the session container (a
    ///   command on the host, a file copy, a GitHub publish or review draft, a knowledge write, a
    ///   mesh message, starting or steering another worker, a supervision drain, an Obsidian
    ///   write) and the ones that read the host's own files (the knowledge graph, the Obsidian
    ///   vault: a re-run only repeats a read, but the step did touch the host): the host never
    ///   declares coverage, so the step reads `unknown`;
    /// - the session's macOS VM or its Linux VM: that environment's reference (the shell feed's);
    /// - the unresolved value, for everything else: a scratch container, the monitor, any MCP
    ///   server of another name, a Nucleic tool this build does not classify, a bare name that is
    ///   not on a list (Grok and ACP name a tool of unknown kind `Tool`), the network built-ins
    ///   (`WebFetch`, `WebSearch`: they act outside every environment), a call with no name.
    nonisolated static func hydrangeaTraceToolTarget(
        toolName: String?, sessionID: SessionID
    ) -> HydrangeaTraceEnvironmentRef {
        // Built through the public initialiser: the package's own constants are not visible here,
        // and the app test pins, through a real node, that the package reads each as intended.
        let unresolved = HydrangeaTraceEnvironmentRef(kind: .unknown("unresolved"), id: "unresolved")
        let own = HydrangeaTraceEnvironmentRef(kind: .unknown("own"), id: "own")
        guard let toolName, !toolName.isEmpty else { return unresolved }
        // The backends' built-in tools, by the names the plugins report: Claude Code's, Codex's
        // (`Bash` is its shell item, `commandExecution` / `fileChange` its step names) and the
        // canonical names Grok and ACP map their tools onto (`GrokToolNames`, `ACPDecoder`).
        let builtIns: Set<String> = [
            "Bash", "BashOutput", "KillShell", "KillBash", "Read", "Edit", "Write", "MultiEdit",
            "NotebookEdit", "NotebookRead", "Grep", "Glob", "LS", "TodoWrite", "Task", "Agent",
            "ExitPlanMode", "AskUserQuestion", "ToolSearch", "Think", "apply_patch",
            "commandExecution", "fileChange",
        ]
        if builtIns.contains(toolName) { return own }
        // Nucleic's own tools are known by their server-qualified name only.
        let prefix = "mcp__nucleic__"
        guard toolName.hasPrefix(prefix) else { return unresolved }
        typealias S = MCPApprovalServer
        let bare = String(toolName.dropFirst(prefix.count))
        func bareNames(_ qualified: [String]) -> Set<String> {
            Set(qualified.map(SandboxToolDisplay.bareName))
        }
        // Ask, approve, review a plan: nothing outside the session changes, and nothing is read
        // from the host.
        let ownEnvironment = bareNames([
            S.qualifiedToolName, S.askUserToolName, S.planReviewToolName,
            S.orchestraAskSupervisorToolName,
        ])
        // Effects outside the session container, in the app or on the host, and reads of the
        // host's own files (the knowledge graph, the Obsidian vault): a step that read them
        // touched the host, though a re-run only repeats a read.
        let host = bareNames([
            S.hostExecToolName, S.copyArtifactToolName,
            GitHubPublishGate.qualifiedToolName, GitPublishGate.qualifiedToolName,
            S.pullRequestReviewToolName, S.knowledgeAddToolName, S.knowledgeEditToolName,
            S.knowledgeSearchToolName, S.knowledgeGetToolName,
            S.meshSendMessageToolName, S.meshSubscribeTopicToolName, S.meshWaitForMessageToolName,
            S.orchestraWorkerToolName, S.legacyOrchestraWorkerToolName, S.orchestraPlanToolName,
            S.orchestraSuperviseToolName, S.orchestraReplyToWorkerToolName,
            S.orchestraArchiveSubsessionToolName, S.orchestraUpdateWorkerToolName,
            S.obsidianStatusToolName, S.obsidianListToolName, S.obsidianReadToolName,
            S.obsidianSearchToolName, S.obsidianGraphToolName,
            S.obsidianWatchToolName, S.obsidianWriteToolName, S.obsidianPatchToolName,
            S.obsidianMoveToolName, S.obsidianDeleteToolName, S.obsidianOpenToolName,
            S.obsidianCommandToolName, S.obsidianPluginsToolName,
        ])
        let macVM = bareNames([
            S.macVMExecToolName, S.macVMComputerToolName, S.macVMComputerBatchToolName,
            S.macVMOperatorToolName, S.macVMClearNotificationsToolName, S.macVMControlToolName,
        ])
        let linuxVM = bareNames([
            S.linuxVMExecToolName, S.linuxVMComputerToolName, S.linuxVMComputerBatchToolName,
            S.linuxVMControlToolName,
        ])
        if ownEnvironment.contains(bare) { return own }
        if host.contains(bare) { return hydrangeaTraceEnvironment(.host) ?? unresolved }
        if macVM.contains(bare) {
            return hydrangeaTraceEnvironment(.macVM(name: MacVMManager.vmName(for: sessionID)))
                ?? unresolved
        }
        if linuxVM.contains(bare) {
            return hydrangeaTraceEnvironment(.linuxVM(name: MacVMManager.linuxVMName(for: sessionID)))
                ?? unresolved
        }
        // The scratch container and the monitor take their target from an argument; any other
        // `mcp__nucleic__…` name is a tool this build does not classify.
        return unresolved
    }

    /// The Hydrashell Viewer reads the trace first and `nash_event` for what is not imported yet
    /// (§3.8 dual-read). Installed only while the trace is on; with it off, `hydrate` reads the
    /// durable store exactly as before.
    func installHydrangeaTraceHydration(_ trace: HydrangeaNodeTrace) {
        guard trace.configuration.enabled,
            let fallback = database as? any HydrashellEventPersisting
        else { return }
        hydrashellEvents.hydrationSource = HydrangeaTraceHydrationStore(
            fallback: fallback, trace: trace, launchStartMs: Self.hydrangeaTraceMs(now()))
    }
}

/// Serves `hydrate(sessionID:)` from the node's trace for a session whose legacy rows are imported
/// and verified (`legacyImportComplete`), and from the durable store otherwise. Writes and deletes
/// pass through to the store, which keeps its dual-writes through the rollback window.
///
/// "Previous runs only": the trace holds this launch's rows too (they were ingested live), and the
/// viewer's ring already has those, so only events observed before the app launched are served. A
/// trace that cannot be read (no project key here) falls back to the store, whose rows are still
/// there.
struct HydrangeaTraceHydrationStore: HydrashellEventPersisting {
    let fallback: any HydrashellEventPersisting
    let trace: HydrangeaNodeTrace
    /// Events at or after this time belong to the running launch.
    let launchStartMs: UInt64

    func saveHydrashellEvents(
        _ records: [HydrashellEventRecord], retention: HydrashellRetention
    ) async throws {
        try await fallback.saveHydrashellEvents(records, retention: retention)
    }

    func deleteHydrashellEvents(sessionID: SessionID) async throws {
        try await fallback.deleteHydrashellEvents(sessionID: sessionID)
    }

    func loadHydrashellEvents(
        sessionID: SessionID, excludingLaunch: String, limit: Int
    ) async throws -> [HydrashellEventRecord] {
        guard let records = await traceRecords(sessionID: sessionID, limit: limit) else {
            return try await fallback.loadHydrashellEvents(
                sessionID: sessionID, excludingLaunch: excludingLaunch, limit: limit)
        }
        return records
    }

    func hydrashellEventTotals(
        sessionID: SessionID, excludingLaunch: String
    ) async throws -> [HydrashellEvent.Kind: Int] {
        guard let records = await traceRecords(sessionID: sessionID, limit: .max) else {
            return try await fallback.hydrashellEventTotals(
                sessionID: sessionID, excludingLaunch: excludingLaunch)
        }
        return records.reduce(into: [:]) { totals, record in totals[record.kind, default: 0] += 1 }
    }

    /// The newest `limit` viewer rows before this launch, oldest first; nil when the trace is not
    /// the source of truth for the session or cannot be read.
    private func traceRecords(sessionID: SessionID, limit: Int) async -> [HydrashellEventRecord]? {
        guard limit > 0, await trace.legacyImportComplete(sessionID: sessionID),
            launchStartMs > 0
        else { return limit > 0 ? nil : [] }
        var rows: [HydrashellEventRecord] = []
        var after: HydrangeaTraceCursor?
        do {
            while rows.count < limit {
                let page = try await trace.query(HydrangeaTraceQuery(
                    sessionID: sessionID, kinds: HydrangeaTraceHydration.viewerKinds,
                    after: after, limit: HydrangeaTraceQuery.maxLimit, order: .descending,
                    toMs: launchStartMs - 1))
                rows += page.events.compactMap { HydrangeaTraceHydration.record(from: $0) }
                guard let next = page.nextCursor else { break }
                after = next
            }
        } catch {
            return nil
        }
        return Array(rows.prefix(limit).reversed())
    }
}

/// A trace event as the Hydrashell Viewer's row (the inverse of the legacy import): the same
/// projection a live row goes through, so a restored row renders exactly as the live one did.
/// Events the viewer has no row for (agent steps, environment changes, resolver answers, gaps other
/// than a shell's dropped batch) are skipped.
enum HydrangeaTraceHydration {
    /// The body types a viewer row can come from, for the query's `kinds` filter.
    static let viewerKinds: Set<String> = [
        "shellCommand", "shellActivity", "processExec", "fileWrite", "networkConnect",
        "credentialRead", "gap", "legacyKernel",
    ]

    static func record(from event: HydrangeaTraceEvent) -> HydrashellEventRecord? {
        let environment = AppStore.hydrashellEmitter(of: event)
        let at = Date(timeIntervalSince1970: Double(event.atMs) / 1_000)
        func row(_ kind: MCPApprovalServer.ShellReportCall.Kind, shellID: String) -> HydrashellEventRecord {
            HydrashellEventRecord(
                event: HydrashellEventLog.project(
                    seq: 0, at: at, sessionID: event.sessionID, environment: environment,
                    shellID: shellID, kind: kind),
                launchID: "trace")
        }
        func gate(_ built: HydrangeaGateEvent) -> HydrashellEventRecord {
            HydrashellEventRecord(
                event: HydrashellEventLog.projectKernelGate(
                    seq: 0, sessionID: event.sessionID, gate: built),
                launchID: "trace")
        }
        func preview(_ payload: HydrangeaTracePayload?) -> (bytes: Int, truncated: Bool, hash: String, b64: String) {
            (payload?.bytes ?? 0, payload?.truncated ?? false, payload?.hash ?? "",
             payload?.preview.map { Data($0.utf8).base64EncodedString() } ?? "")
        }

        switch event.body {
        case .shellCommand(let command):
            return row(
                .exec(
                    argv: command.argv, cwd: command.cwd, exitCode: command.exitCode ?? 0,
                    durationMs: command.durationMs,
                    pipeline: command.pipeline.map {
                        HydrashellPipelineSlot(id: $0.id, index: $0.index, length: $0.length)
                    }),
                shellID: command.shellID)
        case .shellActivity(let activity):
            guard let known = activity.activity.known else { return nil }
            let p = preview(activity.payload)
            switch known {
            case .cd:
                guard let from = activity.from, let to = activity.to else { return nil }
                return row(.cd(from: from, to: to), shellID: activity.shellID)
            case .export:
                guard let op = activity.op, let names = activity.names else { return nil }
                return row(.export(op: op, names: names), shellID: activity.shellID)
            case .redirect:
                guard let op = activity.op, let fd = activity.fd else { return nil }
                return row(
                    .redirect(
                        op: op, fd: fd, target: activity.target, bytes: p.bytes,
                        truncated: p.truncated, hash: p.hash, previewB64: p.b64),
                    shellID: activity.shellID)
            case .substitution:
                return row(
                    .cmdsub(bytes: p.bytes, truncated: p.truncated, hash: p.hash, previewB64: p.b64),
                    shellID: activity.shellID)
            case .pipe:
                guard let id = activity.pipelineID, let from = activity.fromIndex,
                    let to = activity.toIndex
                else { return nil }
                return row(
                    .pipe(
                        pipelineID: id, fromIndex: from, toIndex: to,
                        fromText: activity.fromText ?? "", toText: activity.toText ?? "",
                        bytes: p.bytes, truncated: p.truncated, hash: p.hash, previewB64: p.b64),
                    shellID: activity.shellID)
            case .fallback:
                guard let reason = activity.reason, let input = activity.input else { return nil }
                return row(.fallback(reason: reason, input: input), shellID: activity.shellID)
            case .policy:
                guard let lever = activity.lever, let value = activity.value,
                    let action = activity.action, let note = activity.note
                else { return nil }
                return row(
                    .policy(lever: lever, value: value, action: action, note: note),
                    shellID: activity.shellID)
            }
        case .gap(let gap):
            guard gap.reason == .shellDropped else { return nil }
            return row(.dropped(count: Int(gap.count ?? 0)), shellID: "")
        case .processExec(let exec):
            return gate(gateEvent(
                event, kind: .exec, target: exec.path, command: exec.comm, pid: exec.pid))
        case .fileWrite(let write):
            guard write.op.known != .redirect else { return nil }  // a shell redirect, not a kernel write
            return gate(gateEvent(
                event, kind: .write, target: write.path, writeOperation: writeOperation(write.op)))
        case .networkConnect(let connect):
            return gate(gateEvent(
                event, kind: .connect, target: connectTarget(connect),
                port: connect.port.map { UInt32($0) }))
        case .credentialRead(let read):
            return gate(gateEvent(event, kind: .credentialRead, target: read.path ?? read.label ?? ""))
        case .unknown(let type, let raw) where type == "legacyKernel":
            guard let kindText = raw["gate"]?.stringValue,
                let target = raw["target"]?.stringValue
            else { return nil }
            return gate(gateEvent(
                event, kind: HydrangeaGateEvent.Kind(rawValue: kindText) ?? .unknown, target: target,
                command: raw["command"]?.stringValue))
        default:
            return nil
        }
    }

    private static func gateEvent(
        _ event: HydrangeaTraceEvent, kind: HydrangeaGateEvent.Kind, target: String,
        command: String? = nil, pid: UInt32? = nil,
        writeOperation: HydrangeaGateEvent.WriteOperation? = nil, port: UInt32? = nil
    ) -> HydrangeaGateEvent {
        let container = event.attribution.environment.id
        let verdict = event.attribution.verdict.flatMap { HydrangeaGateEvent.Verdict(rawValue: $0.rawValue) }
            ?? .observed
        return HydrangeaGateEvent(
            containerID: container.hasPrefix("container:") ? String(container.dropFirst(10)) : container,
            sessionID: event.sessionID, kind: kind, target: target, verdict: verdict,
            timestamp: Date(timeIntervalSince1970: Double(event.atMs) / 1_000),
            seq: event.attribution.sourceSeq ?? event.seq,
            pid: pid ?? event.attribution.process?.pid ?? 0,
            command: command ?? event.attribution.process?.comm ?? "",
            writeOperation: writeOperation, port: port)
    }

    private static func writeOperation(
        _ op: HydrangeaTraceOpen<HydrangeaTraceFileWrite.Op>
    ) -> HydrangeaGateEvent.WriteOperation? {
        switch op.known {
        case .openForWrite?: .openForWrite
        case .truncate?: .truncate
        case .create?: .create
        case .unlink?: .unlink
        case .rmdir?: .rmdir
        case .symlink?: .symlink
        case .link?: .link
        case .rename?: .rename
        default: nil
        }
    }

    /// The gate's own spelling of a connect target (`tcp4 1.2.3.4:443`, `tcp6 [::1]:80`, `unix`).
    private static func connectTarget(_ connect: HydrangeaTraceNetworkConnect) -> String {
        let family = connect.family.rawValue
        guard let address = connect.address else { return family }
        let host = connect.family.known == .tcp6 || connect.family.known == .udp6
            ? "[\(address)]" : address
        return connect.port.map { "\(family) \(host):\($0)" } ?? "\(family) \(host)"
    }

    /// The viewer's environment for a trace one: the ids the live feed files rows under.
    static func hydrashellEnvironment(_ ref: HydrangeaTraceEnvironmentRef) -> HydrashellEnvironment {
        let id = ref.id
        if id == HydrashellEnvironment.agent.id { return .agent }
        if id == HydrashellEnvironment.host.id { return .host }
        for (prefix, make) in [
            ("mac-vm:", HydrashellEnvironment.macVM(name:)),
            ("linux-vm:", HydrashellEnvironment.linuxVM(name:)),
            ("container:", HydrashellEnvironment.container(name:)),
        ] where id.hasPrefix(prefix) {
            return make(String(id.dropFirst(prefix.count)))
        }
        switch ref.kind.known {
        case .linuxVM?: return .linuxVM(name: id)
        case .macVM?: return .macVM(name: id)
        case .host?: return .host
        default: return .container(name: id)
        }
    }
}

// MARK: - Re-run or ask after a takeover (platform plan B7)

// The resuscitator decides, once a takeover is active here, whether the step the previous host
// was in may be re-run (`HydrangeaRedoPolicy`, owner decision 2026-10-08): yes unless the trace
// shows network reach, a write outside the worktree or a credential read, and never without a
// trace that can vouch for the step. It finds this conformance on its transfer payload delegate.
//
// - **Re-run** goes through A5's step resume, the path a step handoff continues on: the lane's
//   accepted checkpoint, localized for where the native file now lives, into
//   `SessionController.resumeAfterHandoff`. A note in the chat says so; a checkpoint the backend
//   refuses leaves the chat waiting for the user, with the refusal noted.
// - **Ask** lists the chat in `pendingResuscitationRedos` (Settings ▸ Remote ▸ Interrupted
//   steps), notes the reasons in the chat and plays the `.blocked` cue. Nothing runs until the
//   user answers `answerResuscitationRedo`.

extension AppStore: HydrangeaResuscitationRedoDelegate {
    public func resuscitationRedoEvaluator() async -> HydrangeaRedoEvaluator? {
        await hydrangeaNode?.redoEvaluator()
    }

    public func resuscitatedSessionRedo(_ redo: HydrangeaResuscitationRedo) async {
        let step = redo.decision.steps.first?.step ?? redo.checkpoint.stepIndex + 1
        let peer = meshHostLabel(redo.ownerDeviceID)
        switch redo.decision.action {
        case .rerun:
            meshDiag(.transfer,
                "resuscitate: \(redo.sessionID.short) re-running step \(step) from \(peer)'s checkpoint",
                detail: "the trace shows no network reach and no write outside the worktree")
            await rerunResuscitatedStep(
                redo.sessionID, from: redo.checkpoint,
                nativeTranscriptPath: redo.nativeTranscriptPath,
                note: "This chat moved here from \(peer), which stopped in the middle of step "
                    + "\(step). Its trace shows no network access and no writes outside the "
                    + "worktree, so step \(step) is being re-run.")
        case .ask:
            guard let controller = await remoteController(for: redo.sessionID) else { return }
            let reasons = ResuscitationRedoPrompt.describe(redo.decision.reasons)
            meshDiag(.transfer, level: .warning,
                "resuscitate: \(redo.sessionID.short) step \(step) not re-run — \(reasons); waiting for you",
                detail: redo.decision.reasons.map(\.rawValue).joined(separator: ","))
            await controller.note(
                "This chat moved here from \(peer), which stopped in the middle of step \(step). "
                    + "It was not re-run because \(reasons). Choose Re-run or Resume without "
                    + "re-running in Settings ▸ Remote ▸ Interrupted steps, or send a message to "
                    + "carry on.",
                icon: "questionmark.circle")
            let session = await controller.snapshot.session
            pendingResuscitationRedos.removeAll { $0.sessionID == redo.sessionID }
            pendingResuscitationRedos.append(ResuscitationRedoPrompt(
                sessionID: redo.sessionID, title: session.title,
                previousOwnerDeviceID: redo.ownerDeviceID, step: step,
                reasons: redo.decision.reasons, checkpoint: redo.checkpoint,
                nativeTranscriptPath: redo.nativeTranscriptPath, askedAtSeq: session.lastSeq,
                askedAt: now()))
            chatStatusSoundHook?(.blocked)
        }
    }

    /// The user's answer to a takeover's question: re-run the interrupted step from the previous
    /// host's checkpoint, or leave the chat as it is. A chat that moved on since it asked (the
    /// user sent a message) is not re-run from the old checkpoint.
    public func answerResuscitationRedo(_ sessionID: SessionID, rerun: Bool) async {
        guard let index = pendingResuscitationRedos.firstIndex(where: { $0.sessionID == sessionID })
        else { return }
        let prompt = pendingResuscitationRedos.remove(at: index)
        guard let controller = await remoteController(for: sessionID) else { return }
        guard rerun else {
            await controller.note(
                "Resumed without re-running step \(prompt.step). Send a message to carry on.",
                icon: "pause.circle")
            return
        }
        let snapshot = await controller.snapshot
        if let asked = prompt.askedAtSeq, snapshot.session.lastSeq != asked || !snapshot.isBetweenTurns {
            await controller.note(
                "Step \(prompt.step) was not re-run: the chat has moved on since it was interrupted.",
                icon: "exclamationmark.triangle")
            return
        }
        await rerunResuscitatedStep(
            sessionID, from: prompt.checkpoint, nativeTranscriptPath: prompt.nativeTranscriptPath,
            note: "Re-running step \(prompt.step), as you chose.")
    }

    /// A5's step resume from a takeover's checkpoint. The run starts on its own task so the
    /// resuscitation (or the user's click) does not wait on the agent's spawn.
    private func rerunResuscitatedStep(
        _ sessionID: SessionID, from checkpoint: AgentStepCheckpoint,
        nativeTranscriptPath: String?, note: String
    ) async {
        guard let controller = await remoteController(for: sessionID) else { return }
        await controller.note(note, icon: "arrow.clockwise.circle")
        let localized = Self.localized(checkpoint, nativeTranscriptPath: nativeTranscriptPath)
        Task { [weak self] in
            guard let refusal = await controller.resumeAfterHandoff(at: localized) else { return }
            await self?.noteResuscitationRerunRefused(
                sessionID, step: checkpoint.stepIndex + 1, controller: controller, refusal: refusal)
        }
    }

    private func noteResuscitationRerunRefused(
        _ sessionID: SessionID, step: Int, controller: SessionController, refusal: any Error
    ) async {
        let why = (refusal as? LocalizedError)?.errorDescription ?? String(describing: refusal)
        meshDiag(.transfer, level: .warning,
            "resuscitate: \(sessionID.short) step \(step) could not be re-run — \(why)")
        await controller.note(
            "Step \(step) could not be re-run here (\(why)). Send a message to carry on.",
            icon: "exclamationmark.triangle")
    }
}

// C5 P11 borrower entry. Backend selection/UI remain the caller's policy; this method keeps the
// current owner, transcript consumer, tool registrations and approval broker on this Mac.
extension AppStore {
    func startLeasedAgentRun(_ run: RunSpec, backend: BackendID, workspace: WorkspaceSpec,
                             node: HydrangeaNode) async throws -> WorkspaceRunLease {
        guard let client = await node.workspaceLeaseClient() else {
            throw WorkspaceLeaseRefusalError(.servingDisabled)
        }
        let provider = MeshWorkspaceExecProvider(client: client,
            offer: { [weak self] spec, session, generation in
                guard let self else { throw WorkspaceLeaseRefusalError(.servingDisabled) }
                return try await self.leaseOffer(for: spec, session: session, ownerGeneration: generation)
            }, candidates: { [weak self] offer in await self?.leaseCandidates(for: offer) ?? [] },
            laneCursor: { session in await node.leaseExecCursor(for: session) })
        let lease = try await provider.acquire(workspace, for: run.sessionID,
            ownerGeneration: await sessionWorktree(run.sessionID)?.ownerGeneration, kind: .run)
        let endpoint = runtimeHost.toolEndpointAdapter
        let owner = HydrangeaToolServer.RunLeaseToolOwner(endpoint: endpoint,
            request: ToolEndpointRequest(sessionID: run.sessionID, backend: backend, placement: .host,
                                         grants: PlatformToolGrants(run), extensions: run.extensions),
            broker: runtimeHost.approvals(for: run.sessionID),
            accept: { lease, path, body in try await endpoint.acceptRunLease(lease, path: path, body: body) })
        do {
            return try await provider.run(RunLeaseSpecification(run).request(backend: backend), in: lease,
                serve: { peer, method, value in try await owner.handle(peer: peer, method: method, value: value) },
                finished: { await owner.close() })
        } catch {
            await owner.close()
            await provider.release(lease)
            throw error
        }
    }
}

// MARK: - Owner backup review (B9 W4)

/// The node's former-owner backup calls (`HydrangeaNode+Lanes`), as a seam so the adapter below is
/// testable without a node.
protocol HydrangeaFormerOwnerBackupNode: Sendable {
    func formerOwnerBackups() async -> [HydrangeaFormerOwnerBackup]
    func acknowledgeFormerOwnerBackups(sessionID: SessionID) async -> Bool
    func discardFormerOwnerBackups(sessionID: SessionID) async -> Bool
    func noteFormerOwnerReturned(sessionID: SessionID) async
}

extension HydrangeaNode: HydrangeaFormerOwnerBackupNode {}

/// The Mesh Viewer's owner-backup review (`HydrangeaOwnerBackupSource`) over the live node: one
/// backup per session, keyed by the session's raw ID. A hold with no backup taken yet is not
/// listed: there is nothing for the user to decide until the mirror's first reset has run.
struct HydrangeaNodeOwnerBackupSource: HydrangeaOwnerBackupSource {
    let node: any HydrangeaFormerOwnerBackupNode

    init(node: any HydrangeaFormerOwnerBackupNode) { self.node = node }

    func ownerBackups() async -> [HydrangeaOwnerBackup] {
        await node.formerOwnerBackups()
            .filter { !$0.calls.isEmpty }
            .map(Self.backup(from:))
    }

    func acknowledgeOwnerBackup(id: String) async -> Bool {
        await node.acknowledgeFormerOwnerBackups(sessionID: SessionID(rawValue: id))
    }

    func discardOwnerBackup(id: String) async -> Bool {
        await node.discardFormerOwnerBackups(sessionID: SessionID(rawValue: id))
    }

    /// `id` is the session; `createdAt` is when the newest held backup was taken, else when the
    /// hold was placed.
    static func backup(from held: HydrangeaFormerOwnerBackup) -> HydrangeaOwnerBackup {
        HydrangeaOwnerBackup(
            id: held.sessionID.rawValue, sessionID: held.sessionID, path: held.path,
            pathCount: held.pathCount, bytes: held.bytes,
            createdAt: held.newestBackupAt ?? held.since)
    }
}

// MARK: - Credential vault host delegate (vault wave V2, W5)

/// What the node asks of this Mac to run the credential vault (`HydrangeaVaultHostDelegate`, vault
/// plan §6.1.4): where vault items are stored, this device's credential-sealing key and a box
/// opened with it, a place to publish the `vault.audit` cast, and the Mac's recently-deleted rule.
///
/// A `Sendable` struct rather than an `AppStore` conformance: the app's credential work is
/// main-actor work, and every Keychain read here has to stay off the main actor (the Settings
/// beach-ball lesson, as `credentialNeed` does). The key is the one behind
/// `CredentialProvider.sealingPublicKey` (`DeviceSealingKeyStore`), exactly the key this Mac's
/// `credentialManifest` and `credentialNeeded` advertise; the delegate holds no key of its own.
///
/// Vault items are Keychain items that never leave the device: `SecretStores.default` is the
/// package's store, whose access class for a service starting `hydrangea.vault` is this-device-only
/// on add and on update (`KeychainOwnedAccess`). This delegate writes no second Keychain path.
///
/// The app has no vault user interface in V2. A held entry is reported to the node's own audit
/// chain and, through `vaultPublishAudit`, to the `vault.audit` cast; the app records nothing else.
struct NucleicVaultHostDelegate: HydrangeaVaultHostDelegate {
    /// Publishes one `vault.audit` payload; false when nothing was published.
    typealias AuditPublisher = @Sendable (Data) async -> Bool

    /// Reads this device's sealing public key (empty when there is none). The app's reader is
    /// `CredentialProvider`'s; a test injects its own to exercise the stability check.
    typealias SealingKeyReader = @Sendable () -> Data

    /// Only the provenance stamp `CredentialProvider` is built with; the sealing key does not
    /// depend on it.
    let deviceID: String
    private let secretStore: any EnumerableSecretStore
    private let publishAudit: AuditPublisher
    private let sealingKeyReader: SealingKeyReader?

    init(
        deviceID: String,
        secretStore: any EnumerableSecretStore = SecretStores.default,
        sealingKeyReader: SealingKeyReader? = nil,
        publishAudit: @escaping AuditPublisher
    ) {
        self.deviceID = deviceID
        self.secretStore = secretStore
        self.sealingKeyReader = sealingKeyReader
        self.publishAudit = publishAudit
    }

    /// The app's delegate: audit events are published on `store`'s cast table as this host.
    init(deviceID: String, store: AppStore) {
        self.init(deviceID: deviceID, publishAudit: { [weak store] payload in
            guard let store else { return false }
            return await Self.publish(auditPayload: payload, on: store)
        })
    }

    /// The delegate the node is given on this Mac, or nil on a `nucleicd` runner: a runner
    /// advertises a different sealing key (its runner vault key), holds no vault entries in V2, and
    /// must not advertise `canHoldVaultEntries`.
    @MainActor
    static func forHost(_ store: AppStore) -> NucleicVaultHostDelegate? {
        guard store.runnerCredentialVault == nil else { return nil }
        return NucleicVaultHostDelegate(
            deviceID: store.syncHostID ?? store.syncHostName, store: store)
    }

    func vaultSecretStore() -> (any EnumerableSecretStore)? { secretStore }

    /// The device sealing key, but only a stable one: the key is read twice and returned only when
    /// both reads agree. Where the key cannot be saved (no Keychain entitlement, an unsigned build)
    /// `DeviceSealingKeyStore.loadOrCreate` returns a fresh key that is never persisted, so every
    /// read differs: the node would advertise the vault under a key the manifest and `vaultOpen`
    /// do not share, and every record sent to it would fail to open. Nil leaves the vault off on
    /// this device.
    func vaultSealingPublicKey() async -> Data? {
        let deviceID = deviceID
        let injected = sealingKeyReader
        let (first, second) = await Task.detached(priority: .userInitiated) { () -> (Data, Data) in
            // Keychain reads, so off the main actor.
            let read: SealingKeyReader = injected ?? {
                CredentialProvider(deviceID: deviceID).sealingPublicKey
            }
            return (read(), read())
        }.value
        guard !first.isEmpty, first == second else { return nil }
        return first
    }

    /// `openDeliveredProjectKey` is the provider's generic open with the device sealing key: it
    /// opens any box sealed to that key with `additionalData` and returns nil on every failure.
    func vaultOpen(_ box: SealedCredentialBox, additionalData: Data) async -> Data? {
        let deviceID = deviceID
        return await Task.detached(priority: .userInitiated) {
            CredentialProvider(deviceID: deviceID)
                .openDeliveredProjectKey(box, additionalData: additionalData)
        }.value
    }

    func vaultPublishAudit(_ payload: Data) async -> Bool {
        await publishAudit(payload)
    }

    /// A Mac keeps the 30-day recently-deleted copies (V2-D6); `hydrangead` deletes outright.
    func vaultKeepsRecentlyDeleted() -> Bool { true }

    /// True exactly when the cast table stored the cast: `publishCastReportingOutcome` answers
    /// false for a missing cast table, no origin id, an oversize payload and a store failure alike,
    /// so a failed publish is never reported to the node as published.
    @MainActor
    private static func publish(auditPayload payload: Data, on store: AppStore) async -> Bool {
        await store.publishCastReportingOutcome(
            channel: MeshCastChannel.vaultAudit, typeID: VaultAuditEvent.typeID, payload: payload)
    }
}
