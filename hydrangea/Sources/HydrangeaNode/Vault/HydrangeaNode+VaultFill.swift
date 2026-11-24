import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaVault

// The node's half of the fill broker (hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md §3.4 "Executor-facing contract"
// step 5, §6.2.4 P6, §6.2.3 tables V and X, §6.2.6 L3-13 and L3-14).
//
// The node owns two things here:
//
// - the executor registry for executors that run on this device (`registerVaultExecutor`), built once per committed
//   identity on the vault's local store and signing with the node's identity key, which also serves the fill view
//   below; and
// - the broker's transport (`HydrangeaVaultFillTransport`): the registry for executors on this device, and the SDK live
//   view `org.hydrangea.vault.fill`, opened from this node as a client to the executor's host, for executors elsewhere.
//
// The host side of the view is `HydrangeaVaultFillProducer`. It serves `listExecutors`, `attest`, `fill` and `cancel`
// to a member that is at control scope, that holds vault entries itself, and only while this node advertises
// `canHostVaultExecutors`. A guest is never served (decision: no guest support on the fill view in V3), nor a device
// below control scope, nor one without the bit. Every refusal is the view's close reason with its numbered log line and
// nothing else: a refused caller learns nothing about whether an executor or an entry exists. The host re-admits the
// opener on every message, so a pin that became a guest or lost scope stops being served on its open view.
//
// What no log line, error or frame in this file carries: a secret, a seed, a filled value, key material, a label, an
// origin, or a handle. The sealed box of a `fill` is carried as bytes and never decoded, opened or logged here.
//
// An admitted opener is trusted to fill, not to see everything: the host logs one line for every `attest` and `fill` it
// serves and one for every message it declines (L3-18, L3-19), with the opener's shortened device id, the executor's
// shortened id and the workspace, rate-limited per opener (L3-20). A `cancel` is honoured only for a nonce this opener's
// own `attest` started, so one broker cannot cancel another's fill. `listExecutors` names only executors that serve the
// workspace asked.
//
// Live views open from client to host only, so a broker whose node is the host of the executor's device (a Mac that a
// `hydrangead` dialed) cannot fill into it in V3: the path answers `executorUnreachable` (§6.2.1; V8's relay decides the
// reverse path). There is no loopback.

/// What the node keeps for the fill service. Dropped together on `stopVaultFill()`, except the settings and the
/// executors an embedder registered, which a restart brings back.
struct HydrangeaNodeVaultFillState: Sendable {
    /// Whether the node is started (set by `startVaultFill()`, cleared by `stopVaultFill()`).
    var running = false
    /// A test seam: false stands in for a build that predates the fill view, so the node advertises no
    /// `canHostVaultExecutors` and answers `.unsupported`.
    var servesFillView = true
    /// A test seam: the broker admits the conformance fake (table X3). Never set in production.
    var allowsFakeExecutor = false
    /// B6's browsers for a page (Q22). Production keeps `.production`; only a test that fills through the conformance
    /// fake adds the fake's browser (`setVaultBrowsersForTesting`).
    var browsers: VaultBrowserAllowlist = .production
    /// The host's resolver from a workspace of a session to the device that hosts the executors serving it (V4 and V8
    /// supply the real one). Consulted only for workspaces the broker already found in the session's own set (B4).
    var hostResolver: (@Sendable (String) async -> String?)?
    /// A test seam for the opener's `canHoldVaultEntries`, which the real check reads from the live connection.
    var openerHoldsEntriesOverride: (@Sendable (String) async -> Bool)?
    /// A test hook: runs on the host after the executor answered an `attest` and before the view writes the answer.
    /// The broker measures attestation age on its own monotonic clock from its own send (B5), so a test advances that
    /// clock (`monotonicNanosecondsOverride`) here instead of waiting.
    var afterAttest: (@Sendable () async -> Void)?
    /// A test seam: the broker's monotonic clock (B5's age, the nonce lifetime). Read when the broker is built; nil is
    /// the machine's uptime clock. The 2 s bound itself is never touched.
    var monotonicNanosecondsOverride: (@Sendable () -> UInt64)?
    /// A test seam: the clock the per-opener log windows read; nil is the node's clock.
    var logClock: (@Sendable () -> Date)?
    /// A test hook: every message the host side of the view reads (`inbound`) or writes, as the bytes on the wire.
    var tap: (@Sendable (_ inbound: Bool, _ message: Data) -> Void)?
    /// How long a transport view may sit unused before it is closed (60 s; a test seam).
    var idleTimeout: Duration = .seconds(60)

    var registry: VaultExecutorRegistry?
    var registryHostID: String?
    /// Executors registered through `registerVaultExecutor`, by ID, so a registry rebuilt for a new identity or after a
    /// restart serves them again.
    var executors: [String: any HydrangeaVaultExecutor] = [:]
    var broker: VaultBroker?
    var brokerHostID: String?
    var transport: HydrangeaVaultFillTransport?
    var client: HydrangeaVaultFillClient?
    /// Open fill views by opener, for the per-device cap.
    var openViews: [String: Int] = [:]
    /// What each opener's `attest` messages started, so only that opener can `cancel` them (N3). Bounded per opener.
    var started: [String: [HydrangeaVaultFillStarted]] = [:]
    /// The per-opener log windows (N2).
    var logWindows: [String: HydrangeaVaultFillLogWindow] = [:]
}

