# Node tenancy: many programs on one Hydrangea node, or on many

Status: PLANNED, 2026-11-08. Scouted read-only at `nucleic/tidy-coral-lynx-jkxd` `276df7bdee`; nothing built. The credential
vault this plan carries a scope for is planned separately in `HYDRANGEA_CREDENTIAL_VAULT_PLAN.md`.

Programs other than the Nucleic app (a headless agent product, a script, a CI bot) get the same mesh and the same Nucleic data,
on the Mac that runs Nucleic or on a machine attached to another install. Stage 1 makes `hydrangead` the shared local daemon:
its control socket becomes multi-client, it grows a view, dispatch and runner surface, and every such program appears in the
user's mesh as a separate `headless` device under today's identity model, held as a non-transitive **guest** with four grants
the user picks at pairing (view, dispatch, runner, receive credentials). Stage 2 pulls forward the post-D2 option: the app itself
becomes a client of the machine's one `hydrangead`, so the app and every headless product share one identity, one store and one
lock table, with the in-process node kept as the fallback. Sixteen waves, ~52 eng-days for Stage 1 and ~44 for Stage 2, fifteen
owner decisions with defaults.

> **Owner goal (2026-11-08).** "Multiple discrete programs on the same machine can use the same Hydrangea node daemon, or use
> separate daemons, so that something like a headless agent product running on the same machine as Nucleic, or on a machine
> attached to another Nucleic install, can access Nucleic data and the same mesh for dispatching and so on."

> **Owner decisions (2026-11-08).**
>
> 1. **Staged, both.** Stage 1: external programs attach to a local `hydrangead` over its control socket (or run their own
>    `hydrangead`, or embed a node) and appear as separate mesh devices under today's identity model. Stage 2: pull forward the
>    post-D2 option in which the Nucleic app itself becomes a client of the machine's single `hydrangead`, so the app and
>    headless products share one identity, store and lock table. This supersedes the proposal in platform plan open question 3
>    (`HYDRANGEA_PLATFORM_PLAN.md:3074-3076`: "attaching to a local `hydrangead` waits until after D2") and the "later option"
>    sentence of D2 (`:1969-1971`) as to timing; Stage 2 still builds on what D2 finishes (§5.6).
> 2. **All four rights, each a scope the user grants at pairing.** A third-party headless agent product may hold: **view**
>    sessions and data (sessions, transcripts, presence, shared state, project settings); **dispatch** work to Macs (start and
>    steer sessions, mesh-ranked placement); act as a **runner** (publish a runner presence card, hold projects and worktrees,
>    receive sealed project keys and Git bundles on consent); **receive credentials** (sealed OAuth logins, API keys and the new
>    credential vault entries) to act on the user's behalf off the Mac.
> 3. **The vault is separate.** The credential vault is planned in `HYDRANGEA_CREDENTIAL_VAULT_PLAN.md` (Hydrangea-owned, no
>    Nucleic required). This plan carries only the "receive credentials" scope and the device kind that can hold it.

> **Owner decisions (2026-11-08, second round).**
>
> e. **`hydrangead`'s default `PeerKind` becomes `headless`.** Existing runner boxes keep `cloud` only by setting
>    `node.kind = cloud` explicitly. Migration: a one-line config change on each of the owner's runner boxes, made before they
>    run a T2 build; exact-`.cloud` project-key delivery depends on it (§3.4). **Relaxed 2026-11-10 by decision l:** an install that
>    already has an identity and no `node.kind` keeps `cloud`; the explicit setting is still the way to choose a kind.
> f. **Secrets are never typed through host-side synthetic keystrokes.** A fill is set only through the guest accessibility agent
>    after it attests the field, with the host blocking other input meanwhile; an app with no accessible secure field falls back to
>    operator handoff. Recorded here for completeness; the vault plan carries it.
> g. **Tier B is a separate hardened macOS base image** (non-admin `agent` user, lockdown profile: no exec tool for the session,
>    DevTools and scripting disabled). Sessions that hold standing-grant fills boot from it; today's base is unchanged. Vault plan
>    work.

> **Owner decisions (2026-11-10, third round).**
>
> h. **The §6 wire and SDK changes are approved, except item 11.** Items 1 to 10 and 12 are approved: `PeerKind` `headless`;
>    optional `trust` and `grant` on `PairedDevice` and roster entries; the signed `GuestGrant` record and the `guest-grant/v1`
>    corpus; `Hello.requestedGrants` and `Welcome.grant`; `canHoldGuests`; `WireSessionSummary.startedByDeviceID`;
>    `RunnerPresence.isolation`; the dispatch delegate split; the new `hydrangead-control/v1` verbs with `hello.clientVersion`,
>    `welcome.client` and the error codes; the JSON-lines socket with its CDDL schema; and the app UI item. Item 11,
>    `hydrangead-control/v2` for Stage 2, is not approved yet: it comes back to the owner when Stage 2 is designed in detail. The
>    `HydrangeaLockClient` seam in item 8 is Stage 2 work and waits with it. T1 starts in the next wave.
> i. **All 15 §11 open decisions are accepted with their defaults as written.**
> j. **In-guest typing is allowed (clarifies decision f).** Decision f bans host-side synthetic keystrokes only. When a field
>    cannot be set through accessibility, the guest agent may type into the attested process with `CGEventPostToPid`, after
>    focusing the field, under the workspace input lock, re-checking focus afterwards. The vault plan carries the detail (§3.7).
> k. **Refresh-token rotation (platform open question 8).** The owner's own member `hydrangead` hosts and runner boxes may take
>    the refresh lease and send rotations back sealed, so unattended meshes keep working. Guests stay access-only, with the
>    granting Mac re-sealing before expiry (§11 decision 4).

> **Owner decisions (2026-11-10, second round, afternoon; wave T2).** All three were answered with the recommended option.
>
> l. **Sticky kind for existing `hydrangead` installs.** An install that already has an identity and no `node.kind` in its config
>    keeps `cloud` and logs a warning to set it explicitly; fresh installs default to `headless`. This relaxes decision e, which
>    made `cloud` come only from setting `node.kind` explicitly. Decision e's text above is kept as the earlier decision.
> m. **Two SDK additions outside the text approved earlier that day (§6 items 5 and 13), both APPROVED.** (1) `canHoldGuests` is
>    also on the dialing side's `Hello` (`WireClientCapabilities.canHoldGuests`), because a host otherwise never learns that a
>    peer which dialed it can hold guest entries. (2) Additive, defaulted Swift API for pairing as a guest and editing grants:
>    `joinMesh(with:requestedGrants:requireGuestHolder:)`, `updateGuestGrant(deviceID:terms:)`, `receivedGrants()`, extra pairing
>    request and response fields, and `SyncHostBridge.decideInboundPairing` with a default implementation.
> n. **Gap defaults for T2, ACCEPTED.** A `headless` device with no verified grant is pinned as a guest at view scope and its
>    connection is refused until a Mac confirms it. `hydrangead pair` refuses a host without `canHoldGuests` only when grants are
>    requested. A received grant is kept in a local file, `received-grants.json` under the node's persistence root, and never goes
>    on the wire. `hydrangead` never issues grants: as an accepting host it approves an inbound `headless` device as a member or
>    declines. (The vault V1 defaults accepted in the same round are in `HYDRANGEA_CREDENTIAL_VAULT_PLAN.md` §10.)

> **Owner decisions (2026-11-11; the external agent gateway, Track G).** Given with the approval of Track G
> (`HYDRANGEA_EXTERNAL_AGENT_GATEWAY_PLAN.md`); the ones that touch this plan are recorded here. D4, D5 and D8 are in the vault and
> gateway plans.
>
> o. **Placement (D2).** Gateway waves ride with Track T items: G0 beside T3, G1 with T8, G3 with T4, and G4's Mac half in T5's
>    build (§7). The gateway is a separate device paired as a guest over the mesh; it adds no remote control socket (§1).
> p. **Every guest-started session is tainted (D3).** For any guest product and not only the gateway, a session started by a guest
>    device runs on the Mac under the restricted tainted profile: sandboxed container required, no host or VM tools, never Auto,
>    egress allowlist, work only on `ext/<connector>/` branches, no publishing. The Mac half ships in the same build as T5's
>    Mac-side guest start gate, so no Mac build accepts an unrestricted guest start. This changes the approved T5 behaviour (§3.7:
>    the gate checked only scope, grant and project) and adds to those checks.
> q. **A fifth grant, `workspace.lease` (D6).** Machine lending is expressed as a new signed `DeviceGrant`. The Mac's lease grantor
>    enforces it, and Macs on older builds fail closed (§3.3).
> r. **The gateway's wire items are staged (D7).** G-W6 and G-W7 are approved; G-W1 and G-W2 are to be approved before T5 starts;
>    the rest return after the G0 spike (§6 note).

**History.** SDK plan decision 2026-08-12 (KG `HydrangeaSDKPlan` obs 358): "Nucleic is to become a GUI client of the Hydrangea
system". 2026-08-14 (obs 690): `hydrangead` as a reverse-RPC companion executor, superseded on 2026-10-08 by plugins in the SDK
(D1 plan inputs). D2 kept the app's in-process node (`PLAN:1969-1971`). This plan makes the 2026-08-12 direction concrete and
dates it.

---

## 1. Goal, non-goals and tenants

**Goal.** Any program on any machine the user controls, or that the user explicitly admits, reaches the user's mesh through a
Hydrangea node with exactly the rights the user granted, and nothing more. On a Mac that runs Nucleic, the program and the app
coexist without wedging each other's store, locks, ports or git. Stage 2 makes that Mac one device, not two.

**Tenants and attach modes.** A *tenant* is a program that uses Hydrangea on a machine. It attaches one of three ways:

| Mode | How | Mesh identity | Stage |
|---|---|---|---|
| A. Client of a shared daemon | connects to the local `hydrangead` control socket | the daemon's device; clients are told apart locally (§3.2) | 1 (and the app itself in 2) |
| B. Own daemon | runs its own `hydrangead` with its own `persistenceRoot` | its own device | 1 |
| C. Embedded node | links `HydrangeaNode` with `HydrangeaPersistenceRuntime.live(root:)` | its own device | 1 |

