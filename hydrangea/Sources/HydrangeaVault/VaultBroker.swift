import Foundation
import HydrangeaProtocol

// The fill broker (hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md §3.4, §3.5, §6.2.3 table B and the rules after it,
// "Handles" and "Operator handoff", §6.2.4 P3, §6.2.6).
//
// It decides whether one secret may be sent to one executor to be set into one element, and it holds against a hostile
// agent (which chooses the handle, the target and the fields), a hostile page (which the executor attests, truthfully
// or not) and a member daemon that authored a rotation (rule E: the broker reads only `effectiveEntry`, which never
// lends a held rotation's content).
//
// Table B, in order; the first failure is the outcome, audited `fillRefused` with its code and logged L3-6:
//   B0  the vault is on here, the session and the requesting device are not suspended   vaultDisabled, vaultSuspended
//   B1  the handle decodes for this lease and `effectiveEntry` is non-nil (then: the entry is not suspended)
//                                                                                         entryUnavailable, vaultSuspended
//   B2  grant steps 1 to 3 on the effective entry with the effective lease                grantDisabled, grantHardExpired,
//                                                                                         grantLeaseExpired
//   B3  grant step 4, the session's product                                               productNotAllowed
//   B4  the target's workspace is the session's; then one registered, admitted executor
//       (table X and the grant) on a reachable host                                       workspaceNotAllowed,
//                                                                                         executorUnreachable,
//                                                                                         executorNotAllowed
//   B5  the attestation (signature, nonce, executor, host, workspace, app; at most 2 s
//       from send to receipt on the broker's monotonic clock)                              attestationInvalid
//   B6  origins, and the app: for a page, a browser on `VaultBrowserAllowlist` (Q22)      originMismatch, originUnattested,
//                                                                                         appUnverified
//   B7  every field the agent named is one the entry has (finding F9: asked here, not
//       at B1, so an entry the agent may not use tells it nothing); the §3.5 checks       entryUnavailable,
//                                                                                         fieldNotSecure, fieldUnmasked,
//                                                                                         notVisible
//   B8  window, rates, concurrency (the usage ledger)                                     outsideWindow, rateLimited, busy
//   B9  per-use grant: a person's decision through the approval port; no card after two
//       denials in the breaker window (finding F5)                                        approvalDenied, rateLimited
//   --  the second look (owner decision D3), only when the person took longer than 10 s: the page and field are
//       attested again with a fresh nonce (the first is cancelled) and must be the same (`elementChanged`; after a slow
//       approval that is not counted as a misfill: a page may simply have timed out while the person decided)
//   --  the check before sealing, the LAST thing before a secret is sealed, run on the attestation that is sealed to
//       (the second one after a second look): the session has not ended (F3), the entry read, B0 to B4 and B6 to B8
//       re-run on it against that attestation, and then the entry read ONCE MORE as the very last suspension before
//       `Checked` is built (the lease renewal, the host's facts, the trust and the registry are all awaited before
//       it); an entry that is not equal to the one the rows were checked against refuses `entryUnavailable`. A
//       refusal here is the owner's change, the host's or the page's after a slow approval, never a misfill (F10).
//       The vault switch, the breaker and the session's end are read again, synchronously, in `release`.
//       `recheck` is the only producer of `Checked`, which is the only thing `release` accepts and holds the entry,
//       attestation, digest and nonce it seals, so nothing reaches B10 that was not re-checked as it stands
//   B10 seal, send, verify the signed receipt                                             executorFailed, elementChanged,
//                                                                                         watchTripped
//
// A refusal before B4's executor half contacts no executor. Nothing is sealed before every check has passed, the plaintext
// is zeroed after sealing, and the version sealed (in the AAD and in the `filled` event) is the one last checked.
//
// The audit (§6.2.6; findings F1 and F5). Once `transport.send(.fill)` has been called, the secret has left this device
// (or, when the transport returned nothing, possibly has): every outcome from there is written at once, never limited
// and never folded into a summary, and a refusal carries `stage:released` in its `fields`. When that write returns no
// seq (the writer failed, or the task was cancelled) one log line says so (`vault: audit not written entry <id8> ...`),
// since nothing else records that a secret was sent. Before the send, the kinds an agent can cause (`fillRequested`,
// `fillRefused`, `fillDenied`) are limited per session and per requesting device in the breaker window, and a refusal
// before the entry is known (B0, or B1's unknown handle) uses its own allowance, so made-up handles never use the slots
// a real refusal needs. `fillApprovalRequested` is never limited: a card that is raised always has its request on the
// feed (the cap on raising cards is the denials').
//
// Nothing this type writes carries a secret, a username, a TOTP seed or code, an origin, a label or a handle: log lines
// carry 8-character ID prefixes and codes; audit drafts carry IDs, codes and `VaultFillAuditFields` values (the site as a
// salted digest), and the label only in the draft's `label`, which the writer digests.

// MARK: - Session context, list item, outcome, ports

package struct VaultSessionContext: Sendable, Equatable {
    package var sessionID: String
    package var requesterDeviceID: String  // this device
    package var product: String?           // the tool endpoint's identity (B3)
    package var leaseToken: String         // HostToolContext.token; the broker derives the handle key from it (Handles)
    /// B4: the workspaces this session may fill into. The host's session resolver supplies them: the VMs it leased to the
    /// session for computer use, plus the run's own placement when that is `.vm(spec)` (`spec.name`). Empty: every fill is
    /// `workspaceNotAllowed`.
    package var workspaceIDs: Set<String>

    package init(
        sessionID: String, requesterDeviceID: String, product: String? = nil, leaseToken: String,
        workspaceIDs: Set<String>
    ) {
        self.sessionID = sessionID
        self.requesterDeviceID = requesterDeviceID
        self.product = product
        self.leaseToken = leaseToken
        self.workspaceIDs = workspaceIDs
    }
}

/// The lease token is a bearer credential: it is never printed or reflected.
extension VaultSessionContext: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    package var description: String {
        "VaultSessionContext(session: \(sessionID.prefix(8)), workspaces: \(workspaceIDs.count))"
    }
    package var debugDescription: String { description }
    package var customMirror: Mirror {
        Mirror(self, children: ["sessionID": String(sessionID.prefix(8))], displayStyle: .struct)
    }
}

/// One `credentials_list` item. `origins` is empty unless the agent named an origin, and then it is that origin alone
/// (owner decision D2).
package struct VaultListItem: Sendable, Equatable, Codable {
    package var handle: String; package var label: String?; package var kind: String; package var origins: [String]
    package var usernameHint: String?; package var grant: String; package var fillable: Bool
    package var notFillableReason: String?

    package init(
        handle: String, label: String?, kind: String, origins: [String], usernameHint: String?, grant: String,
        fillable: Bool, notFillableReason: String?
    ) {
        self.handle = handle
        self.label = label
        self.kind = kind
        self.origins = origins
        self.usernameHint = usernameHint
        self.grant = grant
        self.fillable = fillable
        self.notFillableReason = notFillableReason
    }
}

package enum VaultFillOutcome: Sendable, Equatable {
    case filled(fields: [VaultFillField], auditSeq: UInt64?)
    case refused(VaultFillRefusal, auditSeq: UInt64?)
    case handedToOperator(auditSeq: UInt64?)
}

/// B9. Built by the host from the session's `HydrangeaApprovalBroker.waitForDecision(_:)` only (never `cachedDecision`,
/// never `ToolServerApprovals.decide`), so auto mode and remembered rules never answer a fill.
package typealias VaultApprovalPort = @Sendable (ApprovalRequest) async -> Decision
package typealias VaultOperatorPort = @Sendable (_ workspaceID: String, _ prompt: String) async -> Bool

// MARK: - The broker