/// An `attest` an opener started on this host: the executor, the nonce and the workspace it asked about.
struct HydrangeaVaultFillStarted: Sendable {
    let executorID: String
    let nonce: Data
    let workspace: String
}

/// One opener's log window: the first `logBurst` lines of a window are written, the rest are counted, and the count is
/// written as one line when the next window starts.
struct HydrangeaVaultFillLogWindow: Sendable {
    var start: Date
    var logged = 0
    var suppressed = 0
}

/// What `registerVaultExecutor` and `buildVaultBroker` can refuse before the registry's own errors
/// (`VaultExecutorRegistryError`).
package enum HydrangeaVaultFillError: Error, Sendable, Equatable {
    /// The vault is off, or no server is committed yet: there is no identity to sign a record with.
    case vaultOff
    /// `buildVaultBroker` for an identity that already has a broker: the first caller's ports stay, and the second
    /// caller's are not used (L3-17).
    case brokerExists
}

enum HydrangeaVaultFillLimits {
    /// Open fill views one device may hold on this host. A broker holds one per host and reuses it.
    static let maximumViewsPerDevice = 4
    /// At most this many records answer a `listExecutors` (the wire's cap, P1).
    static let maximumListedRecords = 64
    static let listTimeout: Duration = .seconds(5)
    /// Longer than the broker's 2 s attestation age (B5), so a late answer still arrives and is refused by the broker,
    /// not lost.
    static let attestTimeout: Duration = .seconds(5)
    static let fillTimeout: Duration = .seconds(30)
    /// Lines one opener may cause per log window; the excess is counted into one summary line (L3-20).
    static let logBurst = 20
    static let logWindow: TimeInterval = 60
    /// Openers with a log window; past this the lines of a new opener are dropped until a window expires.
    static let maximumLogWindows = 256
    /// Nonces remembered per opener for `cancel`; the oldest is forgotten first.
    static let maximumStartedNonces = 128
}

extension HydrangeaNode {
    // MARK: - Lifecycle

    /// Whether this node advertises `canHostVaultExecutors` (credential vault plan §8 item 2, §6.2 P6) on its host
    /// `Welcome`: true whenever the vault is on and this build serves the fill view, whether or not an executor is
    /// registered. The bit travels only in `Welcome` and nothing refreshes capabilities on a live connection, so a bit
    /// tied to registration would go stale. Derived from `advertisesCanHoldVaultEntries`, which follows the vault's own
    /// resolution (including a sealing key that arrives late), so the two never disagree. It gates nothing that existed
    /// before this build.
    var advertisesCanHostVaultExecutors: Bool {
        advertisesCanHoldVaultEntries && vaultFillState.servesFillView
    }

    /// Starts the fill service. No I/O: the registry, the broker and the transport are built on first need.
    func startVaultFill() async {
        defer { nodeStartLaps?.lap("vaultFill") }
        vaultFillState.running = true
    }

    /// Stops the fill service: closes the transport's views and drops the registry, the broker and the transport.
    /// Executors an embedder registered stay known and are served again after a restart.
    func stopVaultFill() async {
        vaultFillState.running = false
        let client = vaultFillState.client
        vaultFillState.client = nil
        vaultFillState.transport = nil
        vaultFillState.broker = nil
        vaultFillState.brokerHostID = nil
        vaultFillState.registry = nil
        vaultFillState.registryHostID = nil
        vaultFillState.openViews = [:]
        vaultFillState.started = [:]
        vaultFillState.logWindows = [:]
        await client?.closeAll()
    }

    // MARK: - Executors on this device

    /// Registers an executor that runs on this device: the registry signs its record with this node's identity (X1) and
    /// serves it to brokers here and, through the fill view, to brokers on other devices.
    package func registerVaultExecutor(_ executor: any HydrangeaVaultExecutor) async throws -> VaultExecutorRecord {
        guard let registry = await vaultFillRegistry() else { throw HydrangeaVaultFillError.vaultOff }
        let record = try await registry.register(executor)
        vaultFillState.executors[record.executorID] = executor
        return record
    }

    package func unregisterVaultExecutor(_ executorID: String) async {
        vaultFillState.executors.removeValue(forKey: executorID)
        await vaultFillState.registry?.unregister(executorID)
    }

