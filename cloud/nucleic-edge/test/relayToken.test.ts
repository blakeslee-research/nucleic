// node --experimental-strip-types --test
import { test } from "node:test";
import assert from "node:assert/strict";
import {
  MEMBERSHIP_TTL,
  PAIRING_MEMBERSHIP_TTL,
  isRelayDeviceRevoked,
  membershipTTL,
  mintClaims,
  roomRevocationKey,
  signToken,
  verifyToken,
} from "../src/relayToken.ts";

const SECRET = "test-secret-please-change";
const T0 = 1_767_322_245_000; // fixed "now" in ms

function conn(now = T0) {
  return mintClaims({ roomId: "room1", deviceId: "dev1", role: "client", typ: "c", ttlSeconds: 120, now });
}

test("sign + verify round-trips valid claims", async () => {
  const token = await signToken(SECRET, conn());
  const v = await verifyToken(SECRET, token, T0);
  assert.equal(v.ok, true);
  if (v.ok) {
    assert.equal(v.claims.roomId, "room1");
    assert.equal(v.claims.typ, "c");
    assert.equal(v.claims.role, "client");
  }
});

test("rejects a tampered payload (role escalation)", async () => {
  const claims = conn();
  const token = await signToken(SECRET, claims);
  const sig = token.split(".")[1];
  const forged = Buffer.from(JSON.stringify({ ...claims, role: "host" })).toString("base64url") + "." + sig;
  const v = await verifyToken(SECRET, forged, T0);
  assert.equal(v.ok, false);
});

test("rejects a wrong secret", async () => {
  const token = await signToken(SECRET, conn());
  const v = await verifyToken("other-secret", token, T0);
  assert.equal(v.ok, false);
});

test("rejects an expired token", async () => {
  const token = await signToken(SECRET, conn());
  const v = await verifyToken(SECRET, token, T0 + 121_000);
  assert.equal(v.ok, false);
  if (!v.ok) assert.equal(v.error, "expired");
});

test("rejects a malformed token", async () => {
  assert.equal((await verifyToken(SECRET, "garbage", T0)).ok, false);
  assert.equal((await verifyToken(SECRET, ".", T0)).ok, false);
});

test("mintClaims sets ttl from iat", () => {
  const m = mintClaims({ roomId: "r", deviceId: "d", role: "host", typ: "m", ttlSeconds: 100, now: 0 });
  assert.equal(m.exp - m.iat, 100);
  assert.equal(m.typ, "m");
  assert.equal(m.role, "host");
});

test("pairing-purpose membership claims are explicit and expire after ten minutes", async () => {
  const pair = mintClaims({
    roomId: "r",
    deviceId: "joining-device",
    role: "client",
    typ: "m",
    purpose: "pair",
    ttlSeconds: membershipTTL("pair"),
    now: T0,
  });
  assert.equal(pair.purpose, "pair");
  assert.equal(pair.exp - pair.iat, PAIRING_MEMBERSHIP_TTL);
  assert.equal((await verifyToken(SECRET, await signToken(SECRET, pair), T0)).ok, true);

  const ordinary = mintClaims({
    roomId: "r",
    deviceId: "paired-device",
    role: "client",
    typ: "m",
    ttlSeconds: membershipTTL(),
    now: T0,
  });
  assert.equal(ordinary.purpose, undefined);
  assert.equal(ordinary.exp - ordinary.iat, MEMBERSHIP_TTL);
});

test("revocation checks room-scoped and legacy global keys", async () => {
  const values = new Map<string, string>();
  const kv = {
    get: async (key: string) => values.get(key) ?? null,
  } as unknown as KVNamespace;

  assert.equal(await isRelayDeviceRevoked(kv, "room-a", "phone"), false);
  values.set(roomRevocationKey("room-a", "phone"), "1");
  assert.equal(await isRelayDeviceRevoked(kv, "room-a", "phone"), true);
  assert.equal(await isRelayDeviceRevoked(kv, "room-b", "phone"), false);

  values.clear();
  values.set("revoked:phone", "1");
  assert.equal(await isRelayDeviceRevoked(kv, "room-a", "phone"), true);
  assert.equal(await isRelayDeviceRevoked(kv, "room-b", "phone"), true);
});