All three meet the mesh as a `headless` device (§3.4). Rights attach to the *device*; a daemon in mode A divides its device's
rights among its local clients by its own client policy (§3.2), so two products on one daemon are one guest to the Macs.

**Non-goals.** iPhones are unchanged. No multi-user Mac (two macOS accounts sharing one daemon) beyond what `control.allowedGroups`
already allows. No remote control socket: the control endpoint stays local; a remote program pairs over the mesh. No delegated or
sub-identity keys (one device, one static key, as today). No change to the Noise handshake, the relay, or `protocol-abi` vectors
that exist today (every wire change is additive, §6). The vault's own storage, UI and sync are the vault plan's. Stage 2 does not
move product state (projects, transcripts, Orchestra, nvrsion) into the SDK; it moves the node's process boundary.
Added 2026-11-11: the external agent gateway (`HYDRANGEA_EXTERNAL_AGENT_GATEWAY_PLAN.md`, Track G) is a separate device paired as a
guest over the mesh; it adds no remote control socket.

## 2. Current behaviour (verified at 276df7bdee)

**File key.** App: `Sources/NucleicCore/`; daemon: `hydrangea/Sources/{hydrangead,HydrangeadCore,HydrangeadControl}/`; mesh:
`hydrangea/Sources/HydrangeaMesh/`; node: `hydrangea/Sources/HydrangeaNode/`; wire: `hydrangea/Sources/HydrangeaProtocol/Sync/`.
D1 = `HYDRANGEA_HYDRANGEAD_D1_PLAN.md`; PLAN = `HYDRANGEA_PLATFORM_PLAN.md`; SDK = `HYDRANGEA_SDK_DESIGN.md`; S = `HYDRANGEA_SHARED_STATE_S_PLAN.md`;
PAIRING = `docs/MAC_TO_MAC_PAIRING_DESIGN.md`; SHARDING = `HYDRANGEA_SHARDING.md`.

**The app's node is in-process and has no local door.**
- `AppStore.hydrangeaNodeForStart` builds `HydrangeaNode` with profile `.full`; the app is every delegate
  (`AppStore+HydrangeaNode.swift:333-468`). The node borrows the app's one `lockManager` and `mirrorStore`; the comment at
  `:425-430` makes a second lock table a compile error ("`lockEngine` is deliberately undefaulted upstream").
- The app exposes no local IPC into its node. Its control sockets (`<dataRoot>/run/<container>.sock`, `ControlSocketServer`,
  HTTP/1.1 over NIO, a bearer token per lease, a flock claim per path, `peer_pid` as telemetry only, KG `ControlSocketUnixClaim`)
  serve agent containers, leased by `NucleicToolEndpoint`.

**`hydrangead` is a real daemon with a single-tenant control socket.**
- It composes a workspace host, the SDK `ToolEndpointServer` on `tools.sock`, `WorkspaceExecAdapter`, the four agent plugins,
  `HydrangeadSessionController` and its own headless node (profile `.headless`, `alwaysOnHint` true, `dispatch` nil, a fail-closed
  empty durability source, and presence kind `cloud` by default, `HydrangeadConfiguration.swift:133`) (KG `Hydrangead` obs 4157; D1 §3.2-§3.17). Version 0.4.0; a `.deb` and systemd unit; a launchd plist at
  `hydrangea/packaging/launchd/xyz.blakeslee.hydrangea.hydrangead.plist`, a system LaunchDaemon as `_hydrangead`, "Not exercised
  on macOS in slice 7".
- Control v1 at `runtimeDirectory/control.sock`: a 4-byte length, then one deterministic CBOR map `{t, id, body}`; `hello`
  (whose `client` is "a free-form client name for the daemon's log", `ControlMessages.swift:37-49`) and `welcome`; 20 request tags
  incl. `sessionEvents` (long-poll); corpus `hydrangea/fixtures/hydrangead-control/v1` (each vector as `.cbor.hex` and `.json`).
  Auth is kernel peer credentials (`SO_PEERCRED`, `LOCAL_PEERCRED`): own euid or `control.allowedGroups`; socket 0600 or 0660; no
  token (D1 §3.5); `welcome.peer` already echoes uid, gid, pid and the grant (`sameUser` or `group`). Every connected caller sees and may act on every session, lease and approval.
- Gaps that matter here: `HydrangeadNodeControl` throws `unsupported` for `releaseLocks`, `createProject` and `integrate`
  (`HydrangeadNodeControl.swift:99`, `:114-115`, `:128-129`); there are no projects or worktrees; `publishPresenceNow` returns early
  without a dispatch delegate (`HydrangeaNodePresence.swift:21-24`), so no runner card; an inbound `startChat` with a `requestID`
  answers "This host can't accept mesh dispatches." (`HydrangeaNodeDispatch.swift:467`, `HydrangeaServerBridgeAdapter.swift:552`,
  `SyncHostBridge.swift:692`); `startChatDirect` (the phone path) works. `HydrangeadContainerExecProvider` exists only on rung 2
  (hydrangeaOS kernel gate, uid 0, crun; KG obs 4229), so a Darwin `hydrangead` places every session on the host. Run leases (C5
  P11) host a borrower's run on rung 2 only. `nucleicd`, the full-AppStore headless host, is what D2 retires.
- The node already folds what a view needs: `HydrangeaNode.Event.peersChanged(HydrangeaPeerSnapshot)` carries one `MeshPeer` per
  peer with `kind`, `grantedScope`, `sessions: [WireSessionSummary]`, `dashboard` and `appFacets`
  (`HydrangeaNodeClient.swift:9-33`, `:212-214`), plus `runnerPresenceChanged`; the facade has `openRemoteSession`, `openLiveView`,
  `sendRemoteInput`, `sendCommand` and `startDirectChat`. `hydrangead` consumes none of these today (its only `for await` drains
  gate events, `HydrangeadDaemon.swift:284`).

**Identity and trust.**
- One device is one Curve25519 static key plus one Ed25519 signing key (`SecureChannel.swift:13-41`); `hostID` = SHA-256 of the
  static key; pairing pins it (Noise IK, XXpsk0). The app keeps its identity in the data-protection Keychain (access group
  `L7UDTQ6F5W.xyz.blakeslee.nucleic`, `KeychainOwnedAccess.swift:39`) with a 0600 mirror; `hydrangead` and embedded nodes keep
  0600 files under their own root (`HydrangeaPersistenceRuntime.live(root:)`; KG obs 4256). Two identities over one store wedge
  every lock, because the lock ledger is single-writer and stamped with the writing host ID (SHARDING §17.2, §17.3).
- `PeerKind` is an **open** `RawRepresentable` string with `mac`, `iphone`, `cloud`; an unknown kind decodes to its raw value;
  `canOwnSessions` is `mac || cloud` (`PeerTypes.swift:6-26`). It is self-declared in `Hello.deviceKind`.
- `DeviceScope` is a **closed** `String` enum `view < approve < control` (`WireMessages.swift:28-41`): a new case throws on decode
  in every older build. It is granted at pairing and gates every verb; session transfer needs control plus `canOwnSessions`.
- **Roster trust is transitive.** `MeshRosterMerge.apply` auto-pins any unknown member a trusted peer introduces **at control
  scope** ("matching a directly-paired Mac"), lets gossip update an existing pin's `kind` and capabilities, and checks
  `hostID == sha256(staticKey)` only for kinds that `canOwnSessions` (`MeshRosterMerge.swift:17-27`, `:49-53`, `:62-65`, `:84-93`).
  Every host pushes its whole roster (members and tombstones) to every client that advertises `canSyncRoster`
  (`ConnectionHandler.swift:660-665`, `SyncHost.swift:1064-1089`). Pairing into any member joins the whole group.
- `WireCapabilities` is a closed struct of ~44 Bools (`WireMessages.swift:173`). Under `OwnerCapabilityGating` (KG obs 3190), product
  verbs advertise in the Nucleic facet `com.nucleic.commands`, and SDK bits change only with owner approval. `BackendID` is a closed
  wire enum (`.acp` is the third-party escape hatch). `CredentialKind` is an open `RawRepresentable` string
  (`RunnerMessages.swift:341-364`).

**Data, and what is single-process.**
- `NucleicPaths.dataRoot` (`~/Library/Application Support/Nucleic`): `nucleic.sqlite` (GRDB `DatabasePool`: sessions, resuscitation
  activation, cast, legacy dispatch, `nash_event`), the Hydrangea store (`carbon/` or `hydrangea/store`: encrypted shards,
  `heads.json`, retention, dispatch `queue.json`, the lock ledger, key custody), per-project `knowledge.sqlite`.
- In-process actors with no cross-process lock: `HydrangeaShardStore`, the GC window, the sync lease, the compaction ledger. Key
  custody uses flock plus a per-process coordinator (KG `HydrangeaKeyCustody` obs 2603). `GitSpawnGate` (max 6) is process-wide
  (`HydrangeaCore/Support/GitRunner.swift:1553`). Lanes assume one owner per worktree path.

**What a paired peer gets, by scope and kind.** View: the session list, `sessionUpdated`, `streamTranscript`, dashboards. Runner
presence cards ride the cast. Lanes need `canFollowLanes` and Mac kind (B9 §3.3). S3 project settings come from Mac senders only;
S1/S2 views answer `.forbidden` unless the opener is `.mac` or `.cloud` (S §3). Retention roots, workspace leases, durability shards
(placement members, `canServeHydrangea`). Credentials seal only to recipients with `kind.canOwnSessions`, then by an exact-kind switch
(`AppStore.managedCredentialKinds`, `AppStore.swift:25560-25570`): Macs get the Git bundle and `macSyncedKinds`
(`CredentialLineage.swift:21-23`), `.cloud` runners the Git bundle and, when offered, the project-key bundle, and any other kind
nothing; runners pull provider logins with their own `credentialNeeded` (KG `ManagedGitDeviceConvergence` obs 1751); Git bundles and Track S records come from Mac senders;
`hydrangead` refuses `hydrangeaProjectKeyBundle` (KG `HydrangeadCredentialDelegate` obs 4721) and takes per-dispatch keys only
through the consent path (KG `PerDispatchProjectKeyDelivery`).

