# Remote Live Views — Shell Viewer, VM Monitor and the other side panels, on remote devices

Status: **approved design, implementation in progress** (revised 2026-09-29).
Scope decided with the owner:

- **Targets:** iPhone and peer Macs.
- **Panels:** every side panel (Shell Viewer, VM Monitor, Terminal, Files, Editor, Workers, Plan,
  Pull Request).
- **Remote should feel identical to local.** Anything the local panel can *write*, the remote
  panel can write too, at control scope:
  - **Terminal:** full interactive shells hosted on the owner.
  - **Editor:** save.
  - **VM:** stays view-only. The local VM Monitor is read-only, and agents drive the VM through
    tools.
- **Relay cap:** VM frames may travel over the cloud relay at a **fixed** low tier (800 px, 1 fps,
  64 KB/s per connection). It is **not user-adjustable**.
- **Bandwidth optimizations** (H.264, change detection, compression, adaptive bitrate) are **on by
  default**. A single user-facing toggle turns them off (§10.1).
- **Terminal access for paired devices** is on by default.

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
   capture and H.264/JPEG encode). Congestion never causes wasted encodes, only fewer of them.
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
8. **Remote feels local.** A remote panel reads what the local panel reads, and writes what the
   local panel writes. Input rides the same view (`viewInput`) at control scope, so there is no
   parallel verb family per panel.

## 3. Architecture

```
 viewer (iPhone / peer Mac)                      owner Mac
 ─────────────────────────                      ─────────────────────────────────────────────
 Panel UI  ──▶ RemoteViewModel (@Observable)     NucleicLiveViewProvider (HydrangeaLiveViewDelegate)
                 │  NucleicLiveViews schemas        ├─ ShellViewProducer   ← HydrashellEventLog
                 ▼                                  ├─ VMScreenProducer    ← VMScreenCaptureHub
 SyncClient.openView(…) ──── viewOpen ─────────▶    ├─ TerminalProducer    ← TerminalHost (PTYs)
     AsyncThrowingStream ◀── viewFrames (batch) ─   ├─ FilesProducer       ← worktree (confined)
     auto viewAck        ──── viewAck ─────────▶    └─ (Workers/Plan/PR: projection + facets, §9)
     LiveView.send(input) ─── viewInput ───────▶       (control scope; keys, resize, save)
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
`tools/hydrangea-convergence/check.py`). All messages are CBOR on the wire, and `blob` is a native
CBOR byte string (major type 2) with no base64.

That takes an explicit opt-in. `Data`'s default `Codable` form, which the CBOR codec keeps for every
existing field because it is wire contract, is an array of integers. That form costs about 1.9× on
random bytes such as H.264 or deflate output. `LiveViewFrame` and `LiveViewInput` encode `blob`
through `CBORByteString` (`HydrangeaProtocol/CBOR/CBORValue.swift`), which the encoder writes as
major type 2. Its decoder also accepts the integer-array form, and JSON sees plain base64 `Data`.

```swift
// Client → host
case viewOpen(LiveViewOpen)
case viewUpdate(LiveViewUpdate)
case viewInput(LiveViewInput)     // control scope; keystrokes, resize, save …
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
public struct LiveViewInput  { viewID; inputSeq: UInt64; body: JSONValue; blob: Data? }
// inputSeq is per-view, client-assigned, monotonic; the host applies inputs in order and
// ignores a seq it has already applied (reconnect replays are harmless).
public struct LiveViewAck    { acks: [Item] }  // Item { viewID, throughSeq } — one ack per batch
public struct LiveViewClose  { viewID }

