import Foundation

/// Client → Host messages (SYNC_PROTOCOL §5.1). The phone subscribes, approves, and — at
/// `control` scope — drives the same actions the Mac can (start chats, manage to-dos, manage
/// and integrate sessions).
public enum ClientMsg: Sendable, Equatable {
    case hello(Hello)
    case listSessions
    case listDashboard                        // request Home/Projects/To-Dos state
    case subscribe(Subscribe)
    case unsubscribe(SessionID)
    case approvalRespond(ApprovalID, Decision)
    case sendInput(SessionID, AgentInput)     // scope ≥ approve
    case interrupt(SessionID, reason: String? = nil) // scope ≥ control
    case skipToolCall(SessionID, toolCallID: String)
    case revert(SessionID, toSeq: UInt64)
    case stopBackgroundWatches(SessionID)
    case releaseLocks(SessionID)
    case ping
    // Control scope:
    /// **Mesh dispatch**: place a chat on this host on another device's behalf, correlated by
    /// `StartChatRequest.requestID` and answered with `HostMsg.chatStarted`. Subject to the
    /// receiving host's "Accept Hydrangea-dispatched chats" gate.
    ///
    /// On a v1 connection this verb *also* carries the phone's remote-control "start a chat here"
    /// — distinguished only by a nil `requestID`, which is the ambiguity §7.2(b) resolves. On a v2
    /// connection `requestID` is **required** and this verb means dispatch and nothing else;
    /// remote-control start has its own verb, `startChatDirect`.
    case startChat(StartChatRequest)
    /// **Remote control**: "start a chat here", the phone's/peer-Mac's own composer action — a
    /// different feature from dispatch with a different delegate, no dispatch-accept gate, and a
    /// rendered outcome. Answered with `HostMsg.chatStarted` correlated by
    /// `StartChatRequest.requestID` (required for this verb), where the v1 shared-frame arm
    /// replied with nothing at all. Additive and capability-gated: send only when the host
    /// advertised `WireCapabilities.canStartChatDirect`; an older host throws on the unknown tag.
    case startChatDirect(StartChatRequest)
    case captureTodo(CaptureTodoRequest)
    case dispatchTodo(TodoID, ProjectID)
    case setTodoStatus(TodoID, TodoStatus)
    case deleteTodo(TodoID)
    case renameSession(SessionID, String)
    case setFavorite(SessionID, Bool)
    case setArchived(SessionID, Bool)
    /// Hand-mark a chat "Done" — flip its last turn's disposition to `.completed` so a chat stuck
    /// reading "Awaiting Input" drops out of "needs you" (the wire counterpart of the Mac sidebar's
    /// "Mark Done"). A no-op on the host unless the chat is idle at `.awaitingInput`, the only state
    /// the disposition refines. `.control` scope. Send only when the host advertised
    /// `WireCapabilities.canMarkSessionDone`; an older host throws on the unknown tag.
    case markSessionDone(SessionID)
    case deleteSession(SessionID)
    case integrate(SessionID, IntegrationMode)
    case discard(SessionID)
    // Control scope: change a session's model / reasoning / automation mid-stream (the same
    // affordances the Mac header exposes). `nil` model/effort resets to the host/app default.
    case setSessionModel(SessionID, String?)
    case setSessionEffort(SessionID, String?)
    /// Control scope: move an existing chat's Intelligence rail to a stop
    /// (`IntelligenceLevel.rawValue`), the wire counterpart of the Mac's in-session rail. The host
    /// re-routes *within the chat's fixed backend lane* and applies the resulting model + effort +
    /// routing note, so the phone never has to know the matrix — it just names the stop. Gated on
    /// `WireCapabilities.canRouteIntelligence`; an older host throws on the unknown tag.
    case setSessionIntelligence(SessionID, Int)
    /// Ask the host to resolve every rail stop for one context — a new-chat draft or an existing
    /// chat — with its own classifier and router (`WireIntelligencePreviewRequest`), answered by
    /// `HostMsg.intelligencePreview`. Read-only. Send only when the host advertised
    /// `WireCapabilities.canPreviewIntelligence`; an older host throws on the unknown tag.
    case previewIntelligence(WireIntelligencePreviewRequest)
    case setSessionAuto(SessionID, Bool)
    case setSessionAutoShip(SessionID, Bool)
    case setSessionShipBranch(SessionID, String?)
    /// Cancel one queued (not-yet-sent) follow-up by id — matches the Mac composer's per-message
    /// ✕. The `UUID` is the `QueuedMessage.id` from the session summary.
    case cancelQueuedMessage(SessionID, UUID)
    /// Resolve a live "host command looks hung" alert from a remote surface (the Mac's
    /// `AppStore.resolveProcessStall`, lifted to the wire): `kill == true` tears down that
    /// command's whole process tree, `false` dismisses the alert and lets it run on. `stallID` is
    /// the `ProcessStallNote.id` from the alert note. `.control` scope. Send only when the host
    /// advertised `WireCapabilities.canResolveProcessStall`; an older host throws on the unknown tag.
    case resolveProcessStall(SessionID, stallID: String, kill: Bool)
    /// Ask for the session's full worktree diff (`HostMsg.sessionDiff`) — the Mac Diff tab's
    /// patch, on demand. Read-only (scope ≥ view). Send only when
    /// `WireCapabilities.canFetchDiff`; an older host treats it as an undecodable frame.
    case fetchDiff(SessionID)
    /// Ask the host for its mesh peer list (`HostMsg.peerList`) — the other devices it knows,
    /// for the mesh device list and the transfer destination picker (mesh P4). Read-only. Send
    /// only when `WireCapabilities.canListPeers`; an older host rejects the unknown tag.
    case listPeers
    /// Refresh the addresses the host has on file for *this* device (mesh P4) — a mac peer
    /// whose LAN endpoint or tailnet IP changed mid-connection. The host updates the sender's
    /// own record only. Send only when `WireCapabilities.canUpdateAddresses`; an older host
    /// rejects the unknown tag.
    case addressUpdate(PeerAddresses)
    /// Push this device's mesh roster (live members + revocation tombstones) to the host it's
    /// talking to (mesh "join"). The host merges it, so a device that scanned a *different* member
    /// still learns everyone. Send only when the host advertised `WireCapabilities.canSyncRoster`;
    /// an older host rejects the unknown tag.
    case meshRoster(MeshRosterPush)

    // Session transfer (mesh P5) — the source acts as a client of the destination. All gated
    // on `WireCapabilities.canReceiveSessionTransfer` + `.control` scope + a mac peer.
    /// Open a transfer with the manifest; the destination replies `transferAccept`/`transferReject`.
    case transferOffer(TransferOffer)
    /// One ordered slice of a transfer item; the destination replies `transferChunkAck`.
    case transferChunk(TransferChunk)
    /// Phase-2 commit (idempotent): the source has durably tombstoned; activate the staged session.
    case transferCommit(String)
    /// The source is abandoning the transfer (user cancelled / error); discard any staged data.
    case transferCancel(String)
    /// Ask the *owner* of a session to move it to a third device — the "Transfer…" menu on a chat
    /// this device doesn't own (mesh P5 follow-up). The owner runs its own `moveSession`, so every
    /// transfer still originates at the machine holding the worktree; this only names the
    /// destination (`deviceID`, which may be the requester itself — "bring it here"). `.control`
    /// scope + a session-owning peer. Send only when the owner advertised
    /// `WireCapabilities.canTransferOnRequest`; an older host throws on the unknown tag.
    case requestSessionTransfer(SessionID, String)

    /// Ask a peer for a session's full transcript after a seq cursor (full-transcript mesh sync).
    /// The requester acts as a client of the holder; the holder answers with `transcriptChunk`
    /// batches then `transcriptFetchComplete`, or `transcriptUnavailable`. Read-only (scope ≥
    /// view). Send only when the holder advertised `WireCapabilities.canSyncTranscripts`; an
    /// older peer throws on the unknown tag.
    case fetchTranscript(TranscriptFetch)

    // Hydrangea shard replication (docs/HYDRANGEA_SHARDING.md §8.1) — a mirror acts as a client of a
    // holder. All four gated on `WireCapabilities.canServeHydrangea`; an older peer throws on the
    // unknown tag. Read-only (scope ≥ view): blobs are ciphertext, verifiable without the key.
    /// Ask a peer for its Hydrangea head state (`nil` project = all). Answered by `hydrangeaHeads`.
    case fetchHydrangeaHeads(HydrangeaHeadsFetch)
    /// Fetch manifest ciphertexts by id (≤ 64). Each id answers as `hydrangeaManifestData` or
    /// `hydrangeaManifestUnavailable`.
    case fetchHydrangeaManifests(HydrangeaBlobsFetch)
    /// Fetch shard ciphertexts by id (≤ 256). Served under the §8.3 ack window: at most
    /// `HydrangeaFormat.shardAckWindow` un-acked `hydrangeaShardData` frames in flight.
    case fetchHydrangeaShards(HydrangeaBlobsFetch)
    /// Window ack for received `hydrangeaShardData` frames — the server sends more as these arrive.
    case hydrangeaShardAck(HydrangeaShardAck)

    // Hydrangea lock verbs (HYDRANGEA_SHARDING §17.5) — a remote session's host acts as a client of
    // the domain's lock authority. Both gated on `WireCapabilities.canServeHydrangea`; an older
    // peer throws on the unknown tag. Mutating (scope ≥ control): they arbitrate edits.
    /// Acquire `paths` in a lock domain for a remote session. Answered by `hydrangeaLockDecision`
    /// (an interim `queued` may precede the final `granted`/`cancelled`).
    case hydrangeaLockAcquire(HydrangeaLockRequest)
    /// Release a remote session's locks (`paths == nil` = all). No reply; the ledger carries
    /// the released state to every member.
    case hydrangeaLockRelease(HydrangeaLockRequest)
    /// Try to take `paths` in a lock domain for ONE holder, without waiting: every path is decided
    /// on its own in one engine turn, and the reply names exactly which were granted and which were
    /// denied. Never parks, never queues. Sent only to a host whose Welcome set
    /// `WireCapabilities.canTryAcquireLocks` (an older host throws on the unknown tag). Answered by
    /// exactly one `hydrangeaLockTryDecision`. Same spelling in both dialects. Mutating (scope ≥ control).
    case hydrangeaLockTryAcquire(HydrangeaLockTryRequest)