    /// Builds the broker for this node's replicator and registry, with these ports, once for the committed identity.
    /// The ports are fixed at the build and the broker keeps exactly these: a second call for an identity that already
    /// has a broker does not replace it and does not succeed, because its ports would be ignored. It logs L3-17 and
    /// throws `.brokerExists` (the first broker and its ports are untouched; read it with `vaultBroker()`). A new
    /// committed identity, or a restart of the fill service, builds a new broker with the new caller's ports. Throws
    /// `.vaultOff` while the vault is off, this build does not serve the view or no server is committed.
    ///
    /// - Parameters:
    ///   - approvals: B9's port. It MUST be one that waits for a person: it must never answer from a remembered
    ///     decision ("always allow", a rule, a prior session's grant) and never from auto mode, because a per-use fill
    ///     exists to put a person in front of every release of a secret. nil refuses every per-use fill
    ///     `approvalDenied`.
    ///   - operatorHandoff: `credentials_request_operator`'s port; nil refuses it `executorUnreachable`.
    package func buildVaultBroker(
        approvals: VaultApprovalPort?, operatorHandoff: VaultOperatorPort?
    ) async throws -> VaultBroker {
        guard let replicator = await vaultReplicator(), let registry = await vaultFillRegistry(),
              let identity = currentCommittedServer()?.identity, let localStore = vaultState.localStore
        else { throw HydrangeaVaultFillError.vaultOff }
        // Everything from here to the install is synchronous, so a concurrent caller finds this broker and is refused,
        // not given a second one.
        if vaultFillState.broker != nil, vaultFillState.brokerHostID == identity.hostID {
            vaultFillLog("vault fill: broker refused reason exists")
            throw HydrangeaVaultFillError.brokerExists
        }

        let log = vaultFillLogSink()
        let client = HydrangeaVaultFillClient(
            opener: { [weak self] host in await self?.openVaultFillChannel(to: host) ?? .unreachable("noView") },
            log: log, idleTimeout: vaultFillState.idleTimeout)
        let transport = HydrangeaVaultFillTransport(
            selfDeviceID: identity.hostID, registry: registry, client: client,
            resolver: { [weak self] workspaceID in await self?.vaultFillHost(for: workspaceID) })
        let clock = serverDependencies.clock
        let monotonic: @Sendable () -> UInt64
        if let override = vaultFillState.monotonicNanosecondsOverride {
            monotonic = override
        } else {
            monotonic = { DispatchTime.now().uptimeNanoseconds }
        }
        let broker = VaultBroker(
            replicator: replicator, registry: registry, transport: transport,
            approvals: approvals, operatorHandoff: operatorHandoff,
            macTrust: { [weak self] deviceID in await self?.vaultTrustsMacKind(deviceID) ?? false },
            audit: { [weak self] draft in await self?.vaultAudit(draft) },
            log: log,
            nowMilliseconds: { Int64((clock.now().timeIntervalSince1970 * 1000).rounded()) },
            monotonicNanoseconds: monotonic,
            allowsFakeExecutor: vaultFillState.allowsFakeExecutor,
            // Table X1 judges a remote executor's host by this device's own pin of it; with no facts only a record this
            // device's registry signed is admitted.
            hostFacts: { [weak self] deviceID in await self?.vaultFacts(deviceID) },
            // Rule B2 evaluates the entry's effective lease: the author's, or this device's renewal.
            leaseRenewal: { id in try? localStore.lease(for: id) },
            browsers: vaultFillState.browsers)
        let previous = vaultFillState.client
        vaultFillState.client = client
        vaultFillState.transport = transport
        vaultFillState.broker = broker
        vaultFillState.brokerHostID = identity.hostID
        await previous?.closeAll()
        return broker
    }

    /// The broker `buildVaultBroker` built for the committed identity, or nil before one was built (or after the fill
    /// service stopped or the identity changed). Never builds one and never takes ports.
    package func vaultBroker() -> VaultBroker? {
        guard let identity = currentCommittedServer()?.identity, vaultFillState.brokerHostID == identity.hostID
        else { return nil }
        return vaultFillState.broker
    }

    /// The transport of the current broker (nil before `buildVaultBroker(...)` built one): the registry for this device,
    /// the fill view for another host. Package: the integration tests read it; a host that builds a broker does not
    /// need it.
    package func vaultFillTransport() -> (any VaultExecutorTransport)? {
        vaultFillState.transport
    }

    /// The host's resolver from a workspace to the device that hosts the executors serving it. Tests supply one; V4 and
    /// V8 supply the real one. It is asked only for workspaces in the session's own set (B4), after the broker's
    /// `workspaceNotAllowed` check, and its answer is not widened here.
    package func setVaultFillHostResolver(_ resolver: (@Sendable (String) async -> String?)?) {
        vaultFillState.hostResolver = resolver
    }

    /// The executor registry for the committed identity, built (and the executors the embedder registered served again)
    /// on first need. nil while the vault is off, this build does not serve the view, or no server is committed.
    func vaultFillRegistry() async -> VaultExecutorRegistry? {
        guard advertisesCanHostVaultExecutors, let store = await vaultLocalStore(),
              let identity = currentCommittedServer()?.identity
        else { return nil }
        if let existing = vaultFillState.registry, vaultFillState.registryHostID == identity.hostID {
            return existing
        }
        let registry = VaultExecutorRegistry(
            selfDeviceID: identity.hostID, selfIsMac: configuration.selfKind == .mac, store: store,
            sign: { try identity.sign($0) }, log: vaultFillLogSink())
        // Installed before any await, so a concurrent caller finds this one rather than building a second.
        vaultFillState.registry = registry
        vaultFillState.registryHostID = identity.hostID
        for executor in Array(vaultFillState.executors.values) {
            _ = try? await registry.register(executor)
        }
        return registry
    }

    /// The device that hosts the executors for `workspaceID`: the host's resolver, else this device when a local
    /// executor is bound to exactly that workspace. nil: `executorUnreachable`. Never wider than what the broker passed,
    /// which is a workspace of the session.
    func vaultFillHost(for workspaceID: String) async -> String? {
        if let resolver = vaultFillState.hostResolver, let host = await resolver(workspaceID) { return host }
        guard let registry = vaultFillState.registry, let selfID = vaultFillState.registryHostID else { return nil }
        let bound = await registry.localRecords(workspaceID: workspaceID).contains { $0.workspaceID == workspaceID }
        return bound ? selfID : nil
    }

