# Nucleic — Mac-to-Mac Pairing, Discovery, and Connection Repair

> **Status:** proposed, 2026-08-28. This design records the fixes required after tracing the
> current Mac-to-Mac pairing path through the Nucleic app, `HydrangeaNode`, `PeerClient`,
> `SyncClient`, `ConnectionHandler`, paired-device persistence, and peer publication. It is not
> yet implemented.
>
> **Amendment (2026-08-29): implemented.** The whole design — approval routing, the shared
> candidate planner, multi-source discovery including wide-area DNS-SD and Hydrangea rendezvous,
> the LAN candidate vocabulary, the viability gate, and the relay-revocation hardening that came
> out of review — is landed. The prose below is preserved as written; each section now carries a
> dated as-built note recording what was actually built, where it differs from the sketch, and why.
> Where a claim in the original text was wrong about the code as it stood on 2026-08-28, the
> correction is marked **Correction (2026-08-29)** rather than silently rewritten.

## Goal

Make Mac-to-Mac pairing complete reliably after the accepting user chooses **Join**, publish the
new member on both Macs, and use the same best-to-worst connection policy for initial pairing and
ordinary reconnects:

1. live Direct (LAN), including Bonjour and routed discovery;
2. explicit or persisted Direct (LAN) endpoints;
3. Tailnet;
4. Hydrangea Relay.

Discovery and Direct (LAN) connections must work across routed subnets and VLANs when network
routing and firewall policy permit them. Bonjour/mDNS is one discovery source, not an assumption
that both Macs share a broadcast domain.

## Scope and terminology

- The **accepting Mac** displays the join code and decides whether to admit the new Mac.
- The **joining Mac** pastes the code and initiates the Noise pairing handshake.
- A **pairing connection** is the temporary connection used to authenticate and exchange the first
  `Hello`/`Welcome`.
- A **managed connection** is the ordinary post-pairing IK reconnect maintained by `PeerClient`.
- **Direct (LAN)** includes a Bonjour-resolved local service and an explicitly discovered routed
  IP/DNS endpoint. It does not imply the peers are on the same subnet.
- `SyncTransportHint.direct` is the STUN/hole-punched upgrade of a Relay connection. It is not an
  initial dial target because its candidates are negotiated over an established encrypted Relay
  session.

This design changes neither the Noise trust model nor the mesh roster model. Discovery results are
untrusted routing hints; the expected static key in the join code or paired-device record remains
the authentication authority.

## Current failure

The current path reaches the accepting dialog correctly:

1. `PairMacSheet` calls `AppStore.joinMesh(with:)`.
2. `HydrangeaNode.joinMesh(with:)` delegates to the node-owned `PeerClient.pair(with:)`.
3. `PeerClient` opens an endpoint, runs XXpsk0 through `SyncClient`, and sends `Hello` as a Mac.
4. `ConnectionHandler` calls `HydrangeaServerBridgeAdapter.approveMacPairing`.
5. The adapter suspends in `HydrangeaNode.requestInboundPairing`, keyed by a fresh request ID.
6. `AppStore.inboundPairingConfirmationRequested` projects that request into
   `pendingMacPairRequest`, which presents `PairingQRSheet`'s confirmation dialog.

The dialog then takes the wrong return path. Its buttons call `AppStore.resolveMacPairing`, which
only resumes the retired app-owned `macPairContinuation`. The active Hydrangea request-ID
continuation is never answered. The dialog disappears locally, but the accepting
`ConnectionHandler` remains suspended until the node's 120-second fail-closed timeout. Therefore:

- the accepting host never upserts the joining device;
- the accepting host never sends `Welcome`;
- the joining Mac never pins the host or finishes `joinMesh`;
- neither Mac publishes the new peer in its Peers list.

`AppStore.respondToMacPairing(deviceID:approve:)` already reaches the node-owned request, but only
remote-phone responses and tests use it. The existing app lifecycle test calls this working method
directly and therefore does not cover the broken UI action.

**Correction (2026-08-29):** the last paragraph named the wrong owner of the working path. A
remote-phone approval never travels through `AppStore`. It arrives as a `ClientMsg` on the
accepting host's own connection and is dispatched by `ConnectionHandler` straight to
`HydrangeaServerBridgeAdapter.respondToMacPairing(deviceID:approve:)`
(`Sources/NucleicCore/Sync/ConnectionHandler.swift:734`), which resolves the node's request-ID
waiter. `AppStore.respondToMacPairing` was the app-local convenience wrapper that tests called; the
production remote path did not depend on it. Everything else in the narrative held: the macOS
dialog resolved only the retired app-owned `macPairContinuation`, the node waiter was never
answered, and the ceremony died at the 120-second fail-closed timeout. Both the wrapper and the
continuation are gone as of this change (see §1 as-built).

## Current transport and discovery gaps

The join payload can already carry LAN, Tailnet, and Relay bootstrap hints together, and
Relay-only pairing is supported. The gaps are policy and discovery consistency:

- `PeerClient.endpoints(fromPayload:)` currently orders Relay, LAN, Tailnet.
- The Mac's ordinary `PeerClient.manage` path also constructs a Relay-first list.
- Nucleic Remote already uses Direct (LAN), Tailnet, Relay ordering.
- The pairing path does not consult fingerprint-matched live discovery even though the join code
  contains the host static key needed to do so.
- `PeerLANBrowsing` and Bonjour are link-local. mDNS generally does not cross a subnet or VLAN
  unless the network supplies a reflector or gateway.
- A single `lanHost`/`lanPort` is insufficient for a multihomed Mac or a Mac whose useful routed
  address is not `LANAddress.primaryIPv4()`.
- LAN's OS-assigned port can change at relaunch. A stored IP with a stale port cannot provide
  reliable cross-subnet reconnects because Bonjour cannot repair it from another VLAN.
- Relay membership minting currently fails softly. In Relay-only mode that can still produce a
  visually valid but undialable pairing code.