**Dispatch.** `HydrangeaNode.dispatch(chat:)` ranks `RunnerPresence` cards (`MeshDispatchScorer`), parks in `FileMeshDispatchStore`
and sends `startChat` with a `requestID`. It needs a whole `HydrangeaDispatchDelegate` (`runDispatchedChat`, `materializeProject`,
`placementFacts`, `recaptureForDispatch`, `presenceCard`, `dispatchStore`, `rebalanceCandidates`, `didRebalanceSession`; only
`canMaterializeProjectsNow` and `sealProjectKeys` have defaults, `HydrangeaDispatchDelegate.swift:63-139`). Inbound needs control
scope. There is no pull or claim model.

**Same-machine collisions.** The app's LAN port lives in UserDefaults `nucleic.sync.lanPort` behind a channel-scoped stable port
(PAIRING §3); `hydrangead` keeps `<root>/hydrangea/legacy/lan-port` (KG obs 4358); a second process on a taken port gets an
ephemeral one. Bonjour is Darwin-only (SDK §11). Control-socket paths are flock-claimed. The Keychain group needs Team-ID signing,
so a third-party binary cannot read the app's identity or escrowed keys. The app is not App-Sandboxed, so any same-user process
reads its files. The `hydrangea` package (incl. `hydrangead`) builds on Linux; `NucleicCore` (projects, worktrees,
`SessionController` transcript writers) does not.

## 3. Design: Stage 1 (separate devices; `hydrangead` as the shared local daemon)

### 3.1 Shape

```
  same machine                                   the user's mesh
  +------------------------------+
  | product A -+                 |   Noise IK    +-----------+
  | product B -+- control.sock - hydrangead -----+ octopus   |  (member Mac, Nucleic)
  | script   --+  (+ json.sock)  |  (guest,      | atlas     |  (member Mac, Nucleic)
  |                              |   headless)   | iPhone    |
  | Nucleic.app (own node) ------+---------------+           |
  +------------------------------+               +-----------+
```

The app's node and `hydrangead` are two devices that pair like any other two (loopback works: the app's listener binds every
interface). A product that embeds a node (mode C) is a third device. Nothing in Stage 1 lets two processes open one store.

### 3.2 Multi-client control socket

- **Client identity.** Kernel peer credentials stay the authentication (uid, gids, pid). `hello.client` becomes the *declared
  client name*: a reverse-DNS string (`com.example.agent`), validated `[A-Za-z0-9.-]{1,128}`; a non-conforming legacy string maps to
  `legacy.<sanitized>` and keeps today's behaviour. New optional `hello.clientVersion`. On Darwin the listener also reads the
  peer's audit token (`LOCAL_PEERTOKEN`) and, when a client entry pins a Team ID, checks the peer's code signature against it
  (`SecCodeCopyGuestWithAttributes`, then a designated-requirement check); on Linux `/proc/<pid>/exe` is logged as telemetry only
  (racy, not an authenticator). The `welcome` gains an optional `client` record: the resolved name and the client's rights
  (the grant, `sameUser` or `group`, is already in `welcome.peer`).
- **Client registry and admission.** `<stateDirectory>/clients.json` (0600) lists approved clients: name, allowed uids or groups,
  optional Team ID, and a rights subset of the device's grants (`sessions.own`, `sessions.all`, `mesh.view`, `mesh.dispatch`,
  `runner.admin`, `credentials.status`, `credentials.read`, `pairing.admin`, `operator`). An unknown name from an admitted peer is
  recorded as *pending* and may use only today's v1 verbs, restricted to its own sessions and leases; the mesh verbs answer a new
  error code `clientNotApproved`. The operator approves with `hydrangead clients approve <name> [--rights ...]` (or an
  `operator`-right client calls `clientApprove`). Caps: 64 clients, 8 connections per client, 16 open long-polls per connection,
  256 in all; past a cap, `error busy`. Default config keeps today's single-tenant behaviour for a same-uid caller that sends no
  conforming name, so existing scripts and the runner control plane keep working.
- **Ownership.** Each session and lease records the client that opened it. `sessionInput`, `sessionStop` and `leaseRelease` are
  allowed to the owning client, to a client with `sessions.all`, or to `operator`. `sessions` and `approvals` list the caller's own
  unless it holds `sessions.all`. A client's disconnect releases nothing (sessions survive, as they survive a daemon restart, D1
  finding 29); its leases are released after a 60 s grace unless it reconnects under the same name and uid.
- **Approval routing.** An approval belongs to its session; it is offered to the owning client first and to every `sessions.all`
  client. Resolution keeps PAIRING's invariants: the request ID is the identity and the first decision wins; a later answer gets
  `approvalResolved {outcome: alreadyResolved}`. Approvals for sessions a mesh peer started on this daemon go to `sessions.all`
  clients and to the peer, as today.
- **`sessionEvents` fan-out.** Already cursor-based per reader (D1 §3.12), so N clients read one session independently; the change
  is the per-connection and global long-poll caps and fair wake-up (one wake per append per waiter, no busy re-poll).
- **Pairing verbs** (`pairingOpen`, `pairingRespond`, `pairedDeviceRevoke`) require `pairing.admin`: a product must not admit
  devices to the daemon it shares with another product.

### 3.3 Grants: why grant bits and not more scopes

Extending `DeviceScope` fails twice: it is a closed enum, so a new raw value throws in every older build's `PairedDevice`, `Hello`
(`scopeClaim`) and `Welcome` (`grantedScope`) decode (roster `MeshMember`s carry no scope); and its total order cannot say "receive credentials but not dispatch". So `DeviceScope` stays the coarse floor
every verb already checks, and a guest carries an additional set of **grants**, an open `RawRepresentable` string set like
`PeerKind`:

| Right (decision 2) | Grant | Scope floor on the serving Mac | What it opens |
|---|---|---|---|
| View | `mesh.view` | `view` | session lists, transcripts, dashboards, presence, the guest-safe shared values, read-only project settings, for the granted projects |
| Dispatch | `mesh.dispatch` | `control` | `startChatDirect`, `startChat` with a `requestID`, input, interrupt, stop, approvals on sessions it started |
| Runner | `mesh.runner` | `control` | being ranked as a runner, receiving sealed project keys per dispatch on consent and Git bundles for those projects, owning dispatched sessions |
| Receive credentials | `credentials.receive` | `approve` | sealed credentials of the kinds listed in the grant (§3.9) |

A grant also carries `projects` (a list of repo identities, the S3 key, or `all`) and, for `credentials.receive`, `kinds`. A
member's pin has no grants and behaves exactly as today. A guest's scope floor is the highest floor its grants need.

*Update 2026-11-11 (owner decision D6):* a fifth grant, `workspace.lease`, is decided for machine lending and is specified with the
gateway plan's G-W3. T2 landed `DeviceGrant` as an open string set, so the new value decodes on T2 and later builds and fails
closed there until a Mac's lease grantor honours it, and Macs on older builds fail closed. The exact semantics return after the
G0 spike.

**Trust decides, not kind.** `Hello.deviceKind` is self-declared, so a third-party program can claim `cloud` or `mac`. A guest's
rights are its grants and nothing its declared kind would otherwise imply; §3.4 lists the recipient sites where guest status
overrides kind.

**The grant record.** `GuestGrant {deviceID, grants, projects, kinds, revision, grantedBy, grantedAt, signature}`: canonical CBOR,
signed with the granting Mac's Ed25519 signing key. Any member Mac verifies it against `grantedBy`'s pinned signing key, so a guest
cannot forge or widen its own grant through gossip, and every Mac enforces the same grant without a shared database. A higher
`revision` from any member Mac replaces a lower one; a revocation is a tombstone, which dominates as today. Edits happen on any
member Mac (decision 6).

### 3.4 The `headless` device kind

- **New raw value `PeerKind.headless`** for every non-app node that is not the owner's Hydrangea Cloud runner (which stays
  `.cloud`). Today `hydrangead`'s `node.kind` defaults to `cloud` (§2); from T2 the default is `headless` (owner decision e), and the
  owner's runner boxes keep `cloud` only by setting `node.kind = cloud` explicitly, a one-line config change each, which exact-`.cloud`
  project-key delivery depends on. It is an open
  string, so an old build decodes it, labels it "Headless" through `displayName`'s default branch and
  treats it as not owning sessions: fail-closed (no transfer, no Git bundle, no credential).
  *Correction 2026-11-10 (decision l, second round): 'from T2 the default is `headless`' holds for fresh installs only. An install
  that already has an identity and no `node.kind` keeps `cloud` and logs a warning (sticky kind, recorded in
  `<stateDirectory>/node-kind`), so the owner's runner boxes need no config change; boxes running `nucleicd` are unaffected.*
- **Trust is a separate axis:** `trust: member | guest` on `PairedDevice` and `MeshMember` (absent means member). The owner's own
  headless box may be paired as a member at control scope, exactly as a `hydrangead` is today; a third-party product is paired as a
  guest. The pairing sheet asks member or guest for **every** new device, whatever kind it declares, and defaults to guest for
  anything that is not a Mac the user recognises (§4).
- **Guest overrides kind at every recipient site.** For a guest, a declared `mac` or `cloud` counts for nothing: `mayOwnSessions`
  (below); `managedCredentialKinds` and the exact-`.cloud` project-key and Git bundle delivery (`HydrangeaCredentialDelegate`), which
  check trust before kind and give a guest only what its grant names (§3.9); session transfer (a guest is never a transfer target;
  it owns only sessions dispatched to it under `mesh.runner`); dispatch acceptance (a guest's card is ranked only with `mesh.runner`);
  lane and mirror serving (never, whatever the kind); and the vault's automatic admission of executor classes (only on member Macs,
  vault plan §3.4). A device declaring `cloud` and paired as a guest with no grants receives no bundle, no keys and no transfer.