    nonisolated func vaultFillLogSink() -> @Sendable (String) -> Void {
        let log = diagnosticsLog
        let clock = serverDependencies.clock
        return { message in log.append(subsystem: .server, message: message, at: clock.now()) }
    }

    // MARK: - The broker's side of the view

    /// Opens the fill view to `host` over the committed client: only to a host whose `Welcome` advertised
    /// `canHostVaultExecutors`. Never to this device (the registry serves it) and never reverse (a device that dialed
    /// this node is not a host of this node's client).
    func openVaultFillChannel(to host: String) async -> HydrangeaVaultFillOpen {
        guard vaultFillState.running, let client = currentCommittedClient() else { return .unreachable("noView") }
        guard await client.runtime.peerHostsVaultExecutors(host) else { return .unreachable("noBit") }
        do {
            let view = try await openLiveView(
                namespace: VaultFillChannel.namespace, sessionID: nil,
                params: .object(["channelVersion": .number(Double(VaultFillChannel.version))]),
                resume: nil, paused: false, on: host, generationID: client.generationID)
            return .view(view)
        } catch {
            return .unreachable("noView")
        }
    }

    // MARK: - The host's side of the view (table V)

    /// Serve `org.hydrangea.vault.fill` (the SDK routing calls this after its guest refusal and scope floor, which stay).
    /// The checks are made again here, so the rule is one function with one log line per refusal (L3-13) whether or not
    /// the router ran first, and so a direct caller cannot skip them.
    func openVaultFillView(
        _ request: SyncLiveViewRequest, sink: SyncLiveViewSink
    ) async throws -> any SyncLiveViewProducer {
        let opener = request.peer.deviceID
        if let refusal = await vaultFillAdmission(of: request.peer) {
            logVaultFillRefused(opener, refusal)
            throw LiveViewTerminated(reason: refusal)
        }
        guard await vaultFillRegistry() != nil else {
            logVaultFillRefused(opener, .unsupported)
            throw LiveViewTerminated(reason: .unsupported)
        }
        let open = vaultFillState.openViews[opener, default: 0]
        guard open < HydrangeaVaultFillLimits.maximumViewsPerDevice else {
            logVaultFillRefused(opener, .tooManyViews)
            throw LiveViewTerminated(reason: .tooManyViews)
        }
        vaultFillState.openViews[opener] = open + 1
        vaultFillOpenerLog(opener, "vault fill view: opened by \(opener.prefix(8))")
        return HydrangeaVaultFillProducer(node: self, peer: request.peer, sink: sink)
    }

    /// Table V: nil when `peer` is admitted. `.forbidden` for a guest pin (V1), a device below control scope (V2), a
    /// device with no pin here and a device that did not advertise `canHoldVaultEntries`; `.unsupported` when this node
    /// does not host executors (V4). The forbidden checks come first, so a refused caller cannot tell whether this node
    /// hosts executors.
    func vaultFillAdmission(of peer: SyncAppMessagePeer) async -> LiveViewCloseReason? {
        guard let pin = await committedPin(peer.deviceID), !pin.isGuest,
              peer.grantedScope >= HydrangeaSDKLiveViews.scopeFloor, pin.scope >= HydrangeaSDKLiveViews.scopeFloor
        else { return .forbidden }
        guard await vaultFillOpenerHoldsEntries(peer.deviceID) else { return .forbidden }
        guard advertisesCanHostVaultExecutors else { return .unsupported }
        return nil
    }

    private func vaultFillOpenerHoldsEntries(_ deviceID: String) async -> Bool {
        if let override = vaultFillState.openerHoldsEntriesOverride { return await override(deviceID) }
        guard let server = currentCommittedServer() else { return false }
        return await server.host.clientAdvertisesVaultEntries(deviceID)
    }