**Correction (2026-08-29), two items in the list above overstated the defect.**

**One — managed reconnect was not unconditionally Relay-first.** "The Mac's ordinary
`PeerClient.manage` path also constructs a Relay-first list" was true only of the *constructed*
list. `manage` already carried a one-shot promotion: when a LAN probe had succeeded on the
preceding Relay session, that proven endpoint was hoisted ahead of Relay for exactly one attempt,
and Relay became the next candidate if its authenticated session failed. So a peer that had ever
been reached directly did not sit behind Relay forever. What was genuinely missing was a *policy* —
the hoist was a local special case in `manage`, it did not order live discovery, explicit hints, and
Tailnet against each other, and `pair` had no equivalent at all. The planner now supplies the
ordering for both paths and the one-shot promotion is preserved on top of it
(`Sources/NucleicCore/Sync/PeerClient.swift:1163–1175`).

**Two — the LAN listener already persisted and reused its port.** "LAN's OS-assigned port can
change at relaunch" described the failure mode but not the code: the listener already recorded its
assigned port and preferred it on the next launch, best-effort. The real gap was churn — a
best-effort remembered port has nothing to fall back to when another process has taken it in the
meantime, and nothing keeps two release channels on one machine from fighting over the same number.
The fix is a channel-scoped stable port tried *before* the persisted one, so a routed endpoint has a
predictable address across relaunches and across channels (see §3 as-built).

## Required invariants

1. **The node request ID is the pairing-decision identity.** A device ID is display/routing
   context and must not be the sole correlation key.
2. **First decision wins.** Local Join, local Cancel, a relayed phone response, timeout, pairing
   window closure, and server restart may race; exactly one closes the request.
3. **No suspension before claiming a decision.** UI code must synchronously mark a request as
   answered before starting asynchronous node work.
4. **Presentation state does not make trust decisions.** A SwiftUI `isPresented = false` setter
   must not be able to turn an explicit Join into a competing decline.
5. **Pairing fails closed.** Missing, stale, duplicate, and retired-generation answers do nothing.
6. **One candidate policy serves pairing and reconnect.** The two paths may supply different
   inputs, but they must not independently encode transport ordering.
7. **Direct-first means Direct (LAN), then Tailnet, then Relay.** Relay remains the last bootstrap
   fallback and may upgrade to `direct` after the encrypted session is live.
8. **Cross-subnet discovery is first-class.** A direct candidate may come from routed/wide-area
   discovery or the join payload; it must not depend on link-local Bonjour visibility.
9. **Discovery never grants trust.** Every endpoint must complete Noise against the expected static
   key before it can affect pairing or a paired-device record.
10. **Never display an undialable join code.** At least one complete candidate must exist when a
    pairing window opens.
11. **Wire changes are additive.** Older clients continue to use `lanHost`/`lanPort`; newer clients
    may consume a richer LAN-candidate list.
12. **The monorepo and Hydrangea twins remain convergent.** Shared mesh changes and tests land in
    both trees in the same change.

## Proposed design

### 1. One request-ID-aware approval action

Replace the split local/remote answering paths with one `@MainActor` entry point, provisionally:

```swift
func answerPendingMacPairing(_ approved: Bool, requestID: UUID? = nil)
```

The app-side pending projection should retain the node request ID alongside the device ID and
label. Its state is one of:

```text
awaiting(requestID, deviceID, label)
submitting(requestID, approved)
closed
```

`answerPendingMacPairing` must perform the following synchronously on the main actor before its
first `await`:

1. Require an `awaiting` request.
2. If a request ID was supplied, require an exact match.
3. Transition to `submitting(requestID, approved)`.
4. Hide or disable every approval surface for that request.
5. Start one task that sends `HydrangeaInboundPairingResponse(requestID:approved:)` to the node.

Any later local button, presentation callback, relayed phone response, or stale task sees a state
other than `awaiting` and no-ops. `HydrangeaNode` remains the authoritative closer; its
`inboundPairingConfirmationClosed` callback clears the app projection and publishes the final
`macPairResolved` result once.

The local approval UI should use an alert or another explicit modal with Join and Cancel actions.
Its presentation binding only presents/dismisses UI; it does not submit a decision. If the platform
dismisses the presentation without invoking Cancel, the node timeout remains the fail-closed
backstop. This avoids relying on unspecified ordering between a SwiftUI button action and the
binding's `false` setter.

The existing `macPairContinuation` and `macPairTimeoutTask` should be removed if no live legacy
host path remains. If a compatibility host still needs them, isolate that implementation behind an
explicit legacy adapter; the production UI must never guess which owner is waiting.

*(As-built, 2026-08-29 — the shape is as sketched; three details are deliberately stricter.*

***One: the request ID is required, not optional.*** *The signature landed as*

```swift
public func answerPendingMacPairing(_ approved: Bool, requestID: UUID)
```

*(`Sources/NucleicCore/AppStore.swift`). The `requestID: UUID? = nil` sketch above was rejected in
review: a `nil` argument means "answer whatever is awaiting," and an uncorrelated late call — a
duplicated button action, a queued task from a presentation that has already been superseded — could
then approve a **newer** request that the user never saw. Making the ID required moves that class
of bug to the compiler. The guard is one synchronous main-actor statement before any `await`: it
requires `.awaiting`, requires `request.requestID == requestID`, requires a live node, transitions
to `.submitting`, clears `pendingMacPairRequest`, and only then starts the task that sends
`HydrangeaInboundPairingResponse(requestID:approved:)`. `MacPairApprovalState` is exactly the
`awaiting` / `submitting` / `closed` triple above.*

***Two: the dialog shows a key fingerprint.*** *The request the app projects (`MacPairRequest`)
carries the request ID and the joiner's Noise-authenticated static key — the key the pairing
handshake already proved possession of, not a self-asserted label. The alert renders its 64-bit
fingerprint as grouped uppercase four-character blocks (`AB12 CD34 EF56 7890`) and tells the user to
verify it out of band before choosing Join; a peer that supplied no usable key renders as
`Unavailable` rather than an empty or fabricated string. The 64-bit fingerprint is the same
SHA-256-prefix form used for discovery matching (`DeviceIdentity.fingerprint(ofStaticKey:)` in
`Sources/NucleicProtocol/Noise/SecureChannel.swift`), displayed in a shape a human can read aloud.*

***Three: presentation is inert.*** *`RemoteAccessView` uses an alert with explicit Join and Cancel
buttons, both of which call `answerPendingMacPairing(_:requestID:)`. The `isPresented` binding's
setter does nothing on dismissal — verbatim from the source, "Presentation is not a trust decision.
If the system dismisses the alert without invoking Cancel, the node's fail-closed timeout remains
authoritative." Invariant 4 is therefore enforced by the absence of a code path rather than by
ordering luck.*

*No legacy adapter was needed. `macPairContinuation`, `macPairTimeoutTask`, `resolveMacPairing`, and
the app-local `respondToMacPairing` wrapper are removed, and the rollout selector that chose between
the app-owned and node-owned owners no longer exists — there is one owner. The node's 120-second
inbound-request deadline remains the fail-closed backstop and is still the only closer that can
publish `macPairResolved`.)*

