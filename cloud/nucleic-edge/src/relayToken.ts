// Relay admission tokens (docs/CLOUD_INFRA.md §2.1).
//
// A token authorizes *routing* — occupying a room — never content (every frame is Noise-E2EE
// and the relay only sees ciphertext). Two tiers keep a leaked token's blast radius small:
//
//   • membership ("m") — long-lived; "this device belongs to room R with role X". Minted by the
//     host (admin endpoint) at pairing.
//   • connection ("c") — short-lived, single-use-ish; traded from a membership token right before
//     opening a WebSocket. This is what the /relay upgrade requires.
//
// Both are stateless HMAC-signed (`payload.signature`, base64url) so the Worker verifies them
// with no KV read on the hot path; revocation is a small KV denylist checked alongside.

export type TokenType = "m" | "c";
export type MembershipPurpose = "pair";

export interface TokenClaims {
  roomId: string;
  deviceId: string;
  role: "host" | "client";
  typ: TokenType;
  /** Present on short-lived pairing admission. Absent on legacy and ordinary memberships. */
  purpose?: MembershipPurpose;
  iat: number;
  exp: number;
}

const enc = new TextEncoder();
const dec = new TextDecoder();

function b64url(bytes: Uint8Array): string {
  let s = "";
  for (const b of bytes) s += String.fromCharCode(b);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

function b64urlDecode(s: string): Uint8Array {
  s = s.replace(/-/g, "+").replace(/_/g, "/");
  const pad = s.length % 4 ? 4 - (s.length % 4) : 0;
  const bin = atob(s + "=".repeat(pad));
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

function hmacKey(secret: string): Promise<CryptoKey> {
  return crypto.subtle.importKey("raw", enc.encode(secret), { name: "HMAC", hash: "SHA-256" }, false, [
    "sign",
    "verify",
  ]);
}

export async function signToken(secret: string, claims: TokenClaims): Promise<string> {
  const payload = b64url(enc.encode(JSON.stringify(claims)));
  const sig = await crypto.subtle.sign("HMAC", await hmacKey(secret), enc.encode(payload));
  return `${payload}.${b64url(new Uint8Array(sig))}`;
}

export type VerifyResult = { ok: true; claims: TokenClaims } | { ok: false; error: string };

export async function verifyToken(secret: string, token: string, now = Date.now()): Promise<VerifyResult> {
  const dot = token.indexOf(".");
  if (dot <= 0) return { ok: false, error: "malformed" };
  const payload = token.slice(0, dot);
  const sig = token.slice(dot + 1);

  let valid = false;
  try {
    valid = await crypto.subtle.verify("HMAC", await hmacKey(secret), b64urlDecode(sig), enc.encode(payload));
  } catch {
    return { ok: false, error: "badsig" };
  }
  if (!valid) return { ok: false, error: "badsig" };

  let claims: TokenClaims;
  try {
    claims = JSON.parse(dec.decode(b64urlDecode(payload)));
  } catch {
    return { ok: false, error: "badpayload" };
  }
  if (typeof claims.exp !== "number" || claims.exp * 1000 < now) return { ok: false, error: "expired" };
  return { ok: true, claims };
}

export function mintClaims(opts: {
  roomId: string;
  deviceId: string;
  role: "host" | "client";
  typ: TokenType;
  purpose?: MembershipPurpose;
  ttlSeconds: number;
  now?: number;
}): TokenClaims {
  const iat = Math.floor((opts.now ?? Date.now()) / 1000);
  const claims: TokenClaims = {
    roomId: opts.roomId,
    deviceId: opts.deviceId,
    role: opts.role,
    typ: opts.typ,
    iat,
    exp: iat + opts.ttlSeconds,
  };
  if (opts.purpose) claims.purpose = opts.purpose;
  return claims;
}

/** Membership tokens live ~90 days; connection tokens ~5 minutes. The connection token is
 * routing-only (E2EE content, revocable per-device via the KV denylist), and clients cache and
 * reuse it across reconnects — a 5-minute window lets the fast path back from an iOS lock/unlock
 * reuse the same token instead of re-minting, without meaningfully widening a leaked token's
 * blast radius. */
export const MEMBERSHIP_TTL = 90 * 24 * 60 * 60;
export const PAIRING_MEMBERSHIP_TTL = 10 * 60;
export const CONNECTION_TTL = 300;

export function membershipTTL(purpose?: MembershipPurpose): number {
  return purpose === "pair" ? PAIRING_MEMBERSHIP_TTL : MEMBERSHIP_TTL;
}

export function roomRevocationKey(roomId: string, deviceId: string): string {
  return `revoked:${roomId}:${deviceId}`;
}

export function legacyRevocationKey(deviceId: string): string {
  return `revoked:${deviceId}`;
}

// A room-scoped revocation is a cutoff, not a flag: tokens issued at or before the cutoff second
// are refused, later ones are not. That is what lets a device the host removed and then paired
// again use the relay with its fresh membership while every token minted before the removal
// stays dead. Without it the deviceId (stable across re-pairs on a phone) stayed refused for the
// whole 90-day KV TTL: the phone worked on LAN and showed "No devices reachable" off it.
const REVOCATION_CUTOFF_PREFIX = "before:";

/** The KV value for a room-scoped revocation refusing tokens issued at or before `cutoffSeconds`. */
export function revocationValue(cutoffSeconds: number): string {
  return `${REVOCATION_CUTOFF_PREFIX}${Math.floor(cutoffSeconds)}`;
}

/** The cutoff a stored revocation value names: nil when absent, +Infinity for the bare "1" that
 * revocations wrote before cutoffs existed (it refuses every token, as it always did). */
export function revocationCutoff(value: string | null): number | null {
  if (value === null) return null;
  if (value.startsWith(REVOCATION_CUTOFF_PREFIX)) {
    const seconds = Number(value.slice(REVOCATION_CUTOFF_PREFIX.length));
    if (Number.isFinite(seconds)) return seconds;
  }
  return Number.POSITIVE_INFINITY;
}

/** Check the owner-scoped denylist and the pre-scoping operator-global denylist. `issuedAt` is the
 * presented token's `iat`: a room-scoped revocation refuses only tokens issued at or before its
 * cutoff. Without it (a caller that cannot see the token) any room-scoped revocation refuses. The
 * operator-global key refuses every token for the deviceId, whatever its age. */
export async function isRelayDeviceRevoked(
  kv: KVNamespace,
  roomId: string,
  deviceId: string,
  issuedAt?: number,
): Promise<boolean> {
  const [scoped, legacy] = await Promise.all([
    kv.get(roomRevocationKey(roomId, deviceId)),
    kv.get(legacyRevocationKey(deviceId)),
  ]);
  if (legacy !== null) return true;
  const cutoff = revocationCutoff(scoped);
  if (cutoff === null) return false;
  return issuedAt === undefined || !Number.isFinite(issuedAt) || issuedAt <= cutoff;
}

/** The host just minted an ordinary membership for `deviceId` in its own room, which it only does
 * for a device that authenticated against its pinned key: it trusts the device again. Move any
 * room-scoped cutoff to just before the new token so the token (and later ones) are admitted;
 * tokens issued before the revocation stay refused. A cutoff already earlier than the token is
 * left alone. The operator-global key is never touched. Best-effort: a KV failure leaves the
 * device refused, as before, and must not fail the mint. */
export async function readmitRelayDevice(
  kv: KVNamespace,
  roomId: string,
  deviceId: string,
  issuedAt: number,
): Promise<void> {
  try {
    const key = roomRevocationKey(roomId, deviceId);
    const cutoff = revocationCutoff(await kv.get(key));
    if (cutoff === null || cutoff < issuedAt) return;
    await kv.put(key, revocationValue(issuedAt - 1), { expirationTtl: MEMBERSHIP_TTL });
  } catch {
    /* best-effort */
  }
}
