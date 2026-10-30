# A6: Host hook forwarding across the mesh (Top Shelf parity)

Status: PLANNED, 2026-10-30.

This design forwards sandbox hook events from the Mac running a session to its origin watcher Mac over an authenticated live view, where the watcher runs its own configured hooks and stand-in. Forwarding is opt-in and observational, preserves hook input rather than reconstructing it from projection facets, and drops/counts events when the watcher is unavailable; the plan covers wire, node, app, and failover/Darwin slices, with five owner decisions still open.

---

# Host hook forwarding across the mesh (Top Shelf parity) — scout + design

Scout 2026-10-30 against `nucleic/tidy-coral-lynx-jkxd` (dev at e60a30479). Read-only; nothing built.

## 1. Verified: there is no mesh forwarding today

Current flow (all on the Mac R that hosts the container):

1. Root-owned managed hooks in the container run the relay only when `NUCLEIC_AGENT_HOOK_URL` is set
   (`Sources/NucleicCore/AgentHookPassthrough.swift:528-530`, relay source `:567-619`, install `:624-635`).
2. The URL is emitted only while **R's own** toggle is on: `CommandInterceptor.swift:100-104`
   (`if agentHookPassthrough { env[urlEnvKey] = "http://host:port/agent-hook" }`), flag passed from
   `NucleicToolEndpoint.swift:505` (`AgentHookPassthrough.isEnabled`, a local `UserDefaults` read, `:45-47`).
3. `MCPApprovalServer` routes `POST /agent-hook` (`MCPApprovalServer.swift:2455-2457`) to
   `handleAgentHook` (`:5286-5299`): bearer-token lookup, parse, fire-and-forget 202.
4. The handler is registered per lease in `NucleicToolEndpoint.swift:238-243` and calls
   `AgentHookPassthrough.runner.dispatch(call, session:)` — the **process-wide local** Runner.
5. `Runner.dispatch` (`AgentHookPassthrough.swift:252-257`) reads R's `~/.claude/settings.json` /
   `~/.codex/hooks.json` and runs hooks under R's `StandIn` (`:332-440`); `release` ends it
   (`NucleicToolEndpoint.swift:464`).

Nothing leaves R:
- `grep -rniE "agent.?hook|hook_event|agentHook|hookEvent"` over `hydrangea/Sources` → **0 hits**; outside
  the files above, none in `Sources/` either. No `ClientMsg`/`HostMsg` kind, lane frame or facet carries one.
- The only SDK live-view namespace is `org.hydrangea.workspace.lease`
  (`HydrangeaProtocol/Workspace/WorkspaceLeaseMessages.swift:23`); the router serves only it and answers
  `.unsupported` for any other `org.hydrangea.*` (`HydrangeaNode/LiveViews/HydrangeaSDKLiveViewRouting.swift:29-35`).
- No owner/origin routing of hook events exists. How R *could* know the owner:
  `Session.hydrangeaOriginDeviceID` (`Session.swift:183-189`; "the device this chat was dispatched from",
  carried across transfers; persisted as `covalence_origin_device_id`, `GRDBMetadataStore.swift:308-319,1331`),
  and `Session.arrivedFromDeviceID` (`Session.swift:173-176`, last hop of a P5 transfer/resuscitation,
  set at import `GRDBMetadataStore.swift:1353`).
- Projection facets are summaries, not hook inputs: `NucleicWorkerActivityFacet`
  (`SessionActivity+Facet.swift:4-18`) carries kind/verb/tool name. Synthesising hook JSON from it would
  lose `tool_input`, `prompt`, `session_id`, `transcript_path` and the event cadence Top Shelf keys on, so
  hook state should **not** ride a facet.

Precedent (KG `HydrangeaLeasesC5Plan`): lease traffic is "not a ClientMsg/HostMsg kind", it rides one live
view under an `org.hydrangea.` namespace with its own corpus `hydrangea/fixtures/workspace-lease/v1/`;
`protocol-abi` stayed byte-identical; gated by the additive host bit `WireCapabilities.canServeWorkspaceLeases`
(`WireMessages.swift:386-391`), which implies `canServeLiveViews`. Gotchas to inherit: live views are lossy
(mux append cap 256 KiB local / 64 KiB relayed, up to 8 frames queued → size frames to cap/10); a producer
never sees credit acks; emit only while `!sink.isCongested`.

## 2. Design

### (a) Routing rule
- Hook events of a session running on R go to the session's **watcher Mac O** =
  `hydrangeaOriginDeviceID` (the Mac it was dispatched from); for a session with no origin that arrived
  by transfer/failover, the Mac it was first moved from (`arrivedFromDeviceID` of the first hop, recorded
  as the origin at import if absent). O ≠ R by construction ("Hydrangea" never runs on its origin).
- O runs **its own** user hooks under its existing `Runner` and stand-in, exactly as for a local session.
- R runs its own local hooks only if **R's** toggle is on. Recommended default: **owner-only** — the
  owner's toggle governs owner forwarding, R's toggle stays a per-Mac choice and defaults off, so a
  dispatched session shows once (on O) instead of as a phantom agent on a Mac nobody is at.
- O unreachable / view not open / congested: drop. Per-session ring of 64 events (drop-oldest) bridges a
  short reconnect; `dropped` counter per session surfaced in the Mesh Viewer. The agent never waits: the
  relay's 202 is unchanged and forwarding is off the HTTP path.