### 2. Shared connection-candidate planner

Introduce one policy component in the mesh layer, provisionally
`PeerConnectionCandidatePlanner`. It accepts available endpoints plus a purpose (`pair` or
`reconnect`) and returns a stable, de-duplicated ordered list.

The normal order is:

1. fingerprint-matched live Direct (LAN) endpoints:
   - Bonjour/mDNS service endpoints on attached links;
   - routed or wide-area discovery endpoints;
2. explicit Direct (LAN) endpoints from the pairing payload or paired-device record;
3. Tailnet endpoints;
4. Relay membership endpoints.

Within a class, live discoveries precede persisted hints, IPv6/IPv4 ordering follows the current
system path preference, and duplicate host/port pairs are attempted once. Every candidate has a
bounded connect/handshake deadline. An endpoint that cannot connect or authenticate falls through
to the next candidate. A sealed host decline and a channel mismatch remain terminal for the whole
pairing ceremony rather than prompting again on another transport.

Both `PeerClient.pair(with:)` and `PeerClient.manage(deviceID:)` must call this planner. Pairing
supplies the join payload and its host-key fingerprint; reconnect supplies the paired-device record
and live discovery results. This prevents the two paths from drifting back to different orders.

A connection that lands on Relay retains the existing multipath behavior: once Noise is live, it
checks Direct (LAN), then attempts STUN/hole punching, and keeps Relay as the failback path.

*(As-built, 2026-08-29 — `Sources/NucleicCore/Sync/PeerConnectionCandidatePlanner.swift`, plus the
convergent copy under `hydrangea/Sources/HydrangeaMesh/`. Both trees carry the same file.*

*`candidates(explicitOrPersisted:liveDiscovered:purpose:)` is the single entry point, and both call
sites use it: `PeerClient.pair` with `purpose: .pair` and the payload's hints as the
explicit-or-persisted input, `PeerClient.manage` with `purpose: .reconnect` and the paired-device
record plus its Relay membership. `Purpose` is carried in the API but the two cases deliberately
share one body — the ordering is identical for pair and reconnect, and keeping the parameter means a
future divergence is a change inside the planner rather than a new order at a call site.*

***Ordering is a deterministic total comparator, not a system-path preference.*** *The sketch said
"IPv6/IPv4 ordering follows the current system path preference"; that was dropped because it makes
test-visible order vary by host. The comparator is source rank (live 0, explicit/persisted 1,
Tailnet 2, Relay 3), then transport-kind rank (`bonjour` 0, `lan` 1, `tailnet` 2, `relay` 3), then a
case-folded canonical address, then port, then the original spelling as a final tiebreak. Live
input is filtered to `.lan`/`.tailnet` before ranking, so a discovery source cannot promote a Relay
membership. The resulting order is live LAN → explicit/persisted LAN → Tailnet → Relay for both
purposes, and is stable on every platform.*

***Dedup is by normalized identity.*** *Canonicalization lowercases, strips IPv6 brackets, and
strips a trailing root dot, so `[FE80::1]` and `fe80::1`, and `host.example.com.` and
`host.example.com`, are one candidate. Identity is a socket (host, port), a Bonjour (service,
domain), or a Relay (base URL, membership token); the earlier — that is, live or better-transport —
entry wins and the duplicate is dropped, so an endpoint that both discovery and persistence supplied
is dialed exactly once.*

***Deadlines are injectable, with production defaults `Deadlines.standard`:*** *connect 8s,
pair handshake 130s, reconnect handshake 10s. `PeerClient.dialWithDeadline` races each dial against
the connect bound in a task group and cancels the loser, so a black-holed candidate costs 8 seconds
rather than a TCP timeout. Tests inject short values by constructing the planner they hand to
`PeerClient`.*

*Two pre-existing behaviors are preserved rather than absorbed: the proven-LAN one-shot promotion in
`manage` (see the correction under "Current transport and discovery gaps"), which now reorders the
planner's output rather than a hand-built list; and the per-endpoint v2→v1 protocol retry, which
still happens inside a single candidate's attempt before falling through to the next. The post-Relay
Direct/STUN upgrade is unchanged.)*

### 3. Cross-subnet and VLAN discovery

Bonjour alone cannot meet the cross-subnet requirement. Generalize `PeerLANBrowsing` into a
multi-source `PeerDiscovery` interface:

```swift
protocol PeerDiscovery: Sendable {
    func endpoints(forFingerprint fingerprint: String) async -> [PeerEndpoint]
}
```

The production aggregator should support these sources:

1. **Bonjour/mDNS:** fast, zero-configuration discovery on directly attached networks.
2. **Explicit pairing candidates:** routed interface addresses embedded in the join code. This is
   the guaranteed initial-pairing path when mDNS is blocked between VLANs.
