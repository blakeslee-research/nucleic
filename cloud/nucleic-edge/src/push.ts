// Out-of-band push routes (Phase C). The in-band path stores tokens when a phone connects
// over the relay WebSocket (Room control frame); `registerPushToken` covers LAN-only
// pairings — the host uploads the token it received in the sync Hello, so it can wake a
// phone that has never used the relay transport. Auth (the admin bearer) is checked by the
// caller in index.ts; these handlers own validation + storage semantics and are unit-tested
// directly (test/push.test.ts).

/** Push-token TTL: refreshed on every host upload (the phone re-sends its token in each
 * sync Hello), so a live pairing never lapses; an abandoned one ages out. */
export const PUSH_TOKEN_TTL = 60 * 60 * 24 * 90; // 90 days

export interface PushRegisterBody {
  deviceId?: string;
  token?: string;
  env?: string;
}

/** Store a phone's APNS token under its device id (sandbox unless stamped production). */
export async function registerPushToken(kv: KVNamespace, body: PushRegisterBody | null): Promise<Response> {
  if (!body?.deviceId || !body.token) return new Response("deviceId and token required", { status: 422 });
  const apsEnv = body.env === "production" ? "production" : "sandbox";
  await kv.put(body.deviceId, JSON.stringify({ token: body.token, env: apsEnv }), {
    expirationTtl: PUSH_TOKEN_TTL,
  });
  return new Response(JSON.stringify({ registered: body.deviceId }), {
    status: 200,
    headers: { "content-type": "application/json" },
  });
}
