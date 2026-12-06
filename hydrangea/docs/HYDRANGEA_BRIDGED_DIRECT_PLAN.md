# Bridged direct: reach a Mac through a sibling instead of the relay

Status: plan for review, 2026-12-06. Nothing here is built yet.

## 1. Problem and goal

A client away from home (an iPhone on cellular, or a Mac on another network) connects to every
Mac in a home cluster. Each Mac is a separate relay session that tries its own STUN hole punch
(SYNC_PROTOCOL §3.3). In the reported case one home Mac goes direct and the others stay on the
relay.

Goal: when the client has a non-relay path to a home Mac A, and A has a non-relay path to Mac B,
the client should be able to carry its session with B through A (client → direct → A → LAN → B)
instead of through the Cloudflare relay, whenever that path measures faster.

Decisions taken with the owner on 2026-12-06:

| Question | Decision |
|---|---|
| Which clients | Remote Mac (`PeerClient`) and iPhone/iPad (`HostConnection`). Not cloud runners. |
| Root cause first? | Yes. Diagnose why only one Mac punches, fix it if cheap, then build the hop. |
| Mechanism | Forward sealed frames. The bridge copies opaque end-to-end-encrypted frames; it never reads them. |
| Choosing a path | By measured round-trip time, with hysteresis. |
| Who may bridge | Any Mac paired with both ends, on by default. |
| Second leg | LAN, Tailnet or direct. Never relay, and only one bridge. |
| Delivery | Diagnosis and this plan first, then build. |
| Repro | Client was an iPhone on cellular. |
| Router port mapping | Never available. UPnP is off on the owner's router and should stay off; no NAT-PMP/PCP/UPnP work. |

## 2. Diagnosis

### 2.1 What the code rules out

- **No state shared between Macs.** `SyncHost.handleDirectOffer` keys `DirectHostUpgrader` by
  connection; every attempt opens fresh ephemeral sockets (`DirectCandidateGatherer.openSockets`,
  port 0) on both ends. Two Macs behind one router never compete for a socket or a token.
- **No port-mapping clash by design.** Ports are random per attempt, so a port-preserving home
  router assigns each Mac's punch socket its own external port. A clash would need two Macs to
  pick the same ephemeral port at once.
- **No UPnP / NAT-PMP / PCP, and none planned.** Nothing in the tree maps a port on the router,
  so success relies entirely on the router's mapping and filtering behaviour. Owner decision
  2026-12-06: assume router port mapping is never available. Current guidance is to keep UPnP
  disabled, and the owner's router has it off. Nothing in this plan may depend on it.

### 2.2 How the punch should behave with a phone on cellular

`StunClient.discover` classifies only mapping behaviour (same external port from two STUN
servers = `cone`, different ports = `symmetric`). It cannot see filtering. `punchWorthAttempting`
gives up only when both ends are `symmetric`.

| Phone (carrier NAT) | Home router filtering | Expected IPv4 result |
|---|---|---|
| symmetric (common on carrier-grade NAT) | address-restricted | works |
| symmetric | address-and-port-restricted (common; Linux conntrack, most consumer routers) | **fails for every Mac** |
| cone | either | works for every Mac |

So the IPv4 outcome depends on the phone's carrier NAT and the router, both the same for every
home Mac. On its own it explains "nothing punches" or "everything punches", not "exactly one".

### 2.3 Hypotheses for "exactly one Mac", ranked

1. **The one success was IPv6.** Carriers give iPhones a global IPv6 address, and candidates
   probe IPv6 first. If only one Mac has a global IPv6 address (another network interface, IPv6
   turned off, a different VLAN) or only one Mac's firewall lets the probes through, only that
   Mac connects. The status chip shows IPv6 and IPv4 direct paths the same way ("Direct (STUN)"),
   so the user can't tell which one worked.
2. **A per-Mac firewall difference.** The macOS application firewall ("Block all incoming",
   stealth mode) is a per-Mac setting and can drop the inbound punch on some Macs only.