3. **Persisted and roster-updated candidates:** the addresses authenticated peers exchange in
   `Hello`, `Welcome`, `addressUpdate`, and mesh-roster messages.
4. **Wide-area/unicast DNS-SD:** query configured discovery domains for `_nucleic._tcp` records.
   Domains may come from user settings, MDM, or network configuration. Records carry the same
   static-key fingerprint used to match Bonjour results.
5. **Hydrangea rendezvous discovery:** when Hydrangea is enabled, publish a short-lived,
   identity-signed endpoint set keyed by host fingerprint. A joining or paired client may fetch
   candidates using its existing Relay admission, but still attempts the returned Direct (LAN)
   endpoints before opening a Relay data connection. The rendezvous is a discovery aid, not a
   trust authority.

Initial pairing must not require Hydrangea or administrator-managed DNS. A copied join code must
carry enough routed LAN candidates to connect directly across VLANs when a route exists.

*(As-built, 2026-08-29 — `Sources/NucleicCore/Sync/PeerDiscovery.swift`,
`Sources/NucleicCore/Sync/WideAreaDiscovery.swift`,
`Sources/NucleicCore/Sync/DiscoveryDomainSetting.swift`, `Sources/NucleicCore/Sync/LANBrowser.swift`.*

*The protocol landed exactly as written above. `LANBrowsingDiscovery` adapts the existing Bonjour
browser to it, and `PeerDiscoveryAggregator` fans a fingerprint query out across sources. The
aggregator is bounded on both axes: a **1.5-second per-source deadline** (a slow or hung DNS server
cannot stall a dial), **first-win dedup** so the highest-priority source that answers for a given
endpoint owns it, and a **four-candidate cap** so a hostile or misconfigured source cannot enumerate
a long dial list for the client to work through. Source order is the priority order.*

***Bonjour matching is strict on the fingerprint and nothing else.*** *`LANDiscoveryTXTMatcher`
accepts a service only when the `fp` TXT key is present, is canonical lowercase hex, and is
byte-for-byte equal to the expected fingerprint. The user-controlled instance label is never an
identity hint. Every matching instance is retained — a multihomed host legitimately advertises more
than one — and the planner dedups them.*

***Wide-area DNS-SD is off by default and manual when on.*** *`LANBrowser` gained
`init(domain:)`, and `WideAreaDiscovery` runs one browser per configured domain, with domain order
supplying source priority. `DiscoveryDomainMode` is `off` (the default) or `manual`. Automatic
derivation of a search domain from DHCP/network configuration was deliberately **not** built: a
machine that automatically queries whatever domain the current network hands it leaks the fact that
it is looking for a specific host fingerprint to any network it joins. Deriving domains
automatically is listed under open questions. The settings surface is:*

| Key | Environment override | Meaning |
| --- | --- | --- |
| `nucleic.sync.discoveryDomains` | `NUCLEIC_SYNC_DISCOVERY_DOMAINS` | Ordered domain list |
| `nucleic.sync.discoveryDomainMode` | `NUCLEIC_SYNC_DISCOVERY_DOMAIN_MODE` | `off` (default) or `manual` |

*Domains are normalized before use: empty names, `local` (that is mDNS, and is already covered by
the Bonjour source), names with empty labels, and names over 253 bytes are rejected; a single root
dot is appended. Per-domain health is reported as `looking`, `dnsError(String)`, `noRecords`, or
`servicesFound(Int)` through `DiscoveryDomainHealthCenter`, which is what lets diagnostics
distinguish "no routed candidate discovered" from "candidate discovered but refused."*

***Explicit non-goal: the app cannot register wide-area records for itself.*** *There is no dynamic
DNS update path and none is planned. An administrator authors a static zone; the recipe and its
prerequisites are in `docs/SYNC_PROTOCOL.md` §3.1b. A build that reads the setting but has no zone
to read simply reports `noRecords` and falls through.*

*One deviation from the review write-up to record honestly: `DiscoveryDomainSetting` reads
`UserDefaults.standard`, not a machine-level suite. The keys are the MDM surface in intent, but as
built they are per-user defaults, so an MDM payload must target the user domain to take effect. That
is a gap, not a decision, and is listed under open questions.)*

#### LAN candidate vocabulary

Add an optional additive field to `PairingPayload` and `PeerAddresses`, conceptually:

```swift
struct WireLANEndpoint: Codable, Sendable, Equatable {
    let host: String       // IPv4, IPv6, or DNS name
    let port: UInt16
}

var lanCandidates: [WireLANEndpoint]?
```

The host candidate collector should enumerate usable listener-bound addresses across active
interfaces rather than publishing only the primary IPv4 address. It should exclude loopback from
remote pairing, retain routable private/ULA/global addresses, canonicalize IPv6, and produce a
deterministic order. The legacy `lanHost`/`lanPort` and `lanHint` fields remain populated from the
first preferred candidate for older clients.

The LAN listener should prefer a stable, channel-scoped port so a routed endpoint survives an app
relaunch. If that port is unavailable, it may bind an ephemeral port, but the refreshed candidate
set must be republished through discovery, `addressUpdate`, and roster gossip before old endpoints
are treated as authoritative. Different Nucleic release channels must not contend for one fixed
port.

Cross-subnet support does not bypass network policy. If inter-VLAN routing or the host firewall
blocks the advertised port, Direct (LAN) fails normally and the planner proceeds to Tailnet and
Relay. Diagnostics must distinguish “no routed candidate discovered” from “candidate discovered
but connection refused/timed out.”

