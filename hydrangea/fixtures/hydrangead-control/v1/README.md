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

- `request/<tag>.cbor.hex`: one vector per request tag (23).
- `reply/<tag>.cbor.hex`: one vector per reply tag (24).
- Node tenancy T1 added `clients`, `clientApprove` and `clientRevoke` (requests) and `clients`,
  `clientApproved` and `clientRevoked` (replies), `welcome.client`, and the error codes
  `clientNotApproved` and `busy`; `reply/welcome` was regenerated for them. Optional fields added
  to existing bodies (`hello.clientVersion`, `sessionEvents.scope`, and the optional `{scope}`
  body of `sessions` and `approvals`) are omitted when absent, so those vectors are unchanged; the
  codec tests pin them.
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