### (b) Transport: `org.hydrangea.agent.hook` live view
- **O opens** the view on R (O is the subscriber; R produces `viewFrames`). O opens it on each paired Mac
  advertising the capability, only while O's toggle is on — so the open *is* the owner's opt-in and R
  needs no copy of O's setting. No `viewInput` is accepted except an optional keepalive; nothing O sends
  can make R act.
- Capability: additive host bit `WireCapabilities.canServeAgentHooks` (omitted ⇒ false, implies
  `canServeLiveViews`, forced from the node in `HydrangeaServerBridgeAdapter`'s overlay like
  `canServeWorkspaceLeases`). An old R answers `.unsupported` anyway, so the bit only avoids futile opens.
- Frame body `AgentHookEvent` (v1, additive rule, own corpus `hydrangea/fixtures/agent-hook/v1/`):
  `sessionID`, `backend` (`claude`|`codex`, raw string), `event` (hook_event_name), `input` (the hook
  input JSON as opaque base64 bytes, **≤ 6 KiB** after the relay's existing bulky-field trimming —
  `tool_response`, `tool_input`, `last_assistant_message`, `prompt` replaced with the omission marker;
  cap/10 of the relayed 64 KiB append cap), `seq` (per session, monotonic), `firedAtMs`, `hostID` (R).
  Plus a lifecycle frame `AgentHookSessionEnded{sessionID, reason: ended|moved|released}` and an
  `AgentHookDrops{sessionID, count}` summary after a gap. `viewOpen.params = {channelVersion: 1}`.
- `protocol-abi` corpus unchanged; no new `ClientMsg`/`HostMsg` kind.

### (c) Ownership and security
- Scope floor `.control` (SDK views' floor), authenticated paired peer only. R emits a session's events
  only on views whose peer device ID **is** that session's watcher; others get nothing.
- O re-validates before running anything: the session ID is one O dispatched / owns per its own records
  (origin == self in O's projection), and the frame's `hostID` matches the peer the view is open on.
- The bearer-token gate stays local to R (`/agent-hook` unchanged); tokens never cross the mesh.
- Implication to state in Settings: with O's toggle on, content produced by a sandbox on **another Mac**
  now reaches O's host hooks on stdin (same trust as the local passthrough: which programs run is O's
  config, never the agent's). Still opt-in, still observational, hook output never returns.

### (d) Stand-in on O
- `Runner` is keyed by `SessionID`, so O calls `AgentHookPassthrough.runner.dispatch(call, session:)`
  unchanged; the stand-in (`nucleic-claude-agent`/`nucleic-codex-agent`) starts on the first event, so Top
  Shelf finds a live process with `TERM_PROGRAM=Nucleic`. `cwd` falls back to O's home when the
  worktree path does not exist on O (`workingDirectory(for:home:)`, `:515-523`).
- `endSession` on O when: `SessionEnded` frame (R's `release`), session moved (frame or O's projection
  shows `movedTo`), view terminated / peer lost for > 30 s grace (a reconnect inside the grace keeps the
  stand-in so Top Shelf does not flap), O's toggle turned off.

### (e) Interaction with mesh resilience
- Forwarding never touches the serving permit (`HydrangeaServerServingPermit`), persistence gates or the
  lock authority: no durable writes, nothing stamped. It rides the existing peer connection; a server
  teardown or permit withdrawal terminates the view and the ring is discarded (drop, counted).
- Transfer/failover: the watcher is a property of the session (origin carried across transfers), so the
  new host R' serves O; O's stand-in for the session survives the 30 s grace and continues. Verify in
  slice 1 that `hydrangeaOriginDeviceID` survives resuscitation/standby promotion (B6), not just P5.
- R-side env: `hookEnv` must emit `NUCLEIC_AGENT_HOOK_URL` when `isEnabled || watcherSubscribed(session)`
  and `stripUserHooks` must follow the same predicate (`SessionController.swift:1498`), else the seeded
  user hooks double-fire in the container. Env is per turn, so a subscription arriving mid-turn takes
  effect next turn (acceptable; document).

### (f) Slices, tests, estimate (~6 days, Linux-verifiable except S4)
- **S1 wire (1 d):** payloads + capability bit + `agent-hook/v1` corpus (frame, ended, drops, params,
  unknown-backend-as-itself); protocol-abi byte-identical.
- **S2 node (2 d):** producer/subscriber in `HydrangeaNode/LiveViews`, `Delegates.agentHooks` port
  (source on R, sink on O). Fake-mesh tests: two nodes, a hook event on R reaches O's sink in order;
  non-watcher peer gets nothing; below-control refused; O unreachable → bounded ring, drop count, agent
  path never blocks; teardown discards.
- **S3 app (1.5 d):** endpoint handler fans out (local Runner if toggle, node forwarder always); env and
  strip predicate; O-side sink → Runner with validation; stand-in lifecycle tests (ended, moved, peer
  loss grace, toggle off) using `Runner(home:environment:)` with a temp home.
- **S4 failover + Darwin (1.5 d):** transfer/standby retarget test; real two-Mac e2e with Top Shelf.

## 3. Open decisions for the owner
1. Owner-only by default (recommended) or run hooks on both R and O when both toggles are on.
2. Codex hook events in the first slice, or Claude only (Codex's five events are cheap; recommended include).
3. Watcher = origin Mac only, or every same-account Mac with the toggle on (the user may sit at a third Mac).
4. Add `canServeAgentHooks` to the fleet capability/gate summary (Mesh Viewer), or leave it out.
5. The 6 KiB forwarded-input cap (trimmed fields) vs a larger cap with an acked ring like C5's.