*(As-built, 2026-08-29 — `Sources/NucleicProtocol/Noise/SecureChannel.swift`,
`Sources/NucleicProtocol/Sync/PeerTypes.swift`, `Sources/NucleicCore/Sync/LANAddress.swift`,
`Sources/NucleicCore/Sync/LANTransport.swift`.*

*`WireLANEndpoint` and the optional `lanCandidates` array landed as sketched, on both
`PairingPayload` and `PeerAddresses`, both decoded with `decodeIfPresent` so an older encoder's
output still parses. Legacy compatibility is derived rather than duplicated: `lanHost`/`lanPort`
default from `lanCandidates?.first`, and `PeerAddresses.lanHint` falls back to
`lanCandidates?.first?.legacyHint`. "First" is meaningful because the collector's order is
deterministic — see below. `PeerAddresses.merged(with:)` treats `lanCandidates` as one more
per-field overlay (`incoming.lanCandidates ?? lanCandidates`), so a `Welcome` that omits the field
does not erase what the payload supplied.*

***The collector enumerates and canonicalizes.*** *`LANAddress.candidates(port:)` walks the active
interfaces and excludes unspecified, loopback, link-local, multicast, and broadcast addresses while
retaining private, ULA, and global ones. IPv6 is canonicalized through `inet_pton`/`inet_ntop` and
any `%scope` suffix is stripped, so the same address advertised twice collapses to one host. Order
is interface class (`en*`, then `bridge*`, then everything else), then interface name, then family
(IPv4 first), then the numeric address bytes — total and platform-independent, which is what makes
the legacy first-candidate fallback predictable.*

***Port selection is channel-stable first.*** *`LANTransport.channelPreferredPort` is compiled per
release channel — 43760 stable, 43761 RC, 43762 beta, 43763 canary, 43764 otherwise (Tailnet's
43753 is deliberately outside the range). The listener tries the channel port, then the persisted
port from the previous launch, then an ephemeral port. The port it actually got (`assignedPort`)
is what feeds the candidate set and what is persisted, so a fallback binding still advertises the
truth. Channels on one machine no longer contend for a single number, and the common case is a
routed endpoint whose port is known before the peer has ever seen it.)*

#### Hydrangea rendezvous

*(As-built, 2026-08-29 — new section; source 5 of the discovery list above was a paragraph of
intent, and this records what it became.
`Sources/NucleicProtocol/Sync/HydrangeaRendezvous.swift`,
`Sources/NucleicCore/Sync/HydrangeaRendezvousRuntime.swift`,
`cloud/nucleic-edge/src/rendezvous.ts`. The wire and API details are in `docs/SYNC_PROTOCOL.md` §3.4;
what follows is the trust argument.*

***Storage reuses the relay Room, so it introduces no new trust boundary.*** *A record lives in the
host's existing relay Room Durable Object under
`/v1/relay/rendezvous/<64-hex hostID>` — `PUT` to publish, `GET` to fetch, `DELETE` to withdraw.
Publishing requires the host's proof-of-possession bearer for its own room. Fetching requires a
membership token **for that exact room**, so the set of clients that can learn a host's direct
endpoints is exactly the set already admitted to talk to it through Relay. Responses are
`cache-control: private, no-store`.*

***The relay is not trusted with the contents.*** *The record is Ed25519-signed by the host's
identity signing key over a domain-separated context — the literal
`nucleic-rendezvous-record-v1` followed by a `0x00` byte — with the record serialized as
deterministic CBOR (wire dialect v1). A relay that tampers with, substitutes, or replays another
host's record produces a signature that does not verify against the pin the client already holds.
Records carry a 120-second lifetime and are renewed at roughly 60 seconds (with jitter); a
`generationID` chosen at publisher start plus a monotonic `sequence` gives per-generation replay
control, and the client refuses a sequence it has already accepted for that generation.*

***The signing key is distributed the same way the static key is, and gossip can never rotate it.***
*`hostSigningPublicKey` is an additive optional field on `PairingPayload`, `Hello`, `HostInfo`,
`MeshMember`, and the persisted `PairedDevice` — all `decodeIfPresent`, so a peer that predates it
decodes fine and simply has no rendezvous capability. The merge rule in `MeshRosterMerge` is
`existing.signingPublicKey ?? introducedSigningKey`: an authenticated introducer may **fill** a
missing pin, but a key already learned through pairing or Noise is never replaced by gossip. A
genuine rotation needs a fresh scan, exactly as a static-key rotation does.*

***Fetched endpoints are hints and are treated as such.*** *They are dialed like any other
candidate, they must complete Noise against the already-pinned static key, they are never persisted
into the paired-device record, and they are never pinned before Noise. Every failure path — no
record, an expired record, a bad signature, a stale sequence, a relay error — is soft: the client
caches a short negative result (15 seconds) and continues down the planner's list. A rendezvous
outage degrades to the pre-rendezvous behavior and nothing else.)*

### 4. Pairing-code viability gate

`HydrangeaTransportManager.pairingHints` should return structured candidate and failure data, not
silently collapse every failure to `nil`. Before `SyncHost.beginPairing` mints a secret,
`HydrangeaNode.openServerPairingWindow` must require at least one complete candidate:

- one LAN host/port candidate;
- one Tailnet host/port candidate; or
- one Relay room/token candidate.

If Relay membership minting fails while LAN or Tailnet remains viable, generate the code without
Relay and record a degraded diagnostic. If Relay was the only possible method, fail the operation
with a user-facing error such as “Hydrangea Relay is not ready; no pairing connection is currently
available.” Do not render a QR or copyable code.

