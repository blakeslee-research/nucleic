# Protocol ABI fixtures

The checked-in ABI has two full-parity corpora, `v1/` and `v2/`. Each corpus contains one paired
vector (`.json` plus matching `.cbor.hex`) for every known `ClientMsg` and `HostMsg` wire
discriminator: `client/` has 166 files (83 pairs), and `host/` has 122 files (61 pairs). The
`.json` file is the exact UTF-8 document exposed by `NucleicProtocolC.dll`; the matching
`.cbor.hex` file is the exact CBOR wire payload.

`v1` pins the permanently-supported legacy `carbon*` dialect; its bytes are frozen forever because
v1 decoding is permanent under design doc §7.3. `v2` pins the dormant `hydrangea*` dialect. The
corpora differ only in the Hydrangea-owned `carbon*` → `hydrangea*` discriminator spellings;
decoders accept both dialects.

`ProtocolABIFixtureTests` parameterizes the pinning test over `HydrangeaWireDialect.allCases` and
verifies both encodings byte-for-byte, then decodes them back to the same representative value.
`HostMsg.unknown` is intentionally absent: it is the forward-compatibility fallback for future
tags, not a protocol message kind.

After an intentional wire change, regenerate the corpus from the package root with:

```sh
NUCLEIC_UPDATE_PROTOCOL_ABI=1 swift test --filter ProtocolABIFixtureTests.checkedInVectorsMatchTheCodecs
```

The updater regenerates both dialects in one run. Review the fixture diff as an ABI change. Do not
update it merely to make a failing test pass.

## Corpus status

`v1` is frozen forever. `v2` was finalized on 2026-10-08 (SDK design §7.3, §7.4 step 2): like v1 it
holds 264 files, a `.json`/`.cbor.hex` pair for every `ClientMsg` and `HostMsg` discriminator
(76 + 56 pairs, including `startChatDirect` and its `chatStarted` reply), and the root and
`hydrangea/` copies are byte-identical. `ProtocolABIFixtureTests` pins the per-directory file
names, the tree shape and the 264 total, so any addition, removal or regeneration must be an
intentional, reviewed change to that test.

**Reviewed exception, 2026-10-14 (platform plan B5, owner-approved).** The live lane verbs
`laneFollow` and `laneAck` (client) and `laneFrame` (host) are the first discriminators added
after the freeze (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md §4.4). Each tree now holds
270 files: `client/` 156 (78 pairs), `host/` 114 (57 pairs). The tags have no legacy `carbon*`
spelling, so their `v1/` and `v2/` files are byte-identical, and no existing vector changed: v1's
existing bytes stay frozen. They are gated by `WireCapabilities.canFollowLanes`, which no host sets
yet. The pinned total in `ProtocolABIFixtureTests` was 270.

**Reviewed exception, 2026-11-08 (platform plan B9 W4, owner decision).** The client verb
`laneRoleSwitch`, a follower's in-place switch between `mirror` and `standby` on a session lane with
its cursor kept, is a new vector rather than an overloaded `laneFollow`. Each tree now holds 272
files: `client/` 158 (79 pairs), `host/` 114 (57 pairs). Like the other lane tags it has no legacy
spelling, so its `v1/` and `v2/` files are byte-identical, and no existing vector changed. It is
gated by `WireCapabilities.canSwitchLaneRoles`. The pinned total in `ProtocolABIFixtureTests` was
272.

**Reviewed exception, 2026-12-06 (bridged direct, owner-approved plan
`hydrangea/docs/HYDRANGEA_BRIDGED_DIRECT_PLAN.md` §3.3).** Eight new discriminators carry a client's
relay session through another Mac: client `bridgeOffer`, `bridgeOpen`, `bridgeData`, `bridgeClose`
and host `bridgeOfferReply`, `bridgeOpened`, `bridgeData`, `bridgeClosed`, all under the envelope key
`bridge`. Each tree now holds 288 files: `client/` 166 (83 pairs), `host/` 122 (61 pairs). The tags
have no legacy spelling, so their `v1/` and `v2/` files are byte-identical, and no existing vector
changed (the optional `PeerSummary.bridgeTransport` and `WireCapabilities.canBridge` keys are
omitted at their defaults). Client verbs are gated by `WireCapabilities.canBridge`; the host verbs
answer only a connection's own offers and opens. The pinned total in `ProtocolABIFixtureTests` is
288.

The freeze rules match v1's: bytes change only for an intentional wire change, never to make a
failing test pass; additive optional keys pin at their memberwise defaults and fixture builders are
not edited to force non-default values; non-default shapes get separate round-trip vectors in the
tests instead; no fixture is regenerated merely to reorder keys; and both copies are updated
together. Since the SDK Phase 8 cutover, the convergence checker's `abi fixtures` group fails on any
byte difference between them, until Phase 13 retires the root copy.
