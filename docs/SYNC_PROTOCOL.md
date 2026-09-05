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
- **Bonjour matching is fingerprint-only.** A browsed service is a candidate only when its TXT
  `fp` key is present, is canonical lowercase hex, and equals the expected host fingerprint
  byte-for-byte. The user-controlled instance name is never an identity hint. TXT also carries
  `v` (the advertised protocol version). Every matching instance is kept — a multihomed host
  legitimately advertises several — and duplicates collapse in the planner (§3.0).
- **Listener port is channel-scoped and stable.** The listener binds, in order: the
  compiled-in per-channel port (43760 stable, 43761 RC, 43762 beta, 43763 canary, 43764
  otherwise — Tailnet's 43753 is deliberately outside the range), then the port persisted from
  the previous launch, then an ephemeral port. Whatever it actually got is what is advertised
  and persisted. A stable port is what lets a routed endpoint survive a relaunch when mDNS
  cannot repair it from another VLAN.
- **A host advertises every usable address, not just the primary one.** See `lanCandidates` in
  §3.5.

### 3.0 Candidate ordering

One policy orders candidates for **both** initial pairing and managed reconnect
(`Sync/PeerConnectionCandidatePlanner.swift`, twinned in `HydrangeaMesh`). Neither path encodes
its own order.

1. fingerprint-matched **live** Direct (LAN) discovery — Bonjour, routed DNS-SD (§3.1b), and
   Hydrangea rendezvous (§3.4);
2. **explicit or persisted** Direct (LAN) endpoints — from the pairing payload or the
   paired-device record;
3. Tailnet;
4. Relay.

The comparator is a deterministic total order — source rank, then transport-kind rank
(`bonjour`, `lan`, `tailnet`, `relay`), then a case-folded canonical address, then port, then
the original spelling — so ordering does not vary with the host's system path preference.
Canonicalization lowercases, strips IPv6 brackets, and strips a trailing root dot; an identical
normalized host/port is dialed exactly once even when discovery and persistence both offered it,
and the earlier (live, or better-transport) entry wins. Live discovery input is filtered to LAN
and Tailnet, so a discovery source cannot promote a Relay membership.

Per-candidate bounds are 8 s connect, 130 s pairing handshake, 10 s reconnect handshake. A
candidate that cannot connect or authenticate falls through to the next; a **sealed host decline
or a channel mismatch is terminal for the whole ceremony** and is not retried on another
transport. The per-endpoint v2→v1 protocol retry happens inside a single candidate's attempt.

### 3.1a Tailnet

- Both devices run an embedded tsnet node (`NucleicTailnet`) and the phone dials the Mac's
  tailnet IP — so it works from anywhere the tailnet reaches, with no relay in the path.
- Dialed as a `PeerEndpoint.tailnet(host:port:)` candidate alongside `.lan`, `.bonjour`, and
  `.relay` (`Sync/PeerDialer.swift`); a pairing QR can name it as its transport hint.

### 3.1b Wide-area (unicast) DNS-SD

mDNS does not cross a subnet or VLAN without a reflector. A second Direct (LAN) discovery source
queries **configured unicast domains** for the same `_nucleic._tcp` service
(`Sync/WideAreaDiscovery.swift`).

- **Off by default.** `nucleic.sync.discoveryDomainMode` (env
  `NUCLEIC_SYNC_DISCOVERY_DOMAIN_MODE`) is `off` or `manual`; domains come from
  `nucleic.sync.discoveryDomains` (env `NUCLEIC_SYNC_DISCOVERY_DOMAINS`) as an ordered list, and
  domain order is source priority. Domains are normalized before use: empty names, `local`
  (that is mDNS, already covered by §3.1), names with empty labels, and names over 253 bytes are
  rejected, and one root dot is appended. Automatic derivation of a search domain from the
  current network is deliberately not implemented — a machine that queries whatever domain a
  network hands it advertises which host fingerprint it is hunting for.
- **Aggregation is bounded.** Sources are queried through one aggregator with a 1.5 s per-source
  deadline, first-win dedup, and a hard cap of four candidates, so a slow or hostile source
  cannot stall a dial or enumerate a long dial list.
- **Per-domain health** is reported as `looking`, `dnsError`, `noRecords`, or `servicesFound(n)`,
  which is what lets diagnostics separate "no routed candidate discovered" from "candidate
  discovered but refused."
- **Non-goal: self-registration.** Nucleic does not perform dynamic DNS updates and has no plan
  to. An administrator authors a static zone.

**Zone recipe.** For discovery domain `example.com.`, host fingerprint
`ab12cd34ef567890` (the 16-hex, 64-bit `DeviceIdentity` fingerprint), listener `mac1.example.com`
port 43760:

```dns
; Service enumeration: one PTR per advertised host.
_nucleic._tcp.example.com.                     PTR  ab12cd34ef567890._nucleic._tcp.example.com.

; Where it listens. Priority/weight are unused; port must match the listener's advertised port.
ab12cd34ef567890._nucleic._tcp.example.com.    SRV  0 0 43760 mac1.example.com.

; Identity + protocol version. `fp` MUST be the canonical lowercase-hex fingerprint;
; `v` mirrors SyncProtocol.defaultOutboundVersion (1 today) and is informational — clients
; match on `fp` alone and negotiate the dialect in the handshake.
ab12cd34ef567890._nucleic._tcp.example.com.    TXT  "fp=ab12cd34ef567890" "v=1"

; Stable A/AAAA for the SRV target.
mac1.example.com.                              A    198.51.100.24
```

By convention the **instance label is the fingerprint**, which keeps records self-describing and
collision-free — but the label is cosmetic: clients match on `fp` alone, so a label that lies is
simply ignored rather than trusted.

Administrator prerequisites, all of which must hold or the record is worse than useless:

1. **A stable listener port**, so the SRV port stays correct across relaunches — that is what the
   channel-scoped port in §3.1 is for.
2. **A stable address** for the SRV target, via DHCP reservation or a static assignment.
3. **Routing and firewall policy** that actually permits the advertised port between the two
   subnets. A reachable record over a blocked path just means the planner spends its 8 s connect
   budget before moving to Tailnet.
4. Records are hints only. A stale, wrong, or hostile record fails Noise against the pinned
   static key and falls through; it can waste time, never trust.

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
- Selection: **Relay is the last bootstrap candidate, not the first.** Both pairing and managed
  reconnect dial in the §3.0 order — live Direct (LAN), then explicit/persisted Direct (LAN),
  then Tailnet, then Relay — so a Relay session is what you get when no direct path answered
  within its bounds. Once a Relay session is live it behaves as before: it checks LAN and
  switches when the authenticated peer is local, otherwise it attempts the §3.3 STUN/direct
  upgrade and remains on Relay if punching fails. One carve-out preserves the old behavior's
  benefit without its cost: if a LAN probe succeeded on the *preceding* Relay session, that
  proven endpoint is tried once ahead of Relay on the next reconnect, and Relay is the next
  candidate if its authenticated session fails. Without Relay admission, LAN and tailnet remain
  the ordinary direct candidates. The host registers with the relay whenever reachable.
- Revocation is **room-scoped**: the denylist key is `revoked:<roomID>:<deviceID>`, with the
  legacy global `revoked:<deviceID>` form still honored on read. A host revokes members of its
  own room with `POST /v1/relay/revoke`, authenticated by its proof-of-possession bearer for
  that room; entries carry the membership TTL and expire rather than accumulating. Unpairing,
  roster tombstoning, device removal, and leaving the mesh all invoke it best-effort — a failed
  revoke is a diagnostic, never a reason to abort the local removal.
- A membership minted **for a pairing window** carries `purpose: "pair"` and a 600-second TTL,
  against 90 days for an ordinary membership. A leaked join code buys ten minutes of relay
  reachability, and the purpose tag keeps a pairing token from being mistaken for a durable one.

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

### 3.4 Hydrangea rendezvous (signed direct-endpoint records)

A third Direct (LAN) discovery source, for peers that share a relay room but no DNS and no
broadcast domain. A host publishes a short-lived, identity-signed list of its direct endpoints;
an admitted client fetches it and dials those endpoints **before** opening a Relay data
connection. `Sync/HydrangeaRendezvous.swift`, `Sync/HydrangeaRendezvousRuntime.swift`,
`cloud/nucleic-edge/src/rendezvous.ts`.

**Storage and API.** Records live in the host's existing relay Room Durable Object — no new
service and no new trust boundary:

| Method | Path | Authorization |
| --- | --- | --- |
| `PUT` | `/v1/relay/rendezvous/<hostID>` | The host's proof-of-possession bearer for its own room |
| `GET` | `/v1/relay/rendezvous/<hostID>` | A membership token **for that exact room** |
| `DELETE` | `/v1/relay/rendezvous/<hostID>` | The host's proof-of-possession bearer |

`<hostID>` is the 64-character lowercase hex SHA-256 of the host's static key. The readership is
therefore exactly the set already admitted to talk to that host through Relay. Responses are
`cache-control: private, no-store`.

**Envelope.** The body is a small JSON envelope whose `record` is opaque to the relay:

```json
{
  "record":    "<base64url of the canonical-CBOR record>",
  "signature": "<base64url of 64-byte Ed25519 signature>",
  "hostID":    "<64-hex>",
  "generationID": 1234567890,
  "sequence": 7,
  "expiresAtMilliseconds": 1756500000000
}
```

The outer fields are routing/indexing copies; a client that finds them disagreeing with the
signed record rejects the envelope (`envelopeMismatch`). The record itself carries `version` (1),
`hostID`, `signingPublicKey`, `generationID`, `sequence`, `issuedAtMilliseconds`,
`expiresAtMilliseconds`, and up to **16** endpoints of the form `{kind, host, port}` where
`kind` is `lan` or `tailnet`. Encoded size is capped at **4096 bytes**.

**Signing.** Ed25519 over the domain-separated context — the literal
`nucleic-rendezvous-record-v1` followed by a `0x00` byte — with the record serialized as
**deterministic CBOR (wire dialect v1)**. A client re-encodes what it decoded and rejects a
record that does not round-trip (`nonCanonicalRecord`), so signature validity cannot be smuggled
past a non-canonical encoding. Verification also enforces: the signing key equals the key the
client has **pinned** for that host, the record's `hostID` equals the one requested, lifetime is
at most **120 s**, issuance is at most **30 s** in the future, the record is not expired, and the
sequence has not already been accepted for that `generationID`.

**Publication.** The publisher chooses a random `generationID` at start, publishes immediately,
and renews at ~60 s with ±5 s jitter (half the record TTL). `sequence` increments per publish; a
`staleSequence` response is retried exactly once. With no direct endpoints to advertise the
publisher deletes its record rather than publishing an empty one. Every error stays in
diagnostics.

**Trust.** Fetched endpoints are **routing hints only**: they are dialed like any other
candidate, they must complete Noise against the already-pinned static key, they are never
persisted into the paired-device record, and they are never pinned before Noise. Every failure —
no record, expired, bad signature, replayed sequence, relay error — is soft: the client caches a
15-second negative result and continues down the §3.0 list. A rendezvous outage degrades exactly
to the pre-rendezvous behavior.

### 3.5 Additive endpoint vocabulary and legacy decode rules

Two fields were added in this generation of the vocabulary (this is independent of the
`HydrangeaWireDialect` v1/v2 negotiation in §9 — these fields ride either dialect). Both are
optional, both are decoded with `decodeIfPresent` everywhere they appear, and neither changes an
existing field's meaning — an older peer decodes a newer message successfully and simply does not
see them.

**`lanCandidates: [WireLANEndpoint]?`** — on `PairingPayload` and `PeerAddresses`. Each entry is
`{host, port}` where `host` is an IPv4 literal, a canonicalized IPv6 literal, or a DNS name.
A host advertises every usable listener-bound address rather than only its primary IPv4:
unspecified, loopback, link-local, multicast, and broadcast addresses are excluded; private,
ULA, and global addresses are kept; IPv6 is canonicalized and any `%scope` suffix stripped. Order
is total and platform-independent — interface class (`en*`, then `bridge*`, then the rest),
interface name, address family (IPv4 first), then the numeric address bytes.

Legacy decode rules:

- `lanHost` / `lanPort` on `PairingPayload`, and `lanHint` on `PeerAddresses`, remain populated —
  derived from the **first** candidate (`lanCandidates?.first`, and
  `lanCandidates?.first?.legacyHint` for the hint). The collector's deterministic order is what
  makes "first" a meaningful, reproducible choice.
- A decoder that has never heard of `lanCandidates` reads the legacy pair and behaves as before.
- `PeerAddresses.merged(with:)` overlays field by field, `lanCandidates` included
  (`incoming.lanCandidates ?? lanCandidates`). A `Welcome` that omits the field does **not**
  erase what the pairing payload supplied.

**`hostSigningPublicKey` / `signingPublicKey: Data?`** — the Ed25519 identity signing key used to
verify §3.4 records, carried additively on `PairingPayload`, `Hello`, `HostInfo`, `MeshMember`,
and the persisted `PairedDevice`. Absent means "no rendezvous capability," never an error. The
merge rule is `existing.signingPublicKey ?? introduced`: an authenticated introducer may **fill**
a pin that is missing, but **gossip can never rotate a key already learned through pairing or
Noise** — a genuine rotation needs a fresh scan, exactly as a static-key rotation does.

Unknown future transports still produce `unsupportedTransport` rather than a decode failure, and
the v2→v1 per-endpoint protocol retry is unchanged.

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
    case interrupt(SessionID, reason: String?) // scope ≥ control; nil preserves old bytes
    case skipToolCall(SessionID, toolCallID: String) // each new verb has its own capability
    case revert(SessionID, toSeq: UInt64)
    case stopBackgroundWatches(SessionID)
    case releaseLocks(SessionID)
    case appRequest(namespace: String, body: JSONValue)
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

`skipToolCall`, `revert`, `stopBackgroundWatches`, and `releaseLocks` are independently gated by
`canSkipToolCall`, `canRevertSession`, `canStopBackgroundWatches`, and `canReleaseLocks`.
`appRequest` is gated by `canRouteAppMessages`, requires control scope, and carries an opaque
lenient `JSONValue`; Hydrangea validates only the reverse-DNS namespace and frame limits before
forwarding it to the optional app delegate. The corresponding `HostMsg.appEvent(namespace:body:)`
is likewise opaque. An old host throws on an unknown client tag, so a client never sends any of
these cases without its bit (`ClientMsg` is strict today at
`Sources/NucleicProtocol/Sync/MessageEnvelope.swift:5–264`).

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
    case appEvent(namespace: String, body: JSONValue)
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
// `sessionUpdated` is an upsert into that same host-qualified list. It never removes another row.
// A reconnect begins a new host epoch: discard pre-disconnect rows, wait for the fresh list, then
// apply updates from that connection. The projection store owns a monotonic local revision for
// each accepted replacement/upsert; it does not compare revisions from different connections.

// The dashboard snapshot also rides account-level projections for the phone's home
// surfaces: `usage` (subscription quota windows — the Mac's gauges) and `statusFeeds`
// (provider incident feeds — the Mac's status pill), plus per-todo `triage`. All are
// decodeIfPresent-tolerant, so old/new host–phone pairs interoperate (§9).

struct SessionSummary: Codable {
    let sessionID: SessionID
    let projectName: String
    let backend: BackendID
    let status: SessionStatus          // idle/queued/provisioning/running/awaiting…/terminal
    let title: String
    let branch: String
    let lastSeq: UInt64
    let diffStat: DiffStat?            // +added / −removed / files
    let updatedAt: Date
    let workerParentSessionID: SessionID?   // direct spawn parent (Orchestra ancestry)
    let workerRootSessionID: SessionID?     // denormalized spawn root for partial mirrors
    let dependencyParentSessionID: SessionID? // worktree/lock ancestry (LOCKING §5); distinct
    let worktreePath: String?          // path on the owning host
    let createdAt: Date?
    let parentRef: String?
    let appFacets: [String: JSONValue]? // reverse-DNS keys; opaque to Hydrangea
}

struct SessionSnapshot: Codable {
    let summary: SessionSummary
    let recentEvents: [AgentEvent]     // tail window, oldest→newest
    let pendingApprovals: [ApprovalRequest]
    let treePendingApprovals: [ApprovalRequest]? // subscribed row + descendants, capability-gated
    let cursor: UInt64                 // client continues from here
}
```

`WireProject` adds optional `rootPath` and the same optional `appFacets`; `MeshPeer`/peer presence
adds the facet carrier as well. Nil maps are omitted, and Hydrangea carries and compares their
values without interpreting keys. A facet namespace is a lower-case reverse-DNS name such as
`com.nucleic.session`; unknown namespaces and unknown keys remain preserved.

`SessionStatus.queued` means prepared but parked on a host concurrency slot. It is current
liveness, not how the preceding turn ended, so it does not belong in the presentation-only
`TurnDisposition` (`Sources/NucleicProtocol/CoreIdentifiers.swift:256–318`). Because deployed
clients strictly decode that enum — a hazard already recorded at
`Sources/NucleicCore/Session.swift:163` — the host emits `.queued` only to a client advertising
`WireClientCapabilities.canServeUnifiedProjection`; otherwise it emits `.running`.

### 5.3 Catch-up & history

- **Cold subscribe** (`sinceSeq == nil`): host returns a `snapshot` — current status, pending
  approvals, and the last *N* events — not the whole transcript (which can be huge). When both
  ends advertise `canServeTreeApprovals`, `treePendingApprovals` contains unresolved requests for
  the subscribed session and every descendant in the current session list, ordered by
  `(createdAt, id)`; legacy `pendingApprovals` remains the subscribed session's own requests.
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
With `canServeTreeApprovals`, it also sends the request to a subscriber of any ancestor. The
ancestor match is made **on the host**, over the worker graph
(`workerParentSessionID`/`workerRootSessionID`), not on the client: today `ConnectionHandler`
sends an approval only for an exact subscription
(`Sources/NucleicCore/Sync/ConnectionHandler.swift:1078`), so a client-side filter cannot recover
a frame that was never sent. The host bridge gains a descendant predicate, and cold subscribes
pass the negotiated tree support into `snapshot` — which today takes no capability argument
(`Sources/NucleicCore/Sync/SyncHostBridge.swift:40`) and returns only that session's approvals
(`Sources/NucleicCore/AppStore.swift:20498`). One frame is sent per connection when any of its
subscriptions matches, then upserted into every matching local bucket. The full
request must be carried: viewers can derive worker counts and supervisor rollups from session rows,
but a count cannot render or answer an approval. The answer remains
`approvalRespond(request.id, decision)` and is routed by the request's existing
`ApprovalRequest.sessionID` (`Sources/NucleicProtocol/Approval.swift:28–59`), so no supervisor ID
is substituted. `approvalResolved` continues to fan out by approval ID and retires the matching
tree item.

The generic projection store keys this transient source state by `(hostID, subscribedSessionID)`:
a snapshot replaces that subscription's request set, a live request upserts into every ancestor
subscription that received it, and a resolution removes the id from every set on that host.
Layer 2 deduplicates an approval visible through multiple open ancestors before deriving its
presented form. Disconnect clears the sets with the rest of that host's projection; viewer-only
answered ids remain a separate host-qualified overlay.

An inbound `approvalRespond` is resolved by an **owner-only** path that never consults this Mac's
viewer state. The existing `AppStore.respondToApproval` forwards to a peer when a peer-owned chat
happens to be open (`Sources/NucleicCore/AppStore.swift:20975`), which would relay a remote
answer to a third Mac and attribute it to the intermediate device. `ConnectionHandler` therefore
calls a resolver that searches only locally owned pending approvals by id, preserves the
authenticated responder label, and throws `.alreadyResolved` when the id is absent. Peer
forwarding stays in the UI owner router, where it acts for this Mac's own user.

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
- The preceding sentence is directional: `HostMsg` has an `.unknown` fallback, but unknown
  `ClientMsg` tags currently throw. Every new client verb therefore has a separately advertised
  host capability and is never sent speculatively. Optional fields default absent; boolean
  capabilities decode absent as `false` and encode explicitly, so adding a bit intentionally
  changes the `hello`/`welcome` ABI fixtures.
- `canServeUnifiedProjection` covers the generic lineage/root/path/liveness core plus opaque
  facets. It appears in both `WireCapabilities` and `WireClientCapabilities`: the host bit tells a
  renderer whether to admit that host at all, while the client bit prevents strict older clients
  from receiving `.queued`. A connected host without the host bit contributes no project/session
  rows and renders one update-required row.
- Readiness is **two-part**. The generic bit above promises only the Hydrangea contract; it does
  not promise that the host authors any Nucleic facet, so a host advertising it alone would emit
  rows whose product fields are unknown once dual emit ends — the partial modern row the hard
  block exists to prevent. The product half is a `com.nucleic.projection` entry in the peer's
  `appFacets`, carrying `{ "version": 1, "sessionFacet": 1, "projectFacet": 1 }`. Nucleic rows are
  admitted only when both halves are present at understood versions; either half alone resolves to
  the update-required row. The same pair gates transfer destinations and mesh dispatch candidates
  (`Sources/NucleicCore/AppStore.swift:20055–20061`, `:21442–21455`), so a session cannot be moved
  to a host whose rows the viewer would then refuse to render.
- The client bit is enforced by a **connection-local outbound mapper**, not by the broadcast
  producer. `AppStore` emits one shared `sessionUpdated` (`:15501`) that each connection forwards
  unchanged (`Sources/NucleicCore/Sync/ConnectionHandler.swift:1082`), and `send` applies only the
  wire dialect (`:1261`). The negotiated bit is stored at handshake beside `grantedScope`, and a
  single down-conversion runs immediately before sealing on all three carriers that can contain a
  summary: `sessionList`, `snapshot.summary` and `sessionUpdated`.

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