    /// One message of an open view: admitted again, decoded, served by the registry, answered on the view. Malformed,
    /// over-cap and unknown input is answered with a refusal and the view stays open; nothing is guessed. Every `attest`
    /// and `fill` served, and every message declined, is one line (L3-18 to L3-20). A `cancel` is honoured only for a
    /// nonce this opener's own `attest` started.
    func serveVaultFillInput(
        _ input: LiveViewInput, from peer: SyncAppMessagePeer, sink: SyncLiveViewSink
    ) async {
        let opener = peer.deviceID
        if let refusal = await vaultFillAdmission(of: peer) {
            logVaultFillRefused(opener, refusal)
            sink.finish(refusal)
            return
        }
        guard let message = input.blob, !message.isEmpty,
              message.count <= VaultFillChannel.maximumMessageBytes
        else {
            vaultFillDeclined(opener, operation: "message", executorID: nil, workspace: nil, reason: "malformed")
            emitVaultFill(.refused(nonce: nil, reason: "malformed"), re: input.inputSeq, on: sink)
            return
        }
        vaultFillState.tap?(true, message)
        guard let decoded = VaultFillInput.decode(message: message) else {
            vaultFillDeclined(opener, operation: "message", executorID: nil, workspace: nil, reason: "unsupported")
            emitVaultFill(.refused(nonce: nil, reason: "unsupported"), re: input.inputSeq, on: sink)
            return
        }
        guard let registry = await vaultFillRegistry(), let selfID = vaultFillState.registryHostID else {
            sink.finish(.unsupported)
            return
        }
        var operation = "list"
        var executorID: String?
        var workspace: String?
        switch decoded {
        case .listExecutors:
            break
        case .attest(let request):
            operation = "attest"
            executorID = request.executorID
            workspace = request.target.workspaceID
            // Recorded before the executor is asked, so a `cancel` that follows on this opener's view finds it.
            vaultFillNoteStarted(
                opener, executorID: request.executorID, nonce: request.nonce, workspace: request.target.workspaceID)
            vaultFillServed(
                opener, operation, executorID: request.executorID,
                workspace: await vaultFillServedWorkspace(workspace, registry: registry))
        case .fill(let request):
            operation = "fill"
            executorID = request.executorID
            // The workspace the opener attested for; failing that, the one the executor is bound to.
            workspace = vaultFillStarted(opener, executorID: request.executorID, nonce: request.nonce)?.workspace
            if workspace == nil {
                let records = await registry.localRecords(workspaceID: nil)
                workspace = records.first(where: { $0.executorID == request.executorID })?.workspaceID
            }
            vaultFillServed(
                opener, operation, executorID: request.executorID,
                workspace: await vaultFillServedWorkspace(workspace, registry: registry))
        case .cancel(let cancelledExecutor, let nonce):
            operation = "cancel"
            executorID = cancelledExecutor
            guard let started = vaultFillStarted(opener, executorID: cancelledExecutor, nonce: nonce) else {
                // Another opener's nonce, or none this host knows: ignored, and the executor is not told.
                vaultFillDeclined(
                    opener, operation: operation, executorID: cancelledExecutor, workspace: nil, reason: "notYours")
                return
            }
            workspace = started.workspace
        }
        guard let output = await registry.send(decoded, to: selfID) else { return }   // `cancel` has no answer
        if case .refused(_, let reason) = output {
            // The executor's own text is never logged: only whether the executor was unknown here.
            vaultFillDeclined(
                opener, operation: operation, executorID: executorID,
                workspace: await vaultFillServedWorkspace(workspace, registry: registry),
                reason: reason == "unknownExecutor" ? "unknownExecutor" : "executorRefused")
        }
        if case .attestation = output, let hook = vaultFillState.afterAttest {
            await hook()
        }
        emitVaultFill(output, re: input.inputSeq, on: sink)
    }

    // MARK: Who started what, and what is logged

    private func vaultFillNoteStarted(_ opener: String, executorID: String, nonce: Data, workspace: String) {
        var list = vaultFillState.started[opener, default: []]
        list.append(HydrangeaVaultFillStarted(executorID: executorID, nonce: nonce, workspace: workspace))
        let limit = HydrangeaVaultFillLimits.maximumStartedNonces
        if list.count > limit { list.removeFirst(list.count - limit) }
        vaultFillState.started[opener] = list
    }

    private func vaultFillStarted(
        _ opener: String, executorID: String, nonce: Data
    ) -> HydrangeaVaultFillStarted? {
        vaultFillState.started[opener]?.last { $0.executorID == executorID && $0.nonce == nonce }
    }

    /// The workspace a log line may name: the opener's text only when an executor registered on this host is bound to
    /// exactly that workspace (the registry's own `localRecords`), else nil, which prints `-`. A workspace is free text
    /// from the opener, so a name this host does not serve never reaches the log.
    private func vaultFillServedWorkspace(_ workspace: String?, registry: VaultExecutorRegistry) async -> String? {
        guard let workspace else { return nil }
        let bound = await registry.localRecords(workspaceID: workspace).contains { $0.workspaceID == workspace }
        return bound ? workspace : nil
    }

    /// L3-18: `vault fill view: <attest|fill> <dev8> executor <exec8> workspace <workspace or ->`; the workspace is
    /// printed only when `vaultFillServedWorkspace` passed it.
    private func vaultFillServed(_ opener: String, _ operation: String, executorID: String, workspace: String?) {
        vaultFillOpenerLog(
            opener,
            "vault fill view: \(operation) \(opener.prefix(8)) executor "
                + "\(Self.vaultFillLogExecutor(executorID)) workspace "
                + "\(Self.vaultFillLogText(workspace, limit: 36))")
    }

    /// L3-19: `vault fill view: declined <dev8> <list|attest|fill|cancel|message> executor <exec8 or -> workspace
    /// <workspace or -> reason <reason>`, reason one of `malformed`, `unsupported`, `unknownExecutor`,
    /// `executorRefused`, `notYours`.
    private func vaultFillDeclined(
        _ opener: String, operation: String, executorID: String?, workspace: String?, reason: String
    ) {
        vaultFillOpenerLog(
            opener,
            "vault fill view: declined \(opener.prefix(8)) \(operation) executor "
                + "\(Self.vaultFillLogExecutor(executorID)) workspace "
                + "\(Self.vaultFillLogText(workspace, limit: 36)) reason \(reason)")
    }