- **Owning sessions.** New builds compute `PairedDevice.mayOwnSessions`: for a member, true for `kind.canOwnSessions` or a `headless`
  kind; for a guest, true only when it holds `mesh.runner`, whatever its kind. Every site that tests `kind.canOwnSessions` for a
  *recipient* (transfer, Git bundles, credential recipients, durability placement) moves to it. `PeerKind.canOwnSessions` itself is
  unchanged, so old builds stay fail-closed.
- **Forged identity check.** The roster's `hostID == sha256(staticKey)` check is extended to `headless` (its device ID is a key
  hash), closing the hole that unknown kinds skip it today (`MeshRosterMerge.swift:49-53`).

### 3.5 Trust boundary: guest roster entries

Today one guest paired at any Mac would be auto-pinned at control scope on every Mac, and its own pairings (another Nucleic install,
another product) would union into the user's mesh. Guest entries block that:

1. **A guest never introduces.** `MeshRosterMerge.apply` ignores every member and tombstone in a push whose sender is a guest. A
   guest's own pins stay local to it, so pairing the guest with install B never joins B to the user's mesh, nor the user's mesh to B.
2. **A guest is never auto-pinned at control.** A guest member introduced by a member Mac is pinned with `trust: guest`, its
   verified `GuestGrant`, and the scope floor the grant implies. A member without a valid grant signature is dropped and logged.
3. **Kind and trust are pinned.** Gossip may update a guest's label and addresses, never its `kind`, `trust` or grant (only a
   newer signed grant changes the grant).
4. **A guest sees a filtered roster.** It receives members of kind `mac` (and `cloud` when it holds `mesh.runner`) with their keys
   and addresses, so it can dial them; never phones, other guests, tombstones or relay tokens of other members. Its relay
   membership comes from the Macs it dials, as today.
5. **No group admission from a guest.** A guest's pairing window admits devices to the guest only; members never learn them.
6. **Excluded paths.** A guest is never served lanes or mirrors (Mac only, B9 §3.3), S1 files or S2 values beyond the guest-safe
   set, retention roots, or durability shards; it is never a durability placement member (decision 15) and never a standby.
7. **Old builds.** A member Mac whose welcome lacks the new `canHoldGuests` bit never receives a guest in a roster push: each host
   filters its push per recipient. A guest is therefore served only by Macs that understand guests; an old Mac never auto-pins it
   through gossip. Guests are paired only by Macs on or above the T2 build: the pairing sheet that offers guest exists only there,
   and `hydrangead pair` refuses a Mac whose `Welcome` lacks `canHoldGuests`. A pre-T2 Mac paired *directly* to a guest (a program
   that skips that refusal, and a user who accepts the old alert) still pins it at the requested scope; new builds pin a `headless`
   member introduced by a sender without `canHoldGuests` as a guest with no grants until it is confirmed on a T2 Mac (§10).
   *Correction 2026-11-10 (decision n, second round): `hydrangead pair` refuses a host whose `Welcome` lacks `canHoldGuests` only
   when grants are requested (`--request`); a pairing that asks for none proceeds.*
8. **Cast channels and live views are filtered per recipient.** `vault.audit` admits a guest holding `credentials.receive` and sends
   it only the audit events for fills it requested or executed; members receive all. The vault's `org.hydrangea.vault.fill` live view
   admits a holder of `credentials.receive` without control scope (vault plan §3.3, §3.4).

Blocked, in sum: transitive trust, roster disclosure, self-escalation of kind or grant, and every Mac-only data path. Not blocked
(by design, decision 2): what the user granted, which for `credentials.receive` is plaintext secrets off the Mac.

### 3.6 View

The serving side already exists: a Mac serves sessions, transcripts and dashboards at `view`. The work is (a) the Mac filtering
by grant and project for guests, and (b) `hydrangead` exposing what its node already folds.

- **On the Mac** (`ConnectionHandler`, `SyncHostBridge`, live-view routing): for a guest with `mesh.view`, the session list,
  `sessionUpdated`, `streamTranscript`, dashboards and `openRemoteSession` are filtered to the grant's projects; a session whose
  project has no repo identity is hidden from a project-scoped guest. Presence cards are shown whole (decision 3 covers hiding
  them). S2: the producer answers a guest only for keys classified `guestShareable` (theme and display keys, none that run code);
  S3: read-only records for granted projects with executable keys (`setupScript`, hooks) stripped. Without `mesh.view` a guest gets
  none of these.
- **On `hydrangead`**, new control verbs (`mesh.view` right) over the node's fold: `meshPeers` (devices with kind, trust,
  connected, transport), `meshSessions` (per host, `WireSessionSummary` as is, with a cursor and long-poll for changes),
  `meshTranscript {host, session, after}` (long-poll over `openRemoteSession`), `meshPresence` (runner cards), `meshValues` (guest-safe
  S2) and `meshProjectSettings` (S3, read-only). Bodies reuse wire types, as v1 does (D1 §3.5 "Bodies").

### 3.7 Dispatch

- **Direct.** `meshStartChat {host, project, prompt, backend?, model?}` calls `startDirectChat` on the named Mac and returns the
  created `SessionID` or the Mac's failure text (the phone path, KG `StartChatDirectVerb`); `meshSessionInput`, `meshInterrupt` and
  `meshSessionStop` steer it; `meshApprovals` and `meshApprovalResolve` answer its approvals.
- **Mesh-ranked.** `meshDispatch {project, prompt, constraints}` runs `HydrangeaNode.dispatch(chat:)` on the daemon. The delegate is
  split (Swift SDK API, owner approval): `HydrangeaDispatchSourceDelegate` (`placementFacts`, `dispatchStore`,
  `recaptureForDispatch`) for a node that only sends work, and `HydrangeaDispatchRunnerDelegate` (`runDispatchedChat`,
  `materializeProject`, `presenceCard`, `rebalanceCandidates`, `didRebalanceSession`) for a node that also takes it;
  `HydrangeaDispatchDelegate` becomes their composition, so the app's conformance is unchanged. On a source-only daemon,
  `placementFacts` reports "holds nothing" so the scorer ranks the Macs' cards, `recaptureForDispatch` returns nil (dispatch from the
  project's published branch), and `dispatchStore` is a `FileMeshDispatchStore` in the daemon root. `meshDispatches` lists the
  parked queue and outcomes (`HydrangeaNode.Event.dispatchOutcome`).
- **Mac-side gate.** An inbound start from a guest needs control scope, `mesh.dispatch` and the project in the grant; a guest may
  answer approvals and send input only for sessions it started. The Mac records the authenticated starter in a new optional
  `WireSessionSummary.startedByDeviceID`, so the sidebar shows "Started by <product>".
- **Taint (owner decision D3, 2026-11-11).** Every guest-started session is tainted and runs under the restricted profile (sandboxed
  container required, no host or VM tools, never Auto, egress allowlist, work only on `ext/<connector>/` branches, no publishing),
  for any guest product. The Mac half ships in T5's build, with the gate above, so no Mac build accepts an unrestricted guest
  start. This adds to the scope, grant and project checks approved earlier; it does not replace them. Wire items G-W1
  (`startedByClient`) and G-W2 (the taint behaviour and `WireSessionSummary.tainted`) are to be approved before T5 starts.

### 3.8 Runner

- **Card.** With a runner delegate the daemon publishes a `RunnerPresence` card. A Darwin daemon places sessions on the host (no
  rung 2), so the card gains an optional `isolation: host | container | vm` (§6 item 7), and the scorer can be told to prefer
  isolated runners.
- **Projects and worktrees in `hydrangead`.** A portable `HydrangeadProjects` on `HydrangeaCore` (`GitRunner`, `LaneWorktree`,
  `TransferRepository`): a project is a repo identity plus a clone under `<stateDirectory>/projects/<id8>/`, worktrees under its
  `.nucleic/worktrees/`. Clones come from a Git bundle the dispatching Mac sends (Mac senders only, recipients now
  `mayOwnSessions`) or from the remote with a received `gitCredentialBundle` or `githubToken`. `createProject` and `releaseLocks`
  stop throwing; `integrate` stays unsupported (no merge queue off the Mac). The daemon never adopts an existing checkout, so it
  never shares a worktree path with the app (§3.11).
- **Keys.** Per-dispatch project-key delivery extends to guest runners: the consent grant (`nucleic.hydrangea.projectKeySharing`,
  KG obs 3127) gains guest devices; a guest key is foreign custody (never escrowed, never re-delivered, KG obs 3142); the daemon
  still refuses `hydrangeaProjectKeyBundle`. Consent is prompted per guest per project, as for Macs, with "Trust all projects"
  meaning automatic per-dispatch delivery.
- **Relation to D1, D2 and run leases.** `runDispatchedChat` hands the chat to `HydrangeadSessionController` (which already runs the
  plugins, persists sessions and serves them through `HydrangeadNodeObservation`). The inbound "can't accept mesh dispatches" gap is
  the same one D2 must close to switch the runner image without losing ranked placement, so this wave is shared with D2 and counted
  once. Run leases stay as they are: they host a borrower's run in the borrower's workspace (rung 2), independent of this.

### 3.9 Receive credentials

- **Who.** A device with `credentials.receive`. In new builds the credential recipient filter becomes "`mayOwnSessions`, or the
  verified grant lists this kind", evaluated per kind.
- **Which kinds.** Grantable: `claude-oauth`, `codex-auth`, `grok-auth`, `anthropic-api-key`, `openai-api-key`, `xai-api-key`,
  `github-token`, `git-credential-bundle`, and vault entries, which replicate one kind per entry as `vault-entry/<uuid>` (vault plan
  §3.3). Never grantable: `hydrangea-project-key-bundle` (keys travel per dispatch, §3.8), `grok-config` (no secret) and S's
  `mcp-secret-bundle` unless the vault plan absorbs it.