public struct LiveViewFrame: Sendable, Codable, Equatable {
    public let viewID: String
    public let seq: UInt64               // per-view, host-assigned, monotonic within `epoch`
    public let epoch: String             // producer-defined continuity token
    public let mode: LiveViewFrameMode   // .replace | .append | .event (raw-string, unknown ⇒ replace)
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
  H.264 P-frames are appends, and their IDR keyframes are replaces (§6.2).
- **`event`**: a side-channel message that is not view state, such as a save result or an input
  rejection. It is never coalesced, never dropped by a later `replace`, and still counts against
  the credit window.

One-shot reads (a directory listing, file contents, a full shell payload) use the same primitive:
the producer emits one `replace` and the host sends `viewClosed(.complete)`. This avoids adding a
second request/response verb family.

### 4.2 Capabilities, scope, limits

- `WireCapabilities.canServeLiveViews` (Welcome) and `WireClientCapabilities.canReceiveLiveViews`
  (Hello). An absent key decodes as false, and the encoder writes each key **only when true**, so
  no existing Welcome or Hello fixture changes. The host throws on an unknown `ClientMsg`, so a
  client never sends `view*` without the host bit. The host never emits `viewFrames` or `viewClosed` to a client without the Hello bit.
- **Scope floor: view.** This is the explicit read-only scope design §10.6 asks for. It does not
  weaken `appRequest`, which stays at control scope. The delegate receives the peer's granted
  scope and may impose a **stricter per-namespace floor** (the terminal requires control, §7).
- **Input floor: control.** The mux drops `viewInput` from a view-scope peer before it reaches the
  producer, and answers with an `event` frame `{inputRejected: inputSeq, reason: "forbidden"}`.
  This matches the `appRequest` floor, so a read-only device can watch but never type or save. A
  namespace may be stricter still (the terminal also checks the owner setting). Input for an
  unknown `viewID` is ignored, because it races with close. Each input is capped at 1 MiB of
  `blob`, and the mux caps un-applied inputs at 64 per view, rejecting more with `busy`.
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
  timer runs. Two cases skip the tick, because the frame would gain nothing by waiting:
  - **Leading edge.** An emit into an idle mux, a full tick after the last flush, goes out at once.
    That keeps keystroke echo in the interactive terminal off the 50/200 ms tick. The rest of a
    burst still coalesces.
  - **Credit release.** An ack that frees window for already-pending frames flushes them
    immediately. With a 2-frame window, 40 frames drain in about 0.15 s instead of about 1.2 s.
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

As built (`HydrangeaNode/HydrangeaLiveViewDelegate.swift`):

```swift
public protocol HydrangeaLiveViewDelegate: Sendable {
    /// Throw `LiveViewTerminated(reason:)` to refuse: `.unsupported` (namespace not served),
    /// `.forbidden` (scope below the namespace floor), `.notFound` (no such session). A
    /// `WireError` maps the same way; anything else closes with `.error`.
    func openLiveView(_ request: HydrangeaLiveViewRequest, sink: HydrangeaLiveViewSink)
        async throws -> any HydrangeaLiveViewProducer
}

public struct HydrangeaLiveViewRequest: Sendable, Equatable {
    viewID, namespace, sessionID: SessionID?, params: JSONValue, resume: LiveViewResume?,
    paused: Bool,                       // opened as a prefetch; produce nothing until unpaused
    peer: HydrangeaAppMessagePeer,      // deviceID, deviceName, grantedScope
    path: LiveViewPath                  // path at open; changes arrive via pathChanged
}

public protocol HydrangeaLiveViewProducer: AnyObject, Sendable {
    func update(params: JSONValue) async                 // default: no-op
    func setPaused(_ paused: Bool) async                  // default: no-op
    func handleInput(_ input: LiveViewInput) async throws // default: rejects (.unsupported)
    func resync() async          // mux discarded pending appends; emit a fresh replace
    func pathChanged(_ path: LiveViewPath) async          // default: no-op
    func cancel() async          // close, replace, disconnect, or owner teardown
}
// update/setPaused/handleInput run serially per view, in arrival order. Only a control-scope
// peer's input reaches handleInput; a thrown error becomes an `event` frame
// {inputRejected: inputSeq, reason}, and the view stays open.

/// Handed to the producer. Every member is cheap and thread-safe except `waitForCredit`.
public final class HydrangeaLiveViewSink: Sendable {
    var viewID: String; var path: LiveViewPath; var isOpen: Bool
    var isCongested: Bool                  // paused, window full, or budget spent
    func waitForCredit() async             // resumes when uncongested or gone; cancellation-safe
    @discardableResult func emit(epoch:mode:body:blob:) -> UInt64?  // seq, or nil if not queued
    func finish(_ reason: LiveViewCloseReason = .complete)  // after queued frames drain
}
```

`emit` returns nil when the view is gone, or when it is an `append` the mux is discarding until the
producer's next `replace`. A blob over 2 MiB, or an epoch over 64 bytes, closes the view with
`.error`.

Push and pull both work through the same sink. Cheap producers such as shell rows just `emit`, and
the mux coalesces them. Expensive producers such as the VM screen `await waitForCredit()` *before*
capturing, so a slow viewer lowers the capture rate instead of wasting encodes.

Server lifecycle. `HydrangeaServerBridgeAdapter` and `HydrangeaServerLifecycle` wire the delegate
the same way they wire `appMessages`. The mux talks to `SyncHostBridge.openLiveView`, whose default
implementation throws `.unsupported`, so a bridge without a delegate refuses every view and the
legacy (non-node) route can serve views by implementing that one method.

### 4.5 Client half (`SyncClient`)

`SyncClient.Event` is a public enum, so a new case would break exhaustive downstream switches.
The client API is therefore an **actor method**, not an event:

As built (`HydrangeaProtocol/Sync/LiveViewClient.swift`):

```swift
extension SyncClient {
    /// Throws WireError(.unsupported) unless both capability bits were negotiated.
    public func openView(namespace: String, sessionID: SessionID? = nil,
                         params: JSONValue = .null, resume: LiveViewResume? = nil,
                         window: Int = 4, paused: Bool = false) throws -> LiveView
}
public final class LiveView: Sendable {
    let viewID: String, namespace: String
    var frames: Frames                      // AsyncSequence of LiveViewFrame; single consumer
    var resumePoint: LiveViewResume?        // (epoch, seq) of the last frame pulled
    func update(params: JSONValue? = nil, paused: Bool? = nil) async
    @discardableResult func send(_ body: JSONValue, blob: Data? = nil) async throws -> UInt64
    func close() async
}
```

- **View IDs** are minted client-side as UUIDs and never reused. A late frame or `viewClosed` for
  an earlier view therefore can't be mistaken for a live one, and `.replaced` is ignored.
- **Credit.** `SyncClient` routes `viewFrames` by `viewID` and **acks when the consumer pulls a
  frame**, so credit tracks rendering speed rather than socket speed. Acks for all views collapse
  into one `viewAck`, sent once half a view's window has been pulled, or otherwise after 50 ms.
  A consumer that stops iterating (its task is cancelled) closes the view.
- **Endings.**
  - `frames` finishes normally on `.complete` or on a local `close()`.
  - It throws `LiveViewTerminated(reason:)` for every other close reason.
  - A dropped connection throws `LiveViewTerminated(reason: nil)`.
- **Reconnect** is the caller's job. The panel model re-opens on the new connection with
  `resume: view.resumePoint`; a producer that still holds that epoch continues with deltas.

### 4.6 Fixtures and ABI

Seven new discriminator tags, `viewOpen viewUpdate viewInput viewAck viewClose viewFrames
viewClosed`, give 7 × v1/v2 × `.json`/`.cbor.hex` × 2 trees = **56 new files**. Because the
capability keys are written only when true, no existing fixture changes. One Welcome bit
covers all seven tags: a host that serves views also accepts input, and gates input by scope.
Multi-value vectors go into `ProtocolProjectionVectorTests`: every close reason, every frame mode,
blob present or absent, and resume present or absent. The purity gate adds no allowlist rows, because Hydrangea source names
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

| Namespace | Mode pattern | Epoch | Read floor | Input |
| --- | --- | --- | --- | --- |
| `com.nucleic.view.shell` | snapshot `replace`, then `append` deltas | host launch ID + ring-clear generation | view | none |
| `com.nucleic.view.shell-payload` | one-shot `replace` | same as shell | view | none |
| `com.nucleic.view.vm-screen` | H.264: IDR `replace` + P-frame `append`; JPEG: `replace` | encoder-session ID | view | none (view-only, like local) |
| `com.nucleic.view.terminal` | ring `replace`, then `append` VT bytes | terminal instance ID | **control** + owner setting | keys, resize, terminate |
| `com.nucleic.view.files` | one-shot listing/content, optional live `replace` | file identity + mtime | view | save (control) |

**Compression (optimizations on).** Text-heavy blobs (shell row batches, VT output, file content)
over 1 KiB are raw-DEFLATEd when that saves at least 10%. `body = {kind, z: 1, n: inflatedLength}`
marks a compressed blob; the declared length bounds the inflate buffer (capped at 16 MiB), so a
hostile blob can't balloon. `LiveViewBlobCodec` uses `Compression.framework`, which every host and
viewer ships, so no dependency is added. `LiveViewBlobCodec.canDeflate` is false where it's missing
(a Linux build), and a viewer only asks for deflate (the `deflate` param) when it can inflate, so
such a build sends and receives raw blobs. The VM screen is never compressed a second time. Shell
rows and VT output typically shrink 3–6×.

## 6. Shell Viewer and VM Monitor

### 6.1 Shell events (`com.nucleic.view.shell`)

**Params** (`ShellViewParams`): `{ environment?: {kind,id}, kinds?: [String], tail: Int,
previewHead: Int, deflate: Bool }`; the session is the open's own `sessionID`. The phone defaults
to `tail` 200 and a Mac to 1000 (the ring capacity, and the cap). `previewHead` defaults to 160
bytes, capped at 4096. `deflate` is the viewer's "Optimize remote streaming" setting (§10.1),
forced off where the viewer can't inflate. Malformed params parse as the defaults rather than a
refusal. The VM Monitor's embedded log opens the same namespace **with `environment` set**, so the
host filters server-side and never sends agent-shell rows to a VM-only view. Free-text search and
the kind toggles in the header stay client-side over the held tail.

**Serving** (`NucleicLiveViewService`, the app's `HydrangeaLiveViewDelegate`): a session is served
only when `AppStore.liveViewServesSession` holds — persisted, its project known, not
transfer-claimed, not ephemeral. That is the same set the host lists to peers. Anything else is
`notFound`, never `forbidden`, so a peer can't probe for sessions it isn't shown. The floor is
`view`. A cold session's history is hydrated from GRDB before the producer starts.

**Producer** (`ShellViewProducer`, NucleicCore, main actor):

- **Source.** `HydrashellEventLog.addObserver(for:_:)`, a per-session callback delivering
  `.upserted([HydrashellEvent])` or `.reset`. It fires from `record` (one call per hydrashell
  batch), from running-row retirement, and from `clear`/rehydration. It costs nothing without
  observers. The panel's `@Observable` path is unchanged. A remote producer never diffs arrays.
- **Snapshot.** The newest `tail` rows of the in-memory ring, plus lifetime per-kind totals, the
  pipeline stages the rows name, and the environment list (every environment first, so indices are
  stable). The snapshot does **no GRDB read**: the ring is already hydrated. A snapshot whose blob
  would exceed `LiveViewLimits.maxFrameBlobBytes` drops its oldest half of rows until it fits.
- **Epoch and resume.** `HydrashellEvent.seq` is *not durable* across launches (it is renumbered
  on reload), so the epoch is the log's `launchID`. A resume position is deliberately ignored: the
  producer keeps no history of what it sent, and a tail snapshot is cheaper than the bookkeeping
  that would avoid one. Open, resume, `resync`, unpause-after-changes, a params change, a crossing
  of the relay boundary in `pathChanged`, and a log `.reset` all send a fresh snapshot.
- **Coalescing** before `emit`, per view. The window is 100 ms on a LAN path, 200 ms on a
  budgeted local path, and 400 ms on the relay:
  - Multiple upserts of one `seq` collapse to the last. An `exec-start` that finishes inside the
    window arrives as a single finished row. The running→finished rewrite keeps the row's `seq`, so
    it is an upsert, which is exactly how the local panel updates the row in place.
  - Totals are sent only when they changed since the last frame, as absolute values, not
    increments, so a dropped window is self-healing.
  - A burst above 500 pending rows (a `find /` pipeline) keeps the newest 500 plus a
    `gap: {count, fromSeq, toSeq}` marker. The panel renders the marker as "‹n› rows skipped while
    streaming". It can re-fetch them by resyncing, which sends a snapshot of the newest tail.
  - **Credit.** When the sink reports congestion, the flush parks on `waitForCredit()` and keeps
    accumulating, so a slow viewer gets fewer, larger deltas rather than a backlog.
  - **Paused** (prefetch, or the panel is hidden): nothing is collected; unpausing sends one
    snapshot if anything changed.
  - Encoding and deflate run on a detached utility task, chained so frames stay in order. The
    main actor only snapshots rows.
- **Relay caps.** On a relayed path the snapshot tail is capped at 200 and `previewHead` at 160,
  whatever the viewer asked for.
- **Payload previews stay lazy.** Rows carry `previewHead` bytes (enough for a collapsed row, cut
  on a character boundary), `previewMore`, `bytes`, `truncated` and `hash`. Expanding a row opens a
  one-shot `com.nucleic.view.shell-payload {seq, epoch, deflate}` (`ShellPayloadProducer`), which
  emits the full redacted preview (≤ 64 KB, already redacted in-guest per HYDRASHELL.md) as one
  `replace` and finishes `complete`. A seq from another epoch is `notFound`. Most previews are
  never expanded, so this removes most shell-view bytes.
- **Row wire shape** (CBOR positional arrays, not keyed maps): seq, at (ms since epoch), env index
  (into the snapshot's environment table; a delta appends new environments), shellID index
  (interned the same way), kind, summary, detail?, details (the same enum the local panel lays out),
  previewHead?, previewMore, bytes?, truncated, hash?, isRunning. Trailing fields a newer sender adds
  decode as defaults on an older viewer. A typical `exec` row is about 100–180 bytes.

**Viewer (as built).** Frame decoding and folding are shared. `ShellViewFrame(_:)` (in
`NucleicLiveViews`) unpacks a frame into `.snapshot`, `.delta` or `.ignored` (an unknown kind from a
newer host). `ShellViewTimeline` is a value type that folds those frames into a capped tail. A
snapshot replaces everything. A delta from another epoch is dropped. Otherwise a delta upserts by
`seq`, appends to the interned tables and accumulates gap counts until the next snapshot. The
timeline also tracks the local **Clear** watermark, which a new epoch resets. Both viewers decode
off the main actor and fold on it.

- **Peer Mac.** `HydrashellViewerPanel` and the per-kind subtitles in `PaneledChatView` read
  through the `HydrashellFeed` protocol (`events`, `environments`, `total`, `stages`, `clear`,
  `loadPayload`). `HydrashellEventLog` conforms directly for owned chats.
  `RemoteHydrashellFeed` serves peer-owned chats. `AppStore.hydrashellFeed(for:)` hands one out
  per session, and panels retain and release it, so a view is open only while some panel shows
  it. The remote feed rebuilds `HydrashellEvent`s from wire rows, so `HydrashellEventRow` and
  client-side pipeline stitching are reused unchanged.
- **iPhone.** `ShellLiveModel` wraps a `ShellViewTimeline` in a reopen loop that passes the resume
  point and backs off from 1 s to 30 s. `ShellLiveSheet`, reached from the chat's ⋯ menu, shows
  rows newest first. It offers the same filter groups as the Mac panel, fetches a row's full
  payload when the row expands, and stays open only while the sheet is up and the app is active
  (a `.task` keyed on `scenePhase`). The menu item appears only when the owning connection
  advertises `canServeLiveViews` and the host's `com.nucleic.views` facet serves `shell`.

The row's `worktreeRoot` comes from `SessionSummary.worktreePath` (a path on the owner), and is
used only to shorten displayed paths. The remote **Clear** button hides rows locally; it does not
clear the owner's log.

### 6.2 VM screen (`com.nucleic.view.vm-screen`)

**Params** (`VMScreenParams`): `{ maxPixelWidth, maxPixelHeight, maxFps?, codecs, optimize,
needKeyframe? }`. The session comes from the open request. There is no VM selector: a session
runs at most one guest at a time, and the host tracks whichever is up, naming it in
`body.guest` (`"mac"` or `"linux"`). The viewer sends its **pane size in device pixels**, and a
`viewUpdate` only when a resize crosses a tier (so a live window drag sends one update, not
hundreds). `codecs` is the viewer's preference list: `["h264","jpeg"]` when optimizations are on,
`["jpeg"]` when they are off. The host picks the first one it can produce and names it in
`body.codec`. Out-of-range values are clamped; malformed ones fall back to defaults.

**Host: `VMScreenCaptureHub`** (NucleicCore, `VMScreenProducer.swift`). There is one per session
with remote views, created on the first open and dropped when its last producer leaves. It is
the single capture loop for all of that session's remote views. The local panel and PiP keep
their own loop, which a later phase can move onto the hub.

- **Demand-driven.** Each tick, the hub asks every subscribed producer whether it is ready for a
  frame: not paused, not congested (optimizations on), and past its own `1/fps` pacing. With
  none ready it captures nothing. With every producer paused the loop exits and costs nothing
  until one resumes.
- **State ceilings** (the existing overlay state): live 15 Hz, working-in-background 4 Hz,
  waiting or paused 0.5 Hz. The overlay rides in `body.overlay`.
- **No guest.** When no VM is running, or it has no picture yet, the producer sends one
  `.event` with `status: notRunning | booting | noSignal`, sent only when the status changes, and
  the hub re-checks once a second.
- **Tier ladder** (`VMScreenTier`). The requested size is quantized to the nearest ladder width
  at or above it: **480, 800, 1280, 1920**. The relay caps at 800. Aspect ratio is preserved,
  dimensions are even, and there is never an upscale.
- **Change detection** (optimizations on, `VMScreenChange`). With the capture, the hub computes
  a 64×40 luma thumbnail off the main actor. Each producer compares it to the last thumbnail it
  *sent*. If no thumbnail pixel moved past a small noise floor, it **encodes nothing and sends
  nothing**. Captures of one framebuffer are deterministic, so the floor only absorbs scaling
  jitter. It is deliberately not an average: a heartbeat carries no picture, so a small change an
  average smoothed away (one typed character) would never reach the viewer. Every 5 s, or at once
  when the overlay changes, the producer sends a heartbeat `.event` `{unchanged: true, overlay}`
  with no blob, so the viewer's overlay and staleness stay truthful. An agent staring at a static
  dialog costs close to zero bytes.
- **Credit-first.** A congested producer declines the frame instead of capturing it, so a slow
  link lowers the effective fps rather than queueing stale frames. Because a declined frame is
  never encoded, the H.264 reference chain stays intact.

#### H.264 (default codec)

A desktop is mostly static with small moving regions (a cursor, a typing caret, a scrolling log),
which is exactly where inter-frame coding wins. An H.264 P-frame for a caret blink is a few hundred
bytes, where a JPEG re-sends the entire screen.

- **One encoder per view** (`actor VMScreenEncoder`), fed by the session's shared capture hub.
  Views of one session at the same tier are rare (one phone and one Mac is the common case), so
  a per-view encoder keeps each view's reference chain, keyframes, and bitrate independent. It
  also costs no more than a shared one would. The `VTCompressionSession` is configured with:
  - `RealTime = true`, `AllowFrameReordering = false` (no B-frames, so no decode latency);
  - `ProfileLevel = ConstrainedHigh_AutoLevel`, falling back to `Main_AutoLevel`;
  - `EnableLowLatencyRateControl` in the encoder specification;
  - `MaxKeyFrameIntervalDuration` of 10 s, with on-demand IDR through `ForceKeyFrame`;
  - `AverageBitRate`, plus `DataRateLimits` at 1.5× the average per second, from the path
    budget table below, and `ExpectedFrameRate` at the view's fps;
  - BT.709 color tags.
- **Scaling.** The captured `CGImage` is drawn at the tier's size, with CoreGraphics, into an
  IOSurface-backed BGRA `CVPixelBuffer` from the session's pool. VideoToolbox converts it to YUV
  on the media engine. The encode is synchronous: `EncodeFrame` then `CompleteFrames`, so one
  capture produces one output with no callback bookkeeping. The session is rebuilt only when the
  size changes; a bitrate or fps change is applied in place.
- **Framing.** The output is AVCC (length-prefixed NAL units, the VideoToolbox default).
  - An **IDR** is emitted as a `replace`. Its `blob` starts with the SPS and PPS, each behind a
    2-byte big-endian length, followed by the frame's NAL units (`VMScreenH264`), so no
    parameter set is ever base64'd. A `replace` drops any queued P-frames, which is exactly right.
  - A **P-frame** is emitted as an `append`. The body carries `capturedAt` (ms).
  - A new view, `resync()`, a size or guest change, a path budget change, unpausing, or an
    `emit` the mux refused forces an IDR. A viewer's `needKeyframe` is honoured at most once a
    second.
- **Variable frame rate.** Change detection skips the encode entirely when the screen is static,
  so a static screen costs zero bytes apart from the 5 s heartbeat (body only).
- **Adaptive bitrate** (optimizations on, `VMScreenBitrateController`). Each frame the producer
  records whether its view was congested. Once a second, if at least half the frames were,
  it lowers the bitrate by 20%, floored at 25% of the path target. After 5 calm seconds it raises
  the bitrate by 10%, up to the target.
- **Viewer decode** (`VMScreenReceiver`, NucleicLiveViews, shared by the Mac and iOS). Both
  platforms decode in hardware. `CMVideoFormatDescriptionCreateFromH264ParameterSets` builds the
  format from the keyframe's parameter sets. The session is rebuilt only when they change. Each
  frame goes through a `VTDecompressionSession` to a BGRA `CGImage`, off the main actor, which
  both UIs draw as a plain image. A P-frame with no reference, or a decode error, makes the
  receiver call `update` with `{needKeyframe: true}`, at most once a second.
- **JPEG fallback.** When the viewer's list is `["jpeg"]` (optimizations off), or when no H.264
  encoder can be created, each frame is an independent JPEG `replace` (`CGImageDestination`,
  quality in the table below). A view with optimizations off also skips change detection and
  adaptive bitrate, and sends every captured frame at the fps ceiling that its credit allows.
  That is the "raw" mode the toggle promises.

- **Path budgets** (fixed; not user-adjustable):

  | Path | Max tier | Max fps | H.264 target | JPEG quality |
  | --- | --- | --- | --- | --- |
  | LAN | 1920 (as requested) | 15 | 4 Mbps | 0.65 |
  | Tailnet / direct | 1920 (as requested) | 10 | 2 Mbps | 0.6 |
  | Relay | **800** | **1** | **256 kbps** | 0.45 |

  On the relay, H.264 at 800 px and 1 fps averages about 5–15 KB/s on an active screen, against
  about 35 KB/s for JPEG. Both fit inside the 64 KB/s relay budget, with room left for a shell view.
- **Body** (`VMScreenHeader`): `{ kind: "vm-screen", codec, w, h, capturedAt, overlay:
  "live"|"background"|"waiting"|"paused", guest: "mac"|"linux", keyframe?, unchanged?, status? }`.
  A picture carries a blob. A heartbeat has `unchanged: true` and no blob. A `status` says there
  is no picture. The producer's epoch is fixed for its life, so the viewer drops its decoder
  state whenever the epoch changes.

**Viewer.** On the Mac, `VMMonitorPanel` for a peer-owned chat reads `RemoteVMScreenFeed`
(`AppStore.remoteVMScreenFeed(for:)`, keyed and gated like the shell feed) instead of capturing.
The panel maps the feed's picture, overlay, and status onto its existing stage and placeholders,
and names the under-screen shell log's environment from `body.guest`. It holds the feed only while
its window is on screen (`WindowVisibilityReader`). A detached feed pauses the view at once and
closes it after a 20 s linger, so switching tabs resumes on the next keyframe rather than
reopening. The stage's size in device pixels feeds `resize`, which reaches the host only on a
tier change. On iOS, "Screen" in the chat's ⋯ menu opens `ScreenLiveSheet`, a full-screen cover
with pinch-zoom (the stream's tier follows the stage size, not the zoom) and the same overlay
labels. It is open only while the scene is active.

## 7. Terminal (shared, interactive)

Today a terminal is a **view-local PTY**: each Terminal panel's `LocalProcessTerminalView` forks
its own login shell in the worktree, and the shell dies with the view. For a remote device to type
into "the same terminal" as the Mac, the PTY has to move out of the view.

- **`TerminalHost`** (NucleicCore, new). It owns the PTYs, keyed by `(sessionID, terminalID)`. It
  spawns `$SHELL -l` in the session's worktree with the same environment the panel uses today,
  through SwiftTerm's `LocalProcess` (already a root package dependency). For each terminal it
  keeps a 256 KiB ring of raw output bytes, the current cols×rows, the title (OSC 0/2), and the
  exit status. The shell lives until it exits, the user terminates it, or the chat is deleted. It
  no longer dies when a panel closes. This is also a local improvement: reopening the Terminal
  panel reattaches to the running shell instead of starting over.
- **Local panel becomes a client.** `TerminalPanel` renders a plain SwiftTerm `TerminalView` fed
  from `TerminalHost`: the ring on attach, then live bytes. Keystrokes go to `TerminalHost.write`.
  `TerminalCommandBus` targets the host instead of a view. The local and remote paths therefore
  share one implementation, and a local panel and a remote device attached to the same terminal
  see exactly the same session.
- **Params:** `{ sessionID, terminalID? | new: true, cols, rows }`.
  - `terminalID` attaches to a running shell. With neither field set, the host attaches to the
    session's most recently used terminal, or starts one if there are none.
  - `new: true` starts a shell, up to 8 per session.
  - The first frame is a `replace` holding the ring, prefixed with `ESC c` (RIS), so replay
    reconstructs the screen on a clean emulator. The body lists the session's terminals
    `[{id, title, isRunning}]`, so the viewer can offer a switcher.
  - Deltas are raw VT bytes (`append`). When the mux asks for a resync, the producer sends the ring
    again.
- **Input** (`viewInput`, control scope plus the owner setting):
  - `{op: "keys"}` with the bytes in `blob`, written verbatim to the PTY. The viewer's emulator
    produces them, so bracketed paste, arrow keys and control keys behave as they do locally.
  - `{op: "resize", cols, rows}`. The size of the **most recently active client** wins, as in
    tmux's `latest` mode. A local panel counts as a client.
  - `{op: "reply"}` with the bytes in `blob`: what the viewer's emulator sent back while it was
    being fed, which answers a query in the output (cursor position, device attributes). Every
    attached emulator answers the same query, so the host writes a reply only from the active
    client. A viewer never replies to a replayed screen; that query was answered long ago.
  - `{op: "terminate"}` sends SIGHUP to the shell's process group.
- **Latency-aware coalescing.** Output is coalesced over 33 ms on a local path (250 ms on the
  relay). If input arrived on this view in the last 250 ms, the window drops to 16 ms (50 ms on the
  relay), so echo feels immediate while typing and bulk output (`cargo build`) is still batched.
- **Scope:** **control**, plus an owner setting, *Settings → Devices → "Let paired devices use this
  Mac's terminals"* (default **on**). A terminal is a personal shell. A view-scope device, or any
  device while the setting is off, gets `.forbidden`.
- **Viewer:** the peer Mac uses the same SwiftTerm `TerminalView` the local panel uses. The iPhone
  adds the **SwiftTerm** package (it supports UIKit) to the NucleicRemote target. It gets the
  system keyboard and SwiftTerm's accessory bar for Esc, Tab, Ctrl and the arrow keys. On a peer
  Mac, **opening a Terminal panel for a peer-owned chat now attaches to the owner's shells** instead
  of showing the owner-only placeholder (SD08).

**As built.**

- `TerminalHost` / `SharedTerminal` (`Sources/NucleicCore/LiveViews/TerminalHost.swift`) own the
  shells. The local panel (`LocalTerminalModel`) and each `TerminalViewProducer` are equal clients.
  Closing a panel only detaches it. An exited shell stays listed while a client watches it, so
  the viewer can read the last screen and the status. The panel shows "Shell exited with status N"
  and a Restart button.
- SwiftTerm's `LocalProcess.terminate()` cancels its own exit monitor, so `processTerminated`
  never fires for a shell hung up from here. `SharedTerminal.terminate` records the exit itself,
  then reaps the child in a detached task, escalating to SIGKILL after 5 s. A shell hung up from
  here has no exit status. A shell that exits on its own reports its status, or 128 plus the
  signal that killed it.
- With no client attached, nothing would answer a cursor-position query (`ESC[6n`). Some shells,
  hydrashell among them, give up and exit when that happens. So `SharedTerminal` answers
  `ESC[1;1R` itself whenever it has no clients.
- The viewer side is `RemoteTerminal` (`NucleicLiveViews`), shared by the peer-Mac panel and the
  iOS `TerminalLiveSheet`. It keeps its own 256 KiB mirror, so a sheet or panel that comes and
  goes rebuilds without asking the host. It merges runs of keystrokes into one input and a run of
  resizes into the last one, and reconnects with 1–30 s backoff.
- The owner switch is `TerminalSharingSettings.allowPairedDevicesKey`, in the Mac's *Settings →
  Devices → Remote Panels*. When it's off, the facet stops listing the terminal and opens are
  refused.

## 8. Files and Editor (read and save)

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
- **Save** (`viewInput` on a content view, control scope). The local editor's only write is
  `save()`, so the remote gets exactly that: `{op: "save", baseSHA256, force?}`, with the full new
  content in `blob` (zlib-compressed when optimizations are on).
  - The producer hashes the file on disk. If the hash differs from `baseSHA256` and `force` is not
    set, it answers with an `event` frame `{op: "save", result: "conflict", sha256, mtime}` and
    writes nothing.
  - Otherwise it writes atomically (the same `write(to:atomically:)` the local editor uses) and
    answers `{op: "save", result: "ok", sha256, mtime}`.
  - The same confinement applies. A path the save would create must have an existing parent inside
    the worktree.
  - On a conflict the editor shows **Reload** (discard local edits, take the owner's copy) or
    **Overwrite** (resend with `force: true`).
  - A live content view suppresses the watcher echo of its own save.
- **Host.** `FilesListingProducer` (one-shot) and `FilesContentProducer` are in
  `NucleicCore/LiveViews/FilesViewProducer.swift`. `WorktreeConfinement` resolves paths and
  `FilesDisk` does the reads and saves, off the main actor. A content read carries its `sha256`
  only when it is whole; a truncated or binary read is never `writable`. `writable` also requires
  the viewer's scope to be at least control. On non-Darwin hosts the watcher falls back to a 2 s
  poll.
- **Viewer.** `RemoteWorktreeFiles` and `RemoteFileDocument` (in `NucleicLiveViews/RemoteFiles.swift`)
  are shared by the Mac and the phone.
  - `list(path)` opens a listing view and returns its one frame.
  - A `RemoteFileDocument` keeps a live content view open while a task runs it, and reconnects
    with backoff.
  - `save(data, base:, force:)` sends the input and awaits the matching `saveResult` or
    `inputRejected` event, keyed by `inputSeq`.
- **Mac.** `FileSelectionStore` holds a `Target`: either `.local(URL)` or `.remote(RemoteFileRef)`.
  - For a peer-owned chat, `FileExplorerPanel` draws a `RemoteFileTree`. It lists each directory
    when it opens, and lists it again when it reopens.
  - `EditorModel` gains a remote backing:
    - While the buffer is clean, it follows the document.
    - Once the buffer has edits, it notes that the host's copy changed instead.
    - Save sends the buffer's base hash. A conflict offers **Reload** and **Overwrite**.
    - The header shows a network chip, "Editing ‹host›'s copy".
  - Highlighting, preview and ⌘S behave as they do locally. Save is disabled while the host says
    the file isn't writable.
  - Several Editor panels on one file share one live view, and the last panel to leave closes it.
- **Phone.** The ⋯ menu has a **Files** sheet (`FilesLiveSheet`) with a navigation stack of
  directories (pull to refresh). A file opens live in a monospaced editor:
  - **Save** appears only when the file is writable.
  - A conflict raises a Reload/Overwrite alert.
  - A file that isn't writable is shown read-only, with a note explaining why.

## 9. Workers, Plan, Pull Request (no new stream)

These panels are served by the **unified projection** and session facets that are already mirrored.

All three ride the `com.nucleic.session` facet. The owner already broadcasts `sessionUpdated` on
every event batch, so the new fields add a few dozen bytes to frames that were going out anyway.
Every new field is optional and decoded leniently: a malformed field reads as absent, and an older
peer ignores it.

- **Workers.** The worker tree, status and Orchestra placement already came from the projection.
  Two owner-only reads needed the facet, because a peer never receives a worker's events:
  - `workerActivity` (`NucleicWorkerActivityFacet`: `kind`, `verb`, `detail`, `toolName`,
    `sinceMs`) is the owner's `SessionActivity`. `WorkersPanel` prefers the local reading and falls
    back to the facet (`SessionActivity(facet:)`).
  - `workerLocks` (`[NucleicWorkerLockFacet]`) is the worker's own lock trail, the newest
    `NucleicSessionFacet.workerLockLimit` (16) moments. The ledger fold can't be used here: the
    supervisor holds the ledger's locks, so the fold can't attribute them to a worker. The owner
    collects each worker's `note.lock` moments in `ingestUI`. The trail starts empty after the
    owner relaunches, until the worker takes its next lock.
  - On iOS, `SessionDetailView`'s menu gains **Workers** (a sheet listing the chat's workers with
    status, live line, placement and the latest held or awaited lock).
- **Plan.** It already works on peer Macs: `openTranscript`/`openApprovals` are populated for a
  peer chat and `respondToOpenApproval` routes to the owner. On iOS, the menu gains **Plan**, which
  renders the newest `ExitPlanMode` card from the transcript. A plan still awaiting review is
  answered from the chat bar's existing plan card.
- **Pull Request.** `pullRequest` (`NucleicPullRequestFacet`: `number`, `title`, `state`
  (`open|draft|merged|closed`), `checks` (`pass|fail|pending`), `url`, `repo`, `host`) is resolved
  on the owner from its GitHub snapshot. It uses the same branch-then-number join as
  `PullRequestChatLinks` (`Session.pullRequestLinkBranches` / `pullRequestLinkNumbers`). The owner
  republishes a session's summary when its GitHub poll changes that session's PR facet; the
  republish is coalesced and diffed per session.
  - A peer Mac's `PullRequestPanel` falls back to the facet whenever local resolution finds nothing,
    which is always the case for a peer chat's stand-in `Session`. If a local project's GitHub
    remote matches `host` + `repo`, the full `PullRequestDetailView` opens through **this** Mac's
    GitHub access. Otherwise a summary card links to GitHub. The panel header shows `#N · State`
    from the facet.
  - On iOS, the menu gains **Pull Request #N** with a summary sheet and "Open on GitHub".
  - The PR's diff and discussion are never proxied through the owner.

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

### 10.1 "Optimize remote streaming" toggle

This is a single setting on the **viewing** device, because that is where the user notices
quality and cost. It lives in Mac *Settings → Devices* and in the iPhone `SettingsView`, and it is
**on by default**. It travels in each view's params (`optimize: true|false`, plus `codecs` for the
VM screen). The owner honours it per view, so two viewers can choose differently.

| Optimization | On (default) | Off |
| --- | --- | --- |
| VM codec | H.264, hardware encode and decode | JPEG per frame |
| VM change detection and heartbeats | skip static frames | send every captured frame |
| VM adaptive bitrate | on | fixed quality |
| zlib on text blobs (shell rows, VT bytes, file content) | on | off |

The **structural** efficiencies are always on, because turning them off would only waste resources:
batching, credit windows, pausing hidden views, lazy shell previews, the tier ladder, server-side
filtering, and the fixed relay caps. The toggle exists for troubleshooting (a decoder bug, a
screen that H.264 renders badly) and for users who prefer JPEG's per-frame sharpness on a fast LAN.

## 11. Resource and bandwidth budget

| Situation | Owner CPU | Bytes on the wire |
| --- | --- | --- |
| No remote viewer | unchanged from today (hooks are idle branches) | 0 |
| Shell view, busy agent (~50 events/s) | project ~50 rows/s from the ring | ~100 ms batches of ~5 rows ≈ 10 KB/s LAN; relay 400 ms batches, same bytes, 2.5 frames/s |
| VM view, static screen | 0.5 Hz capture + 64×40 luma diff | heartbeat only (≈100 B / 5 s) |
| VM view, active screen, LAN, 1280 px, H.264 | ≤15 captures/s, 1 hardware encode per tier | ≤4 Mbps (~0.5 MB/s), typically far less (JPEG: ≤1.5 MB/s) |
| VM view, relay, H.264 | ≤1 capture/s, 800 px | ~5–15 KB/s, cap 256 kbps (JPEG: ≤45 KB/s); budget 64 KB/s per connection |
| Terminal, `cargo build` spew | ring append only | ~33 ms batches, zlib 3–6×; relay 250 ms; resync instead of backlog |
| Terminal, interactive typing | PTY write | 16 ms echo batches (50 ms relay), a few hundred bytes each |
| 3 viewers on one VM + local panel | **one** capture loop, ≤4 shared encoders | per-viewer, independently flow-controlled |

## 12. Security and privacy

- Everything rides the existing Noise SecureChannel. The relay sees only frame sizes and timing.
  (VM frame sizes leak coarse screen activity to the relay operator; this is accepted, and change
  detection reduces it.)
- The read floor is view scope, raised to control for the terminal, which also needs the owner
  setting. **All input is control scope**, enforced by Hydrangea before any producer sees it; this
  is the same bar `appRequest` already sets for sending prompts and approving tools. Files are
  confined to the worktree, `.git/` is denied for both read and save, and reads and saves have
  size caps. Shell previews are already redacted in-guest; the lazy full-payload fetch serves the
  same redacted text.
- The VM screen stays view-only: there is no pointer or key input into a VM, matching the local
  panel. `LiveViewUpdate.params` is validated per namespace and never carries input.
- The terminal gives a control-scope device a shell as the owner's user. That is equivalent to what
  control scope already allows (a prompt to the agent can run commands), but it is direct. Hence
  the owner setting, which is on by default but explicit, and the per-terminal list on the owner
  showing which device is attached.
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
   `ConnectionHandler` twins, the delegate slot and server wiring, the `SyncClient.openView` API
   (with input), 56 fixture files, and `ProtocolProjectionVectorTests`. Mux tests: credit window,
   replace-drops, event survival, append-cap resync, batching, relay budget, the view cap,
   disconnect teardown, the read floor, and the input floor. Run the convergence gate.
   *Status: landed in both twins.* `LiveViewSyncTests` (end-to-end tests over a paired
   host/client), the ABI corpus, the `ProtocolProjectionVectorTests` live-view vectors (resume,
   every frame mode with and without a blob, the hello bit, enum spellings), and the convergence
   and purity gates all pass.
2. **Shell Viewer.** The `NucleicLiveViews` module, the log subscription hook, `ShellViewProducer`
   and the payload one-shot, the `HydrashellFeed` refactor, the peer-Mac panel, and the iOS Shell
   view. *Status: landed.* The "Optimize remote streaming" toggle (`RemoteStreamingSettings`,
   default on) is in Mac Settings and on iOS. `ShellLiveViewTests` and the `NucleicLiveViews`
   tests (codec, schema, timeline) pass, and the app and the iOS target build.
3. **VM Monitor.** `VMScreenCaptureHub`, the tier ladder, change detection, the JPEG and H.264
   encoders, the shared decoder, adaptive bitrate, and the peer-Mac and iOS Screen views.
   *Status: landed.* The `VMScreenSchemaTests` (params, tiers, budgets, keyframe packing, the
   change metric, bitrate control) pass, and the app and the iOS target build. The local panel and
   PiP still run their own capture loop; moving them onto the hub is follow-up work with no
   remote effect.
4. **Workers, Plan, PR.** The worker activity, lock trail and PR facets, the peer-Mac Workers and
   PR fallbacks, and the iOS Workers, Plan and PR sheets. *Status: landed.* The facet round-trip
   and lenient-decode tests, `SessionActivityFacetTests`, `PullRequestChatLink` and the ABI corpus
   pass, and the app and the iOS target build.
5. **Files and Editor.** Producer with confinement, save with conflict detection, the shared
   `RemoteWorktreeFiles` / `RemoteFileDocument` viewer, the Mac remote tree and editor backing,
   and the iOS Files sheet. *Status: landed.* `FilesViewSchemaTests` (params clamping, save
   round-trip, listing order and cap, frame decoding) and `FilesLiveViewTests` (confinement
   including symlink escapes and `.git`, reads, and base-checked saves) pass, and the app and the
   iOS target build.
6. **Terminal.** `TerminalHost` (move the local panel onto it first, with no remote behaviour
   change), then the producer with input, the owner setting, and SwiftTerm on iOS.
   *Status: landed.* The local panel runs on `TerminalHost`. The peer-Mac panel attaches to the
   owner's shells, and the iOS Terminal sheet is in the chat's ⋯ menu. `TerminalViewSchemaTests`
   (params, inputs including `reply`, frames, the output ring, the title scanner, the facet) and
   `TerminalHostTests` (a shared shell, active-client sizing, numbering, pruning, exit status, the
   cap, the unattended cursor query) pass, and the app and the iOS target build.

Each phase ships behind its own facet entry (§5.1), so phases can land independently.

## 15. Validation

- Unit: mux flow control and coalescing, codec round-trips, epoch/resume, the tier-ladder
  quantizer, the change-detection threshold, and path confinement (symlink escape, `..`, `.git`).
- Protocol: the fixture corpus in both trees, the convergence gate, and the purity gate (no new hits).
- Integration (`nucleic-smoke`): two hosts over a loopback relay. Assert the relay VM view stays
  ≤ 64 KB/s and ≤ 1 fps, and that a static screen sends only heartbeats.
- Manual: a peer Mac and an iPhone watching a macOS VM agent over LAN, then forced relay. Instruments
  on the owner confirms one capture loop with 0 captures when all viewers are hidden.

## 16. Resolved questions

1. **Terminal default.** On by default. Paired control-scope devices get full interactive shells
   (§7), and the Editor gets save (§8), so that remote feels identical to local.
2. **Relay VM budget.** 800 px, 1 fps, 64 KB/s per connection, and H.264 at 256 kbps. These are
   fixed and not user-adjustable.
3. **Codec.** H.264 ships as the default, with change detection, adaptive bitrate and text
   compression. A viewer-side toggle, on by default, falls back to plain JPEG (§10.1). Dirty-tile
   coding stays a possible later codec; `codecs` is already negotiated as a list.