    /// Register (or refresh) this device's Live Activity push token so the host can keep the
    /// lock-screen glance fresh over APNs while the phone is backgrounded and its socket is
    /// suspended (UX_IOS §5.3). Carries the per-activity update token (hex) and the activity's id.
    /// Read-only (scope ≥ view — it only enables the host to push the same aggregate the phone
    /// already shows). Send only when the host advertised `WireCapabilities.canPushLiveActivity`;
    /// an older host throws on the unknown tag.
    case registerLiveActivity(String, String)
    /// The phone's Live Activity ended (dismissed / all idle) — stop pushing to it. Carries the
    /// activity id. Same gating as `registerLiveActivity`.
    case endLiveActivity(String)
    /// Register (or refresh) this device's **push-to-start** token (iOS 17.2+) — the device-scoped
    /// token that lets the host *create* the Live Activity over APNs when a session starts while the
    /// app is closed/backgrounded, without the user first having to open it (UX_IOS §5.3). Distinct
    /// from `registerLiveActivity`'s per-activity update token: this one exists before any Activity
    /// does and survives app termination. Read-only (scope ≥ view) and same gating as
    /// `registerLiveActivity` — send only when the host advertised `WireCapabilities.canPushLiveActivity`.
    case registerPushToStartToken(String)
    /// Report whether this device's app is currently **foreground** (`true`) or backgrounded
    /// (`false`). The host uses it to pick the Live Activity path (UX_IOS §5.3): a foreground phone
    /// creates the glance itself over the socket, so the host defers; a backgrounded phone can't
    /// reliably start one — even while its socket lingers — so the host push-to-starts it instead.
    /// Sent on connect and on every foreground/background transition. Read-only (scope ≥ view). Send
    /// only when the host advertised `WireCapabilities.canReceiveForegroundState`; an older host
    /// throws on the unknown tag.
    case setForeground(Bool)

    /// Ask a connected Mac to open a pairing window and hand back its join code so the phone can
    /// display it — the "add a device to this mesh" button. The host answers with
    /// `HostMsg.pairingCode`. `.control` scope; send only when the host advertised
    /// `WireCapabilities.canMintPairingCode` (an older host throws on the unknown tag).
    case requestPairingCode
    /// Close the pairing window opened by `requestPairingCode` (the phone dismissed the sheet) so
    /// the one-time secret doesn't stay armed. Same gating as `requestPairingCode`.
    case cancelPairingCode
    /// Approve or deny a Mac trying to join, forwarded here as `HostMsg.macPairRequested` — so the
    /// phone that shared the join code can allow the join without walking to the Mac. `requestID`
    /// identifies the exact pending attempt; nil is accepted on the wire for compatibility but a
    /// current host fails it closed. First responder wins (the accepting Mac can still answer on
    /// its own screen). `.control` scope; send only when the host advertised
    /// `WireCapabilities.canMintPairingCode`.
    case respondMacPair(String, Bool, requestID: UUID? = nil)

    /// The answer to a delegated intelligence request (`HostMsg.intelligenceRequest`, runner §5) —
    /// an AFM-capable device ran one `IntelligenceProviding` call locally and returns the outputs
    /// (or an error, so the host falls straight back to heuristics). Keyed by the request id.
    /// Read-only in effect (it only feeds soft-AI summaries/classification). Send only when the
    /// host advertised `WireCapabilities.canDelegateIntelligence`; an older host throws on the
    /// unknown tag.
    case intelligenceResult(WireIntelligenceResult)
    /// Push this device's credential manifest — descriptors + refresh leases, never secret bytes
    /// (runner §6). The host learns what it can ask for (`HostMsg.credentialNeeded`) and who
    /// refreshes each kind. Scope ≥ approve. Send only when the host advertised
    /// `WireCapabilities.canReceiveSealedCredentials`; an older host throws on the unknown tag.
    case credentialManifest(CredentialManifest)
    /// Deliver credential records sealed to the host's sealing key (runner §6) — answering a
    /// `credentialNeeded`, or proactively after this device refreshed a token. The host can only
    /// open boxes sealed to *its* key; everything in between carries ciphertext. Scope ≥ approve.
    /// Same gating as `credentialManifest`.
    case credentialProvision(SealedCredentialEnvelope)
    /// Delete credential kinds mesh-wide (the tombstone counterpart of `credentialProvision`):
    /// the host clears its own copy, records each tombstone, fans it out to its other clients
    /// (`HostMsg.credentialRevoked`) and re-gossips it peer-ward — `deletedAt`-monotonic, so a
    /// stale holder can never resurrect what the user removed. `.control` scope (deleting the
    /// mesh-wide credential is the same trust tier as rotating it via `agentLoginBegin`). Send
    /// only when the host advertised `WireCapabilities.canRevokeCredentials`; an older host
    /// throws on the unknown tag.
    case credentialRevoke([CredentialTombstone])
    /// Clone a git repository on the host and register it as a project (CLOUD_RUNTIME §4.3) —
    /// how a device seeds work onto a fresh runner, whose store starts empty. `.control` scope.
    /// Send only when the host advertised `WireCapabilities.canCreateProjects`; an older host
    /// throws on the unknown tag. Failure comes back as `HostMsg.error`; success surfaces via
    /// the dashboard broadcast carrying the new project.
    case createProject(WireCreateProjectRequest)

    /// Subscribe to the host's cast feed (mesh casting, `CastMessages.swift`): live `casts`
    /// fanout plus a `castCatchUp` pass over every (origin, channel) the host holds at this
    /// device's scope, resumed from the carried cursors. Read-only (scope ≥ view, per-channel
    /// minimums on top). Send only when the host advertised `WireCapabilities.canCast`; an
    /// older host throws on the unknown tag.
    case castSubscribe(CastSubscribe)

    /// Report this device's live composer state for a session (mesh composer streaming) so the
    /// host can republish it on the `composer.typing` cast channel — a client can't cast, so the
    /// session's host is its relay. Throttled sender-side (`ComposerTypingState
    /// .minPublishInterval`); `active: false` ends the typing (send / cleared / idle). Scope ≥
    /// approve (the same trust that lets the device send input lets it stream a draft). Send
    /// only when the host advertised `WireCapabilities.canStreamComposer`; an older host throws
    /// on the unknown tag.
    case composerTyping(WireComposerTyping)

    /// Ask the host to change the account-level synced settings (`SyncedSettings`) — e.g. toggle
    /// whether Live-Activity approvals resolve over the Nucleic Edge. The host is the source of
    /// truth: it applies, persists, enforces (a change here can force the relay method on), and
    /// re-broadcasts the result as `HostMsg.settings`. Approve scope (these settings govern how
    /// approvals behave, matching `approvalRespond`). Send only when the host advertised
    /// `WireCapabilities.canSyncSettings`; an older host throws on the unknown tag.
    case updateSettings(SyncedSettings)

    /// Start a direct-path upgrade of this relay session (Hydrangea direct, SYNC_PROTOCOL §3.3):
    /// the client's punch candidates, NAT class, probe token, and QUIC cert pin — exchanged
    /// inside Noise so the relay never sees an address. The host answers `directAnswer` (and
    /// both sides start punching) or `directDecline`. Read-only in effect (it changes the byte
    /// path, not any state). Send only when the host advertised
    /// `WireCapabilities.canDirectConnect` AND the session rides the relay; an older host
    /// throws on the unknown tag.
    case directOffer(DirectPunchOffer)
    /// The client proved a round trip to this host candidate: stop punching, rebind the punch
    /// socket as the QUIC listener, answer `directGo`. Same gating as `directOffer`.
    case directSelect(DirectSelect)

    // Remote agent sign-in (docs/REMOTE_AGENT_LOGIN.md). All three gated on
    // `WireCapabilities.canBrokerAgentLogin` + `.control` scope — starting a sign-in rotates a
    // mesh-wide credential, the same trust tier as the other control verbs.
    /// Ask this host to start one agent sign-in (Claude/Codex OAuth, brokered host-side). The
    /// host answers `agentLoginChallenge` (open this URL, capture the redirect) and eventually
    /// `agentLoginResult`, both correlated by the carried `requestID`.
    case agentLoginBegin(WireAgentLoginBegin)
    /// The captured redirect for an in-flight attempt — the authorization code (+ state) from
    /// the device's loopback listener or the user's paste. The host verifies state and runs the
    /// token exchange; the PKCE verifier never leaves it.
    case agentLoginCallback(WireAgentLoginCallback)
    /// The device abandoned the attempt (sheet dismissed / timeout) — the host discards the
    /// PKCE state and answers with a failed `agentLoginResult`. Carries the `requestID`.
    case agentLoginCancel(String)
    /// A schema-blind application request. The namespace owns and interprets the complete body.
    case appRequest(namespace: String, body: JSONValue)
    /// Open a live view (docs/REMOTE_LIVE_VIEWS.md §4). Sent only to a host advertising
    /// `canServeLiveViews`; view scope is the floor, and the producer may demand more.
    case viewOpen(LiveViewOpen)
    /// Change an open view's parameters or pause state.
    case viewUpdate(LiveViewUpdate)
    /// Input into an open view — keystrokes, a resize, a save. Control scope.
    case viewInput(LiveViewInput)
    /// Return credit for consumed frames, possibly across several views.
    case viewAck(LiveViewAck)
    case viewClose(LiveViewClose)
    // Live lanes (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md §4.1). Sent only to a host
    // advertising `WireCapabilities.canFollowLanes`. The tags have no legacy spelling, so they
    // encode identically in both dialects.
    /// Attach to, re-attach to, or stop following a lane.
    case laneFollow(LaneFollowRequest)
    /// What a follower has applied, and the chunks it lacks.
    case laneAck(LaneAck)
    /// B9 W4: a follower switched its role on a session lane in place, cursor kept. Sent only to
    /// a host advertising `WireCapabilities.canSwitchLaneRoles`; an older host throws on the
    /// unknown tag. No legacy spelling, like the other lane tags.
    case laneRoleSwitch(LaneRoleSwitch)

    // Bridged direct (HYDRANGEA_BRIDGED_DIRECT_PLAN.md §3, `BridgeMessages.swift`). All four are
    // sent only to a host advertising `WireCapabilities.canBridge`; an older host throws on the
    // unknown tag. No legacy spelling.
    /// On a relay session, to its target: expect a bridged leg carrying this token.
    case bridgeOffer(BridgeOffer)
    /// To a bridge (or, from a bridge, to the target): open one bridge stream.
    case bridgeOpen(BridgeOpen)
    /// Upstream bytes of a bridge stream.
    case bridgeData(BridgeData)
    /// End a bridge stream.
    case bridgeClose(BridgeClose)
}

/// Host → Client messages (SYNC_PROTOCOL §5.2). Forward-compatible: unknown tags decode to
/// `.unknown` rather than throwing, so a newer host can add cases without breaking older
/// clients (SYNC §9).
public enum HostMsg: Sendable, Equatable {
    case welcome(Welcome)
    case sessionList([SessionSummary])
    case snapshot(SessionSnapshot)
    case events(EventBatch)
    case approvalRequested(ApprovalRequest)
    case approvalResolved(ApprovalResolved)
    case sessionUpdated(SessionSummary)
    case dashboard(DashboardSnapshot)
    /// The full worktree diff a `fetchDiff` asked for.
    case sessionDiff(WireSessionDiff)
    /// The host's mesh peer list, answering `ClientMsg.listPeers` (mesh P4).
    case peerList([PeerSummary])
    /// The host's mesh roster (live members + revocation tombstones), pushed to a client that
    /// advertised `WireClientCapabilities.canSyncRoster` (mesh "join"). The client merges it —
    /// auto-pinning mac members it didn't know and dropping tombstoned ones — so joining via any
    /// member converges the whole group. Safe as a new tag (`.unknown` fallback), but the client
    /// must also have a `SyncClient.Event.meshRoster` case + `messageLoop` branch to act on it.
    case meshRoster(MeshRosterPush)

