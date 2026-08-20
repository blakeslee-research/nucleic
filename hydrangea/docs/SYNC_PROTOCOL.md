<!-- Copied verbatim from nucleic monorepo docs/SYNC_PROTOCOL.md on 2026-08-12. Some relative links reference monorepo files (e.g. Sources/NucleicApp/..., AppStore.swift) that intentionally did not move into this repository. -->

# Nucleic — Mac ↔ iPhone Sync Protocol (v0)

How the iPhone (thin client) talks to the Mac (host). The host owns all state — repos,
processes, transcripts. The phone subscribes, renders, answers approvals, and (later) sends
input. The wire protocol is a **projection of the backend layer**: it ships `AgentEvent`s
and the approval round-trip from [BACKEND_PROTOCOL.md](BACKEND_PROTOCOL.md) across a secure
channel.

**Status:** shipped; doc updated 2026-08-07. The application message set is the stable
contract — and it is defined in code, not here:
`Sources/NucleicProtocol/Sync/MessageEnvelope.swift` (see §5). Three transports —
**LAN**, **tailnet**, and the **Cloudflare relay** (all deployed), plus the relay's direct
upgrade — sit behind one `SecureChannel` so the message layer is transport-agnostic.

---

## 1. Invariants & goals

1. **Host is the single authority.** The phone never holds canonical state; it mirrors a
   subscription. Conflicts (e.g. two phones answering one approval) are resolved by the host.
2. **End-to-end encrypted, always — even on LAN.** We do not trust the local network or the
   relay. Plaintext exists only on the two paired devices. The relay forwards opaque frames.
3. **One message set, two transports.** LAN and relay differ only in how bytes move; the
   encrypted `Frame`s and the application messages inside them are identical.
4. **Resumable & idempotent.** Every subscription is driven by the monotonic `seq` from the
   backend protocol. Reconnect → re-handshake → re-subscribe `sinceSeq` → catch up. No
   message is required exactly once; consumers dedupe on `(sessionID, seq)` — **within one
   revert epoch**. A revert/undo truncates the transcript and resets the seq counter, so
   post-revert turns reuse dropped seqs with different content; `SessionSummary.revertEpoch`
   (a per-session monotonic revert count, also stamped on the transcript header and carried
   on `transcriptReverted` / `transcriptFetchComplete`) is what scopes the dedupe. A device
   holding events under a different epoch than the owner advertises must drop and refetch
   them — every seq-gated merge below assumes epoch equality (the Mac mirror coordinator and
   the phone cache both heal on mismatch; a nil epoch means "predates the field": legacy
   behavior, tip-regression heals only).
5. **Capability-scoped per device.** A paired device is granted a scope (`view` / `approve` /
   `control`). v1 iPhone = `approve`. The host enforces; the protocol carries it.

---

## 2. Layer cake

```
┌─────────────────────────────────────────────┐
│ Application messages (§5)  ClientMsg/HostMsg  │  ← projection of AgentEvent + approvals
├─────────────────────────────────────────────┤
│ SecureChannel  (Noise XX/IK, §4)              │  ← E2EE, mutual device auth, framing
├─────────────────────────────────────────────┤
│ Transport (§3): LAN (Network.framework) │ tailnet │ Relay (WS, Cloudflare DO) │ direct │
└─────────────────────────────────────────────┘
```

Encryption and authentication live in `SecureChannel`, *above* the transport, so the relay is
a dumb pipe and LAN gets the same guarantees. Swapping transports never touches §4/§5.

---

## 3. Transports

### 3.1 LAN (v1)

- Host advertises `_nucleic._tcp` via Bonjour (`NWListener` + `NWTxtRecord` carrying host
  identity-key fingerprint + protocol version).
- Client browses, resolves, opens an `NWConnection` (TCP). Then the `SecureChannel` handshake
  (§4) runs over it. **TLS is not relied on for secrecy** — Noise provides E2EE and mutual
  auth; the TCP layer is just bytes.
- Works only when co-located. No server to run. This was the entire v1 networking story; it is
  now one of three transports (`SyncTransportHint` — `lan`, `tailnet`, `relay`, plus the runtime
  `direct` state; `Sync/SyncTransportHint.swift`).

### 3.1a Tailnet

- Both devices run an embedded tsnet node (`NucleicTailnet`) and the phone dials the Mac's
  tailnet IP — so it works from anywhere the tailnet reaches, with no relay in the path.
- Dialed as a `PeerEndpoint.tailnet(host:port:)` candidate alongside `.lan`, `.bonjour`, and
  `.relay` (`Sync/PeerDialer.swift`); a pairing QR can name it as its transport hint.

