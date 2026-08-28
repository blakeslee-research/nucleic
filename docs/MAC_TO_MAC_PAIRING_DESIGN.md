# Nucleic — Mac-to-Mac Pairing, Discovery, and Connection Repair

> **Status:** proposed, 2026-08-28. This design records the fixes required after tracing the
> current Mac-to-Mac pairing path through the Nucleic app, `HydrangeaNode`, `PeerClient`,
> `SyncClient`, `ConnectionHandler`, paired-device persistence, and peer publication. It is not
> yet implemented.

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