    // Session transfer replies (mesh P5), dest→source. Safe as new tags (`.unknown` fallback),
    // but each ALSO needs a `SyncClient.Event` case + `messageLoop` branch, or the source —
    // which receives these as a client — silently drops them.
    case transferAccept(TransferAccept)
    case transferReject(TransferReject)
    /// The destination staged the session non-runnable and verified every item hash.
    case transferReady(String)
    /// The destination activated the staged session (answers `transferCommit`, idempotent).
    case transferCommitted(String)
    /// Flow-control ack for one persisted chunk.
    case transferChunkAck(TransferChunkAck)

    // Full-transcript mesh sync replies (holder→requester). Safe as new tags (`.unknown`
    // fallback), but each ALSO needs a `SyncClient.Event` case + `messageLoop` branch, or a
    // requester — which receives these as a client — silently drops them.
    /// One ordered batch of the requested transcript events.
    case transcriptChunk(TranscriptChunk)
    /// Terminal success: every batch was sent (carries the tip seq and, on a full fetch, header).
    case transcriptFetchComplete(TranscriptFetchComplete)
    /// Terminal failure: this holder can't serve the fetch (e.g. `notHeld` while probing peers).
    case transcriptUnavailable(TranscriptUnavailable)

    // Hydrangea shard replication replies + push (holder→mirror, docs/HYDRANGEA_SHARDING.md §8.1).
    // Safe as new tags (`.unknown` fallback), but each ALSO needs a `SyncClient.Event` case +
    // `messageLoop` branch, or a mirror — which receives these as a client — silently drops them.
    /// Full head state answering `fetchHydrangeaHeads` (idempotent).
    case hydrangeaHeads(HydrangeaHeadsReply)
    /// Owner push on every new manifest (§8.2 step 1) — mirrors pull-fetch what they lack.
    case hydrangeaHeadAdvanced(HydrangeaHead)
    /// The host's current storage posture changed. Mirror-capable clients fold it into presence.
    case hydrangeaStorageChanged(WireHydrangeaStoragePresence)
    /// One manifest ciphertext answering `fetchHydrangeaManifests`.
    case hydrangeaManifestData(HydrangeaBlobData)
    case hydrangeaManifestUnavailable(HydrangeaBlobUnavailable)
    /// One shard ciphertext answering `fetchHydrangeaShards` (§8.3 window applies).
    case hydrangeaShardData(HydrangeaBlobData)
    case hydrangeaShardUnavailable(HydrangeaBlobUnavailable)
    /// Lock-arbitration outcome for a `hydrangeaLockAcquire` (HYDRANGEA_SHARDING §17.5). Safe as a
    /// new tag (`.unknown` fallback) but needs its `SyncClient.Event` case + branch.
    case hydrangeaLockDecision(HydrangeaLockDecisionMsg)
    /// The answer to a `hydrangeaLockTryAcquire`: exactly one per request, never interim. Safe as
    /// a new tag (`.unknown` fallback) and only ever sent in answer to a verb the peer sent.
    case hydrangeaLockTryDecision(HydrangeaLockTryDecision)
    /// Authority push on every lock-ledger append (§17.5) — members chain-sync the `lock`
    /// stream exactly like any other Hydrangea head and re-fold.
    case hydrangeaLockLedgerAdvanced(HydrangeaHead)

    /// The current collapsed Bash summary lines for a subscribed session (mesh session sync),
    /// pushed to peers viewing it as the owner (re)computes them. Safe as a new tag (`.unknown`
    /// fallback), but a client that acts on it ALSO needs a `SyncClient.Event.toolSummaries`
    /// case + `messageLoop` branch, or it silently drops them.
    case toolSummaries(ToolSummaryBatch)

    /// A subscribed session's transcript was truncated in place — the owner reverted (undid) the
    /// chat to just before a prior message. A viewer drops every event with `seq > throughSeq`, so
    /// its transcript shrinks to match instead of waiting for a manual refetch. Safe as a new tag
    /// (`.unknown` fallback), but a client that acts on it ALSO needs a
    /// `SyncClient.Event.transcriptReverted` case + `messageLoop` branch, or it silently drops it.
    case transcriptReverted(TranscriptReverted)

    /// This device's relay credential (mesh P2), pushed after every hello when the host has
    /// the Hydrangea method enabled. Devices persist it and use the relay as a
    /// dial fallback; devices paired before the relay adopt it from this push alone.
    case relayMembership(WireRelayMembership)

    /// A pairing/join code a client asked this host to mint (`ClientMsg.requestPairingCode`) — the
    /// `nucleic://pair?d=…` string the phone renders as a QR and offers to copy. `nil` when the
    /// host has meshing on but couldn't mint one right now (e.g. the sync server isn't running).
    /// Safe as a new tag (`.unknown` fallback), but a client that acts on it ALSO needs a
    /// `SyncClient.Event.pairingCode` case + `messageLoop` branch.
    case pairingCode(String?)

    /// A Mac is trying to join the group and needs the user's allow/deny (mesh P4) — forwarded to
    /// control-scope clients so the phone that shared the join code can approve it, in parallel
    /// with the accepting Mac's own dialog (first responder wins). Safe as a new tag (`.unknown`
    /// fallback), but a client that acts on it ALSO needs a `SyncClient.Event.macPairRequested`
    /// case + `messageLoop` branch.
    case macPairRequested(WireMacPairRequest)
    /// The pending Mac-pair (identified by `deviceID`) was answered or withdrawn — `approved`
    /// carries the outcome. Clients dismiss the forwarded prompt by id. Same forward-compat notes
    /// as `macPairRequested`.
    case macPairResolved(String, Bool)

    /// One delegated intelligence call (runner §5), pushed only to clients that advertised
    /// `WireClientCapabilities.canProvideIntelligence`. The device runs it on its local AFM
    /// queue and answers `ClientMsg.intelligenceResult` with the same id. Safe as a new tag
    /// (`.unknown` fallback), but an executor ALSO needs a `SyncClient.Event.intelligenceRequest`
    /// case + `messageLoop` branch, or it silently drops the work.
    case intelligenceRequest(WireIntelligenceRequest)
    /// The host lacks (or lost) credentials it needs to run agents (runner §6): which kinds, and
    /// the X25519 key to seal them to. A holding device answers `ClientMsg.credentialProvision`.
    /// Safe as a new tag (`.unknown` fallback) with the same `SyncClient.Event` caveat.
    case credentialNeeded(WireCredentialNeed)
    /// The host rotated a credential itself (it holds the refresh lease) and mirrors the new
    /// revision back, sealed to this device's own sealing key from its last manifest (runner §6) —
    /// the cloud analogue of `syncClaudeLoginBack`. Same forward-compat notes as
    /// `credentialNeeded`.
    case credentialUpdate(SealedCredentialEnvelope)
    /// Credential kinds were deleted mesh-wide (key deletion from any device): pushed post-hello
    /// (the host's whole tombstone table, so a late joiner converges) and fanned out when a
    /// deletion lands. Receivers clear their local copies (`deletedAt`-monotonic — a strictly
    /// newer login still wins) and record the tombstones so their own manifests stop offering
    /// the kind. Safe as a new tag (`.unknown` fallback) with the usual `SyncClient.Event` caveat.
    case credentialRevoked([CredentialTombstone])

    /// The outcome of this connection's `ClientMsg.createProject` (CLOUD_RUNTIME §4.3), keyed by
    /// the request's `requestID` — success (project id + name) or a human-readable failure. Sent
    /// only to the requester; everyone else sees the project via the dashboard broadcast. Safe as
    /// a new tag (`.unknown` fallback), but a client that acts on it ALSO needs a
    /// `SyncClient.Event.projectCreated` case + `messageLoop` branch.
    case projectCreated(WireProjectCreated)

    /// The owner's runner-pool credential riding the mesh (HYDRANGEA_RUNNER §0.2 item 4),
    /// pushed post-hello to control-scope peers the way `relayMembership` is — so every trusted
    /// device manages the SAME pool instead of PoP-enrolling its own (which rotates the secret).
    /// Receivers merge on `updatedAt` (newest wins). Safe as a new tag (`.unknown` fallback),
    /// with the usual `SyncClient.Event` caveat.
    case runnerPoolCredential(WireRunnerPoolCredential)

    /// The definitive outcome of a mesh-dispatched `startChat` (correlated by `requestID`) —
    /// sent only to the requester, and idempotent per id (a retried request acks the same
    /// session). Safe as a new tag (`.unknown` fallback), but a dispatcher ALSO needs the
    /// `SyncClient.Event.chatStarted` case + `messageLoop` branch.
    case chatStarted(WireChatStarted)

    /// A live batch of casts (mesh casting) — pushed to subscribed clients that advertised
    /// `WireClientCapabilities.canCast`. Safe as a new tag (`.unknown` fallback), but a client
    /// that acts on it ALSO needs the `SyncClient.Event.casts` case + `messageLoop` branch.
    case casts(CastBatch)
    /// Catch-up for one (origin, channel) of the subscriber's cast feed — ordered batches, then
    /// `complete: true` with the holder's tip. Same forward-compat notes as `casts`.
    case castCatchUp(CastCatchUp)

    /// The account-level synced settings changed (`SyncedSettings`) — broadcast to every connected
    /// device whenever the host applies an `updateSettings` or changes the value locally, so the
    /// mesh converges on one truth. The connect-time value also rides in `Welcome.settings`. Sent
    /// only to clients whose host advertised `WireCapabilities.canSyncSettings`. Safe as a new tag
    /// (`.unknown` fallback), but a client that acts on it ALSO needs a `SyncClient.Event.settings`
    /// case + `messageLoop` branch.
    case settings(SyncedSettings)

    /// The Intelligence rail's ladder and freshly-resolved routes (`WireIntelligenceCatalog`) —
    /// pushed whenever the host's routing posture moves (a provider connects or signs out, a quota
    /// window fills or resets, an incident opens), so a phone that has been connected for hours
    /// still previews the route the Mac would actually take. The connect-time value rides in
    /// `Welcome.intelligence`. Sent only to clients whose host advertised
    /// `WireCapabilities.canRouteIntelligence`. Safe as a new tag (`.unknown` fallback), but a
    /// client that acts on it ALSO needs a `SyncClient.Event.intelligenceCatalog` case +
    /// `messageLoop` branch.
    case intelligenceCatalog(WireIntelligenceCatalog)
    /// The answer to this connection's `ClientMsg.previewIntelligence`, correlated by
    /// `requestID`. Safe as a new tag (`.unknown` fallback), but a client that acts on it ALSO
    /// needs the `SyncClient.Event.intelligencePreview` case + `messageLoop` branch.
    case intelligencePreview(WireIntelligencePreview)