### 3.2 Relay (Cloudflare — deployed)

Shipped as `cloud/nucleic-edge` — the room Durable Object is `src/room.ts`, token minting and
verification `src/relayToken.ts`, enrollment `src/relayEnroll.ts`.

- A Worker upgrades a WebSocket and routes it to a **Durable Object** keyed by `roomID`
  (derived from the pairing group / host identity). The DO holds the host's and clients'
  sockets and forwards opaque `Frame`s between them; it also tracks presence.
- The relay **cannot decrypt** — the same Noise session runs end-to-end *through* it. The DO
  sees only `roomID`, frame sizes, and timing.
- Relay admission: a short-lived `relayToken` (issued at pairing, rotatable) gates who may
  occupy a room, so strangers can't squat or flood. It authorizes routing, not content.
- Selection: when Relay is enabled, the client connects there first to establish a dependable
  session immediately. It then checks LAN and switches when the authenticated peer is local;
  otherwise it attempts the §3.3 STUN/direct upgrade and remains on Relay if punching fails.
  Without Relay admission, LAN and tailnet remain the ordinary direct candidates. The host
  registers with the relay whenever reachable.

### 3.3 Direct upgrade (Hydrangea direct)

The relay is a metered pipe, so a relay session **upgrades in the background to a direct
peer-to-peer path** when the network allows — "Hydrangea" is the whole internet path (direct
preferred, relay fallback), and the relay only brokers the first seconds of a session.

- **Relay-first, then upgrade.** The session connects and completes the Noise handshake over
  the relay exactly as §3.2. Once live, both ends (when both advertised
  `WireCapabilities.canDirectConnect` / `WireClientCapabilities.canDirectConnect`, the session
  rides the relay, and the `NUCLEIC_DIRECT` kill switch is off) run a hole punch in the
  background and migrate the frames to the direct path when it's proven.
- **Signaling inside Noise.** Candidates (STUN-reflexive + local + global IPv6), NAT class,
  and a per-attempt secret token are exchanged as `ClientMsg.directOffer`/`.directSelect` and
  `HostMsg.directAnswer`/`.directGo`/`.directDecline` — over the established E2EE channel, so
  the relay never sees an address. STUN reflexive addresses come from public STUN servers
  (`NUCLEIC_STUN_SERVERS`, default Cloudflare + Google); two servers classify the NAT so a
  symmetric↔symmetric pair skips punching.
- **Punch + transport.** Both sides UDP-hole-punch each other's candidates (`PunchEngine`);
  the punch token, exchanged only inside Noise, authenticates the path. The validated,
  *live* socket then carries a reliable ordered byte stream — **RUDP** (`RUDPFrameChannel`:
  go-back-N window, cumulative ACKs, keepalives, address-latching) — wrapped as a
  `FrameChannel`. Noise still rides on top, so the direct path is E2EE like every transport;
  RUDP is plaintext-below-Noise and needs no TLS. (An earlier cut used Network.framework QUIC
  over a close-punch-socket-then-rebind handoff; RUDP replaced it — pure POSIX so Linux
  `nucleicd` gets a direct path too, no port-handoff race, no TLS identity to manage.)