- **Consent per device**, modelled on `PerDispatchProjectKeyDelivery`: the kinds are chosen in the pairing sheet and are part of the
  signed grant, so every Mac that holds a credential seals it only if the grant names it. For vault entries the grant names the
  pattern `vault-entry/*`, and the vault's own rules still decide each entry: a guest receives `vault-entry/<uuid>` only when it is
  also in that entry's `delivery` list and advertises `canHoldVaultEntries` (vault plan §3.3; `hydrangead` hosts are never in
  `delivery` by default). The grant is the device-level ceiling and the vault's `delivery` the per-entry choice. The prompt shows
  what leaves the Mac in plain words ("product X will be able to use your Claude subscription anywhere").
- **Rotation (platform open question 8).** A guest that refreshes a rotating login rotates the refresh token and logs the user's
  Macs out. Default (decision 4): guests get **access-only** copies of the rotating kinds (the refresh token stripped by each
  plugin's codec), never refresh, and the Mac that granted them re-seals a fresh access token before expiry while the guest is
  connected. API keys and vault entries go as is.
- **Track S rules.** Guest senders are refused: a credential (vault entries included), S3 record or Git bundle from a guest is
  dropped. Member senders keep today's rules (Macs, plus a member runner mirroring its own rotation) and the vault plan's (a member
  `hydrangead` may author vault entries, vault plan §3.2). Recipients widen
  only by grant, as above.
- **Local clients.** A product attached in mode A usually wants the daemon to run agents with the credential, which needs nothing
  new. A product with its own runtime may ask `credentialRead {kind}` for the material; that needs the client right
  `credentials.read` (default off, decision 5), is logged every time, and is never available to a pending client.
- **Revocation** deletes the grant; the guest is told to purge, and Macs stop sealing, but plaintext already delivered cannot be
  recalled. The sheet says so.

### 3.10 Non-Swift clients

Control v1 is CBOR with a Swift client. Recommendation: publish the contract, add a JSON-lines socket, ship two thin clients.

- **Schema.** A CDDL file for every v1 body (`hydrangea/fixtures/hydrangead-control/v1/control.cddl`), checked against the corpus
  in `ControlFixtureTests`. The corpus already holds each vector as `.json` (`ProtocolJSON`), which becomes the normative JSON form.
- **JSON lines.** A sibling `json.sock` beside `control.sock` with the same peer-credential auth, the same handler and the same
  verbs: one JSON object per line in the `.json` fixture form, newline framing and the same 4 MiB cap. Any language reads it with
  its standard library.
- **Reference clients** in Python and TypeScript under `hydrangea/clients/`, generated against the CDDL, each with the `hello`,
  `meshSessions`, `meshTranscript` and `meshStartChat` examples.
- **Rejected for now:** an HTTP adapter (v0 was HTTP and was replaced on purpose; long-poll and ordering are simpler on frames; an
  out-of-tree proxy can add it) and gRPC (a new toolchain for little gain). TCP is never offered: remote programs pair over the
  mesh. Note 2026-11-11: the external agent gateway's remote MCP is not an HTTP adapter of control v1. It is its own surface on a
  separate guest device, and gateway G3 calls the same in-process node view layer that T4 builds for the control verbs.

### 3.11 Same-Mac coexistence (Stage 1)

- **Store roots.** `hydrangead` on a Mac roots at `~/Library/Application Support/Hydrangea/hydrangead` (agent mode) or
  `/var/db/hydrangead` (daemon mode), never under `NucleicPaths.dataRoot`. A new **store-root claim**, an exclusive flock on
  `<root>/hydrangea/owner.lock` holding the host ID and pid, is taken by every node (the app's and the daemon's) before it opens a
  store; a second opener fails with the holder's identity instead of wedging the lock ledger (SHARDING §17.2). `hydrangead` also
  refuses a root that contains a `host-id` other than its own.
- **Ports.** `hydrangead` binds a strict, configured port outside the app's channel-scoped set (`TransportSelection.lanListener`),
  so neither falls back to an ephemeral port that peers cannot reach after a relaunch.
- **Bonjour.** A Darwin `hydrangead` advertises `_nucleic._tcp` under the instance name `<host> (hydrangead)`; peers match by key
  fingerprint, so two services on one host are fine.
- **Git.** `GitSpawnGate` gains a config knob; `hydrangead` defaults to 3 when it finds the app installed on the same Mac, so the
  machine stays near today's 6 concurrent git processes. (Stage 2 makes it moot.)
- **Sockets.** The app's `<dataRoot>/run/*.sock` and the daemon's runtime directory never overlap. Darwin's `sun_path` is 104 bytes,
  so the agent-mode runtime directory is `~/.hydrangea/run` (short), with `--check` failing loudly if a configured path is too long.
- **Keychain.** The daemon keeps 0600 files; it cannot read the app's group and does not try.
- **Projects.** The daemon never registers a project at a path the app holds (§3.8), so lanes keep one owner per worktree path.

### 3.12 launchd on macOS

- **Agent mode (default on a Mac with a user, decision 7).** `hydrangead install --user` writes
  `~/Library/LaunchAgents/xyz.blakeslee.hydrangea.hydrangead.plist` for the `gui/<uid>` domain (`RunAtLoad`, `KeepAlive` on crash,
  `ThrottleInterval` 3, `ProcessType` `Background`, the descriptor limits of the shipped plist) and loads it with `launchctl
  bootstrap`. It runs as the user, so same-uid products connect without groups.
- **Daemon mode** (a dedicated headless Mac, or products under other uids): the shipped LaunchDaemon as `_hydrangead` with
  `control.allowedGroups`. It must finally be run on Darwin (D2's open item).
- `hydrangead uninstall [--user]`, `--check` reporting the mode, and a `launchctl print` line in the README. Stage 2 replaces
  agent mode on Nucleic Macs with an app-registered `SMAppService` agent (§5.4).

### 3.13 Embedded nodes (mode C)

A product that links `HydrangeaNode` gets the same rules for free: it declares `headless`, pairs as a guest with grants, and must
take the store-root claim. It is documented as supported, with the caveat that each embedded node is one more device and one more
set of mesh connections, so mode A is preferred on a machine with several products.

## 4. Pairing a guest

1. The product (or `hydrangead pair --code <code> --request mesh.view,mesh.dispatch`; corrected 2026-11-10: the flag is `--code`, the plan said `--join`) sends `Hello` with `deviceKind:
   "headless"` and the new optional `requestedGrants`.
2. The accepting Mac shows a pairing sheet (`PairingQRSheet`'s alert grows into a sheet): the fingerprint, the declared kind shown
   as a claim, and a **member or guest** choice asked for every new device regardless of declared kind, defaulting to guest for
   anything that is not a Mac the user recognises. For a guest it also shows the requested rights as checkboxes (the user may grant
   fewer), a project picker, and the credential kinds and vault entries. Decisions follow PAIRING's request-ID rules; a declined
   right is simply unchecked. Only T2 or later builds offer guest; `hydrangead pair` refuses a Mac without `canHoldGuests` (§3.5,
   item 7).
   *Correction 2026-11-10 (decision n, second round): the refusal applies only when grants are requested.*
3. The Mac pins the guest with `trust: guest`, signs the `GuestGrant`, and returns it in `Welcome` (new optional field) so the guest
   knows its rights. It gossips the guest only to `canHoldGuests` members (§3.5, item 7). From then on guest status overrides the
   declared kind at every recipient site (§3.4).
4. The Peers row shows the guest's rights with Edit and Revoke; any member Mac can edit (a new revision) or revoke (a tombstone).

## 5. Design: Stage 2 (one node per machine; the app becomes a client)

### 5.1 Shape

The Mac runs one `hydrangead`, registered by the app as a per-user `SMAppService` agent and shipped inside the app bundle. It owns
the identity, the Hydrangea store, the lock table and ledger, key custody, the mesh and the dispatch queue. The app connects as the
**primary client** and serves the node's product delegates back over the socket (the *delegate bridge*); headless products connect
as ordinary clients. When the app is not running, the daemon keeps the mesh, presence and durability up with fail-closed product
delegates, and products can still view and dispatch to other Macs.

### 5.2 What the control API must grow (control v2)

| Area | Today (in-process) | Stage 2 |
|---|---|---|
| Delegates | the app is every delegate | **delegate bridge**: the primary client claims the product role and answers daemon-to-client calls (`HydrangeaDispatchRunnerDelegate`, convergence host delegate, `sharedState`, observation, credentials, `hostControl`); calls carry deadlines and fail closed when the app is gone. This needs requests in both directions, so it is control **v2** |
| Projects, worktrees | `NucleicCore` (Darwin-only) | stay in the app; the daemon asks through the bridge (`placementFacts`, `materializeProject`, capturable sessions) |
| Transcripts, `SessionController` writers | app writes; node borrows `mirrorStore` | the daemon constructs `TranscriptMirrorStore`; the app appends through a batched `transcriptAppend` stream (one frame per flush, not per event) |
| Lock table, lock ledger | the app's one `HydrangeaLockManager`, ~35 call sites | the daemon owns both; the app talks to an async `HydrangeaLockClient` with `acquire`, `release`, `reservedBySession` and `lockContexts`; the ledger is stamped with the one machine identity; on reconnect the app re-asserts held locks under the authority generation (SHARDING §17.3) |
| Key custody | flock plus a per-process coordinator | one process (the daemon); the app asks for sealing through the node, as it mostly does today |
| Dispatch | app delegate | bridge; when the app is absent the daemon advertises no runner card for the app's projects |
| Durability source | app | the daemon reads the store it owns; project enrollment questions go through the bridge |
| Approvals | node to app | node to the primary client first, then to clients by §3.2 rules |
| Evacuation | node events to the app | same events over the bridge; an absent app means its sessions are already gone, and standby or resuscitation elsewhere proceeds as today |
| Convergence lanes | node in the app process | node in the daemon (same uid, so it reads and writes the app's worktrees); the host delegate comes over the bridge |
| Tool endpoint for agent containers | `NucleicToolEndpoint` in the app | unchanged in 2a; after the app adopts the SDK tool server (D1 §6, last bullet) it may move to the daemon in 2b |
| Projection | `NucleicProjectionEngine` folds `MeshPeer` snapshots in-process | the daemon streams `meshSnapshot` once, then per-host `meshDelta {hostID, generation, peer}`; the fold and its per-host memo stay in the app (§5.5) |

### 5.3 Identity migration

The app's identity is a data-protection Keychain item in `L7UDTQ6F5W.xyz.blakeslee.nucleic`. Options:

- **(a) Recommended: the daemon is a Team-ID-signed helper inside the app bundle** (a nested helper bundle with the
  `keychain-access-groups` entitlement and, if macOS requires it for that entitlement, an embedded provisioning profile), so it
  reads the same item. The host ID does not change and nobody re-pairs. Feasibility is the first task of the identity wave.
- (b) Fallback: the app exports the identity once into the daemon's 0700/0600 files and deletes nothing until the daemon has
  run a week; this loses Keychain protection on that Mac.
- (c) Rejected: a new identity for the daemon (every device re-pairs, every lock ledger stamp changes).

Third-party products never see the identity in any option; they use the daemon's socket.

### 5.4 Lifecycle

- **Registration and ownership.** The app registers the agent with `SMAppService.agent(plistName:)` on first launch with
  `nucleic.hydrangea.nodeHost = daemon`. Data root split: the daemon owns `<dataRoot>/carbon` (or `hydrangea/store`), paired devices,
  the LAN port and the dispatch queue, in place (same uid, same path, same identity, so no copy); the app owns `nucleic.sqlite`,
  knowledge stores and projects. The store-root claim (§3.11) arbitrates.
- **Upgrades.** The daemon binary ships in the app bundle, so an app update brings a new daemon. On launch the app compares the
  daemon's version to its bundled one; on a mismatch it asks the daemon to drain (stop accepting mesh work, flush, release the
  claim) and restarts it (`launchctl kickstart -k`). Control v2 negotiates; a primary client never attaches across builds.
- **Crashes.** Daemon crash: launchd restarts it within the 3 s throttle; the app shows "Reconnecting to Hydrangea", holds new tool
  writes at the lock gate (bounded, then fails them the way a lock timeout does), and re-asserts its locks on reconnect. App crash:
  the daemon keeps the mesh up and marks the app's sessions unavailable in presence; products keep working.

### 5.5 Projection fold over IPC

The fold memo made a change burst re-fold only the changed hosts (6-host, 2,496-session mesh with one host changed: 32 ms in
debug, PLAN Hardening, `58c8da50c`). Over IPC the added cost is encoding and moving the changed host's `MeshPeer`. Budget: with
per-host deltas, p99 change-to-fold latency within 5 ms of in-process on that fixture and no main-thread decode (decode on a
background actor, hand the fold a decoded value). A snapshot is sent only at attach and after a sequence gap. Measured in the
acceptance wave; if the budget fails, the fold moves into the daemon and the app receives the folded projection.

### 5.6 What D2 must finish first

Stage 2 starts when these are on dev: D2's store migration step under the frozen `carbon/` rules (the in-place open in §5.4 rests
on the same layout argument, D1 §6); the launchd plist run on Darwin; the runner control plane on the v1 verbs and
`control.legacyV0` removed; the runner switch to `hydrangead`, including the dispatch runner gap (shared with T7). Also needed and
not D2: the app adopting the SDK tool server (for 2b only), and Stage 1's T1-T3 (multi-client socket, grants, enforcement), which
Stage 2 reuses.

### 5.7 Migration and fallback

- `nucleic.hydrangea.nodeHost = inProcess | daemon`, default `inProcess`. Stage 2a moves the node's process boundary only;
  Stage 2b (optional) moves the tool endpoint.
- In `daemon` mode the app attaches; if the daemon is missing, of another build, fails its health check, or the identity
  entitlement check fails, the app falls back to its in-process node, but only after the daemon has released the store claim (or
  never took it). The in-process node stays a maintained, tested path for at least two canaries after default-on.
- Rollback is flipping the flag: the store, identity and paths are the same in both modes.

## 6. Wire and ABI changes needing owner approval (`OwnerCapabilityGating`)

Every item is additive: absent means today's behaviour, and every existing `protocol-abi` vector stays byte-identical.

**Approval status (owner, 2026-11-10).** Items 1 to 10 and 12 are APPROVED. Item 11 (`hydrangead-control/v2`, Stage 2) is NOT yet
approved and comes back to the owner when Stage 2 is designed in detail; the `HydrangeaLockClient` seam in item 8 is Stage 2 work
and waits with it. T1 starts in the next wave.

**Gateway wire items (owner decision D7, 2026-11-11).** The external agent gateway adds wire and SDK items G-W1 to G-W11
(`HYDRANGEA_EXTERNAL_AGENT_GATEWAY_PLAN.md` §6); they are not numbered in the table below. Approved now: G-W6 (framing for the
`hydrangead edge` forwarder) and G-W7 (the `gateway` role and its configuration). To be approved before T5 starts: G-W1
(`WireSessionSummary.startedByClient`) and G-W2 (the taint behaviour and `WireSessionSummary.tainted`). To come back to the owner
when written up after the G0 spike: G-W3 (the `workspace.lease` grant; its shape is decided by D6, its semantics return), G-W4
(the `gateway-connector/v1` and `gateway-mandate/v1` corpora), G-W5 (the `gateway.audit` channel), G-W8 (a guest-to-Mac request
path for cards and the Mac's signed answer), G-W9 (a Mac-served diff and result view for guest-started sessions), G-W10
(streamable-HTTP MCP transport with OAuth on `HydrangeaToolServer`) and G-W11 (guest admission to the
`org.hydrangea.workspace.lease` grantor).

| # | Surface | Change | Fixtures |
|---|---|---|---|
| 1 | `PeerKind` | raw value `headless`; `hydrangead`'s default `node.kind` becomes `headless` (decision e; configuration, not wire) | round-trip vector |
| 2 | `PairedDevice`, `MeshMember` (roster wire) | optional `trust` (`member`, `guest`) and `grant` (`GuestGrant`) | round-trip tests for a guest member (the corpus pins optional keys at their defaults and takes new vectors only for new discriminators, `protocol-abi/README.md`); existing vectors unchanged |
| 3 | `GuestGrant` | new signed record; `DeviceGrant` open string set `mesh.view`, `mesh.dispatch`, `mesh.runner`, `credentials.receive`; `projects`, `kinds`, `revision` | new corpus `hydrangea/fixtures/guest-grant/v1` (canonical bytes, signature, tamper cases) |
| 4 | `Hello`, `Welcome` | optional `requestedGrants` in `Hello`; optional `grant` in `Welcome` | vectors for both |
| 5 | `WireCapabilities` | `canHoldGuests` (encoded only when true); since 2026-11-10 (decision m) the bit is on both capability structs: `WireCapabilities` (the `Welcome` side) and `WireClientCapabilities` (the dialing side's `Hello`) | capability test |
| 6 | `WireSessionSummary` | optional `startedByDeviceID` | vector |
| 7 | `RunnerPresence` | optional `isolation` (`host`, `container`, `vm`) | vector |
| 8 | Swift SDK API | `HydrangeaDispatchDelegate` split into source and runner protocols; `.headless` profile may carry either; `HydrangeaLockClient` seam (Stage 2) | none (API) |
| 9 | `hydrangead-control/v1` | `hello.clientVersion`, `welcome.client`, error codes `clientNotApproved` and `busy`; new tags `clients`, `clientApprove`, `clientRevoke`, `meshPeers`, `meshSessions`, `meshTranscript`, `meshPresence`, `meshValues`, `meshProjectSettings`, `meshStartChat`, `meshSessionInput`, `meshInterrupt`, `meshSessionStop`, `meshApprovals`, `meshApprovalResolve`, `meshDispatch`, `meshDispatches`, `projects`, `projectAdd`, `projectRemove`, `runnerStatus`, `credentialStatus`, `credentialRead`; `pairingJoin` gains optional `requestedGrants` | a request and a reply vector per new tag (each `.cbor.hex` and `.json`); `reply/welcome` regenerates (D1 §5 "Protocol") |
| 10 | Control JSON lines | `json.sock`, the `.json` form framed by newlines | `hydrangead-control/v1/jsonl/` line-framing vectors; `control.cddl` |
| 11 | `hydrangead-control/v2` (Stage 2) | daemon-to-client requests (delegate bridge), `transcriptAppend`, lock verbs, `meshSnapshot` and `meshDelta`, `drain` | new corpus `hydrangead-control/v2` |
| 12 | Product facet | guest grant editing and "Started by" are app UI; any new app-to-app command rides `com.nucleic.commands` | none |
| 13 | Swift SDK API (pairing), APPROVED 2026-11-10 (decision m) | additive, defaulted API for pairing as a guest and editing grants: `joinMesh(with:requestedGrants:requireGuestHolder:)`, `updateGuestGrant(deviceID:terms:)`, `receivedGrants()`, extra pairing request and response fields, `SyncHostBridge.decideInboundPairing` with a default implementation | none (API) |

Deferred, not requested: binding the recipient device and grant revision into the credential seal's additional data for guests
(today the AAD is the kind; a guest-specific AAD needs a capability and a second open path).

## 7. Waves

Stage 1 waves are portable unless marked Darwin; Stage 2 waves follow D2. The waves are interleaved with existing platform
items, not run after them (owner, 2026-11-09): the last column names the item each wave rides with, as in the platform plan's
Track T Placement paragraph. Stage 2 overlaps the Hydrangea Platform Conversion: T10-T14 run in its owner-step tail and T15
follows it.

| Wave | Size | Days | Scope | Rides with (2026-11-09) |
|---|---|---|---|---|
| T0 Same-Mac groundwork | S | 3 | Store-root claim in both node hosts, with the `host-id` check (1). `hydrangead install --user` LaunchAgent, short runtime path and `sun_path` check, strict port default, Bonjour instance name, first Darwin run of both plists (1.5). `GitSpawnGate` knob (0.25). `--check` mode and coexistence lines (0.25) | Now, beside the B9 W4 two-Mac drill and the 1036 soak; the first Darwin launchd run is D2's launchd item, counted once |
| T1 Multi-client control socket | M | 5 | Declared client names, `clientVersion`, Darwin audit-token Team-ID check, Linux exe telemetry (1). Client registry, pending state, operator verbs and CLI (1.5). Per-client ownership of sessions and leases, approval routing, long-poll caps and fair wake-up (1.5). Corpus and caps tests (1) | D1's open items, beside moving the runner control plane to the v1 verbs |
| T2 Grants and guest trust (wire) | M | 7 | `headless`, `trust`, `GuestGrant` with signing and verification, `DeviceGrant` (1.5). Roster merge guest rules, per-recipient roster filtering, `canHoldGuests` floor, the extended forged-identity check (2). `requestedGrants` and `Welcome.grant` in the node pairing path, revocation and revision rules (1.5). `protocol-abi` round-trip tests, `guest-grant/v1` corpus, fake-mesh tests (2) | Before D2's runner image switch, which sets `node.kind = cloud` on the runner boxes. **Status 2026-11-10: T2 landed in code 2026-11-10 (`d44d1ff004`).** |
| T3 Mac enforcement and UI (Darwin) | M | 6 | Grant and project filters on lists, transcripts, dashboards, live views, approvals and starts; S1/S2/S3 guest rules; lane, mirror, durability and standby exclusions; `mayOwnSessions` at every recipient site (3). Headless pairing sheet, Peers row edit and revoke, Mesh Viewer guest section, Network activity rows (2). Darwin tests (1) | Lands before D2 closes (Stage 2 reuses T1-T3); guest rules follow the S1, S2 and S3 app waves. +G0; the gateway pairs as a guest from here (2026-11-11) |
| T4 View API on `hydrangead` | S | 4 | `meshPeers`, `meshSessions`, `meshTranscript`, `meshPresence`, `meshValues`, `meshProjectSettings` over the node's fold and client APIs, right checks, CLI, vectors | Track S S2 and S3 follow-ups (the values map and project settings it serves). +gateway G3 (2026-11-11), which wraps its view layer: build it as an in-process node service |
| T5 Dispatch from `hydrangead` | M | 6 | Direct start, input, interrupt, stop and approvals (1.5). Delegate split, source-only delegate, daemon dispatch store, `meshDispatch` and `meshDispatches` (2.5). `startedByDeviceID`, Mac-side guest start gate, tests (2) | D2, as T7's prerequisite. + gateway G4's Mac half (taint; 2026-11-11) |
| T6 Credentials to headless devices | M | 5 | Recipient filter by grant kinds on Macs, consent UI, guest sender refusal (1.5). Access-only codecs for the rotating kinds and the Mac's re-seal before expiry, for guests only (1.5). Member `hydrangead` hosts and runner boxes take the refresh lease and send rotations back sealed (owner, 2026-11-10; sized when T6 is scheduled). The `vault-entry/*` grant pattern intersected with the vault's per-entry `delivery` and `canHoldVaultEntries`, `credentialStatus`, `credentialRead` behind `credentials.read`, audit (1). Tests (1) | S1's `mcp-secret-bundle` kind and platform open question 8 (decided 2026-11-10); vault part after V2 |
| T7 Runner on `hydrangead` (shared with D2) | L | 10 | `HydrangeadProjects` with clones and worktrees on `HydrangeaCore` (3). Runner delegate: `runDispatchedChat` into the session controller, `materializeProject`, card with `isolation`, no rebalance (3). Per-dispatch keys and Git bundles to runner guests with consent (2). Tests incl. a Linux two-node dispatch e2e (2) | Is D2's runner switch, counted once |
| T8 Non-Swift clients | S | 3 | CDDL and its corpus check (1). `json.sock` (0.75). Python and TypeScript reference clients with examples (1.25) | Any time after T1, beside T2 and T3. +G1 (2026-11-11) |
| T9 Stage 1 acceptance | S | 3 | Drills A, B, C and D (§8), Linux suite serially in a scratch container, Darwin `make test` | D2's acceptance (M4) |
| **Stage 1** | | **52** | | |
| T10 Control v2 and delegate bridge | M | 8 | Bidirectional envelope, primary-client role, delegate calls with deadlines and fail-closed defaults, v2 corpus | The conversion's owner-step tail, after D2 and T1-T3 |
| T11 Node host switch in the app (Darwin) | L | 10 | `nodeHost` flag, a remote node facade covering what `AppStore` calls, `meshSnapshot` and `meshDelta`, health check, fallback to in-process | The conversion's owner-step tail, with `nodeHost` left at `inProcess` |
| T12 Lock table and ledger in the daemon | M | 7 | `HydrangeaLockClient`, the ~35 app call sites made async where they are not, re-assert on reconnect under the authority generation, latency budget and soak | The conversion's owner-step tail |
| T13 Mirror store, durability, custody and lanes across the boundary | M | 8 | Daemon-owned `TranscriptMirrorStore` with batched appends, durability source in the daemon, key custody single-process, convergence host delegate over the bridge | The conversion's owner-step tail |
| T14 Identity and lifecycle (Darwin) | M | 6 | Team-ID-signed bundled helper and Keychain read feasibility (first), `SMAppService` registration, store-claim handover, version-skew drain and restart, crash recovery | The conversion's owner-step tail |
| T15 Stage 2 acceptance and soak | M | 5 | Drills E and F, fold budget, one canary soak with `daemon` on both Macs | After the conversion, judged against the converted build |
| **Stage 2** | | **44** | | |
| **Total** | | **96** | | |

Size labels are the nearest tracker bucket (S=2, M=5, L=10, KG obs 5047); days allow for the review rounds recent waves took.

**Dependencies.** T0 and T1 need nothing. T2 needs T1 only for the control side of pairing. T3 needs T2. T4 and T5 need T2 (the
guest must be served). T6 needs T2 and T3, and the vault plan's `delivery` admission and `canHoldVaultEntries` for its vault part (the rest proceeds without). T7 needs
T5's delegate split and lands D2's runner gap with it. T8 can run after T1. Stage 2 needs D2 (§5.6) and T1-T3. Platform open
question 8 is decided (2026-11-10), and T6 implements that decision rather than being gated by it: member `hydrangead` hosts and runner boxes may take the refresh lease and send rotations back sealed; guests stay access-only.

**Owner steps.**
1. Approve the §6 list (or strike items) and answer §11 (the defaults let T0-T2 proceed). Done 2026-11-10: §6 items 1 to 10 and 12 approved, item 11 held for Stage 2's detailed design, all 15 §11 defaults accepted.
2. After T0, install `hydrangead` in agent mode on octopus beside Nucleic and send `--check`.
3. After T3, pair it as a guest from octopus with view and dispatch, and run drill A.
4. Before T6, answer platform open question 8 (decision 4 proposes access-only for guests). Done 2026-11-10: guests stay access-only with the granting Mac re-sealing before expiry; member `hydrangead` hosts and runner boxes may take the refresh lease and send rotations back sealed (decision k).
5. Before T14, confirm the Developer account can sign a bundled helper with the Keychain access group.

## 8. Acceptance drills

- **A. Two processes on one Mac (Stage 1).** On octopus, Nucleic and an agent-mode `hydrangead` under the same user. Pair the
  daemon as a guest from octopus with `mesh.view`, `mesh.dispatch` and two projects. Check: distinct strict ports, two Bonjour
  instances, both stores claimed and a deliberately misconfigured root refused with the holder named. A Python client on
  `json.sock` lists octopus's and atlas's sessions for the two projects only, follows a live transcript, ranks a dispatch onto
  atlas, steers and stops it, and answers its approval; a session in a third project is invisible. The sidebar shows "Started by".
  Concurrent git processes on the Mac stay at or under 9. Revoking the guest on atlas ends its access on both Macs within 5 s.
- **B. Third-party device (Stage 1).** A hydrangeaOS VM runs `hydrangead` as a guest with all four grants, and is also paired with a
  throwaway second mesh (drill identities, `NUCLEIC_DATA_DIR`). Check: neither mesh learns the other's members; a roster push from
  the guest is ignored; a tampered grant (widened kinds, kind changed to `mac`) is dropped by every Mac; the guest receives an
  access-only `claude-oauth` and a vault entry, runs a dispatched session as a runner with the project key delivered after the
  consent prompt, publishes a card with `isolation: container`, and is ranked by the Macs; revocation stops sealing and the guest
  purges what it holds. A second drill device that declares `cloud` (and then `mac`) is paired as a guest with no grants: the sheet
  asked member or guest despite the kind, and it receives no Git bundle, no project-key bundle, no credential, no transfer, no
  dispatch and no lane.
- **C. Old-build floor.** One Mac on a build without `canHoldGuests`: the guest never appears there, nothing is auto-pinned at
  control, and the other Mac serves the guest normally. Then pair that pre-T2 Mac directly to the guest: `hydrangead pair` refuses
  it; forced through with a patched client, the old Mac pins the guest at the requested scope (the known gap, §10), and the T2 Mac
  that hears of it through the old Mac's roster push pins it as a guest with no grants, pending confirmation.
- **D. Two products on one daemon.** Product A (same uid) and product B (another uid in `control.allowedGroups`) on one daemon: each
  sees only its own sessions and leases, approvals reach the owner, an unknown third client is pending and gets
  `clientNotApproved` on mesh verbs, and caps answer `busy`.
- **E. App as a client (Stage 2).** Switch octopus to `daemon`: the host ID is unchanged and no device re-pairs; a product and the
  app share one device; `kill -9` the daemon mid-turn: launchd restarts it, locks are re-asserted, no lock wedges, and the turn
  either completes or fails like a lock timeout; quit the app: products keep viewing and dispatching to atlas; flip back to
  `inProcess` with nothing lost; install an older daemon by hand: the app drains and restarts it.
- **F. Fold budget (Stage 2).** The 6-host, 2,496-session fixture over the socket meets §5.5's budget.

## 9. Tests

**Linux** (scratch container, serial): client registry, ownership, routing and caps; the CDDL against the corpus; `GuestGrant`
canonical bytes, signature and tamper cases; roster merge guest rules (no introduction, no auto-control, pinned kind and trust,
per-recipient filtering, `canHoldGuests` floor, forged `headless` identity, a `headless` member introduced by a sender without
`canHoldGuests` pinned as a grantless guest); trust over kind (a guest declaring `cloud` or `mac` gets no Git or project-key bundle,
no credential outside its grant, no transfer, no dispatch without `mesh.runner`, no lane, and no automatic executor-class
admission); `vault.audit` filtered per recipient and the fill view admitting `credentials.receive`; `hydrangead`'s default kind
`headless` and an explicit `cloud` kept; the view, dispatch, runner and credential verbs on a
fake mesh; a two-daemon dispatch with a runner guest; access-only codecs per plugin; the store-root claim across two processes;
control v2 bridge deadlines and fail-closed defaults.

**Darwin**: the Mac-side filters and gates in `ConnectionHandler` and `SyncHostBridge`, S1/S2/S3 guest rules, the pairing sheet
(member or guest asked for every kind, guest the default for an unrecognised device),
the audit-token Team-ID check, both launchd modes, `SMAppService` registration, the Keychain helper, the node host switch and
fallback, lock latency, and drills A to F.

**Gates.** Existing `protocol-abi` vectors byte-identical and the pinned count unchanged (new shapes in round-trip tests); `hydrangead-control/v1` only gains vectors and the
`welcome` regeneration; purity and convergence checkers green (guest and grant names are portable; product words stay app-side).

## 10. Risks

- **Old builds auto-pin at control.** Any guest gossiped to a pre-T2 Mac becomes a control-scope member there. The per-recipient
  `canHoldGuests` filter is the defence against gossip, so it is tested first and the guest pairing UI stays off until T3 ships
  everywhere. Mitigations for pairing: guests are paired only by Macs on or above the T2 build (only that sheet offers guest, and
  `hydrangead pair` refuses a Mac without `canHoldGuests`); roster pushes to pre-T2 members never include guests; a T2 Mac pins a
  `headless` member introduced by a pre-T2 sender as a grantless guest until confirmed; drill C checks it. Not mitigated: a pre-T2
  Mac paired directly to a guest (a client that ignores the refusal, and a user who accepts the old alert) pins it at the requested
  scope, control included, and serves it as a member until that Mac is updated.
  *Correction 2026-11-10 (decision n, second round): the `hydrangead pair` refusal named in this bullet applies only when grants are
  requested.*
- **`canHoldGuests` is advertised by every T2 node (engineering note, 2026-11-10).** Holding the bit back until T3 would make T2
  Macs treat every gossiped `headless` member as a grantless guest, so every node advertises it from the T2 build.
- **Pin before `Welcome` (engineering note, 2026-11-10).** `hydrangead pair` refusing a host without `canHoldGuests` cannot stop a
  build-1041 Mac from pinning the joiner first, because that pin happens before the `Welcome`. Closing it would need a pairing
  payload field, which is not approved and not planned. This is the same residual case as the pre-T2 Mac paired directly, above.
- **Default-kind change reach (engineering note, 2026-11-10).** Today's runner boxes run `nucleicd`, which hard-codes `cloud`, so
  the default-kind change (decisions e and l) affects only machines already running `hydrangead`.
- **Declared device kind is not authentication.** `Hello.deviceKind` is self-declared, so a program can claim `cloud` or `mac`. The
  pairing sheet asks member or guest for every device, and guest status overrides kind at every recipient site (§3.4); a member pin
  given to a program that lied about its kind is the user's choice on the sheet.
- **Credentials leave the Mac by design.** A compromised guest holds whatever it was granted; revocation cannot recall plaintext.
  Mitigations: per-kind grants, access-only rotating kinds, audit rows, plain-language consent.
- **Declared client names are not authentication.** Any same-uid process can claim any name; only the Darwin Team-ID pin or a
  separate uid makes a client boundary real. The docs say so, and `credentials.read` is off by default.
- **Darwin runner sessions run on the host.** No rung 2 on macOS; a guest runner on a Mac runs agents unsandboxed as the daemon's
  user. The card's `isolation` makes it visible and rankable.
- **Project keys on third-party machines.** Foreign custody rules hold, but a key delivered for a dispatch is readable there.
- **Refresh-token rotation** (platform open question 8) breaks the user's Macs if a guest refreshes. Decision 4.
- **Stage 2 concentrates failure.** A daemon crash takes the Mac's mesh, locks and durability down at once; lock latency on every
  gated write; projection fold over IPC. Budgets, the in-process fallback and drill E bound these.
- **Keychain entitlement for a helper** may need a provisioning profile and a nested bundle; if it cannot be done, option (b)
  weakens identity protection on Stage 2 Macs.
- **More devices, more mesh load.** Each embedded node or extra daemon dials every Mac it may reach and joins presence fan-out.
- **Scope creep into D2.** T7 and §5.6 overlap D2; the tracker must count T7 once.

## 11. Open decisions for the owner (each with a default)

All 15 defaults ACCEPTED by the owner on 2026-11-10 (decision i); each item below is marked decided with its default.

1. **Rights model.** Default: `DeviceScope` stays the floor and guests carry grant bits (§3.3). Alternative: new scope levels
   (breaks old decoders; cannot express credentials without dispatch). Decided 2026-11-10 (default).
2. **Guest roster view.** Default: Macs (and cloud runners for runner guests) only, no phones, guests or tombstones.
   Alternative: the whole roster. Decided 2026-11-10 (default).
3. **Project scoping.** Default: the user picks projects at pairing, with an "All projects" toggle; presence cards are shown whole.
   Alternatives: always all projects; or also redact cards to granted projects. Decided 2026-11-10 (default).
4. **Rotating logins for guests.** Default: access-only copies, the granting Mac re-seals before expiry (settles platform open
   question 8 for guests). Alternative: the full login file, with the guest refreshing and returning rotations. Decided 2026-11-10 (default accepted; for guests only: the owner's own member `hydrangead` hosts and runner boxes may take the refresh lease and send rotations back sealed, decision k).
5. **`credentialRead` to local clients.** Default: off; a per-client right, logged on every read. Alternative: never offered. Decided 2026-11-10 (default).
6. **Who may grant and revoke.** Default: any member Mac; signed revisions, a revocation dominates. Alternative: only the Mac that
   paired the guest. Decided 2026-11-10 (default).
7. **`hydrangead` on a Mac.** Default: per-user LaunchAgent. Alternative: the system LaunchDaemon only. Decided 2026-11-10 (default).
8. **Non-Swift transport.** Default: CDDL plus JSON lines on `json.sock`. Alternative: an HTTP/JSON adapter. Decided 2026-11-10 (default).
9. **Unknown local clients.** Default: pending until approved for mesh verbs; today's v1 verbs on own sessions keep working.
   Alternative: any same-uid client gets every right. Decided 2026-11-10 (default).
10. **Stage 2 identity.** Default: a Team-ID-signed bundled helper reading the Keychain item. Alternative: export to daemon files. Decided 2026-11-10 (default).
11. **Stage 2 start.** Default: after D2's items in §5.6 and T1-T3. Alternative: start T10 in parallel with Stage 1. Decided 2026-11-10 (default).
12. **Tracker placement.** Default: a new "Track T: Node tenancy" in the platform plan, with T7 cross-listed under D2. Decided 2026-11-10 (default).
13. **Project settings to runner guests.** Default: read-only S3 records for granted projects, executable keys stripped.
    Alternative: none. Decided 2026-11-10 (default).
14. **Guest approvals.** Default: only on sessions the guest started. Alternative: all sessions in granted projects with `mesh.dispatch`. Decided 2026-11-10 (default).
15. **Durability placement.** Default: a guest is never a placement member. Alternative: runner guests may hold encrypted shards. Decided 2026-11-10 (default).

## 12. Tracker summary (Track T)

```
## Track T: Node tenancy (owner decisions 2026-11-08)
| Item | Size | Status |
|---|---|---|
| Stage 1: T0 same-Mac groundwork 3 d, T1 multi-client control socket 5 d, T2 grants and guest trust 7 d, T3 Mac enforcement and UI 6 d, T4 view API 4 d, T5 dispatch 6 d, T6 credentials 5 d, T7 runner (shared with D2) 10 d, T8 non-Swift clients 3 d, T9 acceptance 3 d | 52 d | planned (2026-11-08) |
| Stage 2: T10 control v2 and delegate bridge 8 d, T11 node host switch 10 d, T12 lock table in daemon 7 d, T13 mirror store, durability, custody, lanes 8 d, T14 identity and lifecycle 6 d, T15 acceptance 5 d | 44 d | planned; starts after D2 (§5.6) and T1-T3 |
Design: hydrangea/docs/HYDRANGEA_NODE_TENANCY_PLAN.md. Supersedes the timing in platform open question 3 and D2's "later option".
Stage 1: hydrangead is the shared local daemon (multi-client control socket, view/dispatch/runner/credential verbs, JSON lines);
external programs are `headless` guest devices with signed grants (mesh.view, mesh.dispatch, mesh.runner, credentials.receive);
guests never introduce, are never auto-pinned at control, see a filtered roster, and reach only canHoldGuests Macs.
Stage 2: the app is the primary client of one per-user hydrangead (bundled, Team-ID signed), serving delegates over control v2;
in-process node kept as fallback behind nucleic.hydrangea.nodeHost.
Wire (owner approval): PeerKind headless, trust and GuestGrant on roster entries, requestedGrants/grant in Hello/Welcome,
canHoldGuests, startedByDeviceID, RunnerPresence isolation, dispatch delegate split, control v1 tags, json.sock, control v2.
Vault: HYDRANGEA_CREDENTIAL_VAULT_PLAN.md (separate). Decided 2026-11-10: all 15 owner decisions with defaults; the §6 SDK list is approved except item 11.
```