    /// The host's half of a direct-path upgrade (Hydrangea direct, SYNC_PROTOCOL §3.3),
    /// answering `ClientMsg.directOffer` — its own candidates, NAT class, probe token, and
    /// QUIC cert pin. Both sides punch on receipt. Safe as a new tag (`.unknown` fallback),
    /// but an upgrading client ALSO needs the `SyncClient.Event.directAnswer` case +
    /// `messageLoop` branch, or the upgrade silently never starts.
    case directAnswer(DirectPunchOffer)
    /// The host's QUIC listener is up on the selected candidate — dial now. Same
    /// forward-compat notes as `directAnswer`.
    case directGo
    /// The host won't upgrade this session (setting off, punch pointless, attempt already
    /// in flight, …) — the client stays on relay and backs off. Same forward-compat notes.
    case directDecline(String)

    // Remote agent sign-in (docs/REMOTE_AGENT_LOGIN.md). Safe as new tags (`.unknown`
    // fallback), but each ALSO needs a `SyncClient.Event` case + `messageLoop` branch, or the
    // initiating device silently drops them.
    /// The consent challenge for an attempt this connection began (`agentLoginBegin`): open the
    /// authorize URL in a browser and capture the redirect as described. Sent only to the
    /// initiator.
    case agentLoginChallenge(WireAgentLoginChallenge)
    /// The attempt's definitive outcome, keyed by `requestID` — sent only to the initiator;
    /// everyone else converges via the `agentAuthStatus` push that follows a success.
    case agentLoginResult(WireAgentLoginResult)
    /// The host's per-provider install/auth state (and which providers it can broker a sign-in
    /// for), pushed post-hello and on every change — the wire projection of Settings ▸ Agents.
    case agentAuthStatus([WireProviderAuthStatus])

    /// A schema-blind application event. Correlation, when needed, lives inside the body.
    case appEvent(namespace: String, body: JSONValue)

    /// Frames for one or more open live views, sealed as one message per mux flush.
    case viewFrames(LiveViewFrameBatch)
    /// The host ended a live view. Sent only to a client advertising `canReceiveLiveViews`.
    case viewClosed(LiveViewClosed)

    /// One frame of a lane stream, sent only in answer to this connection's `laneFollow`
    /// (B5 §4.1). Safe as a new tag (`.unknown` fallback).
    case laneFrame(LaneFrame)

    // Bridged direct (`BridgeMessages.swift`): sent only in answer to this connection's own
    // `bridgeOffer` / `bridgeOpen`, so a client that never bridges never sees one. Safe as new
    // tags (`.unknown` fallback).
    /// Answer to `ClientMsg.bridgeOffer`.
    case bridgeOfferReply(BridgeOfferReply)
    /// A bridge stream this connection opened is up.
    case bridgeOpened(BridgeOpened)
    /// Downstream bytes of a bridge stream.
    case bridgeData(BridgeData)
    /// A bridge stream ended.
    case bridgeClosed(BridgeClose)

    case error(WireError)
    case pong
    /// An unrecognized future message tag (forward-compat); the client ignores it.
    case unknown(String)
}

// MARK: - Codable (tagged: {"t": <tag>, ...payload})

private enum EnvelopeKey: String, CodingKey {
    case t, sessionID, approvalID, decision, input, tag
    case toolCallID, toSeq, namespace, body
    case request, todoID, projectID, todoStatus, title, flag, mode
    // Remote resolution of a "host command looks hung" alert (the Kill / Keep-waiting buttons).
    case stallID, kill
    case model, effort, branch, messageID, addresses
    // Session transfer (mesh P5).
    case transferID, offer, chunk, accept, reject, ack
    // Full-transcript mesh sync.
    case fetch, transcriptChunk, transcriptComplete, transcriptUnavailable
    // Hydrangea shard replication (docs/HYDRANGEA_SHARDING.md §8.1). Raw values are pinned to the
    // pre-Hydrangea spellings: these are payload keys on the wire, and a mixed-version mesh has
    // peers still emitting and expecting them.
    case hydrangeaFetch = "carbonFetch"
    case hydrangeaHeads = "carbonHeads"
    case hydrangeaHead = "carbonHead"
    case hydrangeaBlob = "carbonBlob"
    case hydrangeaUnavailable = "carbonUnavailable"
    case hydrangeaAck = "carbonAck"
    // Hydrangea lock verbs (HYDRANGEA_SHARDING §17.5). Pinned for the same reason.
    case hydrangeaLock = "carbonLock"
    case hydrangeaLockDecision = "carbonLockDecision"
    // Version-2 payload keys. Decoders accept either family permanently; v2 encoders use these.
    case hydrangeaFetchV2 = "hydrangeaFetch"
    case hydrangeaHeadsV2 = "hydrangeaHeads"
    case hydrangeaHeadV2 = "hydrangeaHead"
    case hydrangeaBlobV2 = "hydrangeaBlob"
    case hydrangeaUnavailableV2 = "hydrangeaUnavailable"
    case hydrangeaAckV2 = "hydrangeaAck"
    case hydrangeaLockV2 = "hydrangeaLock"
    case hydrangeaLockDecisionV2 = "hydrangeaLockDecision"
    // Storage advertisement is new and has the same spelling in both dialects.
    case hydrangeaStorage
    // The batched lock verb and its decision are new too: one spelling in both dialects.
    case hydrangeaLockTry
    case hydrangeaLockTryDecision
    // Collapsed tool-call summaries (mesh session sync).
    case toolSummaries
    // Transcript revert/undo fan-out (a truncate-to-tip across the mesh).
    case reverted
    // Relay membership push (mesh P2).
    case membership
    // Mesh roster gossip (mesh "join").
    case roster
    // Live Activity push registration (UX_IOS §5.3).
    case pushToken, activityID, pushToStartToken
    // Remote pairing-code mint ("add a device to this mesh").
    case qr
    // Forwarded Mac-pair approval (approve a Mac join from the phone).
    case macPairRequest, deviceID, approved
    // Hydrangea runner: intelligence delegation + credential mesh (docs/HYDRANGEA_RUNNER.md).
    case intelligence, intelligenceResult, credentialNeed, credentials, manifest
    // The Intelligence rail on a remote surface: the stop a client selects
    // (`setSessionIntelligence`) and the host's projected ladder + routes (`intelligenceCatalog`).
    case level, intelligenceCatalog
    // A host-resolved rail ladder for one context (`previewIntelligence` / `intelligencePreview`).
    case intelligencePreview
    // Mesh-wide credential deletion (key deletion from any device).
    case tombstones
    // Remote project creation (CLOUD_RUNTIME §4.3).
    case projectCreated
    // Runner-pool credential on the mesh (HYDRANGEA_RUNNER §0.2 item 4).
    case poolCredential
    // Mesh casting (CastMessages.swift).
    case castSub, castBatch, castCatchUp
    // Live composer streaming (the "composer.typing" channel).
    case composerTyping
    // Mesh dispatch.
    case chatStarted
    // Account-level synced settings (SyncedSettings).
    case settings
    // Direct-path upgrade (Hydrangea direct, SYNC_PROTOCOL §3.3).
    case direct, reason
    // Remote agent sign-in (docs/REMOTE_AGENT_LOGIN.md).
    case agentLogin, requestID, authStatus
    // Live views (docs/REMOTE_LIVE_VIEWS.md §4).
    case view
    // Live lanes (B5 §4.1).
    case lane
    // Bridged direct (HYDRANGEA_BRIDGED_DIRECT_PLAN.md §3).
    case bridge
}