package actor VaultBroker {
    /// B9's tool name.
    package static let approvalToolName = "credentials_fill"
    /// B9: a decision not given within this is a timeout (`fillDenied`, reason `timedOut`; `approvalDenied`).
    package static let defaultApprovalTimeout: Duration = .seconds(300)
    /// Owner decision D3: a per-use approval that took longer than this (the broker's monotonic clock, from the card
    /// raised to the answer) is followed by a second attestation before sealing.
    package static let secondLookAfterNanoseconds: UInt64 = 10_000_000_000
    /// A used nonce is remembered this long (monotonic), so a second attestation or fill naming it is refused.
    package static let usedNonceMemoryNanoseconds: UInt64 = 30_000_000_000
    /// §6.2.6 rate limits, per session per breaker window: `fillRefused` events after the entry is known, then one
    /// summary.
    package static let refusalEventsPerWindow = 10
    /// The same window bounds `fillRefused` events before the entry is known (B0, and B1's unknown handle), counted on
    /// their own so that made-up handles never use the slots of a real refusal (finding F1).
    package static let unresolvedEventsPerWindow = 10
    /// The same window bounds `fillRequested` events (an agent looping attestations that fail after B4 must not push
    /// `filled` events out of the audit's retention); the excess is counted into the same summary.
    package static let requestedEventsPerWindow = 30
    /// The same window bounds `fillDenied` events (finding F5). `fillApprovalRequested` is not limited: its card was
    /// raised, so its request is always on the feed.
    package static let approvalEventsPerWindow = 10
    /// Finding F5: on top of each per-session allowance, the requesting device's allowance across all its sessions is
    /// this many times the session's, so new sessions do not each bring a fresh allowance without end.
    package static let deviceWindowMultiple = 3
    /// Finding F5, three levels over the breaker window; at each, no card is raised and the fill is refused
    /// `rateLimited` (table B's code for a limited request) until the window has moved on. Denials are deny, cancel
    /// and timeout.
    /// - Per session: `deniedApprovalsPerSession` denials of the session itself.
    /// - Per device, for sessions with a denial of their own: `deniedApprovalsPerDevice` denials across the requesting
    ///   device's sessions stop the cards of a session that has at least one denial of its own. A session with none is
    ///   still asked at this level, so two misbehaving sessions cannot stop the cards of the owner's other ones.
    /// - Ceiling, for every session: `deniedApprovalsDeviceCeiling` (twice the per-device cap) denials across the
    ///   device's sessions stop the cards of all of them, one with no denial of its own included. It bounds an agent
    ///   that uses a fresh session for each request (`VaultDenialCounts`).
    package static let deniedApprovalsPerSession = VaultDenialCounts.perSession
    package static let deniedApprovalsPerDevice = VaultDenialCounts.perDevice
    package static let deniedApprovalsDeviceCeiling = VaultDenialCounts.deviceCeiling
    /// The tagged value a refusal after the secret was sent carries in its `fields` (finding F1). Unknown prefixes are
    /// ignored by `VaultFillAuditFields.parse`; the spelling lives in `VaultFillAuditFields.released`.
    package static let releasedStageField = VaultFillAuditFields.released
    /// The receipt outcomes accepted from an executor besides `filled` (B6, B7 and B10 codes); any other is
    /// `executorFailed`.
    package static let receiptRefusals: Set<VaultFillRefusal> = [
        .originMismatch, .originUnattested, .appUnverified, .fieldNotSecure, .fieldUnmasked, .notVisible,
        .executorFailed, .elementChanged, .watchTripped,
    ]

    private let replicator: VaultReplicator
    private let registry: VaultExecutorRegistry
    private let transport: any VaultExecutorTransport
    private let approvals: VaultApprovalPort?
    private let operatorHandoff: VaultOperatorPort?
    private let macTrust: @Sendable (String) async -> Bool
    private let audit: @Sendable (VaultAuditDraft) async -> UInt64?
    private let log: @Sendable (String) -> Void
    private let nowMilliseconds: @Sendable () -> Int64
    private let monotonicNanoseconds: @Sendable () -> UInt64
    private let allowsFakeExecutor: Bool
    private let hostFacts: @Sendable (String) async -> VaultDeviceFacts?
    private let leaseRenewal: @Sendable (UUID) async -> VaultLeaseRenewal?
    private let browsers: VaultBrowserAllowlist
    private let approvalSleep: @Sendable (Duration) async -> Void
    private let selfDeviceID: String
    private let handles = VaultHandles()

    private var enabled = true
    private var approvalTimeout: Duration = VaultBroker.defaultApprovalTimeout
    private var breaker = VaultBreaker()
    private var ledger = VaultUsageLedger()
    private var liveNonces: [Data: LiveNonce] = [:]
    private var usedNonces: [Data: UInt64] = [:]
    private var auditWindows: [String: AuditWindow] = [:]
    private var deviceAuditWindows: [String: AuditWindow] = [:]
    private var denials = VaultDenialCounts()
    /// How many times each session ID has ended (F3) while a fill of it was in flight: a fill remembers the count it
    /// began under, and the check before sealing refuses when it has moved. Bounded: `endSession` records an end only
    /// for a session with a fill in flight, and the entry is dropped when the last such fill finishes
    /// (`finishFill`), so the table holds one entry per session that is ended and still being filled, not one per
    /// session that ever ended.
    private var sessionEnds: [String: UInt64] = [:]
    /// Fills in flight per session (from `fill` entry to its return), what `sessionEnds` is pruned by.
    private var fillsInFlight: [String: Int] = [:]
    private var passwordFills: [UUID: [PasswordFill]] = [:]

    /// - Parameters:
    ///   - replicator: the only source of entries: `effectiveEntry` for a fill (rule E), `entryIndex` and
    ///     `effectiveMetadata` for the list and the handoff (rule M).
    ///   - registry: table X (`admits`).
    ///   - transport: how the executor's host is reached (the registry for Self, P6's view for another host).
    ///   - approvals: B9's port; nil refuses every per-use fill `approvalDenied`.
    ///   - operatorHandoff: `credentials_request_operator`'s port; nil refuses it `executorUnreachable`.
    ///   - macTrust: rule K for an executor's host (X2).
    ///   - audit: the node's audit writer; the event's seq, or nil when not written.
    ///   - log: one line per §6.2.6 event (L3-4 to L3-9).
    ///   - nowMilliseconds: wall clock, for audit and windows (grant, limits, the breaker's counts, ledger).
    ///   - monotonicNanoseconds: B5's age, the nonce lifetime, D3's approval duration and the 30-minute expiry of an
    ///     entry or device suspension (a wall clock set back or forward neither lengthens nor shortens it).
    ///   - allowsFakeExecutor: X3; tests and the two-node suite only.
    ///   - hostFacts: this device's pin of an executor's host (X1 verifies the record under its signing key). The
    ///     default answers nil for every host, which fails closed: only a record this device's own registry signed
    ///     passes X1, so every executor on another device is refused `executorNotAllowed`. A node MUST pass its pin
    ///     directory here for a remote fill to work.
    ///   - leaseRenewal: the local lease renewal of an entry (V2-D1; B2 evaluates
    ///     `VaultEffectivePolicy.effectiveLease`). The default answers nil: the entry's own `grantLease` applies, so a
    ///     standing grant stops at the expiry its author wrote. A node MUST pass `VaultLocalStore.lease(for:)` here for
    ///     V4's renewals to take effect.
    ///   - browsers: B6's browsers for a page (Q22). Production passes nothing and gets `.production`; only a test that
    ///     drives the fake executor passes `.production.adding(_:)` with the fake's browser.
    ///   - approvalSleep: how B9 waits out its timeout. The default sleeps on the system clock; a test passes a timer it
    ///     fires itself.
    package init(
        replicator: VaultReplicator, registry: VaultExecutorRegistry, transport: any VaultExecutorTransport,
        approvals: VaultApprovalPort?, operatorHandoff: VaultOperatorPort?,
        macTrust: @escaping @Sendable (String) async -> Bool,
        audit: @escaping @Sendable (VaultAuditDraft) async -> UInt64?,
        log: @escaping @Sendable (String) -> Void,
        nowMilliseconds: @escaping @Sendable () -> Int64,
        monotonicNanoseconds: @escaping @Sendable () -> UInt64,
        allowsFakeExecutor: Bool = false,
        hostFacts: @escaping @Sendable (String) async -> VaultDeviceFacts? = { _ in nil },
        leaseRenewal: @escaping @Sendable (UUID) async -> VaultLeaseRenewal? = { _ in nil },
        browsers: VaultBrowserAllowlist = .production,
        approvalSleep: @escaping @Sendable (Duration) async -> Void = { duration in
            _ = try? await Task.sleep(for: duration)
        }
    ) {
        self.replicator = replicator
        self.registry = registry
        self.transport = transport
        self.approvals = approvals
        self.operatorHandoff = operatorHandoff
        self.macTrust = macTrust
        self.audit = audit
        self.log = log
        self.nowMilliseconds = nowMilliseconds
        self.monotonicNanoseconds = monotonicNanoseconds
        self.allowsFakeExecutor = allowsFakeExecutor
        self.hostFacts = hostFacts
        self.leaseRenewal = leaseRenewal
        self.browsers = browsers
        self.approvalSleep = approvalSleep
        self.selfDeviceID = replicator.selfDeviceID
    }

    // MARK: Host controls

    /// B0: whether the vault tools are enabled here (`hydrangea.vault.enabled`). On when built; off refuses every fill
    /// and handoff `vaultDisabled` and lists nothing.
    package func setEnabled(_ enabled: Bool) {
        self.enabled = enabled
    }

    /// B9's timeout (tests shorten it).
    package func setApprovalTimeout(_ timeout: Duration) {
        approvalTimeout = timeout
    }

    /// Ends the session's suspension (the session key of the breaker) and its misfill count. V4's and V7's callers; no
    /// agent tool reaches it.
    package func resumeSession(_ sessionID: String) async {
        await resume(.session(sessionID))
    }

    /// Ends the entry's suspension on this broker and its misfill count (it also lifts by itself 30 minutes after it
    /// tripped).
    package func resumeEntry(_ id: UUID) async {
        await resume(.entry(id))
    }

    /// Ends the requesting device's suspension and its misfill count (it also lifts by itself 30 minutes after it
    /// tripped).
    package func resumeDevice(_ deviceID: String) async {
        await resume(.device(deviceID))
    }

    /// The session's lease ended: a fill of it still under way (waiting for a person, or between its checks) is refused
    /// `entryUnavailable` before sealing and never sealed (finding F3), its pending refusal summary is written and its
    /// live nonces are forgotten. It does not reset the breaker: a later lease under the same session ID is still
    /// suspended if this one was. A fill that begins after this call, under a later lease, is not affected.
    package func endSession(_ sessionID: String) async {
        // Only a fill in flight can be told that its session ended, so only then is the end remembered (and it is
        // forgotten when the last such fill returns): the table cannot grow by one entry per session.
        if fillsInFlight[sessionID, default: 0] > 0 { sessionEnds[sessionID, default: 0] += 1 }
        liveNonces = liveNonces.filter { $0.value.sessionID != sessionID }
        await flushAuditWindow(sessionID, force: true)
        auditWindows[sessionID] = nil
    }

    package func isSuspended(_ sessionID: String) -> Bool {
        breaker.isTripped(.session(sessionID))
    }

    /// How many sessions' ends the broker still remembers (those with a fill in flight), for the tests of its bound.
    package var rememberedSessionEnds: Int { sessionEnds.count }

    // MARK: credentials_list

    /// Rule M and owner decision D2: the entries this session's product may use, from metadata only (no secret is
    /// decoded). An entry is left out when the grant's product rule refuses the session's product (step 4), or when the
    /// grant's devices name none of the hosts the session's workspaces resolve to (step 5's device half, as a fill would
    /// evaluate it, through the host resolver and without contacting an executor; when no workspace resolves, that rule
    /// cannot be judged here and B4 judges it at the fill). A held-only, withdrawn or deleted entry is not listed. An
    /// entry this broker would refuse before any executor is involved for another reason (suspended, disabled, expired,
    /// lease lapsed) is listed with `fillable: false` and its code.
    ///
    /// With no `origin`, each item carries its cleaned label and kind and no origins. With `origin`, only entries with a
    /// binding (or, for the top, an `ssoOrigins` entry) matching it, and each item's `origins` is that origin alone in
    /// normal form, so the result never names an origin the agent did not name; an origin that does not parse matches
    /// nothing. The label and the kind are cleaned (owner decision w); the username appears only as a hint
    /// (`a***@example.com`) unless the entry reveals it. Not audited.
    package func list(origin: String?, in session: VaultSessionContext) async -> [VaultListItem] {
        guard enabled, !session.leaseToken.isEmpty else { return [] }
        await expireSuspensions()
        var wanted: VaultOrigin?
        if let origin {
            guard let parsed = VaultFillChecks.parseOrigin(origin) else { return [] }
            wanted = parsed
        }
        let hosts = await workspaceHosts(session)
        var items: [VaultListItem] = []
        for metadata in await replicator.entryIndex() {
            if let wanted {
                guard VaultOriginMatcher.matchesAny(bindings: metadata.bindings, origin: wanted)
                    || VaultOriginMatcher.matchesTop(ssoOrigins: metadata.ssoOrigins, topOrigin: wanted)
                else { continue }
            }
            guard Self.productMayUse(metadata.grant, session: session),
                Self.devicesMayServe(metadata.grant, hosts: hosts)
            else { continue }
            guard let handle = handles.handle(for: metadata.id, leaseToken: session.leaseToken) else { continue }
            let reason = await listRefusal(metadata, session: session)
            items.append(
                VaultListItem(
                    handle: handle,
                    label: VaultFillChecks.cleanedForAgent(metadata.label),
                    kind: VaultFillChecks.cleanedForAgent(metadata.kind.rawValue) ?? "unknown",
                    origins: wanted.map { [VaultFillChecks.normalizedOrigin($0)] } ?? [],
                    usernameHint: VaultFillChecks.usernameHint(metadata.username, reveal: metadata.revealUsername),
                    grant: metadata.grant.mode.rawValue,
                    fillable: reason == nil,
                    notFillableReason: reason?.rawValue))
        }
        return items
    }

    // MARK: credentials_fill

    /// Table B, in order. Blocks while a per-use approval waits (outcome `awaitingApproval` is never returned).
    package func fill(
        handle: String, target: VaultFillTarget, fields: [VaultFillField]?, submit: Bool?,
        in session: VaultSessionContext
    ) async -> VaultFillOutcome {
        let generation = sessionEnds[session.sessionID] ?? 0
        fillsInFlight[session.sessionID, default: 0] += 1
        defer { finishFill(session.sessionID) }
        await expireSuspensions()
        var attempt = Attempt(session: session)

        // B0
        if let refusal = sessionRefusal(session, entry: nil) {
            return await refuse(refusal, attempt, stage: .beforeEntry)
        }

        // B1
        guard let resolved = await resolve(handle, session: session) else {
            return await refuse(.entryUnavailable, attempt, stage: .beforeEntry)
        }
        let (id, entry) = resolved
        attempt.note(entry)
        if breaker.suspension(
            session: session.sessionID, device: session.requesterDeviceID, entry: id,
            atNanoseconds: monotonicNanoseconds()) != nil
        {
            return await refuse(.vaultSuspended, attempt)
        }
        let provides = VaultFillChecks.provides(entry)
        // The agent's named fields, without repeats. Whether the entry has them is asked at B7 (finding F9): asked here,
        // the answer told the agent whether an entry it may not use (disabled, another product) has a username or a TOTP.
        var named: [VaultFillField]?
        if let fields {
            var unique: [VaultFillField] = []
            for field in fields where !unique.contains(field) { unique.append(field) }
            named = unique
        }

        // B2, B3
        let lease = VaultEffectivePolicy.effectiveLease(entry, renewal: await leaseRenewal(id))
        if let refusal = grantRefusal(grant: entry.grant, limits: entry.limits, lease: lease, session: session) {
            return await refuse(refusal, attempt)
        }

        // B4: the workspace first, then the executor.
        if let refusal = VaultFillChecks.workspace(target, session: session) { return await refuse(refusal, attempt) }
        guard let host = await transport.hostFor(workspaceID: target.workspaceID) else {
            return await refuse(.executorUnreachable, attempt)
        }
        attempt.host = host
        let records = await transport.executors(on: host, workspaceID: target.workspaceID)
            .filter { $0.hostDeviceID == host && ($0.workspaceID == nil || $0.workspaceID == target.workspaceID) }
        guard !records.isEmpty else { return await refuse(.executorUnreachable, attempt) }
        guard let record = await admitted(records, host: host, grant: entry.grant) else {
            return await refuse(.executorNotAllowed, attempt)
        }
        attempt.record = record

        let reservation = ledger.reserve(id)
        let outcome = await attestAndRelease(
            Prepared(
                handle: handle, id: id, entry: entry, provides: provides, named: named, target: target,
                submit: submit, host: host, record: record, reservation: reservation, session: session,
                sessionGeneration: generation),
            attempt)
        ledger.end(reservation)
        return outcome
    }

    // MARK: credentials_request_operator

    /// B0, B1 (when a handle is given) and B4's workspace check, then the operator port with a prompt the broker writes:
    /// "Log in to <label> on <origin>" from the effective entry's metadata (never its secret), followed by the agent's
    /// cleaned `reason` (§6.2.3 "Operator handoff"), which reaches no log line and no audit event. No port, or a port
    /// that answers false, is `executorUnreachable`.
    package func requestOperator(
        handle: String?, target: VaultFillTarget, reason: String, in session: VaultSessionContext
    ) async -> VaultFillOutcome {
        await expireSuspensions()
        var attempt = Attempt(session: session)
        if let refusal = sessionRefusal(session, entry: nil) {
            return await refuse(refusal, attempt, stage: .beforeEntry)
        }
        var metadata: VaultEntryMetadata?
        if let handle {
            let ids = await replicator.entryIndex().map(\.id)
            guard let id = handles.entryID(of: handle, leaseToken: session.leaseToken, among: ids),
                let found = await replicator.effectiveMetadata(id)
            else { return await refuse(.entryUnavailable, attempt, stage: .beforeEntry) }
            attempt.entryID = id
            attempt.entryVersion = found.version
            attempt.label = found.label
            if breaker.suspension(
                session: session.sessionID, device: session.requesterDeviceID, entry: id,
                atNanoseconds: monotonicNanoseconds()) != nil
            {
                return await refuse(.vaultSuspended, attempt)
            }
            metadata = found
        }
        if let refusal = VaultFillChecks.workspace(target, session: session) { return await refuse(refusal, attempt) }
        guard let operatorHandoff else { return await refuse(.executorUnreachable, attempt) }

        var prompt = "Log in"
        if let metadata {
            if let label = VaultFillChecks.cleanedForAgent(metadata.label) { prompt += " to " + label }
            if let origin = VaultFillChecks.bindingOrigins(metadata.bindings).first { prompt += " on " + origin }
        }
        if let cleaned = VaultFillChecks.cleanedReason(reason) { prompt += "\nReason given by the agent: " + cleaned }
        guard await operatorHandoff(target.workspaceID, prompt) else {
            return await refuse(.executorUnreachable, attempt)
        }
        log("vault: handed to operator entry \(attempt.entryShort) session \(Self.short(session.sessionID))")
        let seq = await audit(
            VaultAuditDraft(
                kind: .fillHandedToOperator, entryID: attempt.entryID, entryVersion: attempt.entryVersion,
                label: attempt.label, requesterDeviceID: session.requesterDeviceID, sessionID: session.sessionID))
        return .handedToOperator(auditSeq: seq)
    }

    // MARK: - B5 to B10

    private func attestAndRelease(_ p: Prepared, _ attempt: Attempt) async -> VaultFillOutcome {
        let session = attempt.session
        log(
            "vault: fill requested entry \(attempt.entryShort) session \(Self.short(session.sessionID)) executor "
                + "\(Self.short(p.record.executorID)) on \(Self.short(p.host))")
        if await admitsAuditEvent(.requested, session: session) {
            _ = await audit(draft(.fillRequested, attempt))
        }

        // B5
        var look: Look
        switch await attest(p) {
        case .refused(let code, let issued):
            if let issued { await cancel(issued, p) }
            return await refuse(code, attempt)
        case .attested(let first, let firstDigest, let firstNonce):
            look = Look(attestation: first, digest: firstDigest, nonce: firstNonce)
        }

        // B6, B7 (from here on a refusal also tells the executor to forget the nonce)
        let fieldsToFill = p.named ?? VaultFillChecks.defaultFields(for: look.attestation, provides: p.provides)
        if let refusal = pageRefusal(p, entry: p.entry, attestation: look.attestation, fields: fieldsToFill) {
            await cancel(look.nonce, p)
            return await refuse(refusal, attempt)
        }

        // B8
        let lease = VaultEffectivePolicy.effectiveLease(p.entry, renewal: await leaseRenewal(p.id))
        if let refusal = limitsRefusal(p.entry, lease: lease, record: p.record, reservation: p.reservation, session: session) {
            await cancel(look.nonce, p)
            return await refuse(refusal, attempt)
        }
        ledger.admit(p.reservation)

        // B9, the second look and the check before sealing. A per-use grant asks a person; when that took longer than
        // 10 s the page is attested again (below); then, always, the entry is re-read and B0 to B4 and B6 to B8 run
        // again on it against the attestation in hand (`recheck`). If the re-read entry became per-use while no one
        // was asked, the person is asked now and the check runs once more.
        //
        // Every pass of this loop ends in `recheck` on the CURRENT `look`: the only place `look` is replaced (the
        // second look) is followed, in the same pass and before anything can leave the loop, by that `recheck`, and
        // only a successful `recheck` produces the `Checked` that `release` seals. `checked` is therefore always the
        // re-check of the attestation that is sealed to, with the entry that re-check read.
        var current = p.entry
        var approved = false
        var latest: Checked?
        for _ in 0..<2 {
            if current.grant.mode == .perUse, !approved {
                var asked = attempt
                asked.note(current)
                let askedAt = monotonicNanoseconds()
                if let refusal = await approve(current, attestation: look.attestation, fields: fieldsToFill, p, attempt) {
                    await cancel(look.nonce, p)
                    return await refuse(refusal, attempt)
                }
                approved = true
                let answeredAt = monotonicNanoseconds()
                if answeredAt >= askedAt, answeredAt - askedAt > Self.secondLookAfterNanoseconds {
                    // Owner decision D3, the second look. The person took longer than 10 s, so the page may have moved
                    // on: the same executor attests the page and field again with a fresh nonce (the first is
                    // cancelled), the new attestation must show the same page and field (else `elementChanged`), and
                    // the fill is sealed to it, after the re-check below runs on IT. When the page or field changed,
                    // the person is not asked again and sees nothing more: the card they answered closed as usual when
                    // they answered it; nothing is filled, the agent gets the refusal, and the audit shows
                    // `fillApproved` followed by that `fillRefused`. A page that changed while the person decided is
                    // not the model's doing (it may simply have timed out), so nothing here counts as a misfill.
                    await cancel(look.nonce, p)
                    log("vault: second look entry \(asked.entryShort) session \(Self.short(session.sessionID))")
                    switch await attest(p) {
                    case .refused(let code, let issued):
                        if let issued { await cancel(issued, p) }
                        return await refuse(code, asked, countsMisfill: false)
                    case .attested(let second, let secondDigest, let secondNonce):
                        guard VaultFillChecks.samePageAndField(look.attestation, second) else {
                            await cancel(secondNonce, p)
                            return await refuse(.elementChanged, asked, countsMisfill: false)
                        }
                        look = Look(attestation: second, digest: secondDigest, nonce: secondNonce)
                    }
                }
            }
            switch await recheck(p, look: look, fields: fieldsToFill) {
            case .failure(let refusal):
                await cancel(look.nonce, p)
                // Finding F10: every check that runs here passed a moment ago, so what changed is the owner's (a
                // binding removed, a grant narrowed, "Disable now"), the host's (the session ended, the executor
                // revoked), the breaker's or, after a slow approval, the page's: not a misfill against the session.
                return await refuse(refusal, attempt, countsMisfill: false)
            case .success(let result):
                latest = result
                current = result.entry
            }
            if current.grant.mode != .perUse || approved { break }
        }
        guard let checked = latest, checked.entry.grant.mode != .perUse || approved else {
            await cancel(look.nonce, p)
            return await refuse(.approvalDenied, attempt)
        }

        // B10
        return await release(p, checked, attempt: attempt)
    }

    /// B5: one `attest` with a fresh nonce, judged on arrival. `.refused` carries the nonce when the executor must be
    /// told to forget it, and nil when it never answered (the nonce is already retired).
    private enum Attested {
        case attested(VaultAttestation, digest: Data, nonce: Data)
        case refused(VaultFillRefusal, nonce: Data?)
    }

    private func attest(_ p: Prepared) async -> Attested {
        forgetExpiredNonces()
        let nonce = Self.randomNonce()
        let request = VaultAttestRequest(executorID: p.record.executorID, nonce: nonce, target: p.target)
        liveNonces[nonce] = LiveNonce(sessionID: p.session.sessionID, executorID: p.record.executorID, stage: .attesting)
        let sentAt = monotonicNanoseconds()
        let answer = await transport.send(.attest(request), to: p.host)
        let receivedAt = monotonicNanoseconds()
        guard let answer else {
            retireNonce(nonce)
            return .refused(.executorUnreachable, nonce: nil)
        }
        guard case .attestation(let attestation) = answer,
            liveNonces[nonce]?.stage == .attesting, liveNonces[nonce]?.sessionID == p.session.sessionID,
            usedNonces[attestation.nonce] == nil,
            VaultFillChecks.attestation(
                attestation, request: request, record: p.record, sentAtNanoseconds: sentAt,
                receivedAtNanoseconds: receivedAt) == nil,
            let digest = try? attestation.digest()
        else { return .refused(.attestationInvalid, nonce: nonce) }
        liveNonces[nonce]?.stage = .attested
        return .attested(attestation, digest: digest, nonce: nonce)
    }

    /// Retires `nonce` and tells the executor to forget it.
    private func cancel(_ nonce: Data, _ p: Prepared) async {
        retireNonce(nonce)
        _ = await transport.send(.cancel(executorID: p.record.executorID, nonce: nonce), to: p.host)
    }

    /// B6 and B7 on `attestation` for `entry`: the origins and the app; then the fields the agent named are fields the
    /// entry has (`entryUnavailable`, finding F9; an empty list names none), and every field to fill is one the entry
    /// has (a re-read entry may have lost one); then the §3.5 field checks.
    private func pageRefusal(
        _ p: Prepared, entry: VaultEntry, attestation: VaultAttestation, fields: [VaultFillField]
    ) -> VaultFillRefusal? {
        if let refusal = VaultFillChecks.origin(attestation, entry: entry, browsers: browsers) { return refusal }
        let provides = VaultFillChecks.provides(entry)
        if p.named != nil, fields.isEmpty { return .entryUnavailable }
        guard fields.allSatisfy({ provides.contains($0) }) else { return .entryUnavailable }
        return VaultFillChecks.fields(
            attestation, fields: fields, recentPasswordFill: recentPasswordFill(p.id, attestation: attestation))
    }

    /// B9: one `ApprovalRequest` through the port, which only waits for a person's decision. `.allow` allows and its
    /// `updatedInput` is ignored (the target and the fields are the broker's); `.allowAlways` is a single allow and
    /// records nothing; `.deny`, `.cancelRun` and a timeout refuse and count as denials. After
    /// `deniedApprovalsPerSession` denials for the session (or `deniedApprovalsPerDevice` for the requesting device, for
    /// a session with a denial of its own, or `deniedApprovalsDeviceCeiling` for the device, for every session) in
    /// the breaker window, no card is raised and the fill is refused `rateLimited` (finding F5). The card's title is
    /// `VaultFillChecks.approvalTitle` (finding F12). nil when allowed.
    private func approve(
        _ entry: VaultEntry, attestation: VaultAttestation, fields: [VaultFillField], _ p: Prepared,
        _ attempt: Attempt
    ) async -> VaultFillRefusal? {
        let session = attempt.session
        var asked = attempt
        asked.note(entry)
        guard let approvals else { return .approvalDenied }
        if deniedTooOften(session) {
            log("vault: approval not asked entry \(asked.entryShort) session \(Self.short(session.sessionID)) after denials")
            return .rateLimited
        }
        let request = ApprovalRequest(
            id: ApprovalID.generate(), sessionID: SessionID(rawValue: session.sessionID), toolCallID: nil,
            toolName: Self.approvalToolName,
            input: JSONValue.object([
                "workspaceID": JSONValue.string(p.target.workspaceID),
                "fields": JSONValue.array(fields.map { JSONValue.string($0.rawValue) }),
            ]),
            title: VaultFillChecks.approvalTitle(
                label: entry.label, attestation: attestation, workspaceID: p.target.workspaceID),
            risk: .network, suggested: nil, createdAt: Self.date(nowMilliseconds()))
        log("vault: approval requested entry \(asked.entryShort) session \(Self.short(session.sessionID))")
        // The card IS raised: its request is always written, never limited by the audit window (a `fillApproved` or
        // `fillDenied` after it would otherwise stand on the feed with no request before it). What limits cards is the
        // denial cap above.
        _ = await audit(draft(.fillApprovalRequested, asked))
        let decision = await Self.awaitDecision(approvals, request, timeout: approvalTimeout, sleep: approvalSleep)
        switch decision {
        case .some(.allow), .some(.allowAlways):
            log("vault: approval granted entry \(asked.entryShort) session \(Self.short(session.sessionID))")
            _ = await audit(draft(.fillApproved, asked))
            return nil
        case .some(.deny), .some(.cancelRun):
            // Table B says `.cancelRun` also cancels the run, as host tools do. The broker cannot: it holds no handle on
            // the run (the host's tool layer and the session's approval broker do, and they saw the same decision), so
            // here it is a denial, refused `approvalDenied` as table B gives for it.
            recordDenial(session)
            log("vault: approval denied entry \(asked.entryShort) session \(Self.short(session.sessionID))")
            if await admitsAuditEvent(.denied, session: session) {
                _ = await audit(draft(.fillDenied, asked))
            }
            return .approvalDenied
        case .none:
            recordDenial(session)
            log("vault: approval timedOut entry \(asked.entryShort) session \(Self.short(session.sessionID))")
            if await admitsAuditEvent(.denied, session: session) {
                _ = await audit(draft(.fillDenied, asked, reason: "timedOut"))
            }
            return .approvalDenied
        }
    }

    /// The attestation a fill is sealed to, with the digest the AAD binds and the nonce that names it.
    private struct Look {
        var attestation: VaultAttestation
        var digest: Data
        var nonce: Data
    }

    /// What a successful `recheck` proves, and everything `release` seals from: the attestation (with its digest and
    /// nonce) the check ran against, the fields it checked, and the entry it read again. Only `recheck` makes one, and
    /// `release` takes nothing else to seal, so no fill is sealed to an attestation, or from an entry, that the last
    /// check did not see.
    private struct Checked {
        let entry: VaultEntry
        let look: Look
        let fields: [VaultFillField]
    }

    /// The check directly before sealing, the last thing before a secret is sealed: the session has not ended since the
    /// fill began (F3), `effectiveEntry` read, and B0 to B4 and B6 to B8 re-run on it against `look`, the attestation
    /// the fill will be sealed to (B5 is not re-run here: an attestation's age is judged when it arrives, D3's second
    /// look takes a new one after a slow approval and this check then runs on that one, and the executor re-attests
    /// itself before it sets). So an ended session, a breaker trip, a revoked executor, a "Disable now", a deletion, a
    /// binding removed, or a narrowed `grant.devices`, `grant.executors` or `minTier` that arrived meanwhile,
    /// including during the second look, refuses with that check's code (an ended session: `entryUnavailable`, as a
    /// handle of a released lease does).
    ///
    /// The order of its suspensions is the rule: `expireSuspensions`, the index, the entry, the lease renewal, the
    /// executor's admission (itself the host's facts, the Mac trust and the registry), and, LAST, the entry read once
    /// more. The entry the rows were checked against may have changed during any of the waits in between (a "Disable
    /// now", a narrowed grant, a rotation delivered meanwhile), so the entry sealed from is the one read after the last
    /// wait and it must equal the one the rows saw (`VaultEntry` is `Equatable`: the whole value, its signed order
    /// and every member). If it does not, the fill is refused `entryUnavailable` and the caller cancels the nonce and
    /// counts no misfill: there is no retry here, the agent may call again. The vault switch, the breaker and the
    /// session's end are not read by it again: `release` does that synchronously, with no suspension before the send.
    /// The outcome of `recheck`: the `Checked`, or the first refusal. Not a `Result`, because `VaultFillRefusal` (P4's
    /// frozen declaration) is a reason code, not an `Error`.
    private enum Recheck {
        case success(Checked)
        case failure(VaultFillRefusal)
    }

    private func recheck(_ p: Prepared, look: Look, fields: [VaultFillField]) async -> Recheck {
        let session = p.session
        let attestation = look.attestation
        await expireSuspensions()
        // F3: the session ended while the person decided.
        if sessionHasEnded(p) { return .failure(.entryUnavailable) }
        // B0
        if let refusal = sessionRefusal(session, entry: p.id) { return .failure(refusal) }
        // B1
        let ids = await replicator.entryIndex().map(\.id)
        guard handles.entryID(of: p.handle, leaseToken: session.leaseToken, among: ids) == p.id,
            let entry = await replicator.effectiveEntry(p.id)
        else { return .failure(.entryUnavailable) }
        // B2, B3
        let lease = VaultEffectivePolicy.effectiveLease(entry, renewal: await leaseRenewal(p.id))
        if let refusal = grantRefusal(grant: entry.grant, limits: entry.limits, lease: lease, session: session) {
            return .failure(refusal)
        }
        // B4
        if let refusal = VaultFillChecks.workspace(p.target, session: session) { return .failure(refusal) }
        guard await admitted([p.record], host: p.host, grant: entry.grant) != nil else {
            return .failure(.executorNotAllowed)
        }
        // The awaits above may have let the session end.
        if sessionHasEnded(p) { return .failure(.entryUnavailable) }
        // B6, B7
        if let refusal = pageRefusal(p, entry: entry, attestation: attestation, fields: fields) {
            return .failure(refusal)
        }
        // B8
        if let refusal = limitsRefusal(entry, lease: lease, record: p.record, reservation: p.reservation, session: session) {
            return .failure(refusal)
        }
        // The entry again, after the last wait above (the lease renewal and the admission): a change that landed in the
        // replicator during those waits is seen here, so the entry sealed from is the one read last and it is the one
        // every row checked. THIS IS THE LAST `await` BEFORE `Checked` IS BUILT: nothing that suspends may be added
        // after it (a suspension after it would reopen the window it closes).
        guard let latest = await replicator.effectiveEntry(p.id), latest == entry else {
            return .failure(.entryUnavailable)
        }
        return .success(Checked(entry: latest, look: look, fields: fields))
    }

    /// B10: seal the requested fields to the executor's sealing key with the AAD of §3.4 (which binds this request's
    /// fields and submit flag too), zero the plaintext, count the fill, send it, and verify the signed receipt under the
    /// executor's signing key. From the send on, every outcome is audited at once, a refusal with `stage:released` (F1).
    ///
    /// It takes only what `recheck` returned (`Checked`): the entry, the attestation with its digest and nonce, and the
    /// fields are all read from it, so what is sealed is what the last check saw. Nothing in it suspends before the
    /// send (the sealing is synchronous), so the checks below are the last to observe the outside world.
    private func release(_ p: Prepared, _ checked: Checked, attempt: Attempt) async -> VaultFillOutcome {
        let entry = checked.entry
        let attestation = checked.look.attestation
        let digest = checked.look.digest
        let nonce = checked.look.nonce
        let fields = checked.fields
        var attempt = attempt
        attempt.note(entry)
        let session = attempt.session
        // F3 and B0 once more, directly after `recheck` returned: the breaker may have tripped, or the session ended,
        // during its last suspension. No suspension follows before the send.
        if sessionHasEnded(p) {
            await cancel(nonce, p)
            return await refuse(.entryUnavailable, attempt, countsMisfill: false)
        }
        if let refusal = sessionRefusal(session, entry: p.id) {
            await cancel(nonce, p)
            return await refuse(refusal, attempt, countsMisfill: false)
        }
        let now = nowMilliseconds()
        var payload = VaultFillPayload()
        if fields.contains(.username) { payload.username = entry.username }
        if fields.contains(.password) { payload.password = entry.secret.value }
        if fields.contains(.totp) {
            guard let totp = entry.totp, let code = VaultTOTPGenerator.code(totp, atMilliseconds: now) else {
                await cancel(nonce, p)
                return await refuse(.entryUnavailable, attempt)
            }
            payload.totpCode = code
        }
        let submit = p.submit ?? fields.contains(.password)
        let aad = VaultFillRequest.additionalData(
            nonce: nonce, attestationDigest: digest, entryID: p.id, version: entry.version, fields: fields,
            submit: submit)
        let box: SealedCredentialBox
        do {
            var plaintext = try VaultFillPayloadCoding.plaintext(of: payload)
            payload = VaultFillPayload()
            defer { plaintext.resetBytes(in: 0..<plaintext.count) }
            box = try SealedCredentialBox.seal(plaintext, to: p.record.sealingKey, additionalData: aad)
        } catch {
            payload = VaultFillPayload()
            await cancel(nonce, p)
            return await refuse(.executorFailed, attempt)
        }
        let request = VaultFillRequest(
            executorID: p.record.executorID, nonce: nonce, attestationDigest: digest,
            entryID: p.id.uuidString.lowercased(), entryVersion: entry.version, fields: fields, box: box,
            submit: submit)

        liveNonces[nonce]?.stage = .filling
        ledger.recordRelease(p.reservation, atMilliseconds: now)
        let answer = await transport.send(.fill(request), to: p.host)
        retireNonce(nonce)

        // The secret has left this device: every refusal from here is `.released`, written at once (F1). With no answer
        // at all it POSSIBLY has (the executor may have set the value and the receipt been lost): the same event and
        // field, `possiblyReleased` for the log wording.
        guard let answer else { return await refuse(.executorFailed, attempt, stage: .possiblyReleased) }
        guard case .receipt(let receipt) = answer,
            receipt.verify(executorSigningKey: p.record.signingKey),
            receipt.executorID == p.record.executorID, receipt.nonce == nonce
        else { return await refuse(.executorFailed, attempt, stage: .released) }

        guard receipt.outcome == "filled" else {
            if let code = VaultFillRefusal(rawValue: receipt.outcome), Self.receiptRefusals.contains(code) {
                return await refuse(code, attempt, stage: .released)
            }
            return await refuse(.executorFailed, attempt, stage: .released)
        }
        var filled: [VaultFillField] = []
        for field in receipt.filled where !filled.contains(field) { filled.append(field) }
        guard !filled.isEmpty, filled.allSatisfy({ fields.contains($0) }) else {
            return await refuse(.executorFailed, attempt, stage: .released)
        }

        var siteOrigin: String?
        if let page = attestation.page, let top = VaultFillChecks.parseOrigin(page.topOrigin) {
            siteOrigin = VaultFillChecks.normalizedOrigin(top)
        }
        if filled.contains(.password) {
            var recent = (passwordFills[p.id] ?? []).filter {
                $0.atMilliseconds > now - VaultFillChecks.totpAfterPasswordMilliseconds
            }
            recent.append(PasswordFill(origin: siteOrigin, windowID: attestation.element.windowID, atMilliseconds: now))
            passwordFills[p.id] = recent
        }
        let mode = Self.knownModes.contains(receipt.fillMode) ? receipt.fillMode.rawValue : "other"
        log(
            "vault: filled entry \(attempt.entryShort) session \(Self.short(session.sessionID)) executor "
                + "\(Self.short(p.record.executorID)) fields \(filled.map(\.rawValue).joined(separator: ",")) mode \(mode)")
        var fieldsValues = [VaultFillAuditFields.executor(p.record.executorID)]
        if let siteOrigin { fieldsValues.append(VaultFillAuditFields.site(origin: siteOrigin, entryID: p.id)) }
        fieldsValues += filled.map { VaultFillAuditFields.filled($0) }
        let seq = await audit(
            VaultAuditDraft(
                kind: .filled, entryID: p.id, entryVersion: entry.version, label: entry.label,
                fields: fieldsValues, requesterDeviceID: session.requesterDeviceID,
                executorHostDeviceID: p.host, sessionID: session.sessionID))
        if seq == nil { logAuditNotWritten(.filled, attempt, possibly: false) }
        return .filled(fields: filled, auditSeq: seq)
    }

    // MARK: - Checks shared by fill, recheck, list and handoff

    /// B0: off, a suspended session or a suspended requesting device (and, with an entry, a suspended entry). An entry
    /// or device trip 30 minutes old is not a suspension.
    private func sessionRefusal(_ session: VaultSessionContext, entry: UUID?) -> VaultFillRefusal? {
        guard enabled else { return .vaultDisabled }
        if breaker.suspension(
            session: session.sessionID, device: session.requesterDeviceID, entry: entry,
            atNanoseconds: monotonicNanoseconds()) != nil
        {
            return .vaultSuspended
        }
        return nil
    }

    /// F3: whether the fill's session has ended since the fill began.
    private func sessionHasEnded(_ p: Prepared) -> Bool {
        (sessionEnds[p.session.sessionID] ?? 0) != p.sessionGeneration
    }

    /// A fill returned: when it was the last of its session in flight, the session's remembered ends are dropped.
    private func finishFill(_ sessionID: String) {
        let remaining = (fillsInFlight[sessionID] ?? 1) - 1
        if remaining > 0 {
            fillsInFlight[sessionID] = remaining
        } else {
            fillsInFlight[sessionID] = nil
            sessionEnds[sessionID] = nil
        }
    }

    /// B1: the handle under this lease names an entry with an effective record.
    private func resolve(_ handle: String, session: VaultSessionContext) async -> (UUID, VaultEntry)? {
        let ids = await replicator.entryIndex().map(\.id)
        guard let id = handles.entryID(of: handle, leaseToken: session.leaseToken, among: ids),
            let entry = await replicator.effectiveEntry(id)
        else { return nil }
        return (id, entry)
    }

    /// B2 and B3: `VaultGrantEvaluator.evaluate` steps 1 to 4. The executor is not known yet, so the evaluator's later
    /// steps are ignored here (B4 and B8 run them).
    private func grantRefusal(
        grant: VaultGrant, limits: VaultLimits, lease: VaultGrantLease?, session: VaultSessionContext
    ) -> VaultFillRefusal? {
        let context = VaultFillContext(
            now: Self.date(nowMilliseconds()), brokerDeviceID: selfDeviceID,
            executor: VaultExecutorIdentity(id: "", executorClass: "", tier: .C, hostDeviceID: ""),
            product: session.product)
        guard case .refuse(let code) = VaultGrantEvaluator.evaluate(
            grant: grant, limits: limits, grantLease: lease, context: context)
        else { return nil }
        switch code {
        case .grantDisabled, .grantHardExpired, .grantLeaseExpired, .productNotAllowed:
            return VaultFillRefusal(code)
        case .executorNotAllowed, .outsideWindow, .rateLimited, .busy:
            return nil
        }
    }

    /// B8: the evaluator in full with the executor and the ledger's counts (steps 1 to 5 passed already and give the
    /// same answer; 6 to 8 are B8's codes).
    private func limitsRefusal(
        _ entry: VaultEntry, lease: VaultGrantLease?, record: VaultExecutorRecord,
        reservation: VaultUsageLedger.Reservation, session: VaultSessionContext
    ) -> VaultFillRefusal? {
        let now = nowMilliseconds()
        let context = VaultFillContext(
            now: Self.date(now), brokerDeviceID: selfDeviceID,
            executor: VaultExecutorIdentity(
                id: record.executorID, executorClass: record.executorClass,
                tier: VaultGrant.Tier(rawValue: record.tier) ?? .C, hostDeviceID: record.hostDeviceID),
            product: session.product, usage: ledger.snapshot(for: reservation, atMilliseconds: now))
        guard case .refuse(let code) = VaultGrantEvaluator.evaluate(
            grant: entry.grant, limits: entry.limits, grantLease: lease, context: context)
        else { return nil }
        return VaultFillRefusal(code)
    }

    /// B4's executor half: the first record (strongest tier, then executor ID) that table X and the grant admit.
    private func admitted(
        _ records: [VaultExecutorRecord], host: String, grant: VaultGrant
    ) async -> VaultExecutorRecord? {
        let facts = await hostFacts(host)
        let trusted = await macTrust(host)
        let ordered = records.sorted {
            let a = VaultGrant.Tier(rawValue: $0.tier) ?? .C
            let b = VaultGrant.Tier(rawValue: $1.tier) ?? .C
            return a != b ? a < b : $0.executorID < $1.executorID
        }
        for record in ordered where record.hostDeviceID == host {
            if await registry.admits(
                record, hostFacts: facts, hostTrustedMac: trusted, allowsFake: allowsFakeExecutor, grant: grant) == nil
            {
                return record
            }
        }
        return nil
    }

    /// Whether the list would offer `metadata` as fillable: B0, the entry's suspension, B2 and B3.
    private func listRefusal(_ metadata: VaultEntryMetadata, session: VaultSessionContext) async -> VaultFillRefusal? {
        if let refusal = sessionRefusal(session, entry: metadata.id) { return refusal }
        let renewal = await leaseRenewal(metadata.id)
        let lease = VaultEffectivePolicy.effectiveLease(VaultEntry(blankedFrom: metadata), renewal: renewal)
        return grantRefusal(grant: metadata.grant, limits: metadata.limits, lease: lease, session: session)
    }

    /// D2: the hosts the session's workspaces resolve to now (the host resolver; no executor is contacted).
    private func workspaceHosts(_ session: VaultSessionContext) async -> Set<String> {
        var hosts: Set<String> = []
        for workspaceID in session.workspaceIDs.sorted() {
            if let host = await transport.hostFor(workspaceID: workspaceID) { hosts.insert(host) }
        }
        return hosts
    }

    /// D2: the grant's product rule (evaluator step 4) for the session's product.
    private static func productMayUse(_ grant: VaultGrant, session: VaultSessionContext) -> Bool {
        guard let products = grant.products else { return true }
        guard let product = session.product else { return false }
        return products.contains(product)
    }

    /// D2: the grant's device rule (evaluator step 5, its device half) for the hosts the session's workspaces resolve
    /// to; true when none resolves (B4 then judges it at the fill).
    private static func devicesMayServe(_ grant: VaultGrant, hosts: Set<String>) -> Bool {
        hosts.isEmpty || hosts.contains { grant.devices.contains($0) }
    }

    /// §3.5 "TOTP": a password of this entry was filled on the same origin and window in the last 5 minutes.
    private func recentPasswordFill(_ id: UUID, attestation: VaultAttestation) -> Bool {
        let now = nowMilliseconds()
        var origin: String?
        if let page = attestation.page, let top = VaultFillChecks.parseOrigin(page.topOrigin) {
            origin = VaultFillChecks.normalizedOrigin(top)
        }
        return (passwordFills[id] ?? []).contains {
            $0.atMilliseconds > now - VaultFillChecks.totpAfterPasswordMilliseconds && $0.origin == origin
                && $0.windowID == attestation.element.windowID
        }
    }

    // MARK: - Refusals, the breaker and the audit window

    /// Where in table B a refusal happened, for its audit event: before the entry is known (B0, B1's unknown handle: its
    /// own allowance), after it (the session's refusal allowance), or after the secret was sent (written at once, with
    /// `stage:released`). `possiblyReleased` is the same stage for a send that returned nothing (the view dropped, the
    /// fill timeout passed): the executor may or may not have set the value, so `released` there means "possibly
    /// released", and the event and its field are the same.
    private enum RefusalStage {
        case beforeEntry, checked, released, possiblyReleased

        var isReleased: Bool { self == .released || self == .possiblyReleased }
    }

    /// Logs L3-6; counts a misfill under the breaker's keys (the session's only for `workspaceNotAllowed`; none when
    /// `countsMisfill` is false, as at the check before sealing); audits `fillRefused` (limited per session and device,
    /// except after the release) and each trip (`breakerTripped`, never limited).
    private func refuse(
        _ code: VaultFillRefusal, _ attempt: Attempt, stage: RefusalStage = .checked, countsMisfill: Bool = true
    ) async -> VaultFillOutcome {
        let session = attempt.session
        var line = "vault: refused entry \(attempt.entryShort) session \(Self.short(session.sessionID)) reason \(code.rawValue)"
        if let record = attempt.record { line += " executor \(Self.short(record.executorID))" }
        if stage.isReleased { line += stage == .possiblyReleased ? " possibly released" : " released" }
        log(line)
        var trips: [VaultBreaker.Trip] = []
        if countsMisfill, code.isMisfill {
            trips = breaker.recordMisfill(
                session: session.sessionID, entry: attempt.entryID, device: session.requesterDeviceID,
                atMilliseconds: nowMilliseconds(), atNanoseconds: monotonicNanoseconds(),
                sessionOnly: !VaultBreaker.countsAcrossSessions(code))
        }
        var seq: UInt64?
        switch stage {
        case .released, .possiblyReleased:
            seq = await audit(draft(.fillRefused, attempt, reason: code.rawValue, extraFields: [Self.releasedStageField]))
            if seq == nil { logAuditNotWritten(.fillRefused, attempt, possibly: stage == .possiblyReleased) }
        case .beforeEntry:
            if await admitsAuditEvent(.unresolved, session: session) {
                seq = await audit(draft(.fillRefused, attempt, reason: code.rawValue))
            }
        case .checked:
            if await admitsAuditEvent(.refused, session: session) {
                seq = await audit(draft(.fillRefused, attempt, reason: code.rawValue))
            }
        }
        for trip in trips {
            log("vault: breaker tripped \(trip.key.name) \(trip.key.shortID) after \(trip.count) misfills")
            _ = await audit(
                VaultAuditDraft(
                    kind: .breakerTripped, entryID: attempt.entryID, entryVersion: attempt.entryVersion,
                    reason: String(trip.count), fields: [VaultFillAuditFields.breakerKey(trip.key.name)],
                    requesterDeviceID: session.requesterDeviceID, sessionID: session.sessionID))
        }
        return .refused(code, auditSeq: seq)
    }

    /// After the send, the audit event is the only record that a secret left this device. When its write returns no seq
    /// (the writer failed, or the task was cancelled) this one line is what remains: the kind, the IDs and the stage,
    /// nothing of the content. `possibly` is a send that returned nothing: the secret possibly released.
    private func logAuditNotWritten(_ kind: VaultAuditKind, _ attempt: Attempt, possibly: Bool) {
        log(
            "vault: audit not written entry \(attempt.entryShort) session \(Self.short(attempt.session.sessionID)) kind "
                + "\(kind.rawValue) \(possibly ? "possibly released" : "released")")
    }

    private func resume(_ key: VaultBreaker.Key) async {
        let count = breaker.count(key, atMilliseconds: nowMilliseconds())
        guard breaker.resume(key) else { return }
        log("vault: breaker resumed \(key.name) \(key.shortID)")
        _ = await audit(resumedDraft(key, reason: String(count)))
    }

    /// Owner decision D1: entry and device trips lift by themselves 30 minutes after they tripped (on the monotonic
    /// clock, so the wall clock cannot lengthen or cut it), each with a `breakerResumed` event whose reason is
    /// `expired` (its time is the wall clock's, as every event's). Run before every read of a suspension.
    private func expireSuspensions() async {
        for key in breaker.expire(atNanoseconds: monotonicNanoseconds()) {
            log("vault: breaker resumed \(key.name) \(key.shortID) expired")
            _ = await audit(resumedDraft(key, reason: "expired"))
        }
    }

    private func resumedDraft(_ key: VaultBreaker.Key, reason: String) -> VaultAuditDraft {
        var entryID: UUID?
        var sessionID: String?
        var deviceID: String?
        switch key {
        case .session(let id): sessionID = id
        case .entry(let id): entryID = id
        case .device(let id): deviceID = id
        }
        return VaultAuditDraft(
            kind: .breakerResumed, entryID: entryID, reason: reason,
            fields: [VaultFillAuditFields.breakerKey(key.name)], requesterDeviceID: deviceID, sessionID: sessionID)
    }

    /// Finding F5: whether no card is raised for the session: it has had `deniedApprovalsPerSession` denials in the
    /// breaker window, or the requesting device has had `deniedApprovalsPerDevice` AND the session itself at least one,
    /// or the requesting device has had `deniedApprovalsDeviceCeiling` (whatever the session itself has had). Below
    /// the ceiling a session with none of its own is still asked, so two sessions cannot switch the cards off for the
    /// rest of the device (every session of a host is the same requesting device); at the ceiling nobody is asked, so
    /// fresh sessions cannot each bring two more cards without end.
    private func deniedTooOften(_ session: VaultSessionContext) -> Bool {
        denials.blocks(
            session: session.sessionID, device: session.requesterDeviceID, atMilliseconds: nowMilliseconds())
    }

    private func recordDenial(_ session: VaultSessionContext) {
        denials.record(session: session.sessionID, device: session.requesterDeviceID, atMilliseconds: nowMilliseconds())
    }

    /// The limited event kinds of §6.2.6 and finding F5, each with its per-session allowance per breaker window; the
    /// device's is `deviceWindowMultiple` times it. `fillApprovalRequested` is not one: the event of a card that is
    /// raised is never suppressed.
    private enum AuditBucket: Hashable, CaseIterable {
        case refused, unresolved, requested, denied

        var sessionAllowance: Int {
            switch self {
            case .refused: VaultBroker.refusalEventsPerWindow
            case .unresolved: VaultBroker.unresolvedEventsPerWindow
            case .requested: VaultBroker.requestedEventsPerWindow
            case .denied: VaultBroker.approvalEventsPerWindow
            }
        }

        var deviceAllowance: Int { sessionAllowance * VaultBroker.deviceWindowMultiple }
    }

    /// The windows of §6.2.6 and finding F5: per session and per requesting device, at most each bucket's allowance in
    /// a breaker window. An event over either allowance is counted in the session's window; when that window has passed
    /// (seen at the session's next limited event, or when it ends) one `fillRefused` summary with reason `rateLimited`
    /// and `fields` `suppressed=<n>` plus `<kind>=<n>` per kind is written. Every other kind, and every event after the
    /// release, is always written.
    private func admitsAuditEvent(_ bucket: AuditBucket, session: VaultSessionContext) async -> Bool {
        let sessionID = session.sessionID
        let deviceID = session.requesterDeviceID
        if let window = auditWindows[sessionID],
            nowMilliseconds() - window.startMilliseconds >= VaultBreaker.windowMilliseconds
        {
            auditWindows[sessionID] = nil
            await writeSummary(of: window, session: sessionID)
        }
        let now = nowMilliseconds()
        if let window = deviceAuditWindows[deviceID], now - window.startMilliseconds >= VaultBreaker.windowMilliseconds {
            deviceAuditWindows[deviceID] = nil
        }
        var sessionWindow = auditWindows[sessionID] ?? AuditWindow(startMilliseconds: now)
        var deviceWindow = deviceAuditWindows[deviceID] ?? AuditWindow(startMilliseconds: now)
        let admitted = sessionWindow.admitted[bucket, default: 0] < bucket.sessionAllowance
            && deviceWindow.admitted[bucket, default: 0] < bucket.deviceAllowance
        if admitted {
            sessionWindow.admitted[bucket, default: 0] += 1
            deviceWindow.admitted[bucket, default: 0] += 1
        } else {
            sessionWindow.suppressed[bucket, default: 0] += 1
        }
        auditWindows[sessionID] = sessionWindow
        deviceAuditWindows[deviceID] = deviceWindow
        return admitted
    }

    /// Writes this session's open window's summary, if anything was suppressed in it, and closes the window.
    private func flushAuditWindow(_ sessionID: String, force: Bool) async {
        guard force, let window = auditWindows[sessionID] else { return }
        auditWindows[sessionID] = nil
        await writeSummary(of: window, session: sessionID)
    }

    private func writeSummary(of window: AuditWindow, session sessionID: String) async {
        let total = window.suppressed.values.reduce(0, +)
        guard total > 0 else { return }
        let refused = window.suppressed[.refused, default: 0] + window.suppressed[.unresolved, default: 0]
        var fields = ["suppressed=\(total)"]
        if refused > 0 { fields.append("fillRefused=\(refused)") }
        if let n = window.suppressed[.requested], n > 0 { fields.append("fillRequested=\(n)") }
        if let n = window.suppressed[.denied], n > 0 { fields.append("fillDenied=\(n)") }
        log("vault: refused entry - session \(Self.short(sessionID)) reason rateLimited suppressed \(total)")
        _ = await audit(
            VaultAuditDraft(
                kind: .fillRefused, reason: VaultFillRefusal.rateLimited.rawValue, fields: fields,
                requesterDeviceID: selfDeviceID, sessionID: sessionID))
    }

    /// A fill event's draft: the entry, the version, the devices, the session and, when an executor was chosen,
    /// `executor:<id>`, then `extraFields`.
    private func draft(
        _ kind: VaultAuditKind, _ attempt: Attempt, reason: String? = nil, extraFields: [String] = []
    ) -> VaultAuditDraft {
        let fields = (attempt.record.map { [VaultFillAuditFields.executor($0.executorID)] } ?? []) + extraFields
        return VaultAuditDraft(
            kind: kind, entryID: attempt.entryID, entryVersion: attempt.entryVersion, label: attempt.label,
            reason: reason, fields: fields.isEmpty ? nil : fields,
            requesterDeviceID: attempt.session.requesterDeviceID, executorHostDeviceID: attempt.host,
            sessionID: attempt.session.sessionID)
    }

    // MARK: - Nonces

    /// A used nonce is remembered for `usedNonceMemoryNanoseconds`, then forgotten. A live one stays while its fill is
    /// in progress (an approval may take longer than 30 s); the session ending forgets it.
    private func retireNonce(_ nonce: Data) {
        liveNonces[nonce] = nil
        usedNonces[nonce] = monotonicNanoseconds()
    }

    private func forgetExpiredNonces() {
        let now = monotonicNanoseconds()
        usedNonces = usedNonces.filter { now < $0.value || now - $0.value <= Self.usedNonceMemoryNanoseconds }
    }

    private static func randomNonce() -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<VaultFillLimits.nonceByteCount).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    // MARK: - Helpers

    private static let knownModes: Set<VaultFillMode> = [.axSet, .typePid, .typeUinput, .dom]

    private static func short(_ id: String) -> String { String(id.prefix(8)) }

    private static func date(_ milliseconds: Int64) -> Date {
        Date(timeIntervalSince1970: Double(milliseconds) / 1000)
    }

    /// The port's decision, or nil when none came before `sleep(timeout)` returned. The port's task is cancelled on a
    /// timeout, and the timer's when the decision comes; the broker does not wait for either to finish.
    private static func awaitDecision(
        _ port: @escaping VaultApprovalPort, _ request: ApprovalRequest, timeout: Duration,
        sleep: @escaping @Sendable (Duration) async -> Void
    ) async -> Decision? {
        let answer = VaultFirstAnswer<Decision?>()
        return await withCheckedContinuation { continuation in
            answer.install(continuation)
            let asking = Task { answer.resume(await port(request)) }
            let timer = Task {
                await sleep(timeout)
                answer.resume(nil)
            }
            answer.onFinish {
                asking.cancel()
                timer.cancel()
            }
        }
    }

    // MARK: - Private types

    private struct LiveNonce {
        enum Stage { case attesting, attested, filling }
        var sessionID: String
        var executorID: String
        var stage: Stage
    }

    private struct AuditWindow {
        var startMilliseconds: Int64
        var admitted: [AuditBucket: Int] = [:]
        var suppressed: [AuditBucket: Int] = [:]
    }

    private struct PasswordFill {
        var origin: String?
        var windowID: UInt32?
        var atMilliseconds: Int64
    }

    /// What a refusal's log line and audit draft name.
    private struct Attempt {
        var session: VaultSessionContext
        var entryID: UUID?
        var entryVersion: UInt64?
        var label: String?
        var record: VaultExecutorRecord?
        var host: String?

        init(session: VaultSessionContext) { self.session = session }

        mutating func note(_ entry: VaultEntry) {
            entryID = entry.id
            entryVersion = entry.version
            label = entry.label
        }

        var entryShort: String { entryID.map { String($0.uuidString.lowercased().prefix(8)) } ?? "-" }
    }

    /// Everything fixed at B4 for one fill.
    private struct Prepared {
        var handle: String
        var id: UUID
        var entry: VaultEntry
        var provides: Set<VaultFillField>
        var named: [VaultFillField]?
        var target: VaultFillTarget
        var submit: Bool?
        var host: String
        var record: VaultExecutorRecord
        var reservation: VaultUsageLedger.Reservation
        var session: VaultSessionContext
        /// `sessionEnds` for this session when the fill began (F3).
        var sessionGeneration: UInt64
    }
}