3. **Luck plus a hard attempt cap.** `DirectUpgradeDriver.run` makes 3 attempts, 60 s apart, and
   then never tries again for the life of that relay session. A transient failure (cellular
   radio waking, a STUN timeout, a slow `directAnswer`) leaves that Mac on the relay until the
   next reconnect. Which Mac "wins" is then down to timing.

None of these can be confirmed from the code: nothing records the outcome of an upgrade
attempt (`DirectDebug` only writes to stderr behind `NUCLEIC_DIRECT_DEBUG=1`, which can't be
set on iOS). The first deliverable is therefore instrumentation.

**Confirmed defect behind hypothesis 3 (found 2026-12-06, fixed in D2).** `SyncHost` kept a
connection's `DirectHostUpgrader` in `directUpgraders` until the connection closed, and
`handleDirectOffer` refused every offer while one was present. So each relay connection got
exactly **one** direct attempt: the client's second and third attempts were always declined
("direct upgrade unavailable"), and after a failback the session could never go direct again.
A host attempt that never got a `select` also kept its UDP sockets open until disconnect. One
unlucky first attempt (a phone's radio waking, a slow STUN answer) therefore left that Mac on
the relay until the next reconnect, which fits "one Mac direct, the others relay" with no
network difference at all.

**NAT simulation (D3, 2026-12-06).** `scripts/nat-sim/two-hosts.sh` on the scratch kernel
(legacy iptables NAT, GNU bash): `cone` — both hosts punched; `cellular` — client classified
symmetric, both hosts failed. Two hosts behind one router behave the same, as §2.2 predicts.

### 2.4 Diagnosis work

- **D1. Record attempt outcomes (both ends).** One `Logger` line per attempt on the client and
  the host: NAT class on each side, candidate kinds offered (counts per kind, with addresses
  logged `.private`), the result (the kind that validated: `ipv6` / `reflexive` / `local`) or
  the failure stage (no answer, decline + reason, no round trip within budget, verify failed),
  and the elapsed time. Keep the last outcome per connection and show it in Mesh Info on iPhone
  and Mac, e.g. "Relay · direct failed: no round trip (phone symmetric, Mac cone, IPv6 not
  offered)".
- **D2. Retry instead of a permanent cap.** After the 3 attempts, retry on a network path
  change and on a slow timer (every 10 min, with backoff) for as long as the session is on the
  relay. This fixes hypothesis 3 directly.
- **D3. NAT-sim scenario.** Extend `scripts/nat-sim/run.sh` with `cellular-home`: client behind
  a `masquerade random` NAT, two hosts behind one port-preserving NAT. This confirms the §2.2
  table against the real punch code (the same conntrack caveat as the existing scenarios).
- **D4. Repro with the owner.** Ship D1 to canary, repro on cellular, read the per-Mac outcome
  lines. Then either fix the cause (IPv6 candidate gathering, firewall guidance) or accept that
  the router filters by address and port and rely on the bridge (§3). With no port mapping, the
  bridge is the expected path for every home Mac the punch can't reach.

## 3. Bridged direct design

### 3.1 Shape

A bridged path is **not a new Noise session**. It is another non-relay leg of the client's
existing relay-established session with B, plugged into B's `MultipathFrameChannel` where a
punched leg goes today. `attachDirect(_:)` already takes `any FrameChannel`, so the mux's SWITCH,
sequencing, ACK and lossless RESYNC fallback to the relay all apply unchanged. The relay
WebSocket stays open and idle as the session's spine.

```
client C ──(C↔A session: LAN / Tailnet / direct)──► bridge A ──(A↔B link: LAN / Tailnet / direct)──► target B
         └──────────────── C↔B session: Noise end to end, relay leg kept open as fallback ─────────────┘
```

A copies opaque bytes. They are C↔B Noise ciphertext wrapped in the mux's direct-leg sequence
framing, and they ride inside A's own encrypted sessions with C and with B. A learns who talks
to whom and how much, never the content.

