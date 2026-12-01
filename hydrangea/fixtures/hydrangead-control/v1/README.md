# Daemon control protocol fixtures (v1)

Byte-exact vectors for `hydrangead-control` version 1, the daemon's local control socket (platform
plan D1 slice 2, `hydrangea/docs/HYDRANGEA_HYDRANGEAD_D1_PLAN.md` §3.5; SDK design §4). The protocol
is the `HydrangeadControl` module. It is a local API with its own compatibility version, so
`protocol-abi` is untouched.

## Wire format

- Each frame is a 4-byte big-endian length, then one CBOR map from the SDK's deterministic encoder
  (definite lengths, sorted keys, float64, dates as seconds since 2001-01-01).
- Request: `{"t": <tag>, "id": <uint>, "body": {...}}`. `body` is omitted for verbs that take none.
- Reply: the same shape, `id` echoing the request's.
- The first request is `hello` (id 0), answered by `welcome` or by `error` (`unsupportedVersion`)
  and a close.
- A peer the daemon does not admit receives `error` `unauthorized` with id 0, then a close.
- Later requests run concurrently, so replies may arrive out of order.
- Unknown tags decode as unknown, and a daemon answers them with `unknownVerb`.
- Every state string (`state`, `availability`, `outcome`, `grant`, `code`) is open-ended.

## Layout

- `request/<tag>.cbor.hex`: one vector per request tag (28).
- `reply/<tag>.cbor.hex`: one vector per reply tag (29).
- Node tenancy T1 added `clients`, `clientApprove` and `clientRevoke` (requests) and `clients`,
  `clientApproved` and `clientRevoked` (replies), `welcome.client`, and the error codes
  `clientNotApproved` and `busy`; `reply/welcome` was regenerated for them. Optional fields added
  to existing bodies (`hello.clientVersion`, `sessionEvents.scope`, and the optional `{scope}`
  body of `sessions` and `approvals`) are omitted when absent, so those vectors are unchanged; the
  codec tests pin them.
- Node tenancy T4 added the mesh view: `meshPeers`, `meshSessions`, `meshTranscript`, `meshPresence`
  and `meshDiff`, each a request and a reply tag (the client right `mesh.view`; the other two verbs
  of the approved set, `meshValues` and `meshProjectSettings`, ship with T7). `meshPeers`,
  `meshSessions` and `meshPresence` take an optional body: with none the verb is its bodiless case
  (`ControlRequest.meshPeers`), with one it is the query case (`meshPeersQuery`) under the same tag,
  as `sessions` is; the request vector of each of these carries the body form, and the bodiless form
  is `{"t": <tag>, "id": <uint>}`. `reply/welcome` was regenerated: its `verbs` list now ends with the
  five mesh tags. Every optional in the new bodies is omitted when absent. A cursor's `epoch` is
  random per daemon run, so a cursor kept across a restart is answered at once with the current
  state, never parked; an unknown `ended` string is read as an ended view.
  - Errors (no code was added): a host that is not connected is `nodeUnavailable` (a daemon with
    no view at all, only while it stops, answers it too); a session or host the view does not
    hold, whether unknown, not listed by its host or refused by it, is `unknownSession`, one
    answer so existence is not disclosed; a host build that does not serve the verb and a host
    that did not answer in time are both `failed`, told apart by the message; a follow cap, or a
    parked read past the connection's or the socket's cap, is `busy`. A request without the
    `mesh.view` right is `clientNotApproved`. The right is checked again before a read that
    parked answers, so a re-approval that takes it back stops the answer.
  - Parked reads: `meshSessions` with both a cursor and a wait, every `meshTranscript` and every
    `meshDiff` count against the same long-poll caps as `sessionEvents`. A request still running
    when its connection closes is cancelled, and when a client's last connection closes its
    follows in the view are released.
  - Default rights: `clients approve` without `--rights` grants `sessions.own,mesh.dispatch`;
    `mesh.view` is granted by name. The operator and legacy clients keep it.
  - Migration: `clients.json` records version 2. A file below it is migrated once on load: a
    record approved by an operator (not `legacy` or `bootstrap`) with exactly the former default
    rights (`sessions.own`, `mesh.view`, `mesh.dispatch`) loses `mesh.view`, one log line each;
    any other set of rights is left as it is. The file is written back at version 2, so a grant of
    `mesh.view` made afterwards is kept.
- Each vector has a `.json` twin: the same frame through `ProtocolJSON`, with sorted keys,
  `Data` as base64 and dates as seconds since 2001.

`ControlFixtureTests` (HydrangeadControlTests) does four things:

- checks each vector byte for byte in both encodings;
- decodes each vector back to the same frame;
- pins the file set and the tree shape;
- pins that the tag lists equal the enums'.

Regenerate after an intentional change from the `hydrangea/` package root:

```sh
HYDRANGEA_UPDATE_HYDRANGEAD_CONTROL_FIXTURES=1 swift test --filter ControlFixtureTests
```

Review the diff as a protocol change. These changes stay version 1:

- an optional body field, omitted when absent;
- a new tag the daemon lists in `welcome.verbs`.

Anything else bumps `HydrangeadControlAPI.version` and starts a `v2/` corpus beside this one.