extension VaultBroker: CustomStringConvertible, CustomReflectable {
    /// No state: neither handles, nonces nor anything an entry holds.
    package nonisolated var description: String { "VaultBroker(redacted)" }
    /// No children: `dump` and a `Mirror` reach none of the broker's state.
    package nonisolated var customMirror: Mirror { Mirror(self, children: [], displayStyle: .class) }
}

/// The first of several answers wins; the others are dropped. A lock, never held across a suspension.
private final class VaultFirstAnswer<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?
    private var answered = false
    private var cleanup: (@Sendable () -> Void)?

    func install(_ continuation: CheckedContinuation<Value, Never>) {
        lock.withLock { self.continuation = continuation }
    }

    /// Runs `action` once an answer has come (at once if it already has).
    func onFinish(_ action: @escaping @Sendable () -> Void) {
        let runNow: Bool = lock.withLock {
            if answered { return true }
            cleanup = action
            return false
        }
        if runNow { action() }
    }

    func resume(_ value: Value) {
        let taken: (CheckedContinuation<Value, Never>?, (@Sendable () -> Void)?) = lock.withLock {
            guard !answered else { return (nil, nil) }
            answered = true
            let pair = (continuation, cleanup)
            continuation = nil
            cleanup = nil
            return pair
        }
        taken.0?.resume(returning: value)
        taken.1?()
    }
}