    /// The executor's short id for a log line: its first 8 characters (after the printable cut) only when all 8 are
    /// lowercase hex digits (`0-9a-f`, as a real executor id's are), else `-`, so an opener's text never reaches the log
    /// through this field.
    nonisolated static func vaultFillLogExecutor(_ executorID: String?) -> String {
        let short = vaultFillLogText(executorID, limit: 8)
        guard short.utf8.count == 8,
              short.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) })
        else { return "-" }
        return short
    }

    /// Printable ASCII only, at most `limit` characters, `-` for none: a caller-supplied id cannot add a line or a
    /// control character to the log.
    private nonisolated static func vaultFillLogText(_ text: String?, limit: Int) -> String {
        guard let text else { return "-" }
        var out = ""
        var count = 0
        for scalar in text.unicodeScalars where scalar.value >= 0x21 && scalar.value < 0x7F {
            out.unicodeScalars.append(scalar)
            count += 1
            if count >= limit { break }
        }
        return out.isEmpty ? "-" : out
    }

    /// Writes `message` through `opener`'s window: at most `logBurst` lines per window, the rest counted and written as
    /// one line (L3-20: `vault fill view: <dev8> suppressed <n> lines`) when the next window starts. A flood of
    /// openers cannot grow the table past `maximumLogWindows`.
    private func vaultFillOpenerLog(_ opener: String, _ message: String) {
        let now = vaultFillState.logClock?() ?? serverDependencies.clock.now()
        let window = HydrangeaVaultFillLimits.logWindow
        let existing = vaultFillState.logWindows[opener]
        if existing == nil, vaultFillState.logWindows.count >= HydrangeaVaultFillLimits.maximumLogWindows {
            vaultFillState.logWindows = vaultFillState.logWindows.filter {
                now.timeIntervalSince($0.value.start) < window
            }
            if vaultFillState.logWindows.count >= HydrangeaVaultFillLimits.maximumLogWindows { return }
        }
        var state = existing ?? HydrangeaVaultFillLogWindow(start: now)
        if now.timeIntervalSince(state.start) >= window {
            if state.suppressed > 0 {
                vaultFillLog("vault fill view: \(opener.prefix(8)) suppressed \(state.suppressed) lines")
            }
            state = HydrangeaVaultFillLogWindow(start: now)
        }
        if state.logged < HydrangeaVaultFillLimits.logBurst {
            state.logged += 1
            vaultFillLog(message)
        } else {
            state.suppressed += 1
        }
        vaultFillState.logWindows[opener] = state
    }

    private func emitVaultFill(_ output: VaultFillOutput, re inputSeq: UInt64, on sink: SyncLiveViewSink) {
        let encoded: Data
        if let data = try? output.encodedMessage() {
            encoded = data
        } else if let data = try? VaultFillOutput.refused(nonce: nil, reason: "tooLarge").encodedMessage() {
            encoded = data
        } else {
            return
        }
        vaultFillState.tap?(false, encoded)
        sink.emit(
            epoch: "fill", mode: .event, body: .object(["re": .number(Double(inputSeq))]), blob: encoded)
    }

    /// The producer's view is gone (closed, replaced or its connection dropped).
    func vaultFillViewClosed(_ opener: String) {
        let open = vaultFillState.openViews[opener, default: 0]
        vaultFillState.openViews[opener] = open > 1 ? open - 1 : nil
        vaultFillOpenerLog(opener, "vault fill view: closed \(opener.prefix(8)) reason ended")
    }

    private func logVaultFillRefused(_ opener: String, _ reason: LiveViewCloseReason) {
        vaultFillOpenerLog(opener, "vault fill view: refused \(opener.prefix(8)) reason \(reason.rawValue)")
    }

    private func vaultFillLog(_ message: String) {
        diagnosticsLog.append(subsystem: .server, message: message, at: serverDependencies.clock.now())
    }

    // MARK: - Test seams

    func setAllowsFakeVaultExecutorForTesting(_ value: Bool) { vaultFillState.allowsFakeExecutor = value }
    /// B6's browsers for the broker built next (a test adds the fake executor's browser); set before the broker is built.
    func setVaultBrowsersForTesting(_ browsers: VaultBrowserAllowlist) { vaultFillState.browsers = browsers }
    func setServesVaultFillViewForTesting(_ value: Bool) { vaultFillState.servesFillView = value }
    func setVaultFillOpenerHoldsEntriesForTesting(_ override: (@Sendable (String) async -> Bool)?) {
        vaultFillState.openerHoldsEntriesOverride = override
    }
    /// Runs on the host after the executor answered an `attest`, before the view writes the answer: a test advances the
    /// broker's injected clock here (`setVaultMonotonicClockForTesting`) to stand for a slow answer, without waiting.
    func setVaultFillAfterAttestForTesting(_ hook: (@Sendable () async -> Void)?) {
        vaultFillState.afterAttest = hook
    }
    /// The broker's monotonic clock (B5's age and the nonce lifetime); set before the broker is built. The bound is
    /// the broker's and is not changed.
    func setVaultMonotonicClockForTesting(_ clock: (@Sendable () -> UInt64)?) {
        vaultFillState.monotonicNanosecondsOverride = clock
    }
    /// The clock the per-opener log windows read.
    func setVaultFillLogClockForTesting(_ clock: (@Sendable () -> Date)?) { vaultFillState.logClock = clock }
    func setVaultFillTapForTesting(_ tap: (@Sendable (_ inbound: Bool, _ message: Data) -> Void)?) {
        vaultFillState.tap = tap
    }
    /// Set before the broker is built.
    func setVaultFillIdleTimeoutForTesting(_ timeout: Duration) { vaultFillState.idleTimeout = timeout }
}