extension ClientMsg: Codable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: EnvelopeKey.self)
        switch try c.decode(String.self, forKey: .t) {
        case "hello": self = .hello(try Hello(from: decoder))
        case "listSessions": self = .listSessions
        case "subscribe": self = .subscribe(try Subscribe(from: decoder))
        case "unsubscribe": self = .unsubscribe(try c.decode(SessionID.self, forKey: .sessionID))
        case "approvalRespond":
            self = .approvalRespond(
                try c.decode(ApprovalID.self, forKey: .approvalID),
                try c.decode(Decision.self, forKey: .decision))
        case "sendInput":
            self = .sendInput(
                try c.decode(SessionID.self, forKey: .sessionID),
                try c.decode(AgentInput.self, forKey: .input))
        case "interrupt":
            self = .interrupt(
                try c.decode(SessionID.self, forKey: .sessionID),
                reason: try c.decodeIfPresent(String.self, forKey: .reason))
        case "skipToolCall":
            self = .skipToolCall(
                try c.decode(SessionID.self, forKey: .sessionID),
                toolCallID: try c.decode(String.self, forKey: .toolCallID))
        case "revert":
            self = .revert(
                try c.decode(SessionID.self, forKey: .sessionID),
                toSeq: try c.decode(UInt64.self, forKey: .toSeq))
        case "stopBackgroundWatches":
            self = .stopBackgroundWatches(try c.decode(SessionID.self, forKey: .sessionID))
        case "releaseLocks":
            self = .releaseLocks(try c.decode(SessionID.self, forKey: .sessionID))
        case "ping": self = .ping
        case "listDashboard": self = .listDashboard
        case "startChat": self = .startChat(try c.decode(StartChatRequest.self, forKey: .request))
        case "startChatDirect":
            self = .startChatDirect(try c.decode(StartChatRequest.self, forKey: .request))
        case "captureTodo": self = .captureTodo(try c.decode(CaptureTodoRequest.self, forKey: .request))
        case "dispatchTodo":
            self = .dispatchTodo(
                try c.decode(TodoID.self, forKey: .todoID),
                try c.decode(ProjectID.self, forKey: .projectID))
        case "setTodoStatus":
            self = .setTodoStatus(
                try c.decode(TodoID.self, forKey: .todoID),
                try c.decode(TodoStatus.self, forKey: .todoStatus))
        case "deleteTodo": self = .deleteTodo(try c.decode(TodoID.self, forKey: .todoID))
        case "renameSession":
            self = .renameSession(
                try c.decode(SessionID.self, forKey: .sessionID),
                try c.decode(String.self, forKey: .title))
        case "setFavorite":
            self = .setFavorite(
                try c.decode(SessionID.self, forKey: .sessionID),
                try c.decode(Bool.self, forKey: .flag))
        case "setArchived":
            self = .setArchived(
                try c.decode(SessionID.self, forKey: .sessionID),
                try c.decode(Bool.self, forKey: .flag))
        case "markSessionDone":
            self = .markSessionDone(try c.decode(SessionID.self, forKey: .sessionID))
        case "deleteSession": self = .deleteSession(try c.decode(SessionID.self, forKey: .sessionID))
        case "integrate":
            self = .integrate(
                try c.decode(SessionID.self, forKey: .sessionID),
                try c.decode(IntegrationMode.self, forKey: .mode))
        case "discard": self = .discard(try c.decode(SessionID.self, forKey: .sessionID))
        case "setSessionModel":
            self = .setSessionModel(
                try c.decode(SessionID.self, forKey: .sessionID),
                try c.decodeIfPresent(String.self, forKey: .model))
        case "setSessionEffort":
            self = .setSessionEffort(
                try c.decode(SessionID.self, forKey: .sessionID),
                try c.decodeIfPresent(String.self, forKey: .effort))
        case "setSessionIntelligence":
            self = .setSessionIntelligence(
                try c.decode(SessionID.self, forKey: .sessionID),
                try c.decode(Int.self, forKey: .level))
        case "previewIntelligence":
            self = .previewIntelligence(
                try c.decode(WireIntelligencePreviewRequest.self, forKey: .request))
        case "setSessionAuto":
            self = .setSessionAuto(
                try c.decode(SessionID.self, forKey: .sessionID),
                try c.decode(Bool.self, forKey: .flag))
        case "setSessionAutoShip":
            self = .setSessionAutoShip(
                try c.decode(SessionID.self, forKey: .sessionID),
                try c.decode(Bool.self, forKey: .flag))
        case "setSessionShipBranch":
            self = .setSessionShipBranch(
                try c.decode(SessionID.self, forKey: .sessionID),
                try c.decodeIfPresent(String.self, forKey: .branch))
        case "cancelQueuedMessage":
            self = .cancelQueuedMessage(
                try c.decode(SessionID.self, forKey: .sessionID),
                try c.decode(UUID.self, forKey: .messageID))
        case "resolveProcessStall":
            self = .resolveProcessStall(
                try c.decode(SessionID.self, forKey: .sessionID),
                stallID: try c.decode(String.self, forKey: .stallID),
                kill: try c.decode(Bool.self, forKey: .kill))
        case "fetchDiff":
            self = .fetchDiff(try c.decode(SessionID.self, forKey: .sessionID))
        case "listPeers": self = .listPeers
        case "addressUpdate":
            self = .addressUpdate(try c.decode(PeerAddresses.self, forKey: .addresses))
        case "meshRoster":
            self = .meshRoster(try c.decode(MeshRosterPush.self, forKey: .roster))
        case "transferOffer":
            self = .transferOffer(try c.decode(TransferOffer.self, forKey: .offer))
        case "transferChunk":
            self = .transferChunk(try c.decode(TransferChunk.self, forKey: .chunk))
        case "transferCommit":
            self = .transferCommit(try c.decode(String.self, forKey: .transferID))
        case "transferCancel":
            self = .transferCancel(try c.decode(String.self, forKey: .transferID))
        case "requestSessionTransfer":
            self = .requestSessionTransfer(
                try c.decode(SessionID.self, forKey: .sessionID),
                try c.decode(String.self, forKey: .deviceID))
        case "fetchTranscript":
            self = .fetchTranscript(try c.decode(TranscriptFetch.self, forKey: .fetch))
        case "fetchCarbonHeads":
            self = .fetchHydrangeaHeads(try c.decode(HydrangeaHeadsFetch.self, forKey: .hydrangeaFetch))
        case "fetchHydrangeaHeads":
            self = .fetchHydrangeaHeads(try c.decode(HydrangeaHeadsFetch.self, forKey: .hydrangeaFetchV2))
        case "fetchCarbonManifests":
            self = .fetchHydrangeaManifests(try c.decode(HydrangeaBlobsFetch.self, forKey: .hydrangeaFetch))
        case "fetchHydrangeaManifests":
            self = .fetchHydrangeaManifests(try c.decode(HydrangeaBlobsFetch.self, forKey: .hydrangeaFetchV2))
        case "fetchCarbonShards":
            self = .fetchHydrangeaShards(try c.decode(HydrangeaBlobsFetch.self, forKey: .hydrangeaFetch))
        case "fetchHydrangeaShards":
            self = .fetchHydrangeaShards(try c.decode(HydrangeaBlobsFetch.self, forKey: .hydrangeaFetchV2))
        case "carbonShardAck":
            self = .hydrangeaShardAck(try c.decode(HydrangeaShardAck.self, forKey: .hydrangeaAck))
        case "hydrangeaShardAck":
            self = .hydrangeaShardAck(try c.decode(HydrangeaShardAck.self, forKey: .hydrangeaAckV2))
        case "carbonLockAcquire":
            self = .hydrangeaLockAcquire(try c.decode(HydrangeaLockRequest.self, forKey: .hydrangeaLock))
        case "hydrangeaLockAcquire":
            self = .hydrangeaLockAcquire(try c.decode(HydrangeaLockRequest.self, forKey: .hydrangeaLockV2))
        case "carbonLockRelease":
            self = .hydrangeaLockRelease(try c.decode(HydrangeaLockRequest.self, forKey: .hydrangeaLock))
        case "hydrangeaLockRelease":
            self = .hydrangeaLockRelease(try c.decode(HydrangeaLockRequest.self, forKey: .hydrangeaLockV2))
        case "hydrangeaLockTryAcquire":
            self = .hydrangeaLockTryAcquire(
                try c.decode(HydrangeaLockTryRequest.self, forKey: .hydrangeaLockTry))
        case "registerLiveActivity":
            self = .registerLiveActivity(
                try c.decode(String.self, forKey: .pushToken),
                try c.decode(String.self, forKey: .activityID))
        case "endLiveActivity":
            self = .endLiveActivity(try c.decode(String.self, forKey: .activityID))
        case "registerPushToStartToken":
            self = .registerPushToStartToken(try c.decode(String.self, forKey: .pushToStartToken))
        case "setForeground": self = .setForeground(try c.decode(Bool.self, forKey: .flag))
        case "requestPairingCode": self = .requestPairingCode
        case "cancelPairingCode": self = .cancelPairingCode
        case "respondMacPair":
            self = .respondMacPair(
                try c.decode(String.self, forKey: .deviceID),
                try c.decode(Bool.self, forKey: .approved),
                requestID: try c.decodeIfPresent(UUID.self, forKey: .requestID))
        case "intelligenceResult":
            self = .intelligenceResult(
                try c.decode(WireIntelligenceResult.self, forKey: .intelligenceResult))
        case "credentialManifest":
            self = .credentialManifest(try c.decode(CredentialManifest.self, forKey: .manifest))
        case "credentialProvision":
            self = .credentialProvision(
                try c.decode(SealedCredentialEnvelope.self, forKey: .credentials))
        case "credentialRevoke":
            self = .credentialRevoke(
                try c.decode([CredentialTombstone].self, forKey: .tombstones))
        case "createProject":
            self = .createProject(try c.decode(WireCreateProjectRequest.self, forKey: .request))
        case "castSubscribe":
            self = .castSubscribe(try c.decode(CastSubscribe.self, forKey: .castSub))
        case "composerTyping":
            self = .composerTyping(try c.decode(WireComposerTyping.self, forKey: .composerTyping))
        case "updateSettings":
            self = .updateSettings(try c.decode(SyncedSettings.self, forKey: .settings))
        case "directOffer":
            self = .directOffer(try c.decode(DirectPunchOffer.self, forKey: .direct))
        case "directSelect":
            self = .directSelect(try c.decode(DirectSelect.self, forKey: .direct))
        case "agentLoginBegin":
            self = .agentLoginBegin(try c.decode(WireAgentLoginBegin.self, forKey: .agentLogin))
        case "agentLoginCallback":
            self = .agentLoginCallback(
                try c.decode(WireAgentLoginCallback.self, forKey: .agentLogin))
        case "agentLoginCancel":
            self = .agentLoginCancel(try c.decode(String.self, forKey: .requestID))
        case "appRequest":
            self = .appRequest(
                namespace: try c.decode(String.self, forKey: .namespace),
                body: try c.decode(JSONValue.self, forKey: .body))
        case "viewOpen": self = .viewOpen(try c.decode(LiveViewOpen.self, forKey: .view))
        case "viewUpdate": self = .viewUpdate(try c.decode(LiveViewUpdate.self, forKey: .view))
        case "viewInput": self = .viewInput(try c.decode(LiveViewInput.self, forKey: .view))
        case "viewAck": self = .viewAck(try c.decode(LiveViewAck.self, forKey: .view))
        case "viewClose": self = .viewClose(try c.decode(LiveViewClose.self, forKey: .view))
        case "laneFollow": self = .laneFollow(try c.decode(LaneFollowRequest.self, forKey: .lane))
        case "laneAck": self = .laneAck(try c.decode(LaneAck.self, forKey: .lane))
        case "laneRoleSwitch":
            self = .laneRoleSwitch(try c.decode(LaneRoleSwitch.self, forKey: .lane))
        case "bridgeOffer": self = .bridgeOffer(try c.decode(BridgeOffer.self, forKey: .bridge))
        case "bridgeOpen": self = .bridgeOpen(try c.decode(BridgeOpen.self, forKey: .bridge))
        case "bridgeData": self = .bridgeData(try c.decode(BridgeData.self, forKey: .bridge))
        case "bridgeClose": self = .bridgeClose(try c.decode(BridgeClose.self, forKey: .bridge))
        case let other:
            throw DecodingError.dataCorruptedError(
                forKey: .t, in: c, debugDescription: "Unknown ClientMsg \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: EnvelopeKey.self)
        let v2 = encoder.hydrangeaWireDialect == .v2
        switch self {
        case .hello(let h):
            try c.encode("hello", forKey: .t); try h.encode(to: encoder)
        case .listSessions:
            try c.encode("listSessions", forKey: .t)
        case .subscribe(let s):
            try c.encode("subscribe", forKey: .t); try s.encode(to: encoder)
        case .unsubscribe(let id):
            try c.encode("unsubscribe", forKey: .t); try c.encode(id, forKey: .sessionID)
        case .approvalRespond(let id, let decision):
            try c.encode("approvalRespond", forKey: .t)
            try c.encode(id, forKey: .approvalID)
            try c.encode(decision, forKey: .decision)
        case .sendInput(let id, let input):
            try c.encode("sendInput", forKey: .t)
            try c.encode(id, forKey: .sessionID)
            try c.encode(input, forKey: .input)
        case .interrupt(let id, let reason):
            try c.encode("interrupt", forKey: .t)
            try c.encode(id, forKey: .sessionID)
            try c.encodeIfPresent(reason, forKey: .reason)
        case .skipToolCall(let id, let toolCallID):
            try c.encode("skipToolCall", forKey: .t)
            try c.encode(id, forKey: .sessionID)
            try c.encode(toolCallID, forKey: .toolCallID)
        case .revert(let id, let toSeq):
            try c.encode("revert", forKey: .t)
            try c.encode(id, forKey: .sessionID)
            try c.encode(toSeq, forKey: .toSeq)
        case .stopBackgroundWatches(let id):
            try c.encode("stopBackgroundWatches", forKey: .t)
            try c.encode(id, forKey: .sessionID)
        case .releaseLocks(let id):
            try c.encode("releaseLocks", forKey: .t)
            try c.encode(id, forKey: .sessionID)
        case .ping:
            try c.encode("ping", forKey: .t)
        case .listDashboard:
            try c.encode("listDashboard", forKey: .t)
        case .startChat(let r):
            // §7.2(a): on v2 the id is required, because the verb now means dispatch and nothing
            // else — a dispatch with nothing to correlate can neither be acknowledged nor made
            // idempotent. v1 still tolerates nil: that is the legacy shared-frame arm that
            // `startChatDirect` replaces. The decoder stays permissive in both dialects.
            if v2 { try requireStartChatRequestID(r, verb: "startChat", in: c) }
            try c.encode("startChat", forKey: .t); try c.encode(r, forKey: .request)
        case .startChatDirect(let r):
            // Required in every dialect: the id is what makes the reply renderable, and a direct
            // start without one would just be v1's silent arm with extra steps.
            try requireStartChatRequestID(r, verb: "startChatDirect", in: c)
            try c.encode("startChatDirect", forKey: .t); try c.encode(r, forKey: .request)
        case .captureTodo(let r):
            try c.encode("captureTodo", forKey: .t); try c.encode(r, forKey: .request)
        case .dispatchTodo(let todo, let project):
            try c.encode("dispatchTodo", forKey: .t)
            try c.encode(todo, forKey: .todoID)
            try c.encode(project, forKey: .projectID)
        case .setTodoStatus(let todo, let status):
            try c.encode("setTodoStatus", forKey: .t)
            try c.encode(todo, forKey: .todoID)
            try c.encode(status, forKey: .todoStatus)
        case .deleteTodo(let todo):
            try c.encode("deleteTodo", forKey: .t); try c.encode(todo, forKey: .todoID)
        case .renameSession(let id, let title):
            try c.encode("renameSession", forKey: .t)
            try c.encode(id, forKey: .sessionID)
            try c.encode(title, forKey: .title)
        case .setFavorite(let id, let flag):
            try c.encode("setFavorite", forKey: .t)
            try c.encode(id, forKey: .sessionID)
            try c.encode(flag, forKey: .flag)
        case .setArchived(let id, let flag):
            try c.encode("setArchived", forKey: .t)
            try c.encode(id, forKey: .sessionID)
            try c.encode(flag, forKey: .flag)
        case .markSessionDone(let id):
            try c.encode("markSessionDone", forKey: .t); try c.encode(id, forKey: .sessionID)
        case .deleteSession(let id):
            try c.encode("deleteSession", forKey: .t); try c.encode(id, forKey: .sessionID)
        case .integrate(let id, let mode):
            try c.encode("integrate", forKey: .t)
            try c.encode(id, forKey: .sessionID)
            try c.encode(mode, forKey: .mode)
        case .discard(let id):
            try c.encode("discard", forKey: .t); try c.encode(id, forKey: .sessionID)
        case .setSessionModel(let id, let model):
            try c.encode("setSessionModel", forKey: .t)
            try c.encode(id, forKey: .sessionID)
            try c.encodeIfPresent(model, forKey: .model)
        case .setSessionEffort(let id, let effort):
            try c.encode("setSessionEffort", forKey: .t)
            try c.encode(id, forKey: .sessionID)
            try c.encodeIfPresent(effort, forKey: .effort)
        case .setSessionIntelligence(let id, let level):
            try c.encode("setSessionIntelligence", forKey: .t)
            try c.encode(id, forKey: .sessionID)
            try c.encode(level, forKey: .level)
        case .previewIntelligence(let request):
            try c.encode("previewIntelligence", forKey: .t)
            try c.encode(request, forKey: .request)
        case .setSessionAuto(let id, let flag):
            try c.encode("setSessionAuto", forKey: .t)
            try c.encode(id, forKey: .sessionID)
            try c.encode(flag, forKey: .flag)
        case .setSessionAutoShip(let id, let flag):
            try c.encode("setSessionAutoShip", forKey: .t)
            try c.encode(id, forKey: .sessionID)
            try c.encode(flag, forKey: .flag)
        case .setSessionShipBranch(let id, let branch):
            try c.encode("setSessionShipBranch", forKey: .t)
            try c.encode(id, forKey: .sessionID)
            try c.encodeIfPresent(branch, forKey: .branch)
        case .cancelQueuedMessage(let id, let messageID):
            try c.encode("cancelQueuedMessage", forKey: .t)
            try c.encode(id, forKey: .sessionID)
            try c.encode(messageID, forKey: .messageID)
        case .resolveProcessStall(let id, let stallID, let kill):
            try c.encode("resolveProcessStall", forKey: .t)
            try c.encode(id, forKey: .sessionID)
            try c.encode(stallID, forKey: .stallID)
            try c.encode(kill, forKey: .kill)
        case .fetchDiff(let id):
            try c.encode("fetchDiff", forKey: .t); try c.encode(id, forKey: .sessionID)
        case .listPeers:
            try c.encode("listPeers", forKey: .t)
        case .addressUpdate(let addresses):
            try c.encode("addressUpdate", forKey: .t)
            try c.encode(addresses, forKey: .addresses)
        case .meshRoster(let roster):
            try c.encode("meshRoster", forKey: .t)
            try c.encode(roster, forKey: .roster)
        case .transferOffer(let offer):
            try c.encode("transferOffer", forKey: .t); try c.encode(offer, forKey: .offer)
        case .transferChunk(let chunk):
            try c.encode("transferChunk", forKey: .t); try c.encode(chunk, forKey: .chunk)
        case .transferCommit(let id):
            try c.encode("transferCommit", forKey: .t); try c.encode(id, forKey: .transferID)
        case .transferCancel(let id):
            try c.encode("transferCancel", forKey: .t); try c.encode(id, forKey: .transferID)
        case .requestSessionTransfer(let id, let deviceID):
            try c.encode("requestSessionTransfer", forKey: .t)
            try c.encode(id, forKey: .sessionID)
            try c.encode(deviceID, forKey: .deviceID)
        case .fetchHydrangeaHeads(let f):
            try c.encode(v2 ? "fetchHydrangeaHeads" : "fetchCarbonHeads", forKey: .t)
            try c.encode(f, forKey: v2 ? .hydrangeaFetchV2 : .hydrangeaFetch)
        case .fetchHydrangeaManifests(let f):
            try c.encode(v2 ? "fetchHydrangeaManifests" : "fetchCarbonManifests", forKey: .t)
            try c.encode(f, forKey: v2 ? .hydrangeaFetchV2 : .hydrangeaFetch)
        case .fetchHydrangeaShards(let f):
            try c.encode(v2 ? "fetchHydrangeaShards" : "fetchCarbonShards", forKey: .t)
            try c.encode(f, forKey: v2 ? .hydrangeaFetchV2 : .hydrangeaFetch)
        case .hydrangeaShardAck(let ack):
            try c.encode(v2 ? "hydrangeaShardAck" : "carbonShardAck", forKey: .t)
            try c.encode(ack, forKey: v2 ? .hydrangeaAckV2 : .hydrangeaAck)
        case .hydrangeaLockAcquire(let req):
            try c.encode(v2 ? "hydrangeaLockAcquire" : "carbonLockAcquire", forKey: .t)
            try c.encode(req, forKey: v2 ? .hydrangeaLockV2 : .hydrangeaLock)
        case .hydrangeaLockRelease(let req):
            try c.encode(v2 ? "hydrangeaLockRelease" : "carbonLockRelease", forKey: .t)
            try c.encode(req, forKey: v2 ? .hydrangeaLockV2 : .hydrangeaLock)
        case .hydrangeaLockTryAcquire(let req):
            try c.encode("hydrangeaLockTryAcquire", forKey: .t)
            try c.encode(req, forKey: .hydrangeaLockTry)
        case .fetchTranscript(let f):
            try c.encode("fetchTranscript", forKey: .t); try c.encode(f, forKey: .fetch)
        case .registerLiveActivity(let token, let activityID):
            try c.encode("registerLiveActivity", forKey: .t)
            try c.encode(token, forKey: .pushToken)
            try c.encode(activityID, forKey: .activityID)
        case .endLiveActivity(let activityID):
            try c.encode("endLiveActivity", forKey: .t)
            try c.encode(activityID, forKey: .activityID)
        case .registerPushToStartToken(let token):
            try c.encode("registerPushToStartToken", forKey: .t)
            try c.encode(token, forKey: .pushToStartToken)
        case .setForeground(let foreground):
            try c.encode("setForeground", forKey: .t)
            try c.encode(foreground, forKey: .flag)
        case .requestPairingCode:
            try c.encode("requestPairingCode", forKey: .t)
        case .cancelPairingCode:
            try c.encode("cancelPairingCode", forKey: .t)
        case .respondMacPair(let deviceID, let approve, let requestID):
            try c.encode("respondMacPair", forKey: .t)
            try c.encode(deviceID, forKey: .deviceID)
            try c.encode(approve, forKey: .approved)
            try c.encodeIfPresent(requestID, forKey: .requestID)
        case .intelligenceResult(let result):
            try c.encode("intelligenceResult", forKey: .t)
            try c.encode(result, forKey: .intelligenceResult)
        case .credentialManifest(let manifest):
            try c.encode("credentialManifest", forKey: .t)
            try c.encode(manifest, forKey: .manifest)
        case .credentialProvision(let envelope):
            try c.encode("credentialProvision", forKey: .t)
            try c.encode(envelope, forKey: .credentials)
        case .credentialRevoke(let tombstones):
            try c.encode("credentialRevoke", forKey: .t)
            try c.encode(tombstones, forKey: .tombstones)
        case .createProject(let request):
            try c.encode("createProject", forKey: .t)
            try c.encode(request, forKey: .request)
        case .castSubscribe(let sub):
            try c.encode("castSubscribe", forKey: .t)
            try c.encode(sub, forKey: .castSub)
        case .composerTyping(let typing):
            try c.encode("composerTyping", forKey: .t)
            try c.encode(typing, forKey: .composerTyping)
        case .updateSettings(let settings):
            try c.encode("updateSettings", forKey: .t)
            try c.encode(settings, forKey: .settings)
        case .directOffer(let offer):
            try c.encode("directOffer", forKey: .t)
            try c.encode(offer, forKey: .direct)
        case .directSelect(let select):
            try c.encode("directSelect", forKey: .t)
            try c.encode(select, forKey: .direct)
        case .agentLoginBegin(let begin):
            try c.encode("agentLoginBegin", forKey: .t)
            try c.encode(begin, forKey: .agentLogin)
        case .agentLoginCallback(let callback):
            try c.encode("agentLoginCallback", forKey: .t)
            try c.encode(callback, forKey: .agentLogin)
        case .agentLoginCancel(let requestID):
            try c.encode("agentLoginCancel", forKey: .t)
            try c.encode(requestID, forKey: .requestID)
        case .appRequest(let namespace, let body):
            try c.encode("appRequest", forKey: .t)
            try c.encode(namespace, forKey: .namespace)
            try c.encode(body, forKey: .body)
        case .viewOpen(let open):
            try c.encode("viewOpen", forKey: .t); try c.encode(open, forKey: .view)
        case .viewUpdate(let update):
            try c.encode("viewUpdate", forKey: .t); try c.encode(update, forKey: .view)
        case .viewInput(let input):
            try c.encode("viewInput", forKey: .t); try c.encode(input, forKey: .view)
        case .viewAck(let ack):
            try c.encode("viewAck", forKey: .t); try c.encode(ack, forKey: .view)
        case .viewClose(let close):
            try c.encode("viewClose", forKey: .t); try c.encode(close, forKey: .view)
        case .laneFollow(let request):
            try c.encode("laneFollow", forKey: .t); try c.encode(request, forKey: .lane)
        case .laneAck(let ack):
            try c.encode("laneAck", forKey: .t); try c.encode(ack, forKey: .lane)
        case .laneRoleSwitch(let roleSwitch):
            try c.encode("laneRoleSwitch", forKey: .t); try c.encode(roleSwitch, forKey: .lane)
        case .bridgeOffer(let offer):
            try c.encode("bridgeOffer", forKey: .t); try c.encode(offer, forKey: .bridge)
        case .bridgeOpen(let open):
            try c.encode("bridgeOpen", forKey: .t); try c.encode(open, forKey: .bridge)
        case .bridgeData(let data):
            try c.encode("bridgeData", forKey: .t); try c.encode(data, forKey: .bridge)
        case .bridgeClose(let close):
            try c.encode("bridgeClose", forKey: .t); try c.encode(close, forKey: .bridge)
        }
    }
}

