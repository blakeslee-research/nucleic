import type { Env } from "./env";
import { authedHostRoom } from "./relayEnroll.ts";
import { isRelayDeviceRevoked, verifyToken, type TokenClaims } from "./relayToken.ts";

export const RENDEZVOUS_RECORD_TTL_MILLISECONDS = 120_000;
export const RENDEZVOUS_CLOCK_SKEW_MILLISECONDS = 30_000;
export const MAX_RENDEZVOUS_BODY_BYTES = 8 * 1024;

const HOST_ID_RE = /^[0-9a-f]{64}$/;
const BASE64URL_RE = /^[A-Za-z0-9_-]+$/;
const ENVELOPE_KEYS = [
  "expiresAtMilliseconds",
  "generationID",
  "hostID",
  "record",
  "sequence",
  "signature",
] as const;

export interface RendezvousEnvelope {
  record: string;
  signature: string;
  hostID: string;
  generationID: number;
  sequence: number;
  expiresAtMilliseconds: number;
}

export function isRendezvousHostID(value: string): boolean {
  return HOST_ID_RE.test(value);
}

type EnvelopeResult =
  | { ok: true; envelope: RendezvousEnvelope }
  | { ok: false; error: string };

/** Read and validate the public envelope without inspecting its E2EE record or signature. */
export async function validateRendezvousEnvelope(
  request: Request,
  urlHostID: string,
  authenticatedRoomID: string,
  now = Date.now(),
): Promise<EnvelopeResult> {
  const bytes = await readBodyAtMost(request, MAX_RENDEZVOUS_BODY_BYTES);
  if (!bytes) return { ok: false, error: "body exceeds 8 KiB" };

  let value: unknown;
  try {
    value = JSON.parse(new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(bytes));
  } catch {
    return { ok: false, error: "invalid json" };
  }
  if (!isObject(value)) return { ok: false, error: "envelope must be an object" };
  const keys = Object.keys(value).sort();
  if (keys.length !== ENVELOPE_KEYS.length || ENVELOPE_KEYS.some((key, i) => keys[i] !== key)) {
    return { ok: false, error: "invalid envelope fields" };
  }

  const envelope = value as unknown as RendezvousEnvelope;
  if (!validBase64url(envelope.record) || decodedBase64urlLength(envelope.record) === 0) {
    return { ok: false, error: "record must be non-empty base64url" };
  }
  if (!validBase64url(envelope.signature) || decodedBase64urlLength(envelope.signature) !== 64) {
    return { ok: false, error: "signature must be a 64-byte base64url value" };
  }
  if (!isRendezvousHostID(envelope.hostID)) {
    return { ok: false, error: "hostID must be 64 lowercase hex characters" };
  }
  if (envelope.hostID !== urlHostID || envelope.hostID !== authenticatedRoomID) {
    return { ok: false, error: "hostID does not match the authorized room" };
  }
  if (!isNonnegativeSafeInteger(envelope.generationID)) {
    return { ok: false, error: "generationID must be a non-negative safe integer" };
  }
  if (!isNonnegativeSafeInteger(envelope.sequence)) {
    return { ok: false, error: "sequence must be a non-negative safe integer" };
  }
  if (!Number.isSafeInteger(envelope.expiresAtMilliseconds)) {
    return { ok: false, error: "expiresAtMilliseconds must be a safe integer" };
  }
  const latestAllowed = now + RENDEZVOUS_RECORD_TTL_MILLISECONDS + RENDEZVOUS_CLOCK_SKEW_MILLISECONDS;
  if (envelope.expiresAtMilliseconds > latestAllowed) {
    return { ok: false, error: "expiresAtMilliseconds exceeds the rendezvous TTL" };
  }
  return { ok: true, envelope };
}

type HostAuthorization =
  | { ok: true; roomId: string }
  | { ok: false; status: 401 | 403 };

export async function authorizeRendezvousHost(
  kv: KVNamespace,
  credential: string | null,
  hostID: string,
): Promise<HostAuthorization> {
  const host = await authedHostRoom(kv, credential);
  if (!host) return { ok: false, status: 401 };
  if (host.roomId !== hostID) return { ok: false, status: 403 };
  return { ok: true, roomId: host.roomId };
}

type MemberAuthorization =
  | { ok: true; claims: TokenClaims }
  | { ok: false; status: 401 | 403 | 404 };