// MARK: - The host's producer

/// One opener's fill view on the executor's host: the live-view producer the node's SDK routing opens for
/// `org.hydrangea.vault.fill`. It holds no state of its own; the node serves each message (`serveVaultFillInput`), so
/// admission is decided in one place and re-decided on every input.
final class HydrangeaVaultFillProducer: SyncLiveViewProducer, @unchecked Sendable {
    // Written once in `init`, read only after.
    private weak var node: HydrangeaNode?
    private let peer: SyncAppMessagePeer
    private let sink: SyncLiveViewSink

    init(node: HydrangeaNode, peer: SyncAppMessagePeer, sink: SyncLiveViewSink) {
        self.node = node
        self.peer = peer
        self.sink = sink
    }

    func handleInput(_ input: LiveViewInput) async throws {
        guard let node else { throw LiveViewTerminated(reason: .ownerGone) }
        await node.serveVaultFillInput(input, from: peer, sink: sink)
    }

    func resync() async {}

    func cancel() async {
        await node?.vaultFillViewClosed(peer.deviceID)
    }
}

// MARK: - The broker's transport

/// What `HydrangeaNode.openVaultFillChannel(to:)` found.
enum HydrangeaVaultFillOpen: Sendable {
    case view(LiveView)
    /// `noView` (no committed client, or the open failed) or `noBit` (the host did not advertise
    /// `canHostVaultExecutors`, or is not a host this node is a client of): L3-14's reasons.
    case unreachable(String)
}

/// The broker's `VaultExecutorTransport` on a node: the registry for executors on this device, the fill view for the
/// executors of another host, and the host's resolver for `hostFor(workspaceID:)`.
final class HydrangeaVaultFillTransport: VaultExecutorTransport, @unchecked Sendable {
    private let selfDeviceID: String
    private let registry: VaultExecutorRegistry
    private let client: HydrangeaVaultFillClient
    private let resolver: @Sendable (String) async -> String?

    init(
        selfDeviceID: String, registry: VaultExecutorRegistry, client: HydrangeaVaultFillClient,
        resolver: @escaping @Sendable (String) async -> String?
    ) {
        self.selfDeviceID = selfDeviceID
        self.registry = registry
        self.client = client
        self.resolver = resolver
    }

    func executors(on hostDeviceID: String, workspaceID: String?) async -> [VaultExecutorRecord] {
        if hostDeviceID == selfDeviceID {
            return await registry.executors(on: hostDeviceID, workspaceID: workspaceID)
        }
        guard case .executors(let records)? = await client.request(
            .listExecutors(workspaceID: workspaceID), to: hostDeviceID)
        else { return [] }
        // Only records that name the host asked and, when a workspace was named, serve it (bound to it, or to none): a
        // host that answers with another workspace's executor is not believed. The broker still verifies and admits
        // every one (table X).
        return Array(
            records
                .filter { record in
                    guard record.hostDeviceID == hostDeviceID else { return false }
                    guard let workspaceID, let bound = record.workspaceID else { return true }
                    return bound == workspaceID
                }
                .prefix(HydrangeaVaultFillLimits.maximumListedRecords))
    }

    func send(_ input: VaultFillInput, to hostDeviceID: String) async -> VaultFillOutput? {
        if hostDeviceID == selfDeviceID { return await registry.send(input, to: hostDeviceID) }
        return await client.request(input, to: hostDeviceID)
    }

    func hostFor(workspaceID: String) async -> String? {
        await resolver(workspaceID)
    }
}