*(As-built, 2026-08-29 — `Sources/NucleicCore/Node/Server/HydrangeaTransportManager.swift:553`,
`Sources/NucleicCore/Node/HydrangeaNodePairing.swift`, `Sources/NucleicApp/RemoteAccessView.swift`.*

*`pairingHints` returns `HydrangeaPairingHints`: the candidates it could actually assemble, the set
of transports it attempted, and a list of typed failures — `absentLAN`, `absentTailnet`,
`relayMintFailed`, `incompleteRelay` — each carrying the transport's own diagnostic message rather
than a generic one. A LAN candidate counts only when it has a non-empty host **and** a non-zero
port; a partially-configured transport is a failure, not a candidate. `hasUsableCandidate` is the
gate's predicate.*

*`HydrangeaNode.openServerPairingWindow` evaluates it **before** calling `SyncHost.beginPairing`, so
a doomed window never mints a secret at all. With no usable candidate it throws
`HydrangeaPairingWindowError.noUsableCandidates`. A Relay mint that fails while LAN or Tailnet
remains viable is nonfatal exactly as specified: the code is produced without Relay and the failure
is recorded as a "pairing window degraded" diagnostic. The QR sheet consumes the thrown error as a
`pairingFailureMessage` — "Couldn't create a join code" with the transport detail and a `Retry`
button — instead of presenting an empty or undialable code.)*

### 5. Successful completion and publication

After an approved request resumes:

1. `ConnectionHandler` pins the joining Mac in the accepting host's shared paired-device store.
2. The accepting host refreshes paired-device diagnostics and publishes the Peers-list update.
3. The accepting host sends `Welcome`, including current addresses and capabilities.
4. The joining `PeerClient` verifies and pins the accepting host, preserving all usable LAN,
   Tailnet, and Relay bootstrap data.
5. The joining node reconciles its managed dial loop, refreshes its paired-device projection, and
   gossips the roster.
6. Both Macs publish presence snapshots; a live managed connection supplies the transport label.

The pairing sheet should show an explicit success or close once the node reports the request as
approved. It must not infer success merely because the user pressed Join.

**Correction (2026-08-29):** step 4 described the joiner as "preserving all usable LAN, Tailnet, and
Relay bootstrap data." That was the requirement, not the behavior. The pin path took
`welcome.addresses ?? payload` — a `Welcome` that carried any address block replaced the payload's
block wholesale, so a host that sent, say, only a Tailnet address discarded the routed LAN
candidates the joiner had just used to reach it, and the next reconnect had to rediscover them.
**This is now a real merge.** `PeerClient.pin` computes
`welcome.addresses.map { bootstrapAddresses.merged(with: $0) } ?? bootstrapAddresses`, and
`PeerAddresses.merged(with:)` overlays field by field — a field the `Welcome` omits keeps the
payload's value, a field it supplies wins. Step 4 now describes the code.

*(As-built, 2026-08-29 — the remaining steps are unchanged, with one ordering fact worth stating
because the open questions below depend on it: on the accepting side the durable pin happens
**before** `didPair()` consumes the pairing secret, and both happen before `Welcome` is sent
(`Sources/NucleicCore/Sync/ConnectionHandler.swift:328`, `:366`, `:385`). The acceptor is therefore
committed to the peer at a point where the joiner may still never receive its `Welcome`.)*

### 6. Pairing secret strength and consumption

*(As-built, 2026-08-29 — new section. Review raised the absence of a stated entropy figure as a
blocker; this records the measured facts rather than a target.)*

The pairing secret carried in `PairingPayload` is minted by
`PairingPayload.freshSecret()` in `Sources/NucleicProtocol/Noise/SecureChannel.swift`:

```swift
public static func freshSecret() -> Data { Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }) }
```

**32 bytes — 256 bits — drawn from Swift's `SystemRandomNumberGenerator`**, which is the platform
CSPRNG (`arc4random_buf` on Darwin, `getrandom` on Linux). Every byte is uniform over its full
range, so the secret's strength is its full 256 bits. It is the XXpsk0 pre-shared key: an attacker
who cannot produce it cannot complete the pairing handshake at all, and offline guessing is not
available because the PSK is mixed into the handshake rather than compared. The secret is generated
once per pairing window by `SyncHost.beginPairing` and is never derived from a user-visible short
code.

For discovery matching and display, two other values derive from the *static* key, not the secret:
the 64-bit fingerprint (`DeviceIdentity.fingerprint(ofStaticKey:)`, a SHA-256 truncated to its first
8 bytes and rendered as 16 lowercase hex characters) used in `fp=` TXT records and in the approval
alert, and the full SHA-256 hex `hostID` used as the rendezvous key. Neither is a secret; both are
public identifiers whose only job is to select which key to authenticate against.

**Consumption, as implemented.** The accepting host's `SyncHost` holds `pairingSecret` for the life
of the window. It is cleared in exactly four places: `cancelPairing()`, `didPair()`, `stop()`, and
by the start of a new window. `ConnectionHandler` calls `await host?.didPair()` — commented
"pairing consumed; host can drop the QR" — immediately after the durable pin/upsert succeeds, and
before `Welcome` is sent. So:

- **The secret is consumed on the first successful admission**, and only on the branch that pins a
  new session-owning peer. A handshake that fails, is declined, or times out leaves the secret
  live, which is the desired behavior — a mistyped or interrupted attempt does not force the user to
  regenerate the code.
- **Until that admission, the code is reusable.** Two joiners racing the same code both reach the
  approval prompt; the first one the user admits consumes it and the second then fails PSK
  negotiation. That is a window, not a leak, but it is a window.
- **There is no TTL on the secret and none on the pairing window.** Neither `SyncHost` nor
  `HydrangeaNode` expires an unused code; it lives until the user cancels, a peer is admitted, or
  the host stops. The only time bound anywhere in the ceremony is the node's 120-second deadline on
  an individual inbound approval request. A join code left on screen — or copied into a chat
  message and forgotten — remains valid indefinitely.

That last point is a real gap and is carried in the open questions below rather than described as a
policy.

## Security hardening record

*(As-built, 2026-08-29 — new section. Review of the relay surface produced these changes; they were
approved and are landed.)*

**Relay revocation is room-scoped.** The denylist key is `revoked:<roomID>:<deviceID>`
(`cloud/nucleic-edge/src/relayToken.ts`). The former global `revoked:<deviceID>` form is still
honored on read, so an existing revocation is not lost, but new revocations name the room. A device
removed from one mesh no longer has its membership invalidated in an unrelated one.

