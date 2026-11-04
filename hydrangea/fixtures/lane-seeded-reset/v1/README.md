# Lane seeded-reset fixtures (v1)

Byte-exact vectors for the B9 W2 additions to the live lane messages
(`hydrangea/Sources/HydrangeaProtocol/Convergence/LaneMessages.swift`;
`hydrangea/docs/HYDRANGEA_SESSION_MIRRORS_B9_PLAN.md` §3.6). A follower's `laneFollow` may declare the
tree it already holds for the lane (`localTreeID`), the commit that tree sits on or that its own
checkout holds for the session's branch (`localBase`), and that it takes a chunk another of its
lanes carries from its shared chunk cache (`chunkRefs`). The owner's `LaneReset` may carry `seed`:
`tree` when the declared tree is its listing (no entries travel; the follower takes its own tree once
its ID is the reset's `manifestID`), `base` when the declared base is the listing's (the listing
travels whole and the follower fills what its own git holds first). An unknown `seed` decodes as
itself and means a full reset. Every key is encoded only when set, so `protocol-abi` is untouched:
its `laneFollow` and `laneFrame` vectors pin these kinds at their memberwise defaults, and this corpus
pins the non-default shapes. The chunk references themselves (`refs`) ride inside the sealed batch,
which is not a wire DTO, and are not pinned here.

Each `.json` file is one `ProtocolJSON` document (sorted keys, unescaped slashes, nil optionals
omitted) of a whole `ClientMsg` or `HostMsg`, and the matching `.cbor.hex` is the same message as the
wire's CBOR codec writes it with no options set, as in `protocol-abi`.

| Files | Message |
|---|---|
| `laneFollow-declared.{json,cbor.hex}` | `ClientMsg.laneFollow`: a mirror re-attaching from a cursor, declaring its tree, its base and `chunkRefs` |
| `laneFollow-chunk-refs.{json,cbor.hex}` | `ClientMsg.laneFollow`: a fresh mirror holding nothing to declare, taking chunk references |
| `laneFrame-reset-tree.{json,cbor.hex}` | `HostMsg.laneFrame` whose reset is seeded from the declared tree (`seed: tree`) |
| `laneFrame-reset-base.{json,cbor.hex}` | `HostMsg.laneFrame` whose reset is seeded from the declared base (`seed: base`) |

`HydrangeaLaneSeededResetTests.theSeededResetCorpusMatchesTheCodecs` (HydrangeaNodeTests) checks every
vector byte for byte through both codecs, decodes them back, and pins the file set (these eight plus
this README). To regenerate after an intentional change, run this from the `hydrangea/` package root:

```sh
HYDRANGEA_UPDATE_LANE_SEEDED_RESET_FIXTURES=1 swift test --filter HydrangeaLaneSeededResetTests
```

Review the diff as a wire change. An additive key leaves these bytes alone, because it is encoded only
when set, and gets its own vector here. Anything that breaks an existing field starts a `v2/` corpus,
and `v1/` is then frozen.