extension HostMsg: Codable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: EnvelopeKey.self)
        let tag = try c.decode(String.self, forKey: .t)
        switch tag {
        case "welcome": self = .welcome(try Welcome(from: decoder))
        case "sessionList": self = .sessionList(try c.decode([SessionSummary].self, forKey: .input))
        case "snapshot": self = .snapshot(try SessionSnapshot(from: decoder))
        case "events": self = .events(try EventBatch(from: decoder))
        case "approvalRequested": self = .approvalRequested(try ApprovalRequest(from: decoder))
        case "approvalResolved": self = .approvalResolved(try ApprovalResolved(from: decoder))
        case "sessionUpdated": self = .sessionUpdated(try SessionSummary(from: decoder))
        case "dashboard": self = .dashboard(try DashboardSnapshot(from: decoder))
        case "sessionDiff": self = .sessionDiff(try WireSessionDiff(from: decoder))
        case "peerList": self = .peerList(try c.decode([PeerSummary].self, forKey: .input))
        case "meshRoster": self = .meshRoster(try c.decode(MeshRosterPush.self, forKey: .roster))
        case "transferAccept": self = .transferAccept(try c.decode(TransferAccept.self, forKey: .accept))
        case "transferReject": self = .transferReject(try c.decode(TransferReject.self, forKey: .reject))
        case "transferReady": self = .transferReady(try c.decode(String.self, forKey: .transferID))
        case "transferCommitted": self = .transferCommitted(try c.decode(String.self, forKey: .transferID))
        case "transferChunkAck": self = .transferChunkAck(try c.decode(TransferChunkAck.self, forKey: .ack))
        case "transcriptChunk":
            self = .transcriptChunk(try c.decode(TranscriptChunk.self, forKey: .transcriptChunk))
        case "transcriptComplete":
            self = .transcriptFetchComplete(
                try c.decode(TranscriptFetchComplete.self, forKey: .transcriptComplete))
        case "transcriptUnavailable":
            self = .transcriptUnavailable(
                try c.decode(TranscriptUnavailable.self, forKey: .transcriptUnavailable))
        case "carbonHeads":
            self = .hydrangeaHeads(try c.decode(HydrangeaHeadsReply.self, forKey: .hydrangeaHeads))
        case "hydrangeaHeads":
            self = .hydrangeaHeads(try c.decode(HydrangeaHeadsReply.self, forKey: .hydrangeaHeadsV2))
        case "carbonHeadAdvanced":
            self = .hydrangeaHeadAdvanced(try c.decode(HydrangeaHead.self, forKey: .hydrangeaHead))
        case "hydrangeaHeadAdvanced":
            self = .hydrangeaHeadAdvanced(try c.decode(HydrangeaHead.self, forKey: .hydrangeaHeadV2))
        case "hydrangeaStorageChanged":
            self = .hydrangeaStorageChanged(
                try c.decode(WireHydrangeaStoragePresence.self, forKey: .hydrangeaStorage))
        case "carbonManifestData":
            self = .hydrangeaManifestData(try c.decode(HydrangeaBlobData.self, forKey: .hydrangeaBlob))
        case "hydrangeaManifestData":
            self = .hydrangeaManifestData(try c.decode(HydrangeaBlobData.self, forKey: .hydrangeaBlobV2))
        case "carbonManifestUnavailable":
            self = .hydrangeaManifestUnavailable(
                try c.decode(HydrangeaBlobUnavailable.self, forKey: .hydrangeaUnavailable))
        case "hydrangeaManifestUnavailable":
            self = .hydrangeaManifestUnavailable(
                try c.decode(HydrangeaBlobUnavailable.self, forKey: .hydrangeaUnavailableV2))
        case "carbonShardData":
            self = .hydrangeaShardData(try c.decode(HydrangeaBlobData.self, forKey: .hydrangeaBlob))
        case "hydrangeaShardData":
            self = .hydrangeaShardData(try c.decode(HydrangeaBlobData.self, forKey: .hydrangeaBlobV2))
        case "carbonShardUnavailable":
            self = .hydrangeaShardUnavailable(
                try c.decode(HydrangeaBlobUnavailable.self, forKey: .hydrangeaUnavailable))
        case "hydrangeaShardUnavailable":
            self = .hydrangeaShardUnavailable(
                try c.decode(HydrangeaBlobUnavailable.self, forKey: .hydrangeaUnavailableV2))
        case "carbonLockDecision":
            self = .hydrangeaLockDecision(
                try c.decode(HydrangeaLockDecisionMsg.self, forKey: .hydrangeaLockDecision))
        case "hydrangeaLockDecision":
            self = .hydrangeaLockDecision(
                try c.decode(HydrangeaLockDecisionMsg.self, forKey: .hydrangeaLockDecisionV2))
        case "hydrangeaLockTryDecision":
            self = .hydrangeaLockTryDecision(
                try c.decode(HydrangeaLockTryDecision.self, forKey: .hydrangeaLockTryDecision))
        case "carbonLockLedgerAdvanced":
            self = .hydrangeaLockLedgerAdvanced(try c.decode(HydrangeaHead.self, forKey: .hydrangeaHead))
        case "hydrangeaLockLedgerAdvanced":
            self = .hydrangeaLockLedgerAdvanced(try c.decode(HydrangeaHead.self, forKey: .hydrangeaHeadV2))
        case "toolSummaries":
            self = .toolSummaries(try c.decode(ToolSummaryBatch.self, forKey: .toolSummaries))
        case "transcriptReverted":
            self = .transcriptReverted(try c.decode(TranscriptReverted.self, forKey: .reverted))
        case "relayMembership":
            self = .relayMembership(try c.decode(WireRelayMembership.self, forKey: .membership))
        case "pairingCode":
            self = .pairingCode(try c.decodeIfPresent(String.self, forKey: .qr))
        case "macPairRequested":
            self = .macPairRequested(try c.decode(WireMacPairRequest.self, forKey: .macPairRequest))
        case "macPairResolved":
            self = .macPairResolved(
                try c.decode(String.self, forKey: .deviceID),
                try c.decode(Bool.self, forKey: .approved))
        case "intelligenceRequest":
            self = .intelligenceRequest(
                try c.decode(WireIntelligenceRequest.self, forKey: .intelligence))
        case "credentialNeeded":
            self = .credentialNeeded(try c.decode(WireCredentialNeed.self, forKey: .credentialNeed))
        case "credentialUpdate":
            self = .credentialUpdate(
                try c.decode(SealedCredentialEnvelope.self, forKey: .credentials))
        case "credentialRevoked":
            self = .credentialRevoked(
                try c.decode([CredentialTombstone].self, forKey: .tombstones))
        case "projectCreated":
            self = .projectCreated(try c.decode(WireProjectCreated.self, forKey: .projectCreated))
        case "runnerPoolCredential":
            self = .runnerPoolCredential(
                try c.decode(WireRunnerPoolCredential.self, forKey: .poolCredential))
        case "chatStarted":
            self = .chatStarted(try c.decode(WireChatStarted.self, forKey: .chatStarted))
        case "casts":
            self = .casts(try c.decode(CastBatch.self, forKey: .castBatch))
        case "castCatchUp":
            self = .castCatchUp(try c.decode(CastCatchUp.self, forKey: .castCatchUp))
        case "settings":
            self = .settings(try c.decode(SyncedSettings.self, forKey: .settings))
        case "intelligenceCatalog":
            self = .intelligenceCatalog(
                try c.decode(WireIntelligenceCatalog.self, forKey: .intelligenceCatalog))
        case "intelligencePreview":
            self = .intelligencePreview(
                try c.decode(WireIntelligencePreview.self, forKey: .intelligencePreview))
        case "directAnswer":
            self = .directAnswer(try c.decode(DirectPunchOffer.self, forKey: .direct))
        case "directGo": self = .directGo
        case "directDecline":
            self = .directDecline(try c.decode(String.self, forKey: .reason))
        case "agentLoginChallenge":
            self = .agentLoginChallenge(
                try c.decode(WireAgentLoginChallenge.self, forKey: .agentLogin))
        case "agentLoginResult":
            self = .agentLoginResult(try c.decode(WireAgentLoginResult.self, forKey: .agentLogin))
        case "agentAuthStatus":
            self = .agentAuthStatus(try c.decode([WireProviderAuthStatus].self, forKey: .authStatus))
        case "appEvent":
            self = .appEvent(
                namespace: try c.decode(String.self, forKey: .namespace),
                body: try c.decode(JSONValue.self, forKey: .body))
        case "viewFrames":
            self = .viewFrames(try c.decode(LiveViewFrameBatch.self, forKey: .view))
        case "viewClosed": self = .viewClosed(try c.decode(LiveViewClosed.self, forKey: .view))
        case "laneFrame": self = .laneFrame(try c.decode(LaneFrame.self, forKey: .lane))
        case "bridgeOfferReply":
            self = .bridgeOfferReply(try c.decode(BridgeOfferReply.self, forKey: .bridge))
        case "bridgeOpened": self = .bridgeOpened(try c.decode(BridgeOpened.self, forKey: .bridge))
        case "bridgeData": self = .bridgeData(try c.decode(BridgeData.self, forKey: .bridge))
        case "bridgeClosed": self = .bridgeClosed(try c.decode(BridgeClose.self, forKey: .bridge))
        case "error": self = .error(try WireError(from: decoder))
        case "pong": self = .pong
        default: self = .unknown(tag)  // forward-compatible
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: EnvelopeKey.self)
        let v2 = encoder.hydrangeaWireDialect == .v2
        switch self {
        case .welcome(let w):
            try c.encode("welcome", forKey: .t); try w.encode(to: encoder)
        case .sessionList(let list):
            try c.encode("sessionList", forKey: .t); try c.encode(list, forKey: .input)
        case .snapshot(let s):
            try c.encode("snapshot", forKey: .t); try s.encode(to: encoder)
        case .events(let b):
            try c.encode("events", forKey: .t); try b.encode(to: encoder)
        case .approvalRequested(let r):
            try c.encode("approvalRequested", forKey: .t); try r.encode(to: encoder)
        case .approvalResolved(let r):
            try c.encode("approvalResolved", forKey: .t); try r.encode(to: encoder)
        case .sessionUpdated(let s):
            try c.encode("sessionUpdated", forKey: .t); try s.encode(to: encoder)
        case .dashboard(let d):
            try c.encode("dashboard", forKey: .t); try d.encode(to: encoder)
        case .sessionDiff(let d):
            try c.encode("sessionDiff", forKey: .t); try d.encode(to: encoder)
        case .peerList(let peers):
            try c.encode("peerList", forKey: .t); try c.encode(peers, forKey: .input)
        case .meshRoster(let roster):
            try c.encode("meshRoster", forKey: .t); try c.encode(roster, forKey: .roster)
        case .transferAccept(let a):
            try c.encode("transferAccept", forKey: .t); try c.encode(a, forKey: .accept)
        case .transferReject(let r):
            try c.encode("transferReject", forKey: .t); try c.encode(r, forKey: .reject)
        case .transferReady(let id):
            try c.encode("transferReady", forKey: .t); try c.encode(id, forKey: .transferID)
        case .transferCommitted(let id):
            try c.encode("transferCommitted", forKey: .t); try c.encode(id, forKey: .transferID)
        case .transferChunkAck(let ack):
            try c.encode("transferChunkAck", forKey: .t); try c.encode(ack, forKey: .ack)
        case .hydrangeaHeads(let reply):
            try c.encode(v2 ? "hydrangeaHeads" : "carbonHeads", forKey: .t)
            try c.encode(reply, forKey: v2 ? .hydrangeaHeadsV2 : .hydrangeaHeads)
        case .hydrangeaHeadAdvanced(let head):
            try c.encode(v2 ? "hydrangeaHeadAdvanced" : "carbonHeadAdvanced", forKey: .t)
            try c.encode(head, forKey: v2 ? .hydrangeaHeadV2 : .hydrangeaHead)
        case .hydrangeaStorageChanged(let presence):
            try c.encode("hydrangeaStorageChanged", forKey: .t)
            try c.encode(presence, forKey: .hydrangeaStorage)
        case .hydrangeaManifestData(let data):
            try c.encode(v2 ? "hydrangeaManifestData" : "carbonManifestData", forKey: .t)
            try c.encode(data, forKey: v2 ? .hydrangeaBlobV2 : .hydrangeaBlob)
        case .hydrangeaManifestUnavailable(let un):
            try c.encode(v2 ? "hydrangeaManifestUnavailable" : "carbonManifestUnavailable", forKey: .t)
            try c.encode(un, forKey: v2 ? .hydrangeaUnavailableV2 : .hydrangeaUnavailable)
        case .hydrangeaShardData(let data):
            try c.encode(v2 ? "hydrangeaShardData" : "carbonShardData", forKey: .t)
            try c.encode(data, forKey: v2 ? .hydrangeaBlobV2 : .hydrangeaBlob)
        case .hydrangeaShardUnavailable(let un):
            try c.encode(v2 ? "hydrangeaShardUnavailable" : "carbonShardUnavailable", forKey: .t)
            try c.encode(un, forKey: v2 ? .hydrangeaUnavailableV2 : .hydrangeaUnavailable)
        case .hydrangeaLockDecision(let decision):
            try c.encode(v2 ? "hydrangeaLockDecision" : "carbonLockDecision", forKey: .t)
            try c.encode(decision, forKey: v2 ? .hydrangeaLockDecisionV2 : .hydrangeaLockDecision)
        case .hydrangeaLockTryDecision(let decision):
            try c.encode("hydrangeaLockTryDecision", forKey: .t)
            try c.encode(decision, forKey: .hydrangeaLockTryDecision)
        case .hydrangeaLockLedgerAdvanced(let head):
            try c.encode(v2 ? "hydrangeaLockLedgerAdvanced" : "carbonLockLedgerAdvanced", forKey: .t)
            try c.encode(head, forKey: v2 ? .hydrangeaHeadV2 : .hydrangeaHead)
        case .transcriptChunk(let chunk):
            try c.encode("transcriptChunk", forKey: .t)
            try c.encode(chunk, forKey: .transcriptChunk)
        case .transcriptFetchComplete(let done):
            try c.encode("transcriptComplete", forKey: .t)
            try c.encode(done, forKey: .transcriptComplete)
        case .transcriptUnavailable(let un):
            try c.encode("transcriptUnavailable", forKey: .t)
            try c.encode(un, forKey: .transcriptUnavailable)
        case .toolSummaries(let batch):
            try c.encode("toolSummaries", forKey: .t)
            try c.encode(batch, forKey: .toolSummaries)
        case .transcriptReverted(let reverted):
            try c.encode("transcriptReverted", forKey: .t)
            try c.encode(reverted, forKey: .reverted)
        case .relayMembership(let m):
            try c.encode("relayMembership", forKey: .t); try c.encode(m, forKey: .membership)
        case .pairingCode(let qr):
            try c.encode("pairingCode", forKey: .t); try c.encodeIfPresent(qr, forKey: .qr)
        case .macPairRequested(let req):
            try c.encode("macPairRequested", forKey: .t); try c.encode(req, forKey: .macPairRequest)
        case .macPairResolved(let deviceID, let approved):
            try c.encode("macPairResolved", forKey: .t)
            try c.encode(deviceID, forKey: .deviceID)
            try c.encode(approved, forKey: .approved)
        case .intelligenceRequest(let request):
            try c.encode("intelligenceRequest", forKey: .t)
            try c.encode(request, forKey: .intelligence)
        case .credentialNeeded(let need):
            try c.encode("credentialNeeded", forKey: .t)
            try c.encode(need, forKey: .credentialNeed)
        case .credentialUpdate(let envelope):
            try c.encode("credentialUpdate", forKey: .t)
            try c.encode(envelope, forKey: .credentials)
        case .credentialRevoked(let tombstones):
            try c.encode("credentialRevoked", forKey: .t)
            try c.encode(tombstones, forKey: .tombstones)
        case .projectCreated(let outcome):
            try c.encode("projectCreated", forKey: .t)
            try c.encode(outcome, forKey: .projectCreated)
        case .runnerPoolCredential(let credential):
            try c.encode("runnerPoolCredential", forKey: .t)
            try c.encode(credential, forKey: .poolCredential)
        case .chatStarted(let outcome):
            try c.encode("chatStarted", forKey: .t)
            try c.encode(outcome, forKey: .chatStarted)
        case .casts(let batch):
            try c.encode("casts", forKey: .t)
            try c.encode(batch, forKey: .castBatch)
        case .castCatchUp(let catchUp):
            try c.encode("castCatchUp", forKey: .t)
            try c.encode(catchUp, forKey: .castCatchUp)
        case .settings(let settings):
            try c.encode("settings", forKey: .t)
            try c.encode(settings, forKey: .settings)
        case .intelligenceCatalog(let catalog):
            try c.encode("intelligenceCatalog", forKey: .t)
            try c.encode(catalog, forKey: .intelligenceCatalog)
        case .intelligencePreview(let preview):
            try c.encode("intelligencePreview", forKey: .t)
            try c.encode(preview, forKey: .intelligencePreview)
        case .directAnswer(let offer):
            try c.encode("directAnswer", forKey: .t)
            try c.encode(offer, forKey: .direct)
        case .directGo:
            try c.encode("directGo", forKey: .t)
        case .directDecline(let reason):
            try c.encode("directDecline", forKey: .t)
            try c.encode(reason, forKey: .reason)
        case .agentLoginChallenge(let challenge):
            try c.encode("agentLoginChallenge", forKey: .t)
            try c.encode(challenge, forKey: .agentLogin)
        case .agentLoginResult(let result):
            try c.encode("agentLoginResult", forKey: .t)
            try c.encode(result, forKey: .agentLogin)
        case .agentAuthStatus(let statuses):
            try c.encode("agentAuthStatus", forKey: .t)
            try c.encode(statuses, forKey: .authStatus)
        case .appEvent(let namespace, let body):
            try c.encode("appEvent", forKey: .t)
            try c.encode(namespace, forKey: .namespace)
            try c.encode(body, forKey: .body)
        case .viewFrames(let batch):
            try c.encode("viewFrames", forKey: .t); try c.encode(batch, forKey: .view)
        case .viewClosed(let closed):
            try c.encode("viewClosed", forKey: .t); try c.encode(closed, forKey: .view)
        case .laneFrame(let frame):
            try c.encode("laneFrame", forKey: .t); try c.encode(frame, forKey: .lane)
        case .bridgeOfferReply(let reply):
            try c.encode("bridgeOfferReply", forKey: .t); try c.encode(reply, forKey: .bridge)
        case .bridgeOpened(let opened):
            try c.encode("bridgeOpened", forKey: .t); try c.encode(opened, forKey: .bridge)
        case .bridgeData(let data):
            try c.encode("bridgeData", forKey: .t); try c.encode(data, forKey: .bridge)
        case .bridgeClosed(let close):
            try c.encode("bridgeClosed", forKey: .t); try c.encode(close, forKey: .bridge)
        case .error(let e):
            try c.encode("error", forKey: .t); try e.encode(to: encoder)
        case .pong:
            try c.encode("pong", forKey: .t)
        case .unknown(let tag):
            try c.encode(tag, forKey: .t)
        }
    }
}

/// Enforce §7.2(a)'s "a start request carries its correlation id".
///
/// `StartChatRequest.requestID` stays optional in the *type* so a v1 peer's nil-id frame still
/// decodes — the decode-both doctrine of §7 — and so the field keeps its shape for the monorepo
/// twins. The requirement lives on the encode side instead, where the dialect is known.
private func requireStartChatRequestID(
    _ request: StartChatRequest, verb: String, in container: KeyedEncodingContainer<EnvelopeKey>
) throws {
    guard request.requestID == nil else { return }
    throw EncodingError.invalidValue(
        request,
        EncodingError.Context(
            codingPath: container.codingPath,
            debugDescription:
                "ClientMsg.\(verb) requires StartChatRequest.requestID; a remote-control start "
                + "with no correlation id is the v1-only ClientMsg.startChat arm."))
}