**A host can revoke its own room's members.** `POST /v1/relay/revoke`
(`cloud/nucleic-edge/src/index.ts`) authenticates with the host's proof-of-possession bearer for
that room and writes the denylist entry with a TTL matching the membership lifetime, so entries
expire rather than accumulating forever.

**Revocation is wired into every path that ends a relationship**, best-effort and non-blocking:
`PeerClient.unpair`, the roster-tombstone path, node device removal
(`HydrangeaClientMembership.revokeNodePairedDevice`), and leaving the mesh
(`HydrangeaClientMembership.leaveNodeMesh`) all call
`HydrangeaTransportManager.revokeRelayMembership(deviceID:)` before tombstoning. A revoke that fails
is logged to diagnostics and does not abort the local removal — the local trust state is the
authority, and the relay entry is a defense-in-depth backstop.

**Pairing mints a short, purpose-tagged membership.** A membership minted for a pairing window
carries `purpose: "pair"` and a 600-second TTL, against 90 days for an ordinary membership
(`PAIRING_MEMBERSHIP_TTL` / `MEMBERSHIP_TTL`). A leaked join code therefore grants relay reachability
for ten minutes, not for a quarter of a year, and the purpose tag keeps a pairing token from being
mistaken for a durable one.

## Resolved review findings

The 2026-08-28 review of this design raised the following; each is closed by the implementation
recorded above.

| Finding | Resolution |
| --- | --- |
| **F01** — an optional `requestID` lets an uncorrelated late call answer a request the user never saw | The parameter is required: `answerPendingMacPairing(_ approved: Bool, requestID: UUID)`, with an exact-match guard before the first `await`. §1 as-built. |
| **F02** — the design never stated the pairing secret's entropy | Stated and sourced: 32 bytes / 256 bits from the platform CSPRNG. §6. |
| **F03** — the approval prompt identified the joiner only by a self-asserted label | The alert shows the Noise-authenticated static key's 64-bit fingerprint in grouped uppercase blocks, with an out-of-band verification instruction, and `Unavailable` when there is no usable key. §1 as-built. |
| **F34** — "preserves all usable bootstrap data" was false; `Welcome` replaced the payload's address block wholesale | Now a genuine per-field merge via `PeerAddresses.merged(with:)`. §5 correction. |
| Viability | A structured `HydrangeaPairingHints` gate runs before `beginPairing`, so no undialable code is ever minted. §4 as-built. |
| Relay hardening | Room-scoped revocation, host self-revocation, revocation on every unpair/removal path, and 600-second purpose-tagged pairing memberships. Security hardening record. |

## Open questions and deferred work

Recorded so the gaps are visible rather than implied by silence. None of these blocks the landed
change; each is a decision that has not been made, or a policy that is not yet enforced in code.

1. **Mesh-union semantics.** `MeshRosterMerge` is a union: a member vouched for by an authenticated
   introducer is auto-pinned at control scope, and that includes phones. Pairing with one Mac
   therefore transitively admits everything that Mac already trusted, without a prompt on this side.
   *This is the current contract* and is documented as such. A proper merge model — per-member
   consent, or at least a review surface for what a join is about to import — is deferred.
2. **Half-pair recovery.** The acceptor pins the joiner and consumes the pairing secret before
   `Welcome` is sent. If the connection dies in that gap, the acceptor holds a peer the joiner has
   never pinned, and the code is already spent. There is no rollback protocol and no reconciliation
   pass; recovery today is a manual re-pair after the user removes the half-pinned device.
3. **Pairing-code TTL and single use.** As found in the code and stated in §6: no expiry on the
   secret or the window, and reuse is prevented only by the first successful admission. A TTL, an
   explicit single-use flag, and an on-screen countdown are all unimplemented.
4. **Capability gating and rollout policy.** Every new field is additive and optional, so old hosts
   interoperate by ignoring what they cannot read — but there is no negotiated capability bit, so a
   newer client cannot tell "this host has no rendezvous key" from "this host has one and did not
   send it." What the fleet should do during a mixed-version window is undecided.
5. **The two-sided UX and error state machine.** Each side's failure presentation was built
   independently. There is no shared model of what the *pair* of screens should show when one side
   times out, declines, or loses its transport mid-ceremony.
6. **Automatic DNS-SD domain derivation.** Deliberately not built, for the privacy reason in the §3
   as-built note. Whether a derived domain can be made safe — and whether the setting should move to
   a machine-level defaults suite so an MDM payload can target it — is open (see the
   `UserDefaults.standard` deviation noted in §3).
7. **Success timing versus bilateral completion.** The joining side's success signal is its own pin
   and `Welcome` receipt. Neither side waits for confirmation that the *other* considers the
   ceremony complete, so a UI can report success against a peer that has already failed.
8. **Durability failures.** If the paired-device store write fails after approval, the code path
   surfaces an error but there is no defined recovery: the in-memory decision has been made and the
   secret may already be consumed.
9. **Concurrent ceremonies.** There is no policy for an inbound approval request arriving while this
   Mac has its own outbound pairing in flight, or for two inbound requests at once. They currently
   interleave on a first-decision-wins basis per request ID, which is safe but is not a considered
   UX.

## Compatibility and convergence

- Preserve the current `PairingPayload` decoder defaults and legacy LAN fields.
- Unknown future transports continue to produce `unsupportedTransport`, not a decode failure.
- Keep Relay-only pairing and the v2-to-v1 per-endpoint protocol retry.
- Apply shared mesh changes to both:
  - `Sources/NucleicCore/Sync/PeerClient.swift` and tests;
  - `hydrangea/Sources/HydrangeaMesh/PeerClient.swift` and tests.
- Apply node transport/pairing vocabulary to the corresponding NucleicCore and HydrangeaNode
  copies.
- Update `docs/SYNC_PROTOCOL.md` and `hydrangea/docs/SYNC_PROTOCOL.md`; both currently describe
  Relay-first selection and would otherwise reintroduce the wrong policy.

