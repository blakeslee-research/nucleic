# nucleic-edge

Cloudflare Worker for Nucleic's cloud edge. See `docs/CLOUD_INFRA.md` for the full design.

- **Phase A (now):** `POST /v1/heartbeat` — anonymous DAU heartbeat → Workers Analytics Engine
  (`nucleic_dau`). `GET /health` for a liveness check.
- **Phase B/C (later):** WebSocket relay (Durable Object `Room`) + APNS approval push. Bindings
  for those are stubbed as comments in `wrangler.jsonc`.

## Develop

```sh
npm install
npm run typecheck      # tsc --noEmit
npm test               # vitest — unit tests for the payload validator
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

1. Ensure the **`blakeslee.xyz` zone** is on this account (the `routes` custom domain needs it).
2. Deploy: `npm run deploy` — provisions `api.nucleic.blakeslee.xyz` + cert and creates the
   `nucleic_dau` dataset on first write.
3. Query DAU (AE SQL API), e.g. last 30 days split by platform:

   ```sql
   SELECT toStartOfDay(timestamp) AS d, blob1 AS platform, count(DISTINCT index1) AS dau
   FROM nucleic_dau
   WHERE timestamp > now() - INTERVAL '30' DAY
   GROUP BY d, platform
   ORDER BY d
   ```

## Blob/index layout (keep in sync with the client + the SQL above)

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