### 3.2 Discovery: when is a bridge possible?

- New additive capability `canBridge` in `WireCapabilities` (host side). A Mac offers it when
  bridging is enabled (default on).
- New optional `PeerSummary.bridgeTransport: SyncTransportHint?`: the transport A currently uses
  to reach that peer, filled in only for non-relay, non-bridged links. Older clients ignore it.
- The client sees a bridge candidate for B when: C's session with B is on the relay; B
  advertises `canBridge`; C has a live non-relay session with A; A advertises `canBridge`; and
  A's roster lists B with a `bridgeTransport`. With several candidates, the client tries the one with the lowest RTT on
  C↔A first.

### 3.3 Wire flow

All messages travel inside existing Noise sessions. New verbs are capability-gated and get
protocol-ABI fixtures.

1. **C → B over the C↔B session (relay):** `ClientMsg.bridgeOffer {bridgeDeviceID: A, token}`.
   The token is 16 random bytes, as for the punch. B records `token → this ConnectionHandler`
   and answers `HostMsg.bridgeAccept` or `bridgeDecline(reason)`.
2. **C → A over the C↔A session:** `ClientMsg.bridgeOpen {streamID, targetDeviceID: B, token}`.
3. **A → B over A's link to B:** `bridgeOpen {streamID', token, originDeviceID: C}`. B looks up
   the token, checks that `originDeviceID` matches the authenticated peer of the handler that
   registered it, and attaches a `BridgedFrameChannel` to that handler's mux. B replies
   `bridgeOpened`, which A relays to C.
4. **Data:** `bridgeData {streamID, bytes}` both ways. A forwards between its two connections by
   stream ID. C and B each wrap their end in a `BridgedFrameChannel: FrameChannel`.
5. **Switch:** both ends run the mux's existing `verifyAndSwitch()`. Its probes carry an HMAC
   under the C↔B handshake-hash binding key, so A cannot fake the path.
6. **Close:** `bridgeClose {streamID, reason}` from any party. On a close or a dead link the mux
   runs RESYNC over the relay leg, which loses nothing and needs no new handshake.

Direction note: A's link to B may be A dialing B (`PeerClient`, `ClientMsg`) or B dialing A
(`SyncHost`, `HostMsg`). The forwarding verbs therefore exist in both message sets, mirroring
how live views run either way.

### 3.4 Bridge rules (at A)

- Forward only when C and B are both paired with A, and C's scope is not a guest scope.
- Forward only over a non-relay, non-bridged link to B. Never chain bridges.
- Limit how much each stream can buffer (start at 8 MiB, using `outboundBacklogBytes`). On
  overflow, close the stream, which sends C and B back to the relay. This avoids repeating the
  unbounded-send-queue memory blowup (see `MeshUnboundedSendQueueJetsam`).
- Limit concurrent streams (start at 16 per client) and close idle streams.
- Bridging is a user setting ("Allow this Mac to bridge connections"), on by default.

### 3.5 Choosing a path by round-trip time

Today the mux holds one direct leg and switches to it as soon as it verifies. Change:

- **Measure.** Time the existing mux `probe` control frames on non-relay legs. For the relay
  leg, add a timed probe exchange, since the relay already carries HMAC'd control frames.
  Keep a smoothed RTT per leg (EWMA, alpha 0.25), sampled every 5 s while idle and taken from
  ACK timing while busy.
- **Candidates.** A punched leg and a bridged leg can both be attached. The mux keeps one
  active leg and at most one standby non-relay leg; the relay is always the fallback.
- **Switch rule.** Move to a leg only when its smoothed RTT beats the current one by at least
  max(15 ms, 20 %) over 3 consecutive samples, and at least 30 s after the last switch. Any
  leg failure falls back at once (no hysteresis) to the next-best live leg, or to the relay.
- **Order of attempts.** Run the punch first. If the punch fails or measures worse than a
  bridge candidate, offer the bridge. If both are up, keep the faster one and close the other
  after 60 s, so a client doesn't hold two extra links per Mac.

This needs the mux to support a second non-relay leg and switching between non-relay legs. Each
SWITCH carries a generation counter already, which keeps the ordering rules intact.

### 3.6 Client wiring

- **Mac (`PeerClient`):** after `DirectUpgradeDriver` finishes (success or failure), run the
  bridge planner over `PeerPresence.remotePeers`. Re-run on roster changes and path changes.
  Show the path in the Mesh viewer as "via <A>".
- **iPhone (`HostConnection` + `RemoteStore`):** the same planner, fed by `meshPeers` from each
  live connection. `RemoteStore.MeshReachability` gains `.bridged(name)`, so the row reads
  "Bridged via <A>" instead of today's label-only "via <A>". The status chip reads
  "Connected · via <A>".
- Both use the shared planner in `HydrangeaProtocol` so the rules exist once.

### 3.7 Compatibility

Everything is additive and gated on capabilities. `canBridge` means both "I forward" and "I
accept a bridged leg", so a client sends `bridgeOffer` only to a target whose welcome advertises
it, and `bridgeOpen` only to a bridge that does. This matters because an older peer drops an
unknown message silently (`.unknown`) rather than declining it, so an ungated offer would only
time out. Either way the session stays on the relay. The `NUCLEIC_DIRECT=off` kill switch also turns bridging off;
bridging can also be switched off alone.

### 3.8 As built (2026-12-06)

Where the implementation settled, including where it departs from §3.2–3.6:

- **Dedicated verbs, not live views.** Live views were considered (the A6/C5 precedent avoids new
  message kinds) and rejected: a credit window of at most 8 frames, a shared connection byte
  budget (8 MiB/s wide area, 64 KiB/s relayed), and `busy` rejection of inputs past 64 queued
  would throttle or drop a stream that must stay gap-free. The eight `bridge*` discriminators are
  a reviewed ABI exception (corpus README, 288 files).
- **All opens are client → host.** A uses its own outbound `PeerClient` session to B, so the
  forwarding verbs exist only as `ClientMsg` upstream / `HostMsg` downstream (the "direction
  note" in §3.3 is moot). Host replies reach clients through `SyncClient.setBridgeSink`, not
  `Event`, like lane frames.
- **Transport label.** A bridged leg reports the existing `.direct` hint;
  `MultipathFrameChannel.directLegBridgeDeviceID` says which Mac it goes through. No new
  `SyncTransportHint` case (it would reach pairing codes, settings and every exhaustive switch).
- **Order of attempts.** The session-long driver punches first and tries a bridge
  (`runForSession(fallback:)`) only after a failed punch. RTT choice applies to **bridge vs
  relay** (the owner's question), not to punched vs bridged; a punched path keeps priority. The
  mux still holds one non-relay leg at a time.
- **RTT rule (`BridgePathChoice`).** After the leg verifies, the client takes 3 interleaved
  `rttProbe`/`rttEcho` samples per leg (new HMAC'd mux control kinds 0x07/0x08) and switches
  unless the bridge's median exceeds the relay's × 1.2 + 15 ms; an unmeasured relay favours the
  bridge, an unmeasured bridge loses. While bridged, the driver re-measures each 30 s poll and
  fails back after 3 consecutive slower readings; that failback counts toward the backoff.
- **The target follows.** B attaches the leg and calls `followPeerSwitch()`: it never decides,
  it moves its outbound when C's SWITCH arrives, so the two ends cannot disagree. Choosing the
  relay is a lossless `failbackToRelay()`, never a one-sided detach.
- **Failback hardening.** A RESYNC toward a side that already let go of its leg used to sit
  unanswered for 10 s and close the whole session (reachable today when a punched leg fails
  verification on one side only). That side now answers with its count at once.
- **Candidate selection.** Peer lists are pulled (on welcome and refresh), so A's
  `bridgeTransport` can be stale. The planner prefers candidates whose list shows the target
  reachable, then LAN over Tailnet over punched; it also tries a bridge-capable candidate whose
  list does not (A answers `unreachable` at the cost of a round trip), and re-requests the top
  candidates' lists on every attempt. A bridge candidate coming up off the relay, or a list that
  newly shows a target reachable, pokes the other relay sessions' drivers; a list that adds
  nothing does not (each attempt re-requests lists, so poking on every list would loop).
- **Bridge-side rules.** A refuses to forward when the client's own link to it rides the relay
  or a bridged leg (no double relay, no chains), when it has no non-relay, non-bridged session to
  the target, and past 16 streams per connection; it closes a stream with `overflow` when either
  side's queue passes 8 MiB. Guests are refused every bridge verb.
- **Settings.** `BridgePathSetting` (`NUCLEIC_BRIDGE` / `nucleic.sync.bridge`, default on) and the
  direct-path kill switch both turn bridging off. There is no UI toggle yet.
- **Test seam.** `PeerClient.Config.punchEnabled` (package) skips the punch so a loopback test
  exercises the bridge alone.

## 4. Milestones

| # | Work | Tests | Status |
|---|---|---|---|
| D1–D2 | Attempt-outcome logging + Mesh Info line; retry beyond 3 attempts | unit tests for the outcome model; driver retry schedule | **Done** (2026-12-06): `DirectAttemptOutcome`, `mesh-direct` log category on Mac host, Mac client and iPhone, Mesh Viewer / Mesh Info line, `DirectUpgradeDriver.runForSession`, host supersedes stale attempts (`DirectOfferAdmission`, 5 s pacing) |
| D3 | `cellular-home` NAT-sim scenario | the sim run in a privileged scratch container | **Done**: `scripts/nat-sim/two-hosts.sh`, both modes pass |
| D4 | Canary repro with the owner; decide on the root-cause fix | owner logs | Waiting on a canary build with D1–D2 |
| B1 | Wire: `canBridge`, `PeerSummary.bridgeTransport`, bridge verbs, ABI fixtures | `ProtocolABIFixtureTests`, coding round trips | **Done**: `BridgeMessagesTests`, corpus 288 files (both copies) |
| B2 | `BridgedFrameChannel` + forwarding at A (limits, rules) | three-node loopback (C, A, B in memory) incl. overflow and bridge death → RESYNC | **Done**: `SyncHost+Bridge.swift`, `BridgedDirectMeshTests` (bridged switch, traffic, failback when A's link goes, unreachable bridge). Overflow is coded, not yet tested |
| B3 | Mux: second non-relay leg, RTT sampling, switch rule | `MultipathFrameChannel` tests with injected delay per leg; ordering under switch | **Done, narrowed** (§3.8: bridge vs relay, one leg): `MultipathRoundTripTests` |
| B4 | Mac client planner + UI | `PeerClientTests` three-node scenario | **Done**: `PeerClient.bridgeAttempt`, `BridgeUplink`, Mesh Viewer names the bridge |
| B5 | iPhone planner + UI | RemoteStore unit tests; manual cellular test | **Code done, compile-checked only**: `RemoteStore.bridgeAttempt`, `MeshReachability.bridged`. Needs the cellular run (B6) |
| B6 | Real-world check: phone on cellular, two home Macs | owner run, reading the D1 lines | |

D1–D2 can land on their own and help whatever the root cause turns out to be. B1–B4 are all
testable on Linux, in the hydrangea package in a scratch container.

## 5. Open points

- Whether a Mac on the same LAN as B but reached by the client over Tailnet should bridge. The
  design allows it (Tailnet counts as non-relay); the RTT rule decides.
- Battery on the phone: the RTT probes every 5 s while idle should pause when the app is in the
  background, as the 20 s ping does.
