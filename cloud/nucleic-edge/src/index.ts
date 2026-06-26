// Nucleic edge Worker.
//
// Phase A: DAU heartbeat → Workers Analytics Engine.
// Phase B/C (later): WebSocket relay (Durable Object `Room`) + APNS approval push.
// Each route stays small so the relay/APNS handlers slot in beside this one.

import { parseHeartbeat, type Heartbeat } from "./heartbeat";

export interface Env {
  DAU: AnalyticsEngineDataset;
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url);

    if (request.method === "GET" && url.pathname === "/health") {
      return new Response("ok\n", { status: 200 });
    }

    if (url.pathname === "/v1/heartbeat") {
      if (request.method !== "POST") {
        return new Response("method not allowed", { status: 405, headers: { allow: "POST" } });
      }
      return handleHeartbeat(request, env);
    }

    return new Response("not found", { status: 404 });
  },
} satisfies ExportedHandler<Env>;

async function handleHeartbeat(request: Request, env: Env): Promise<Response> {
  let body: unknown;
  try {
    body = await request.json();
  } catch {
    return new Response("bad json", { status: 400 });
  }

  const parsed = parseHeartbeat(body);
  if (!parsed.ok) return new Response(`bad field: ${parsed.error}`, { status: 422 });

  // Deliberately NOT reading request.headers CF-Connecting-IP / cf.* — the heartbeat
  // is anonymous and we keep no network identifier. AE captures no IP on its own.
  writeHeartbeat(env, parsed.value);

  // Fire-and-forget: the client doesn't need anything back.
  return new Response(null, { status: 204 });
}

/** One AE data point per heartbeat. installId is the index → accurate count(DISTINCT). */
function writeHeartbeat(env: Env, hb: Heartbeat): void {
  env.DAU.writeDataPoint({
    indexes: [hb.installId],
    blobs: [hb.platform, hb.osVersion, hb.channel, hb.appVersion, hb.build, hb.arch, hb.locale],
    doubles: [1],
  });
}
