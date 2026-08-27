# nucleic-edge

Cloudflare Worker for Nucleic's cloud edge. See `docs/CLOUD_INFRA.md` for the full design.

All three cloud phases and the explicit support-report path are **live in this one Worker**
(`src/index.ts` routes by path):

- **Phase A — telemetry:** `POST /v1/heartbeat` — anonymous **DAI** (daily active installs)
  heartbeat → Workers Analytics Engine (`nucleic_dai`). Indexed by a random install UUID, so it
  counts installs, not users. `GET /health` for a liveness check. (`src/heartbeat.ts`)
- **Phase B — relay:** the WebSocket relay on the `Room` Durable Object, with device enrollment
  and the membership/connection token ladder. (`src/room.ts`, `src/relayEnroll.ts`,
  `src/relayToken.ts`.) It also writes a true daily-active-**user** metric
  (`nucleic_relay_dau`), indexed by `roomId` ≈ account — see [Relay DAU](#relay-dau) below.
- **Phase C — push:** APNS approval wakes, Live Activity start/update, and reconnect nudges.
  (`src/push.ts`, `src/apns.ts`.)
- **Problem reports:** `POST /v1/session-report` validates a user-approved, machine-readable
  session diagnostic plus optional explanation and stores it as an agent-ready work item in the
  private `nucleic-session-reports` R2 bucket. Reports carry no heartbeat install ID and expire
  after 90 days. (`src/sessionReports.ts`.)
- Plus the **trusted-tester** application flow (`src/testers.ts`), documented at the end.

## Develop

```sh
npm install
npm run typecheck      # tsc --noEmit
npm test               # node --test over test/*.ts — heartbeat, relay tokens + enroll,
                       #   room, push, apns, reports, testers
npm run check          # wrangler deploy --dry-run (bundles, no upload, no auth)
npm run dev            # local server at http://localhost:8787
```

`POST` smoke test against a local `npm run dev`:

```sh
curl -i -XPOST http://localhost:8787/v1/heartbeat \
  -H 'content-type: application/json' \
  -d '{"installId":"11111111-2222-3333-4444-555555555555","platform":"macos","osVersion":"26.0","channel":"beta","appVersion":"0.1.0","build":"42","arch":"arm64","locale":"en"}'
# → 204
```

(AE writes are accepted but not queryable from local dev; verify counts after deploy.)

## Provision (one-time, Cloudflare dashboard / API)

Bindings in `wrangler.jsonc`: AE datasets `NUCLEIC_DAI` + `NUCLEIC_RELAY_DAU`; private R2 bucket
`NUCLEIC_SESSION_REPORTS`; the `ROOMS` Durable Object namespace (SQLite-backed `Room`); KV
`NUCLEIC_RELAY_TOKENS`, `NUCLEIC_PUSH_TOKENS`, `NUCLEIC_TESTER_APPS`; the `OWNER_EMAIL` and
`REPORT_EMAIL` Cloudflare Email Service bindings; and both custom-domain routes (`api.` and
`relay.nucleic.blakeslee.xyz`) onto this one Worker. The relay/APNS and tester secrets have their
own sections.

1. Ensure the **`blakeslee.xyz` zone** is on this account (the `routes` custom domains need it).
2. Create the private R2 bucket `nucleic-session-reports`. Do **not** attach a public/custom
   domain. In R2 → Bucket → Settings → Object lifecycle rules, add a rule for prefix `reports/`
   that expires objects after **90 days**. This lifecycle rule is part of the feature's privacy
   contract; do not deploy the client-visible report path without it.
3. In Cloudflare Email Service, onboard `nucleic.blakeslee.xyz` as a sending domain and verify
   `feedback@blakeslee.xyz` as a destination. `REPORT_EMAIL` is pinned to that address; report mail
   is sent from `nucleic-reports@nucleic.blakeslee.xyz`.
4. Create the dedicated HMAC secret for report links:
   `openssl rand -hex 32 | npx wrangler secret put REPORT_LINK_SECRET`.
5. Deploy: `npm run deploy` — provisions both custom domains + certs and creates the `nucleic_dai`
   and `nucleic_relay_dau` datasets on first write.
6. Query DAI — daily active **installs** (AE SQL API), e.g. last 30 days split by platform:

   ```sql
   SELECT toStartOfDay(timestamp) AS d, blob1 AS platform, count(DISTINCT index1) AS dai
   FROM nucleic_dai
   WHERE timestamp > now() - INTERVAL '30' DAY
   GROUP BY d, platform
   ORDER BY d
   ```

## Blob/index layout (keep in sync with the client + the SQL above)

`nucleic_dai` — indexed by the anonymous install UUID (counts installs, not users):

| Field | Slot |
|-------|------|
| `installId` | `index1` |
| `platform` | `blob1` |
| `osVersion` | `blob2` |
| `channel` | `blob3` |
| `appVersion` | `blob4` |
| `build` | `blob5` |
| `arch` | `blob6` |
| `locale` | `blob7` |

## Session problem reports

The macOS transcript toolbar's `exclamationmark.bubble` action opens an explicit consent sheet.
Nothing is uploaded by merely opening a chat or enabling anonymous usage reporting; the user must
press **Send Report** for each submission.

| Method & path | Auth | Purpose |
|---|---|---|
| `POST /v1/session-report` | open; explicit in-app action | Validate and store one report in private R2 |
| `GET /v1/session-report/<id>?expires=…&token=…` | 90-day HMAC capability from fixed-destination email | Return the original machine-readable report from private R2 |

The JSON body uses envelope schema `2` and diagnostic schema `1`. Instead of a rendered Markdown
blob, `diagnostics` contains the complete structured session/project records, live controller
state, every normalized event, exact canonical and provider-native JSONL artifacts when available,
the working-tree file list and full patch, plus explicit capture issues. It also carries an optional
8-KiB explanation and coarse client fields (`platform`, OS/app/build/channel/architecture). It does
**not** separately attach the heartbeat install ID, a device ID, account identity, credential
stores, auth files, unrelated repository files, or a sweep of the provider home. The Worker:

- caps the final encoded request at 75 MiB and rejects invalid bodies without truncating artifacts;
- generates an opaque report ID and returns it to the app (`201 {"id":"…"}`);
- writes `reports/<id>.json` to `NUCLEIC_SESSION_REPORTS` with an `agentTask` dispatch instruction
  and no request headers or IP;
- sends a summary notification through the fixed-destination `REPORT_EMAIL` binding to
  `feedback@blakeslee.xyz` after storage succeeds. The email contains the report/R2 identifiers,
  timestamps, session/backend/status, client/build fields, diagnostic counts/availability, and a
  signed link to the original report plus a **Resolve in Nucleic** deep link. The email itself never
  contains the explanation, transcript contents, patch, error text, or attachments;
- serves that link through the Worker only while its HMAC signature is valid and its 90-day expiry
  has not passed; responses disable caching and the underlying R2 bucket remains private;
- relies on the bucket's required 90-day `reports/` lifecycle rule for deletion.

Email delivery is best-effort. If Cloudflare Email Service is temporarily unavailable, the R2
report remains authoritative and the client still receives its report ID, avoiding duplicate
submissions caused by retrying an already-stored report.

Treat the emailed URL as a bearer capability: anyone who has it can read that one report until the
signed expiry or earlier object deletion. Rotate `REPORT_LINK_SECRET` to invalidate all outstanding
links immediately.

**Resolve in Nucleic** wraps that same signed HTTPS capability in
`nucleic://resolve-report?id=<id>&report=<encoded-url>`. The packaged macOS app registers the
`nucleic` scheme and accepts only this fixed host/path shape. It downloads and validates the stored
report, stages it as a removable JSON file attachment (never prompt text), and opens the normal
new-chat composer with a short fixed investigation prompt, an explicit `debugging` purpose override,
and Intelligence set to `deep`. The recipient still chooses the project and presses Send.

Keep the bucket private. Operators can locate a report by the reference ID shown to the user; that
same ID lets support honor an early-deletion request without needing an email or persistent user ID.

After the private bucket and lifecycle rule exist, a local/deployed smoke request is:

```sh
curl -i -XPOST https://api.nucleic.blakeslee.xyz/v1/session-report \
  -H 'content-type: application/json' \
  -d '{"schemaVersion":2,"kind":"nucleic.session-problem-report","diagnostics":{"schemaVersion":1,"capturedAt":"2026-08-27T12:30:00Z","session":{"id":"session-1","projectID":"project-1","transcriptPath":"/tmp/session.jsonl"},"application":{},"controller":{},"transcript":{"normalizedEvents":[]},"workingTree":{"status":"notApplicable"},"captureIssues":[]},"explanation":"Agent stopped","client":{"platform":"macos","osVersion":"27.0","channel":"beta","appVersion":"0.2.0","build":"1042","arch":"arm64"}}'
# → 201 {"id":"…"}
```

## Relay + APNS (Phase B/C — shipped)

The relay is **E2EE-opaque**: binary WebSocket frames are forwarded byte-for-byte and never
inspected (Noise runs end-to-end through it). A separate *text* control plane carries non-secret
relay metadata. See `docs/CLOUD_INFRA.md` §2–§3 and §2.1 for the token lifecycle.

### Relay DAU

Every admitted `/relay` connection writes one data point to the `nucleic_relay_dau` Analytics
Engine dataset, **indexed by `roomId`**. Because `roomId` is derived from the host's static public
key (`docs/CLOUD_INFRA.md` §2.1), one room ≈ one user/account — so `count(DISTINCT index1)` is a
true daily-active-**user** count, unlike `nucleic_dai` which counts installs. Same-day reconnects
collapse under the `DISTINCT`.

| Field | Slot | |
|-------|------|---|
| `roomId` | `index1` | user/account identity (host static-key hash) |
| `role` | `blob1` | `host` \| `client` |
| `deviceId` | `blob2` | for "distinct devices per user" slices |

```sql
SELECT toStartOfDay(timestamp) AS d, count(DISTINCT index1) AS dau
FROM nucleic_relay_dau
WHERE timestamp > now() - INTERVAL '30' DAY
GROUP BY d
ORDER BY d
```

### Endpoints

| Method & path | Auth | Purpose |
|---|---|---|
| `GET /relay?t=<connToken>` (Upgrade) | connection token | Join a room's WebSocket |
| `POST /v1/relay/token` | `RELAY_ADMIN_SECRET` | Host mints a 90-day membership token for a paired device |
| `POST /v1/relay/connect` | membership token (Bearer) | Trade membership → a ~2-min connection token |
| `POST /v1/relay/revoke` | `RELAY_ADMIN_SECRET` | Revoke a device on unpair (`{deviceId}`) |
| `POST /v1/push/notify` | `RELAY_ADMIN_SECRET` | Out-of-band APNS wake for `{deviceId}` |

The Worker has grown past this table; `src/index.ts` is the authoritative route list. Also live:
`POST /v1/relay/enroll/challenge` + `/v1/relay/enroll` (proof-of-possession — the host proves it
holds the X25519 static key its `roomId` derives from before it may mint tokens), `POST
/v1/relay/roomlog` (the room's structural event trail for the host's mesh-log export), `POST
/v1/host/enroll` and `/v1/push/register` (device push-token registration), and `POST
/v1/push/clear`, `/v1/push/liveActivity`, `/v1/push/liveActivityAdopt`, `/v1/push/reconnect`.

Control-plane frames (text JSON over the room socket):
- phone → relay: `{"t":"register","pushToken":"<hex>","env":"sandbox|production"}`
- host → relay: `{"t":"wake","deviceId":"<id>"}` — pushes only if that device's socket is absent
- relay → all: `{"t":"presence","peers":[{deviceId,role}]}`

### Provision (one-time)

1. **KV:** `wrangler kv namespace create NUCLEIC_RELAY_TOKENS` and `... NUCLEIC_PUSH_TOKENS`; paste the ids into
   `wrangler.jsonc`.
2. **Relay secrets:** `wrangler secret put RELAY_TOKEN_SECRET` (random 32+ bytes), `RELAY_ADMIN_SECRET`.
3. **APNS:** create a `.p8` auth key (Apple Developer → Keys, Push enabled), then
   `wrangler secret put APNS_KEY_P8` (paste the PEM), `APNS_KEY_ID`, `APNS_TEAM_ID` (`L7UDTQ6F5W`),
   `APNS_TOPIC` (`xyz.blakeslee.nucleic-remote` — the app's real bundle id; a mistyped topic is
   silently undeliverable), `APNS_ENV` (`sandbox` for TestFlight/dev, `production` for App Store).
4. Enable **Push Notifications** on the `xyz.blakeslee.nucleic-remote` App ID; ship the iOS app with `aps-environment`.
5. `npm run deploy` (creates the `Room` DO on first deploy).

### Smoke test (after deploy)

```sh
M=$(curl -s -XPOST https://api.nucleic.blakeslee.xyz/v1/relay/token \
      -H "authorization: Bearer $RELAY_ADMIN_SECRET" \
      -d '{"roomId":"r1","deviceId":"host1","role":"host"}' | jq -r .token)
C=$(curl -s -XPOST https://api.nucleic.blakeslee.xyz/v1/relay/connect \
      -H "authorization: Bearer $M" | jq -r .token)
websocat "wss://relay.nucleic.blakeslee.xyz/relay?t=$C"     # then a second client in room r1
```

> APNS delivery must be exercised from the **deployed** Worker — local `wrangler dev` can't do
> HTTP/2 to Apple ([workerd #4841](https://github.com/cloudflare/workerd/issues/4841)).

## Trusted Tester program

The iOS companion ships through TestFlight; rather than hand out the public join link, outside
people **apply** to become trusted testers (form at `website/trusted-tester.html`, plus in-app links
in the macOS Remote settings and iOS Settings). Each application is gated behind the owner's
one-click email approval; on approval the owner hand-invites the applicant into the **internal**
TestFlight group (Apple can't add an outside email to an internal group via API). Source: `src/testers.ts`.

### Endpoints

| Method & path | Auth | Purpose |
|---|---|---|
| `POST /v1/tester/apply` | open (CORS'd to the site; rate-limited; optional Turnstile) | Site form submits an application → stored `pending`, owner emailed |
| `GET /v1/tester/review?id&action&token` | HMAC in the link | Owner clicks Approve/Reject in the email → flips status, renders a page |

- **Storage (KV `NUCLEIC_TESTER_APPS`):** `app:<uuid>` → JSON record; `email:<addr>` dedupe index
  (a rejected applicant may re-apply); `rl:<ip>` coarse rate-limit counter.
- **Review links** are stateless HMAC-SHA256 over `"<id>:<action>"` (`TESTER_APP_SECRET`), so only
  the owner — who receives the email — can act. Approve/Reject is idempotent (safe to re-click).
- **Owner email** uses the `OWNER_EMAIL` `send_email` binding, pinned to `accounts@abkslm.com`, so
  the Worker can only ever mail the owner. We never email applicants (Apple's TestFlight invite is
  the applicant-facing mail once the owner adds them).

### Provision (one-time)

1. **KV:** `wrangler kv namespace create NUCLEIC_TESTER_APPS`; paste the id into `wrangler.jsonc`.
2. **Secret:** `wrangler secret put TESTER_APP_SECRET` (random 32+ bytes).
3. **Email:** enable **Email Routing** on the `blakeslee.xyz` zone and **verify `accounts@abkslm.com`**
   as a destination address (one confirmation-link click) so the `send_email` binding can reach it.
   Optionally `wrangler secret put TESTER_FROM_ADDRESS` (defaults to `nucleic-testers@nucleic.blakeslee.xyz`).
4. **(Optional) Turnstile:** create a widget, add the site key to `website/trusted-tester.html`, and
   `wrangler secret put TURNSTILE_SECRET`. Without it the form still works (rate-limit + honeypot only).
5. `npm run deploy`.

### Smoke test

```sh
curl -i -XPOST https://api.nucleic.blakeslee.xyz/v1/tester/apply \
  -H 'content-type: application/json' \
  -d '{"firstName":"Ada","lastName":"Lovelace","email":"ada@example.com","jobTitle":"Engineer","employer":"AE Ltd","experienceYears":"12","techBackground":"Swift, TS","agentExperience":"Claude Code daily","applePlatform":"iOS 8y","testDevices":"iPhone 15 / iOS 18.1","motivation":"sharp repro bug reports"}'
# → 200 {"ok":true}; the owner receives an email with Approve/Reject links.
```