export async function authorizeRendezvousMember(
  kv: KVNamespace,
  secret: string,
  token: string | null,
  hostID: string,
): Promise<MemberAuthorization> {
  const verified = token ? await verifyToken(secret, token) : null;
  if (!verified || !verified.ok || verified.claims.typ !== "m") {
    return { ok: false, status: 401 };
  }
  // Deliberately collapse a valid membership for another room to the same result as no record.
  if (verified.claims.roomId !== hostID) return { ok: false, status: 404 };
  if (await isRelayDeviceRevoked(kv, hostID, verified.claims.deviceId, verified.claims.iat)) {
    return { ok: false, status: 403 };
  }
  return { ok: true, claims: verified.claims };
}

/** The public Worker route handler; the Room DO remains an internal storage primitive. */
export async function handleRendezvous(
  request: Request,
  env: Env,
  hostID: string,
): Promise<Response> {
  if (!isRendezvousHostID(hostID)) {
    return new Response("hostID must be 64 lowercase hex characters", { status: 400 });
  }
  if (request.method === "GET") return readRendezvous(request, env, hostID);
  if (request.method === "PUT" || request.method === "DELETE") {
    return writeRendezvous(request, env, hostID);
  }
  return new Response("method not allowed", {
    status: 405,
    headers: { allow: "GET, PUT, DELETE" },
  });
}

async function writeRendezvous(request: Request, env: Env, hostID: string): Promise<Response> {
  const authorized = await authorizeRendezvousHost(env.NUCLEIC_RELAY_TOKENS, bearer(request), hostID);
  if (!authorized.ok) {
    return new Response(authorized.status === 401 ? "unauthorized" : "wrong room", {
      status: authorized.status,
    });
  }

  const stub = env.ROOMS.get(env.ROOMS.idFromName(hostID));
  if (request.method === "DELETE") {
    const response = await stub.fetch(new Request("https://room/rendezvous", { method: "DELETE" }));
    return response.status >= 200 && response.status < 300
      ? new Response(null, { status: 204 })
      : response;
  }

  const parsed = await validateRendezvousEnvelope(request, hostID, authorized.roomId);
  if (!parsed.ok) return new Response(parsed.error, { status: 400 });
  return stub.fetch(new Request("https://room/rendezvous", {
    method: "PUT",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(parsed.envelope),
  }));
}

async function readRendezvous(request: Request, env: Env, hostID: string): Promise<Response> {
  if (!env.RELAY_TOKEN_SECRET) return new Response("relay not configured", { status: 503 });
  const authorized = await authorizeRendezvousMember(
    env.NUCLEIC_RELAY_TOKENS,
    env.RELAY_TOKEN_SECRET,
    bearer(request),
    hostID,
  );
  if (!authorized.ok) {
    const text = authorized.status === 404 ? "not found" : authorized.status === 403 ? "revoked" : "unauthorized";
    return new Response(text, { status: authorized.status });
  }

  const stub = env.ROOMS.get(env.ROOMS.idFromName(hostID));
  const response = await stub.fetch(new Request("https://room/rendezvous", { method: "GET" }));
  if (response.status !== 200) return response;
  const headers = new Headers(response.headers);
  headers.set("cache-control", "private, no-store");
  return new Response(response.body, { status: 200, headers });
}

async function readBodyAtMost(request: Request, maximum: number): Promise<Uint8Array | null> {
  const declared = request.headers.get("content-length");
  if (declared !== null && Number(declared) > maximum) return null;
  if (!request.body) return new Uint8Array();

  const reader = request.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    total += value.byteLength;
    if (total > maximum) {
      await reader.cancel();
      return null;
    }
    chunks.push(value);
  }
  const joined = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    joined.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return joined;
}

function validBase64url(value: unknown): value is string {
  return typeof value === "string" && BASE64URL_RE.test(value) && value.length % 4 !== 1;
}

function decodedBase64urlLength(value: string): number {
  return Math.floor(value.length * 3 / 4);
}

function isNonnegativeSafeInteger(value: unknown): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 0;
}

function isObject(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function bearer(request: Request): string | null {
  const header = request.headers.get("authorization");
  const match = header && /^Bearer\s+(.+)$/i.exec(header);
  return match ? match[1] : null;
}