/// One view per executor host, opened on first use, reused, and closed after `idleTimeout` unused. A request is one
/// input and the answer that names it (`re` = the input's seq); answers can come in any order. Every request is bounded.
actor HydrangeaVaultFillClient {
    typealias Opener = @Sendable (String) async -> HydrangeaVaultFillOpen

    private enum Wait: Sendable {
        case answered(VaultFillOutput?)
        case timedOut
        case closed
    }

    /// Confined to the actor: every read and write is in an actor method.
    private final class Channel: @unchecked Sendable {
        let view: LiveView
        var reader: Task<Void, Never>?
        var idle: Task<Void, Never>?
        var waiters: [UInt64: CheckedContinuation<Wait, Never>] = [:]
        /// An answer that arrived before its request began waiting.
        var early: [UInt64: Wait] = [:]
        var closeReason: String?
        var lastUsed = ContinuousClock.now

        init(view: LiveView) { self.view = view }
    }

    private let opener: Opener
    private let log: @Sendable (String) -> Void
    private let idleTimeout: Duration
    private var channels: [String: Channel] = [:]
    private var opening: [String: Task<Channel?, Never>] = [:]

    init(opener: @escaping Opener, log: @escaping @Sendable (String) -> Void, idleTimeout: Duration) {
        self.opener = opener
        self.log = log
        self.idleTimeout = idleTimeout
    }

    /// Sends `input` to `host` and returns its answer. nil: the host cannot be reached, the view ended, nothing came back
    /// in time, or the message has no answer (`cancel`).
    func request(_ input: VaultFillInput, to host: String) async -> VaultFillOutput? {
        guard let message = try? input.encodedMessage() else { return nil }
        if case .cancel = input {
            // Never opens a view just to cancel.
            guard let channel = channels[host], channel.closeReason == nil else { return nil }
            _ = try? await channel.view.send(.null, blob: message)
            return nil
        }
        guard let channel = await openChannel(to: host) else { return nil }
        channel.lastUsed = ContinuousClock.now
        scheduleIdle(channel, host: host)
        let seq: UInt64
        do {
            seq = try await channel.view.send(.null, blob: message)
        } catch {
            await finish(channel, host: host, reason: "error")
            return nil
        }
        switch await wait(on: channel, seq: seq, timeout: Self.timeout(for: input)) {
        case .answered(let output):
            return output
        case .closed:
            return nil
        case .timedOut:
            log("vault fill: host \(host.prefix(8)) unreachable reason timeout")
            if let cancel = Self.cancelMessage(for: input) {
                _ = try? await channel.view.send(.null, blob: cancel)
            }
            return nil
        }
    }

    /// Closes every view (the node stops, or its broker is replaced).
    func closeAll() async {
        for (host, channel) in channels { await finish(channel, host: host, reason: "ended") }
    }

    // MARK: Channels

    private func openChannel(to host: String) async -> Channel? {
        if let channel = channels[host], channel.closeReason == nil { return channel }
        if let pending = opening[host] { return await pending.value }
        let task = Task<Channel?, Never> { await self.makeChannel(host) }
        opening[host] = task
        let channel = await task.value
        opening[host] = nil
        return channel
    }

    private func makeChannel(_ host: String) async -> Channel? {
        switch await opener(host) {
        case .unreachable(let reason):
            log("vault fill: host \(host.prefix(8)) unreachable reason \(reason)")
            return nil
        case .view(let view):
            let channel = Channel(view: view)
            channels[host] = channel
            channel.reader = Task { [weak self] in await self?.read(channel, host: host) }
            return channel
        }
    }

    /// The view's frames: each `event` frame answers the input its `re` names.
    private func read(_ channel: Channel, host: String) async {
        var failed = false
        do {
            for try await frame in channel.view.frames {
                guard case .object(let body) = frame.body, case .number(let number)? = body["re"],
                      number >= 0, number < 9_007_199_254_740_992
                else { continue }
                let output = frame.blob.flatMap { VaultFillOutput.decode(message: $0) }
                deliver(.answered(output), seq: UInt64(number), on: channel)
            }
        } catch {
            failed = true
        }
        await finish(channel, host: host, reason: failed ? "error" : "ended")
    }

    private func deliver(_ answer: Wait, seq: UInt64, on channel: Channel) {
        if let waiter = channel.waiters.removeValue(forKey: seq) {
            waiter.resume(returning: answer)
        } else if channel.early.count < 64 {
            channel.early[seq] = answer
        }
    }

    private func wait(on channel: Channel, seq: UInt64, timeout: Duration) async -> Wait {
        if let early = channel.early.removeValue(forKey: seq) { return early }
        if channel.closeReason != nil { return .closed }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Wait, Never>) in
            channel.waiters[seq] = continuation
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                await self?.expire(seq, on: channel)
            }
        }
    }

    private func expire(_ seq: UInt64, on channel: Channel) {
        channel.waiters.removeValue(forKey: seq)?.resume(returning: .timedOut)
    }

    private func scheduleIdle(_ channel: Channel, host: String) {
        channel.idle?.cancel()
        let timeout = idleTimeout
        channel.idle = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            await self?.closeIfIdle(channel, host: host)
        }
    }

    private func closeIfIdle(_ channel: Channel, host: String) async {
        guard channels[host] === channel, channel.closeReason == nil else { return }
        if !channel.waiters.isEmpty || channel.lastUsed.duration(to: ContinuousClock.now) < idleTimeout {
            scheduleIdle(channel, host: host)
            return
        }
        await finish(channel, host: host, reason: "idle")
    }

    /// Ends `channel` once: every waiter is answered, the view is closed, and L3-13's closing line is written.
    private func finish(_ channel: Channel, host: String, reason: String) async {
        guard channel.closeReason == nil else { return }
        channel.closeReason = reason
        if channels[host] === channel { channels[host] = nil }
        channel.idle?.cancel()
        let waiters = channel.waiters
        channel.waiters = [:]
        for waiter in waiters.values { waiter.resume(returning: .closed) }
        log("vault fill view: closed \(host.prefix(8)) reason \(reason)")
        await channel.view.close()
    }

    // MARK: Per-message policy

    private static func timeout(for input: VaultFillInput) -> Duration {
        switch input {
        case .listExecutors: HydrangeaVaultFillLimits.listTimeout
        case .attest: HydrangeaVaultFillLimits.attestTimeout
        case .fill: HydrangeaVaultFillLimits.fillTimeout
        case .cancel: .zero
        }
    }

    /// The `cancel` an unanswered `attest` or `fill` is followed by (best effort).
    private static func cancelMessage(for input: VaultFillInput) -> Data? {
        switch input {
        case .attest(let request):
            try? VaultFillInput.cancel(executorID: request.executorID, nonce: request.nonce).encodedMessage()
        case .fill(let request):
            try? VaultFillInput.cancel(executorID: request.executorID, nonce: request.nonce).encodedMessage()
        case .listExecutors, .cancel:
            nil
        }
    }
}
