# macOS guest Endpoint Security wire, v1

The host half of the `es-events` op a macOS guest agent serves, and the `es` status object that rides
beside it (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §6). The wire is fixed here **before** the guest
extension exists: the extension and the agent are built against these files, so a change to any byte
is a deliberate regeneration and a change to the contract.

The channel is the guest agent's NDJSON request/reply channel (one JSON object per line each way).
`es-events` needs agent wire version 4 or later.

## Status: the `es` object

Carried by the agent's `ping` reply (`{"ok":true,"version":4,"es":{…}}`) and by every `es-events` reply.

| Key | Type | Meaning |
|---|---|---|
| `state` | string | one of `active`, `notInstalled`, `awaitingApproval`, `notEntitled`, `notPermitted`, `failed`, `absent`; any other value reads as unknown and is not delivering |
| `extensionID` | string, optional | the reporting system extension's identifier; the host compares it with the one it expects |
| `extensionVersion` | string, optional | the extension's version |
| `reason` | string, optional | a short explanation for any state but `active` |

An agent at wire version 3 has no `es` object. A missing `es` object is `absent`. Trace facets
(`processExec`, `fileWrites`) turn on only when the agent version is at least 4, the state is `active`,
the `extensionID` equals the host's expected identifier, and the drain is healthy; otherwise the guest
is shell only. `notPermitted` is Endpoint Security's `NOT_PERMITTED` (the privacy grant is missing);
`notEntitled` is `NOT_ENTITLED`.

## `es-events`

    request  {"op":"es-events","afterSeq":N,"maxBytes":M}
    reply    {"es":{…},"bootID":"<uuid>","events":"<base64 JSONL>","truncated":false}

- `afterSeq` is the highest sequence the host has taken; the guest resends everything past it, so
  delivery is at-least-once. The host de-duplicates on `(bootID, seq)`. `0` asks for everything.
- `maxBytes` caps the decoded JSONL returned this poll; `truncated` is true when more remains.
- `bootID` names the guest boot. A new value restarts the sequence at the guest's first event.
- `events` is the base64 of newline-terminated JSON lines. A final line without a newline is a record
  the guest was still writing; the host skips it and, not having taken its sequence, receives it on the
  next poll.

### One event line

| Key | Type | |
|---|---|---|
| `seq` | integer | ascending within a boot |
| `type` | string | `exec` or `write`; other values are skipped and counted |
| `pid`, `ppid` | integer | default 0 |
| `comm` | string | the process name the kernel reports; default empty |
| `path` | string | an exec's executable, a write's target (a rename's source) |
| `op` | string | writes only: `openForWrite`, `truncate`, `create`, `unlink`, `rmdir`, `symlink`, `link`, `rename`; other values are skipped and counted |
| `to` | string, optional | a rename's destination; a link's or symlink's target |
| `dropped` | integer | events the guest has lost so far this boot, cumulative; default 0 |

A skipped line still advances the host's resume point when it carries a `seq`.

## Files

| File | Pins |
|---|---|
| `status-active.json` | a `ping` reply from an agent whose extension is active |
| `status-notInstalled.json`, `status-notEntitled.json`, `status-notPermitted.json`, `status-awaitingApproval.json` | the refused and waiting states |
| `status-absent-v3.json` | a version 3 agent: no `es` object |
| `reply-batch.json` | an `es-events` reply: an exec, every write operation, a rename with `to`, a drop burst (`dropped` 0 → 5), an unknown `type`, an unknown `op`, and an unterminated last line; `truncated` true |
| `reply-batch.events.jsonl` | the decoded `events` of `reply-batch.json`, for reading (the unterminated last line is its final bytes) |
| `reply-empty.json` | an `es-events` reply with nothing to send |

The extension identifier in the files, `com.example.guest.es`, is the corpus's own neutral value.

## Owner and regeneration

Owner test: `VMGuestEndpointSecurityFixtureTests` (`hydrangea/Tests/HydrangeaWorkspacesTests/Trace`).
This README is hand-written; the other files are generated. After an intentional change, from the
`hydrangea/` package root:

    HYDRANGEA_UPDATE_VM_GUEST_ES_FIXTURES=1 swift test --filter VMGuestEndpointSecurityFixtureTests

and review the diff.