## Implementation touchpoints

Expected primary files include:

- `Sources/NucleicApp/RemoteAccessView.swift`
- `Sources/NucleicCore/AppStore.swift`
- `Sources/NucleicCore/AppStore+HydrangeaNode.swift`
- `Sources/NucleicCore/Node/HydrangeaNodePairing.swift`
- `Sources/NucleicCore/Node/Server/HydrangeaTransportManager.swift`
- `Sources/NucleicCore/Sync/PeerClient.swift`
- `Sources/NucleicCore/Sync/PeerDialer.swift`
- `Sources/NucleicProtocol/Noise/SecureChannel.swift`
- `Sources/NucleicProtocol/Sync/PeerTypes.swift`
- the convergent files under `hydrangea/Sources/`
- `docs/SYNC_PROTOCOL.md` and its Hydrangea twin

The exact type names may change during implementation, but the ownership, ordering, and security
invariants above are binding.

## Regression and validation plan

### Approval routing

1. Exercise the exact UI-facing `answerPendingMacPairing` action and assert the node waiter returns
   `true` for Join and `false` for Cancel.
2. Race Join against the presentation binding's dismissal and prove only Join reaches the node.
3. Race local approval, remote-phone approval, timeout, window close, and server restart; assert
   first-writer-wins by request ID with one close publication.
4. Submit an old request ID while a new request from the same device is pending; assert no effect.

### End-to-end pairing

Run a complete in-memory two-ended ceremony through:

- join-code decode;
- endpoint dial and XXpsk0;
- host approval;
- bilateral durable pinning;
- `Welcome` receipt;
- host and joining paired-device publication;
- managed IK reconnect;
- roster gossip and presence publication.

The test must invoke the same app action as the macOS dialog, not the lower-level node responder.

### Transport matrix and ordering

Add pairing and reconnect tests for:

- LAN only;
- Tailnet only;
- Relay only;
- all methods available, asserting Direct (LAN), Tailnet, Relay order;
- Bonjour live endpoint before an explicit/persisted LAN hint;
- each earlier candidate failing in turn before the next succeeds;
- Relay success followed by the existing Direct/STUN upgrade;
- duplicate discoveries collapsing to one attempt.

Update the current tests that explicitly pin Relay-first behavior in both source trees.

### Cross-subnet/VLAN acceptance

Automated tests should model separate discovery domains with no shared Bonjour result:

1. A join code advertises a routed address from VLAN A; a joining Mac in VLAN B reaches it over
   Direct (LAN), and Tailnet/Relay are never dialed.
2. Wide-area DNS-SD returns a fingerprint-matched endpoint and it precedes a persisted stale hint.
3. A spoofed or stale DNS/rendezvous endpoint fails Noise or times out and falls through safely.
4. A host relaunches with the stable preferred port and reconnects from another VLAN without
   Bonjour.
5. An ephemeral-port fallback republishes its new endpoint and the peer replaces the stale one.
6. Routed LAN blocked by policy falls through to Tailnet, then Relay, without changing trust state.

Before release, repeat the matrix on two physical Macs separated by routed VLANs with mDNS
reflection disabled. Verify pairing, relaunch reconnect, peer-list convergence, and the displayed
transport on both sides.

### Pairing-code viability

- Relay-only with successful membership mint produces one Relay candidate.
- Relay-only with failed membership mint produces no code and a useful error.
- A failed Relay mint with viable LAN/Tailnet still produces a usable direct-only code and a
  degraded Relay diagnostic.
- A transport restart invalidates the old request/window and no stale decision can admit a peer.

## Acceptance criteria

This design is complete when:

1. Pressing Join on the accepting Mac completes the joining Mac's in-flight call and both Peers
   lists show the new Mac.
2. Pressing Cancel produces a prompt terminal decline on the joining Mac and no durable pin.
3. Pairing and normal Mac reconnect use the same candidate planner and observable order.
4. LAN-only, Tailnet-only, and Relay-only pairing all pass.
5. With all methods available, Direct (LAN) is attempted first, Tailnet second, and Relay last.
6. Two routed VLANs with no shared mDNS domain can discover and pair directly using the copied
   code, and can reconnect through routed/wide-area discovery without requiring Relay.
7. Every discovered endpoint remains authenticated by Noise against the expected static key.
8. No pairing window exposes a code with zero dialable endpoints.
9. NucleicCore/Hydrangea convergence and protocol compatibility gates pass.

*(Amendment, 2026-08-29 — criterion 9 as written is stronger than what this change can claim, and
should not be read as "the whole convergence gate is green." The pairing-relevant twins are
convergent: every mesh file this change touched — `PeerConnectionCandidatePlanner.swift`,
`PeerDiscovery.swift`, `WideAreaDiscovery.swift`, `HydrangeaRendezvousRuntime.swift`,
`LANAddress.swift`, `LANTransport.swift`, `LANBrowser.swift`, `PeerClient.swift`, and their tests —
matches its `hydrangea/Sources/HydrangeaMesh` twin byte-for-byte apart from the import lines
`tools/hydrangea-convergence/check.py` already normalizes or accepts (the
`HydrangeaProtocol`/`NucleicProtocol` module rename, and `PeerClient.swift`'s pre-existing extra
`HydrangeaTransfer` import), and the pairing-relevant sections of the two
`SYNC_PROTOCOL.md` copies are byte-identical. One deliberate exception:
`DiscoveryDomainSetting.swift` is monorepo-only and is listed in the tool's `monorepo_ignored` set,
because it is a `UserDefaults` facade over the shared `DiscoveryDomainConfiguration` and the
standalone package does not depend on `UserDefaults`. **Unrelated pre-existing divergence remains**
elsewhere in the trees and in the non-pairing parts of the two protocol documents; it predates this
work and was deliberately left alone, because tidying it here would have made this change
unreviewable. Criterion 9 is met for the files this design owns, not for the whole tree.)*
