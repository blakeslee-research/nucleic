# Tool-endpoint lease fixtures (v1)

Byte-exact vectors for the leases the SDK tool server (`HydrangeaToolServer`'s
`ToolEndpointServer`) hands out, platform plan D1 slice 1
(`hydrangea/docs/HYDRANGEA_HYDRANGEAD_D1_PLAN.md` §3.1). A lease is an in-process value, not a wire
message, so `protocol-abi` is untouched; this corpus pins what a plugin consumes from it.

Each file is one document, two-space indented with sorted keys (`JSONValue.prettyCanonical`):

- `lease`: the lease's canonical JSON (`ToolEndpointLeaseCoding`, version 1);
- `clients`: every plugin-kit rendering of that lease (`MCPClientConfig.codexHostServerArgs`,
  `codexArgs(hostServer: true, exec: false)`, `grokSections`, `acpServers`).

| File | Vector |
|---|---|
| `host-permission-prompt.json` | a host run whose CLI routes its permission prompt through the endpoint; the ephemeral loopback port is written `PORT` |
| `container-hook-only.json` | a containerized run with native approvals and only the pre-tool-use gate, plus host hook env |
| `container-full.json` | everything a lease carries: host tools with roles, risk and long-running, blocked natives, unattended, a bridged and a workspace server, a skipped server |

`ToolEndpointLeaseGoldenTests` (HydrangeaToolServerTests) checks each vector byte for byte,
decodes it back to the same lease, pins the file set, and checks a permission-prompt lease against
the transcribed shape of an embedding app's own endpoint. Regenerate after an intentional change
from the `hydrangea/` package root:

```sh
HYDRANGEA_UPDATE_TOOL_ENDPOINT_LEASE=1 swift test --filter ToolEndpointLeaseGoldenTests
```

Review the diff as a plugin-contract change.