- **One Noise session across two paths.** `MultipathFrameChannel` wraps the relay channel and
  is a pure passthrough until armed (so a never-upgrading session is byte-identical). It keeps
  ONE active outbound path per direction, flipped by an HMAC-authenticated `SWITCH` marker
  (key = HKDF of the Noise handshake hash, so the relay can't forge it), sequences direct-leg
  frames with a retransmit buffer, and on direct-path failure runs a lossless `RESYNC`
  exchange over the still-open relay leg — refilling exactly the frames the peer hadn't
  processed, in order, with **no re-handshake**. The relay WebSocket stays open and idle after
  the upgrade (Durable Object hibernation makes it ≈free) for instant failback.
- **Scope.** Only relay sessions upgrade (LAN/tailnet are already free and direct). The status
  chip reads `Connected · Direct` while frames bypass the relay, and reverts on failback.

---

## 4. Security: pairing & SecureChannel

### 4.1 Identity

Each device generates a long-term **identity keypair** (X25519 for the Noise handshake, plus
an Ed25519 signing key) in the Secure Enclave / Keychain. Public keys are exchanged once, at
pairing, and pinned thereafter (trust-on-first-use, with the QR as the secure out-of-band
channel).

### 4.2 Pairing (one time)

1. Mac shows a **QR** containing: host identity public key, a one-time pairing secret, LAN
   connection hint, and (later) a relay `roomID` + bootstrap token.
2. iPhone scans → has the host's public key over a trusted OOB channel.
3. Devices run an authenticated handshake (Noise **XX**, the pairing secret mixed in as a PSK
   to bind the exchange to this QR and stop MITM). On success each stores the other's pinned
   identity key and a derived long-term shared secret.
4. Host records the device in its **paired-devices** table with a `scope` (default `approve`)
   and a human label. The user can revoke a device anytime (drops the pin → future handshakes
   fail).

### 4.3 Session handshake (every connect)

Reconnecting uses Noise **IK** (client already knows the host's static key), giving mutual
auth + forward secrecy without re-pairing. Output: fresh per-session symmetric keys. All
subsequent `Frame`s are AEAD-encrypted with a per-direction nonce counter.

### 4.4 Frame

```
Frame = length-prefixed AEAD ciphertext
plaintext(Frame) = { seqNonce: UInt64, msg: HostMsg | ClientMsg }   // CBOR-encoded
```

Replay/reorder protection comes from the AEAD nonce counter; the transport guarantees
in-order delivery (TCP / WS), so a gap means a dropped connection → reconnect + resync.

---

## 5. Application messages

CBOR-encoded (compact for the event-heavy path; `AgentEvent` is already `Codable`). Two
enums, both `Sendable`. Identifiers (`SessionID`, `ApprovalID`, `Decision`, `AgentEvent`)
are exactly the backend-protocol types.

> **The authoritative contract is `Sources/NucleicProtocol/Sync/MessageEnvelope.swift`**, not
> the listings below. It has grown well past the handful of cases this section was written
> around: **65 `ClientMsg` cases and 53 `HostMsg` cases** as of 2026-08-07, covering to-dos,
> the dashboard, projects, pairing, casting, mesh transfer, Live Activities, direct-connect
> signaling, and the rest of the phone's control surface. What follows is a **representative
> core subset** — the subscribe/stream/approve spine every other message is layered around.
> Read it for the shape and the invariants; read the source for the roster. (Adding a case is
> routine and non-breaking: unknown tags decode to `.unknown` rather than throwing, §9.)

### 5.1 Client → Host (core subset)

```swift
enum ClientMsg: Codable {
    case hello(Hello)                       // proto version, device id, scope claim
    case listSessions
    case listDashboard                      // Home/Projects/To-Dos state
    case subscribe(Subscribe)               // sessionID + sinceSeq (+ verbosity)
    case unsubscribe(SessionID)
    case approvalRespond(ApprovalID, Decision)
    case sendInput(SessionID, AgentInput)   // scope ≥ approve; queued per backend rules
    case interrupt(SessionID)               // scope ≥ control
    case fetchDiff(SessionID)               // full worktree patch on demand (read-only; gate
                                            // on WireCapabilities.canFetchDiff)
    case ping
    // …and ~55 more at scope=control: startSession, markSessionDone, integrate/discard,
    // to-do CRUD + triage, project management, pairing-code relay, Live Activity
    // registration, mesh dispatch/transfer, directOffer/directSelect …
}

struct Subscribe: Codable {
    let sessionID: SessionID
    let sinceSeq: UInt64?      // nil → host sends a snapshot + tail, not full history
    let verbosity: Verbosity   // .statusOnly | .coalesced | .full
}

enum Verbosity: String, Codable { case statusOnly, coalesced, full }
```

### 5.2 Host → Client (core subset)

```swift
enum HostMsg: Codable {
    case welcome(Welcome)                   // accepted scope, host info, capabilities
    case sessionList([SessionSummary])
    case snapshot(SessionSnapshot)          // status + metadata + recent events + cursor
    case events(EventBatch)                 // ordered batch; carries seq range
    case approvalRequested(ApprovalRequest) // pushed to all subscribers
    case approvalResolved(ApprovalResolved) // dismiss on other clients (first wins)
    case sessionUpdated(SessionSummary)     // status/diff-stat changes
    case sessionDiff(WireSessionDiff)       // fetchDiff's answer: files + capped unified patch
    case error(WireError)
    case pong
    // …and ~42 more: dashboard/project/to-do projections, pairing codes, cast frames,
    // transfer progress, direct-connect answers, usage + status-feed rollups …
    case unknown                            // forward compatibility (§9)
}

// `sessionList` is not only the `listSessions` answer: the host also PUSHES it unsolicited
// after a session is deleted (a deletion has no per-session "updated" shape). Clients treat
// any `sessionList` as a wholesale replacement of their mirrored list — the same handling
// they already do on connect — so a removed row disappears without waiting for a reconnect.

// The dashboard snapshot also rides account-level projections for the phone's home
// surfaces: `usage` (subscription quota windows — the Mac's gauges) and `statusFeeds`
// (provider incident feeds — the Mac's status pill), plus per-todo `triage`. All are
// decodeIfPresent-tolerant, so old/new host–phone pairs interoperate (§9).

struct SessionSummary: Codable {
    let sessionID: SessionID
    let projectName: String
    let backend: BackendID
    let status: SessionStatus          // idle/running/awaitingApproval/awaitingInput/finished/error
    let title: String
    let branch: String
    let lastSeq: UInt64
    let diffStat: DiffStat?            // +added / −removed / files
    let updatedAt: Date
}

struct SessionSnapshot: Codable {
    let summary: SessionSummary
    let recentEvents: [AgentEvent]     // tail window, oldest→newest
    let pendingApprovals: [ApprovalRequest]
    let cursor: UInt64                 // client continues from here
}
```

### 5.3 Catch-up & history

- **Cold subscribe** (`sinceSeq == nil`): host returns a `snapshot` — current status, pending
  approvals, and the last *N* events — not the whole transcript (which can be huge).
- **Full-transcript sync** (`fetchTranscript(sessionID, afterSeq)` → `transcriptChunk`* →
  `transcriptFetchComplete` | `transcriptUnavailable`): a device pulls a session's *entire*
  transcript after a seq cursor (`afterSeq == 0` = whole history, with the header), streamed as
  ordered chunks. Unlike `subscribe`, **any** peer can serve it — from a live controller OR an
  on-disk transcript it holds (owned or mirrored) — so a Mac fetches a peer's full history on open
  (seeding from its local mirror + resuming `subscribe` at `sinceSeq = heldSeq`, so the reply is
  just the gap), and a third Mac can re-serve it when the owner is offline. Gated on
  `WireCapabilities.canSyncTranscripts`; read-only (scope ≥ view). Macs proactively mirror all
  active, non-archived sessions over LAN/Tailnet; the relay stays on-demand. See
  `TranscriptSyncMessages.swift`, `TranscriptMirrorStore`, `TranscriptSyncCoordinator`.
  **Ownership:** since Phase 5 (HYDRANGEA_SDK_DESIGN §5.5) these three live in the SDK —
  `TranscriptFetchUpdate` in `HydrangeaProtocol`, the store and coordinator in `HydrangeaMirror` —
  and under the `.replicationProducer` rollout the node owns the proactive reconcile policy, the
  90 s re-scan and the mirror serve tier, with the app keeping only the app-owned store and its
  transcript UI. On `.legacy`/`.server`/`.client` the app still owns them. The wire contract in
  this section is identical on both routes and is not versioned by that change.
- **Warm resubscribe** (`sinceSeq = k`): host replays events `> k` from the canonical
  transcript JSONL, then live-tails. Because the transcript is the source of truth
  (BACKEND_PROTOCOL §6), catch-up is just a file read from offset.
- Client dedupes on `(sessionID, seq)`; replays are harmless — but only within a revert
  epoch (§1.4). A client that missed a revert (offline across it) detects the moved
  `revertEpoch` on the next `sessionList`/`sessionUpdated` and rebuilds: drop the held copy,
  refetch/resubscribe cold. Full-transcript fetches verify the holder's served epoch against
  the owner's advertised one before committing, so a stale third-party holder (or a fetch
  racing a fresh revert) is rejected rather than stitched in at reused seqs.

### 5.4 Approvals across multiple clients (first-responder-wins)

The host broadcasts `approvalRequested` to every subscriber of that session (and the Mac UI).
The **first** valid `approvalRespond` the host accepts wins; it forwards the `Decision` to the
backend (BACKEND_PROTOCOL §4) and broadcasts `approvalResolved` so other clients dismiss the
prompt. Late responses get `error(.alreadyResolved)`. `decidedBy` on `ApprovalResolved`
records which device answered — a `ResponderLabel` (`"<device name> · <fingerprint>"`) built
from the local Mac's identity, or, for a remote answer, the authenticated peer's name + the
short fingerprint of its key.

### 5.5 Throttling / verbosity (ties to BACKEND_PROTOCOL open-Q #4)

`Verbosity` lets a constrained client opt down:
- `.full` — every `AgentEvent`, including partial `assistantText`/`toolCallInputDelta`. Good
  on LAN.
- `.coalesced` — host buffers partial deltas and flushes on block boundary or every ~150 ms;
  collapses `toolCallInputDelta` into the final `toolCallCompleted`. Default over relay/cell.
- `.statusOnly` — only `sessionUpdated`, `approvalRequested`, `runFinished`. For background /
  lock-screen monitoring.

The host coalesces *before* encryption, per subscriber, so each client gets the firehose it
asked for without affecting others or the canonical transcript.

---

## 6. Push notifications (wake the phone)

**Shipped.** When a session enters `awaitingApproval` or `awaitingInput` and the target device
has no foreground subscription, the host triggers an **APNs** push through the edge worker
(`cloud/nucleic-edge/src/push.ts` + `src/apns.ts`, driven host-side by
`Sync/PushRelayClient.swift`). Payload is **deliberately minimal** — session title + reason,
*no code or diff content* — for privacy and because the push path isn't the E2EE channel.
Tapping the notification opens the app, which establishes the `SecureChannel` and pulls the
actual `ApprovalRequest` over the encrypted link.

Live Activities ride the same path and are **capability-gated in two steps**, because
push-to-start (iOS 17.2+) is a strictly later addition than plain updates: the phone must not
send `registerLiveActivity` unless the host advertised `canPushLiveActivity`, nor
`registerPushToStartToken` unless it advertised `canPushToStartLiveActivity`
(`Sync/WireMessages.swift`; an older host throws on the unknown tag). See PUSH_SETUP.md and
UX_IOS §5.3.

Device push tokens are registered with the host at pairing/connect; the relay stores only
`deviceID → pushToken`, never content.

---

## 7. Connection lifecycle

```
discover/relay ─▶ tcp/ws connect ─▶ Noise handshake (IK) ─▶ hello/welcome
   ▲                                                              │
   │ reconnect (backoff)                                          ▼
   └──────────────── drop ◀── live: subscribe → snapshot → events/approvals
```

- **Drop** (sleep, network change, transport switch): client reconnects with backoff,
  re-handshakes (no re-pairing), re-subscribes each open session with its last `seq`. Idempotent.
- **Host sleeps / quits:** sessions are local processes that keep running (or are suspended by
  the OS); on host wake the canonical transcript still holds the truth and clients resync.
- **Revocation:** removing a device on the host drops its pinned key; its next handshake fails
  with `error(.unauthorized)`.

---

## 8. Errors

```swift
struct WireError: Codable { let code: Code; let message: String; let sessionID: SessionID? }
enum Code: String, Codable {
    case unauthorized        // bad/revoked device or insufficient scope
    case unknownSession
    case alreadyResolved     // lost the approval race
    case unsupported         // e.g. interrupt on a non-control scope
    case backpressure        // host overloaded; client should back off
    case protocolVersion     // version mismatch; client must upgrade
    case channelMismatch     // remote/host built from incompatible release channels
    case malformed           // undecodable frame
}
```

(`WireError.Code` in `Sources/NucleicProtocol/Sync/WireMessages.swift`.)

---

## 9. Versioning

- `hello`/`welcome` exchange a protocol version; mismatch → `error(.protocolVersion)`.
  (Superseded by HYDRANGEA_SDK_DESIGN.md §7.2: strict equality becomes supported-version
  negotiation — a v2 host accepts 1 and 2; a v2 client rejected by an old host reconnects
  with v1.)
- Messages decode leniently; unknown enum cases/fields are ignored (forward-compatible), so a
  newer host can add `HostMsg` cases without breaking older clients.

## 10. Open questions

1. **Noise pattern choice** — **settled and shipped as planned:** XX for pairing, IK for
   reconnect, over CryptoKit primitives.
2. **APNs ownership** — **settled: delegated to the edge**, as the "likely" said. The worker
   holds the provider credentials (`cloud/nucleic-edge/src/apns.ts`) and the host talks to it via
   `PushRelayClient`; remote push (including Live Activities) is live — see §6 and PUSH_SETUP.md.
3. **Relay token model** — **settled: two tiers**, both stateless HMAC-signed so the Worker
   verifies with no KV read on the hot path, with a small KV denylist for revocation
   (`cloud/nucleic-edge/src/relayToken.ts`). A long-lived **membership** token (`"m"`, minted by
   the host at pairing: "this device belongs to room R with role X") is traded for a short-lived
   **connection** token (`"c"`) immediately before each WebSocket upgrade — so a leaked token has
   a small blast radius.
4. **History paging** — finalize `loadBefore` semantics + how far back the phone can scroll vs.
   what stays Mac-only.
5. **Control scope on iPhone** — **settled: exposed.** `scope=control` drives start / mark-done /
   integrate / discard, to-do and project management, pairing, and transfer from the phone. The
   "expands the message set in §5.1" this anticipated is exactly why that section is now 65 cases
   and defers to the source.
