# Remote Live Views — Shell Viewer, VM Monitor and the other side panels, on remote devices

Status: **design, not implemented** (2026-09-29).
Scope decided with the owner: **iPhone and peer Macs**, **view-only** (there is no remote input
into a VM or terminal), VM frames **allowed over the cloud relay at a capped low tier**, and remote
views for **every side panel** (Shell Viewer, VM Monitor, Terminal, Files, Editor, Workers, Plan,
Pull Request).

Related: [SYNC_PROTOCOL.md](SYNC_PROTOCOL.md) §3/§5/§9,
[HYDRANGEA_SDK_DESIGN.md](../hydrangea/docs/HYDRANGEA_SDK_DESIGN.md) §3.3/§10.6/§10.7/§10.9,
[HYDRASHELL.md](HYDRASHELL.md), [MACOS_VM.md](MACOS_VM.md) §12,
[UI_PARITY_AUDIT.md](UI_PARITY_AUDIT.md) (A06/A07/A09/A10/A12/A40, SD08).

---

## 1. Problem

The side panels read **owner-local** state:

| Panel | Reads today | Remote today |
| --- | --- | --- |
| Shell Viewer | `AppStore.hydrashellEvents` (in-memory ring over GRDB `nash_event`) | nothing |
| VM Monitor | `store.captureMacVMScreenData(name:)`, which grabs the `VZVirtualMachineView` framebuffer at 1920×1200 JPEG, polled at 15/4/0.5 Hz | nothing |
| Terminal | a view-local SwiftTerm `LocalProcessTerminalView` PTY | owner-only (SD08) |
| Files / Editor | `FileManager` on the local worktree path | nothing (the path doesn't exist on the viewer) |
| Workers | `openProjection.workerTree` plus owner-only `activity`, `workerLockEvents`, `openSession` | partially empty (A06/A07/A09) |
| Plan | transcript and approvals | **already works** (A11/A13) |
| Pull Request | `githubPullRequest(forBranch:root:)` against the local project root | empty (A40) |

Every existing sync stream is the wrong shape for this:

- **Session subscribe** carries canonical `AgentEvent`s: durable, sequenced, and replayed from the
  transcript.
- **Casts** are durable, mirrored and re-forwarded by every peer Mac, with retention.
- **Hydrangea streams** carry worktree, history and lock bytes for durability.
- **`appRequest`/`appEvent`** is the opaque app channel, but §10.6 fixes its floor at **control
  scope**, and it pushes one app-wide stream per peer with no per-subscription flow control.
  §10.6 explicitly says a read-only namespace needs "an explicit scope design rather than
  weakening the whole envelope."

Panel data is different from all of these: **ephemeral, per-viewer, latest-wins or bounded-tail,
potentially high-rate, and worthless once nobody is looking**. It needs its own primitive.

## 2. Design principles

1. **Zero cost when nobody watches.** No capture, encode, serialization or network traffic unless a
   remote viewer has a *visible* panel subscribed. Hidden, backgrounded or occluded viewers pause
   their views.
2. **Demand-driven production.** A producer asks for credit before doing expensive work (VM
   capture and JPEG encode). Congestion never causes wasted encodes, only fewer of them.
3. **Coalesce before encrypt.** Batching happens host-side per subscriber, before sealing. One
   sealed frame per flush tick, not one per event (the §5.5 `Verbosity` precedent).
4. **Send at the viewer's resolution, not the source's.** The viewer states its pane size; the host
   quantizes it to a small tier ladder and never sends more pixels than will be displayed.
5. **Path-aware budgets.** LAN, tailnet and direct get full quality. The relay gets a hard-capped
   low tier.
6. **Hydrangea stays product-blind.** The SDK owns a generic *live view* transport: subscription
   lifecycle, scope floor, credit window, coalescing, batching and byte budget. Nucleic owns the
   namespaces and schemas (`com.nucleic.view.*`). No hydrashell, VM or terminal vocabulary enters
   `hydrangea/Sources` (purity gate, §10.9).
7. **Additive and capability-gated.** Old hosts and old clients interoperate. Nothing breaks an
   exhaustive `switch` downstream.

## 3. Architecture

```
 viewer (iPhone / peer Mac)                      owner Mac
 ─────────────────────────                      ─────────────────────────────────────────────
 Panel UI  ──▶ RemoteViewModel (@Observable)     NucleicLiveViewProvider (HydrangeaLiveViewDelegate)
                 │  NucleicLiveViews schemas        ├─ ShellViewProducer   ← HydrashellEventLog
                 ▼                                  ├─ VMScreenProducer    ← VMScreenCaptureHub
 SyncClient.openView(…) ──── viewOpen ─────────▶    ├─ TerminalProducer    ← TerminalMirrorRegistry
     AsyncThrowingStream ◀── viewFrames (batch) ─   ├─ FilesProducer       ← worktree (confined)
     auto viewAck        ──── viewAck ─────────▶    └─ (Workers/Plan/PR: projection + facets, §9)
                                                        ▲ sink.emit / sink.waitForCredit
                                                 HydrangeaMesh LiveViewMux (per connection)
                                                   credit window · coalescing · batching · budget
```

Three layers:

| Layer | Lives in | Owns |
| --- | --- | --- |
| **Hydrangea live-view transport** | `HydrangeaProtocol` (DTOs), `HydrangeaMesh` (`LiveViewMux` in `ConnectionHandler`, client half in `SyncClient`), `HydrangeaNode` (delegate slot) | wire tags, capability bits, scope floor, view table, credit window, coalescing, batching, byte budget, cancellation |
| **Nucleic view schemas** | new `NucleicLiveViews` target (Foundation plus `NucleicProtocol` only, so the iPhone links it like `NucleicProjection`) | namespace strings, params and frame payload codecs, tier ladder, client-side state folds |
| **Producers and UI** | `NucleicCore` (producers, capture hub, terminal registry), `NucleicApp` and `ios/NucleicRemote` (panels) | capture and encode, event projection, rendering |

## 4. Hydrangea: the generic live-view primitive

### 4.1 Wire messages

New file `hydrangea/Sources/HydrangeaProtocol/Sync/LiveViewMessages.swift`, with a byte-convergent
twin at `Sources/NucleicProtocol/Sync/LiveViewMessages.swift` (enforced by
`tools/hydrangea-convergence/check.py`). All messages are CBOR on the wire, so `blob` is a native
byte string with no base64.

```swift
// Client → host
case viewOpen(LiveViewOpen)
case viewUpdate(LiveViewUpdate)
case viewAck(LiveViewAck)
case viewClose(LiveViewClose)

// Host → client
case viewFrames(LiveViewFrameBatch)
case viewClosed(LiveViewClosed)

public struct LiveViewOpen: Sendable, Codable, Equatable {
    public let viewID: String            // client-chosen UUID; unique per connection
    public let namespace: String         // lower-case reverse-DNS, same validator as appRequest
    public let sessionID: SessionID?     // routing/authorization hint; nil for host-wide views
    public let params: JSONValue         // namespace-owned; opaque to Hydrangea
    public let resume: LiveViewResume?   // { epoch: String, afterSeq: UInt64 }
    public let window: Int               // max un-acked frames the client will hold (clamped 1…8)
    public let paused: Bool              // open paused (e.g. prefetch) — omitted ⇒ false
}

public struct LiveViewUpdate { viewID; params: JSONValue?; paused: Bool? }  // nil ⇒ unchanged
public struct LiveViewAck    { acks: [Item] }  // Item { viewID, throughSeq } — one ack per batch
public struct LiveViewClose  { viewID }

public struct LiveViewFrame: Sendable, Codable, Equatable {
    public let viewID: String
    public let seq: UInt64               // per-view, host-assigned, monotonic within `epoch`
    public let epoch: String             // producer-defined continuity token
    public let mode: LiveViewFrameMode   // .replace | .append (raw-string backed, unknown ⇒ replace)
    public let body: JSONValue           // small namespace header
    public let blob: Data?               // bulk bytes (JPEG, compact CBOR rows, VT bytes, file data)
}
public struct LiveViewFrameBatch { frames: [LiveViewFrame] }   // may mix views

public struct LiveViewClosed { viewID; reason: LiveViewCloseReason }
// raw-string backed: complete | unsupported | forbidden | notFound | ownerGone |
//                    tooManyViews | budget | replaced | error
```

`mode` is the only semantic Hydrangea reads, and it is what makes product-blind coalescing
possible:

- **`replace`**: this frame supersedes every earlier frame of the view (a snapshot, a keyframe, or
  a latest-value update). When a replace is queued behind congestion, the mux **drops every older
  pending frame of that view**.
- **`append`**: a delta onto held state, which must not be dropped. When a view's pending append
  bytes exceed its queue cap (256 KiB, or 64 KiB on the relay), the mux discards the pending
  appends and calls the producer's `resync()`. The producer answers with a fresh `replace`.

One-shot reads (a directory listing, file contents, a full shell payload) use the same primitive:
the producer emits one `replace` and the host sends `viewClosed(.complete)`. This avoids adding a
second request/response verb family.

### 4.2 Capabilities, scope, limits

- `WireCapabilities.canServeLiveViews` (Welcome) and `WireClientCapabilities.canReceiveLiveViews`
  (Hello). They follow §10.7 exactly: an absent key decodes as false, and the encoder always writes
  every key. The host throws on an unknown `ClientMsg`, so a client never sends `view*` without the
  host bit. The host never emits `viewFrames` or `viewClosed` to a client without the Hello bit.
- **Scope floor: view.** This is the explicit read-only scope design §10.6 asks for. It does not
  weaken `appRequest`, which stays at control scope. The delegate receives the peer's granted
  scope and may impose a **stricter per-namespace floor** (the terminal requires control, §7).
- **Live views come from the owner only.** A mirroring third Mac holds transcripts, not live state.
  The mux answers `.notFound` for a session this host doesn't own, and the client routes to the
  owning host's connection. The phone already holds one connection per host. A peer Mac uses its
  existing `PeerClient` to the owner.
- Limits enforced by the mux: at most 8 open views per connection (then `.tooManyViews`), a 2 MiB
  maximum blob per frame (well under `WireFraming.maxFrameSize` of 16 MiB), and an `epoch` of at
  most 64 bytes. Everything is torn down with the connection.

### 4.3 `LiveViewMux` (in `ConnectionHandler`, both twins)

For each connection it keeps a view table: `viewID → { producer handle, window, unacked, pending
queue, paused }`.

- **Credit window.** `unacked < window` is required to send, the same discipline as the
  Hydrangea shard ack window (`HydrangeaFormat.shardAckWindow`). `ConnectionHandler.send` is
  fire-and-forget with no transport backpressure signal, so application-level credit is the only
  reliable brake, and it protects the relay room too.
- **Batching tick.** Frames emitted between flushes are sealed into **one** `viewFrames` message.
  The tick is 50 ms on LAN, tailnet or direct and 200 ms on the relay. A frame is flushed early
  when it would push the batch past 512 KiB. When nothing is pending, the tick is idle and no
  timer runs.
- **Byte budget.** A token bucket per connection covers all views together: unlimited on LAN, 8 MB/s
  on tailnet or direct, **64 KB/s on the relay**. When the bucket is empty the view counts as
  congested, and the same coalescing rules apply.
- **Path class.** The mux knows the connection's `SyncTransportHint` and exposes
  `.local` (lan/tailnet/direct) or `.relayed` (relay) to producers. A relay→direct upgrade
  (§3.3) raises the class mid-view. The mux calls `pathChanged` so producers can lift their tier.
  The reverse happens on a downgrade.

### 4.4 Delegate (`HydrangeaNode`)

`Delegates` gets a new optional slot `liveViews: (any HydrangeaLiveViewDelegate)?`. When the slot
is nil, the node does not advertise `canServeLiveViews`.

```swift
public protocol HydrangeaLiveViewDelegate: Sendable {
    /// Validate and start a producer. Throwing `HydrangeaLiveViewError.{unsupported, forbidden,
    /// notFound}` maps to the matching close reason; anything else → `.error` (sanitized).
    func openView(_ request: HydrangeaLiveViewRequest, sink: HydrangeaLiveViewSink) async throws
        -> any HydrangeaLiveViewProducer
}

public struct HydrangeaLiveViewRequest: Sendable {
    public let namespace: String; public let sessionID: SessionID?; public let params: JSONValue
    public let resume: LiveViewResume?; public let peer: HydrangeaAppMessagePeer  // scope included
}

public protocol HydrangeaLiveViewProducer: Sendable {
    func update(params: JSONValue?, paused: Bool?) async
    func pathChanged(_ path: HydrangeaLiveViewPath) async
    func resync() async          // mux discarded pending appends; emit a fresh replace
    func cancel() async          // close, disconnect, or owner teardown
}

/// Handed to the producer; all methods are cheap and non-blocking except `waitForCredit`.
public protocol HydrangeaLiveViewSink: Sendable {
    var path: HydrangeaLiveViewPath { get }          // .local / .relayed + budget bytes/s
    var isCongested: Bool { get }                     // window full, paused, or budget empty
    func waitForCredit() async                        // resumes when a frame could be sent now
    func emit(_ mode: LiveViewFrameMode, epoch: String, body: JSONValue, blob: Data?)
    func finish()                                     // one-shot done → viewClosed(.complete)
}
```

Push and pull both work through the same sink. Cheap producers such as shell rows just `emit`, and
the mux coalesces them. Expensive producers such as the VM screen `await waitForCredit()` *before*
capturing, so a slow viewer lowers the capture rate instead of wasting encodes.

Server lifecycle. `HydrangeaServerBridgeAdapter` and `HydrangeaServerLifecycle` wire the delegate
the same way they wire `appMessages`. The legacy (non-node) route adds a matching
`SyncHostBridge.liveViews` accessor, so the feature works on every rollout profile.

### 4.5 Client half (`SyncClient`)

`SyncClient.Event` is a public enum, so a new case would break exhaustive downstream switches.
The client API is therefore an **actor method**, not an event:

```swift
public func openView(_ open: LiveViewOpen) throws -> LiveView   // throws .unsupported w/o host bit
public struct LiveView: Sendable {
    public let frames: AsyncThrowingStream<LiveViewFrame, Error>  // ends on viewClosed / disconnect
    public func update(params: JSONValue?, paused: Bool?) async
    public func close() async
}
```

`SyncClient` routes `viewFrames` by `viewID`. It **acks automatically when the consumer pulls a
frame** from the stream, so credit tracks actual rendering speed rather than socket speed. Acks
for several views collapse into one `viewAck` per 50 ms. On reconnect it re-opens every live view
with `resume` set to the last `(epoch, seq)` it consumed.

### 4.6 Fixtures and ABI

Six new discriminator tags, `viewOpen viewUpdate viewAck viewClose viewFrames viewClosed`, give
6 × v1/v2 × `.json`/`.cbor.hex` × 2 trees = **48 new files**. The Welcome key changes 8 existing
files and the Hello key changes 4, per the §10.7 arithmetic. Multi-value vectors go into
`ProtocolProjectionVectorTests`: every close reason, append/replace, blob present or absent, and
resume present or absent. The purity gate adds no allowlist rows, because Hydrangea source names
no product namespace.

## 5. Nucleic product layer

### 5.1 Readiness advertisement

The host publishes which view schemas it serves in its **peer facet map**, following the
`com.nucleic.projection` pattern (§10.7):
`com.nucleic.views = { "version": 1, "shell": 1, "vmScreen": 1, "terminal": 1, "files": 1 }`.
The viewer shows a panel as live only when the Welcome bit is set **and** the facet names a schema
version it understands. Otherwise it shows an "Update ‹host› to view this panel" row. This keeps
product strings out of `WireCapabilities`, which Hydrangea owns.

### 5.2 `NucleicLiveViews` module

This is the shared namespace constants and codecs. Bulk payloads use **compact CBOR in `blob`**
with short integer keys, not `JSONValue`. That keeps repeated per-row key names off the wire, which
matters for a 1000-row shell tail. `body` stays a small human-debuggable header.

| Namespace | Mode pattern | Epoch | Scope floor |
| --- | --- | --- | --- |
| `com.nucleic.view.shell` | snapshot `replace`, then `append` deltas | host launch ID + ring-clear generation | view |
| `com.nucleic.view.shell-payload` | one-shot `replace` | same as shell | view |
| `com.nucleic.view.vm-screen` | `replace` only (latest wins); v2 tile patches `append` | capture-session ID | view |
| `com.nucleic.view.terminal` | snapshot `replace`, then `append` VT bytes | terminal instance ID | **control** + owner setting |
| `com.nucleic.view.files` | one-shot listing/content, optional live `replace` | file identity + mtime | view |

## 6. Shell Viewer and VM Monitor

### 6.1 Shell events (`com.nucleic.view.shell`)

**Params:** `{ sessionID, environment?: {kind,id}, kinds?: [String], tail: Int, previewHead: Int }`.
The phone defaults to `tail` 200 and a Mac to 1000 (the ring capacity). `previewHead` defaults to
160 bytes. The VM Monitor's embedded log opens the same namespace **with `environment` set**, so the
host filters server-side and never sends agent-shell rows to a VM-only view. Free-text search and
the kind toggles in the header stay client-side over the held tail.

**Producer** (`ShellViewProducer`, NucleicCore):

- **Source.** `HydrashellEventLog` gets a subscription hook: an `AsyncStream` of
  `(sessionID, Change)`, where `Change` is `.upsert(event)`, `.trimmed(belowSeq)` or `.cleared`.
  Today the panel observes the whole `@Observable` log, and a remote producer must not diff arrays.
  The hook fires from the existing `append`, `retireRunningRow` and `clear` paths, and costs
  nothing without subscribers.
- **Snapshot.** The newest `tail` rows of the in-memory ring, plus lifetime per-kind totals, bytes
  intercepted and the environment list. The snapshot does **no GRDB read**: the ring is already
  hydrated.
- **Resume.** `HydrashellEvent.seq` is *not durable* across launches (it is renumbered on reload),
  so the epoch is `launchID:clearGeneration`. A matching epoch with `afterSeq ≥ oldest held seq`
  sends only rows past `afterSeq`. Anything else sends a fresh snapshot.
- **Coalescing** before `emit`, per view, over a 100 ms window (400 ms on the relay):
  - Multiple upserts of one `seq` collapse to the last. An `exec-start` that finishes inside the
    window arrives as a single finished row. The running→finished rewrite is an upsert keyed by
    `seq`, which is exactly how the local panel updates the row in place.
  - Totals are sent once per window as absolute values, not increments, so a dropped window is
    self-healing.
  - A burst above 500 rows per window (a `find /` pipeline) collapses to the newest 500 plus a
    `gap: {count, fromSeq, toSeq}` marker. The panel renders the marker as "‹n› rows skipped while
    streaming". It can re-fetch them by resyncing, which sends a snapshot of the newest tail.
- **Payload previews stay lazy.** Rows carry `previewHead` bytes (enough for a collapsed row),
  `bytes`, `truncated` and `hash`. Expanding a row opens a one-shot
  `com.nucleic.view.shell-payload {seq, epoch}` and receives the full redacted preview (≤ 64 KB,
  already redacted in-guest per HYDRASHELL.md). Most previews are never expanded, so this removes
  most shell-view bytes.
- **Row wire shape** (CBOR int keys): seq, at (ms since epoch), env index (into the snapshot's
  environment table; a delta adds new environments inline), shellID index (interned the same way),
  kind, summary, detail?, details (the same enum the local panel lays out), previewHead?, bytes?,
  truncated, hash?, isRunning. A typical `exec` row is about 120–200 bytes.

**Viewer.** `HydrashellViewerPanel` currently reads `store.hydrashellEvents` directly. Refactor it to
read through a `HydrashellFeed` protocol (`events`, `environments`, `stages(pipeline:)`, `totals`,
`clear`), with two conformers: `LocalHydrashellFeed` (the existing log) and `RemoteHydrashellFeed`
(folds snapshot and deltas from a `LiveView`, and stitches pipelines client-side using the same
`HydrashellPipelineKey` logic). `HydrashellEventRow` is reused unchanged. The row's `worktreeRoot`
comes from `SessionSummary.worktreePath` (a path on the owner), used only to shorten displayed
paths. The remote **Clear** button hides rows locally. It does not clear the owner's log.

### 6.2 VM screen (`com.nucleic.view.vm-screen`)

**Params:** `{ sessionID, vm: "mac"|"linux", maxPixelWidth, maxPixelHeight, maxFps?, codec: ["jpeg"] }`.
The viewer sends its **pane size in device pixels**, and a `viewUpdate` when the pane resizes or
goes fullscreen.

**Host: `VMScreenCaptureHub`** (NucleicCore, new). This is the single owner of framebuffer
capture per VM. It **replaces the direct polling** in `VMMonitorPanel` and `VMMonitorPiPController`,
so local and remote consumers share one capture loop.

- **Consumers** register with `{ tier, maxFps, paused }`: the local panel, the PiP, and each remote
  view. The capture rate is `min(state ceiling, max over consumers of maxFps)`. The rate is **zero
  when every consumer is paused or gone**, so no `cacheDisplay` calls happen at all. That subsumes
  today's `VMMonitorPiPState.visibleSessionID` double-capture guard.
- **State ceilings** (the existing overlay state): live 15 Hz, working-in-background 4 Hz, idle 0.5 Hz,
  waiting or paused 0.5 Hz (the overlay badge rides in `body`).
- **Tier ladder.** The requested size is quantized to the nearest ladder width at or above it:
  **480, 800, 1280, 1920**. The relay caps at 800. N viewers therefore produce at most four encodes
  per captured frame, typically one or two. Aspect ratio is preserved and there is never an upscale.
- **Change detection.** After the (main-actor) capture, the hub computes a 64×40 luma thumbnail
  off-main (~10 µs) and compares it to the last *emitted* thumbnail for each tier. If it is
  unchanged (mean absolute difference below a threshold), the hub **encodes nothing and sends
  nothing**. Every 5 s it sends a heartbeat `replace` with `{unchanged: true, overlay}` and no blob,
  so the viewer's overlay and staleness indicator stay truthful. An agent staring at a static
  dialog costs close to zero bytes.
- **Credit-first capture.** Each remote consumer's loop is `await sink.waitForCredit()`, then take
  the hub's latest frame for its tier (encoding lazily and at most once per tier per capture), then
  `emit(.replace, blob: jpeg)`. A slow link lowers the effective fps. It never queues stale frames,
  and the mux drops any superseded replace anyway.
- **Path budgets:**

  | Path | Max tier | Max fps | JPEG quality | Typical frame |
  | --- | --- | --- | --- | --- |
  | LAN / tailnet / direct | 1920 (as requested) | 10 remote (15 local) | 0.65 | 60–180 KB at 1280 |
  | Relay | 800 | **1** | 0.45 | 25–45 KB |

  At 1 fps and 800 px, a relayed viewer is about 35 KB/s worst case, inside the 64 KB/s relay
  budget, with room left for a shell view. Change detection usually makes it far less.
- **Body:** `{ w, h, capturedAt, overlay: "live"|"background"|"waiting"|"paused", vmState, unchanged? }`.
  The viewer shows "updated ‹n› s ago" when heartbeats say the screen is unchanged.
- **Future codecs (not in v1).** `codec` is negotiated as a list so a later version can add
  `"tiles"` (64 px dirty tiles as `append` patches with a periodic keyframe `replace`, a large win
  for terminal-like guests) or `"h264"` (VideoToolbox, which suits motion-heavy screens). v1 ships
  JPEG plus change detection. That is simple, stateless, and resync-trivial.

**Viewer.** `VMMonitorPanel` reads through a `VMScreenFeed` protocol with two conformers:
`LocalVMScreenFeed`, a hub consumer, and `RemoteVMScreenFeed`. The panel's candidate VM names come
from `MacVMManager.vmName(for:)` and `linuxVMName(for:)` locally. For a remote session they come
from `body.vmState` after opening both `vm` kinds; the host immediately closes a VM that isn't
running with `.notFound`. The embedded shell log is a second view, `shell` with `environment` set.
The `panelRegionKinds` rule still hides it when a full Shell Viewer shares the region. Visibility
drives `paused`: `WindowVisibilityReader` on the Mac, and `scenePhase` plus
`onAppear`/`onDisappear` on iOS.

## 7. Terminal (read-only mirror)

Today a terminal is a **view-local PTY**. Each Terminal panel forks its own login shell in the
worktree. A remote "terminal view" therefore mirrors **the owner's open terminal panels** for that
session. It does not start a shell on the owner; that would be remote execution, which is out of
scope.

- **`TerminalMirrorRegistry`** (NucleicCore) keeps, for each live terminal
  `(sessionID, panel instance id)`: a 256 KiB ring of raw output bytes, cols×rows, and a title. The
  tap is a `LocalProcessTerminalView` subclass overriding `dataReceived(slice:)`, which records into
  the ring and then calls super. Registration ends when the panel closes. **Nothing is recorded
  until a first remote viewer subscribes to that session.** Before that, the tap is a single branch.
- **Params:** `{ sessionID, terminalID? }`. The snapshot lists the session's live terminals and, for
  the selected one, sends the ring (`replace`). Deltas are raw VT bytes (`append`), coalesced over
  33 ms (250 ms on the relay). A resize is a small `replace` of the metadata. When the mux asks for
  a resync (the viewer fell behind by more than the append cap), the producer sends the ring again.
  Ring replay reconstructs the screen, because terminals are replayable byte streams.
- **Scope:** **control**, plus an owner setting, *Settings → Devices → "Let paired devices watch
  open terminals"* (default **on** for control-scope devices). A terminal is the user's personal
  shell and can show things the transcript never did. A view-scope device gets `.forbidden`.
- **Viewer:** the peer Mac renders with SwiftTerm `TerminalView` with input disabled. The iPhone
  adds the **SwiftTerm** package (it supports UIKit) to the NucleicRemote target and renders
  read-only with pinch-to-zoom. If the owner has no terminal open for the session, the viewer shows
  "No terminal open on ‹host›". On a peer Mac, **opening a Terminal panel for a peer-owned chat now
  shows this mirror** instead of the owner-only placeholder (SD08).

## 8. Files and Editor (read-only)

`com.nucleic.view.files` supports two request shapes:

- **Listing** `{ sessionID, op: "list", path }`, one-shot: entries `{name, isDir, size, mtime}`,
  sorted the same way `FileExplorerPanel` sorts, capped at 2000 with a `truncated` flag. The phone
  and a peer Mac expand directories lazily, exactly as the local tree does.
- **Content** `{ sessionID, op: "read", path, maxBytes (default 512 KiB), live? }`: a `replace`
  carrying the bytes in `blob`, with `{size, truncated, isBinary, mtime}`. With `live: true` the view
  stays open. The producer watches the file (a `DispatchSource` vnode source) and emits a new
  `replace`, debounced 500 ms. It only emits when mtime or size changed **and** the view has credit,
  so an agent rewriting a file repeatedly sends its latest version only.
- **Confinement.** Paths are resolved relative to the session's worktree. After resolving symlinks
  (`realpath`), the path must remain inside the worktree root. Otherwise the view closes with
  `.forbidden`. `.git/` internals are denied. Reads use the owner's worktree, so it must be
  provisioned; otherwise the view closes with `.notFound`.
- **Viewer.** `FileExplorerPanel` and `EditorPanel` go through a `WorktreeFileSource` protocol
  (local `FileManager` or remote). The editor is read-only for remote sessions: syntax highlighting
  as today, no save, and a "Viewing ‹host›'s copy" chip.

## 9. Workers, Plan, Pull Request (no new stream)

These panels are served by the **unified projection** and session facets that are already mirrored.

- **Workers.** Fix A06/A07/A09/A10/A12. Replace `WorkersPanel`'s owner-only reads (`store.activity`,
  `store.workerLockEvents`, `store.openSession`) with projection-derived fields
  (`openProjection.workerTree`, worker rows' status and step from the `com.nucleic.session`
  Orchestra facets, and lock state from the Hydrangea lock fold, which peers already observe). On
  iOS, add a Workers list to `SessionDetailView` built from `NucleicWorkerTree`.
- **Plan.** It already works on peer Macs. On iOS, add a Plan tab rendering the latest
  `ExitPlanMode` card and the plan's to-dos from the transcript. Answering goes through the existing
  `approvalRespond`.
- **Pull Request.** Extend the `com.nucleic.session` facet (additive, `decodeIfPresent`) with
  `pullRequest: { number, url, state, title, isDraft, checks: "pass"|"fail"|"pending"|nil }`,
  resolved on the owner by `PullRequestChatLinks.pullRequest(for:live:)`. It rides the existing
  `sessionUpdated` path, so nothing new streams. A peer Mac with GitHub auth renders the full
  `PullRequestDetailView` using the owner's repo slug and number through its **own** `gh`. The
  iPhone shows a summary card with "Open on GitHub". PR diff and discussion are not proxied through
  the owner.

## 10. Client UX

**Peer Mac.** `PanelHost` picks the feed by `store.openHostID`: local conformers for owned chats,
remote conformers for peer-owned chats. The panels, rows and chrome are otherwise identical. The
per-kind subtitles in `PaneledChatView` (event totals, the PR number) read from the feed or facet.
A panel whose host lacks the capability or facet shows the update-required row.

**iPhone.** `SessionDetailView` gets an **Inspect** toolbar menu: *Shell · Screen · Terminal · Files
· Workers · Plan · Pull Request*. Each item is a pushed view. On iPad, `AdaptiveRootView` can dock
one as a trailing column. The Screen view has pinch-zoom, and double-tap goes fullscreen landscape,
which sends a `viewUpdate` with the larger pixel size to lift the tier. Views close on disappear and
pause when the app is backgrounded. Nothing is persisted: `SessionCache` does not store view data,
so previews and file contents live only in memory.

## 11. Resource and bandwidth budget

| Situation | Owner CPU | Bytes on the wire |
| --- | --- | --- |
| No remote viewer | unchanged from today (hooks are idle branches) | 0 |
| Shell view, busy agent (~50 events/s) | project ~50 rows/s from the ring | ~100 ms batches of ~5 rows ≈ 10 KB/s LAN; relay 400 ms batches, same bytes, 2.5 frames/s |
| VM view, static screen | 0.5 Hz capture + 64×40 luma diff | heartbeat only (≈100 B / 5 s) |
| VM view, active screen, LAN, 1280 px | ≤10 captures/s, 1 encode per tier | ≤1.5 MB/s, credit-limited to the viewer's render rate |
| VM view, relay | ≤1 capture/s, 800 px, q0.45 | ≤45 KB/s (budget 64 KB/s per connection) |
| Terminal, `cargo build` spew | ring append only | ~33 ms batches; relay 250 ms; resync instead of backlog |
| 3 viewers on one VM + local panel | **one** capture loop, ≤4 encodes | per-viewer, independently flow-controlled |

## 12. Security and privacy

- Everything rides the existing Noise SecureChannel. The relay sees only frame sizes and timing.
  (VM frame sizes leak coarse screen activity to the relay operator; this is accepted, and change
  detection reduces it.)
- Scope floor view, raised to control for the terminal plus the owner setting. Files are confined
  to the worktree, `.git/` is denied, and reads have size caps. Shell previews are already redacted
  in-guest; the lazy full-payload fetch serves the same redacted text.
- View-only. There is no input path: `LiveViewUpdate.params` is validated per namespace and never
  carries pointer, key or PTY input.
- The phone keeps nothing on disk. A peer Mac keeps nothing either: remote feeds are not written to
  its own `nash_event` table.

## 13. Compatibility

| Pair | Behaviour |
| --- | --- |
| New viewer → old host | no `canServeLiveViews`: the panel shows "Update ‹host›"; no `view*` sent |
| Old viewer → new host | no `canReceiveLiveViews`: the host never emits `view*` |
| New ↔ new, facet lacks a namespace (partial rollout) | that panel shows the update-required row; others work |
| Viewer connected via a mirroring third Mac | live views are owner-only: `.notFound`, client uses its owner connection |
| Relay ↔ direct upgrade mid-view | `pathChanged`: the tier and fps lift or drop without reopening |
| Owner relaunch | epochs change, so resumes fall back to a fresh snapshot |

## 14. Implementation phases

1. **Hydrangea primitive.** DTOs and twins, envelope tags, capability bits, `LiveViewMux` in both
   `ConnectionHandler` twins, the delegate slot and server wiring, the `SyncClient.openView` API,
   48 fixture files, and `ProtocolProjectionVectorTests`. Mux tests: credit window, replace-drops,
   append-cap resync, batching, relay budget, the view cap, disconnect teardown, and the scope floor.
   Run the convergence gate.
2. **Shell Viewer.** The `NucleicLiveViews` module, the log subscription hook, `ShellViewProducer`
   and the payload one-shot, the `HydrashellFeed` refactor, the peer-Mac panel, and the iOS Shell
   view.
3. **VM Monitor.** `VMScreenCaptureHub` (migrate the local panel and PiP onto it first, with no
   remote behaviour change, and verify one capture loop in Instruments), the tier ladder, change
   detection, the remote producer, and the peer-Mac and iOS Screen views.
4. **Workers, Plan, PR.** Projection-backed Workers fixes, the PR facet, iOS tabs.
5. **Files and Editor.** Producer with confinement, `WorktreeFileSource`, read-only editor chrome.
6. **Terminal mirror.** Registry and tap, owner setting, SwiftTerm on iOS.

Each phase ships behind its own facet entry (§5.1), so phases can land independently.

## 15. Validation

- Unit: mux flow control and coalescing, codec round-trips, epoch/resume, the tier-ladder
  quantizer, the change-detection threshold, and path confinement (symlink escape, `..`, `.git`).
- Protocol: the fixture corpus in both trees, the convergence gate, and the purity gate (no new hits).
- Integration (`nucleic-smoke`): two hosts over a loopback relay. Assert the relay VM view stays
  ≤ 64 KB/s and ≤ 1 fps, and that a static screen sends only heartbeats.
- Manual: a peer Mac and an iPhone watching a macOS VM agent over LAN, then forced relay. Instruments
  on the owner confirms one capture loop with 0 captures when all viewers are hidden.

## 16. Open questions

1. **Terminal default.** "Let paired devices watch open terminals" is on by default for
   control-scope devices. Should it default to off?
2. **Relay VM budget.** Is the proposed 1 fps / 800 px / 64 KB/s-per-connection cap right, or should
   the relay tier be user-adjustable per device?
3. **Tile/H.264 codec.** Worth scheduling after v1 telemetry, or only if relay users complain?
