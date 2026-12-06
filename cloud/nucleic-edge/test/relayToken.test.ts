// node --experimental-strip-types --test
import { test } from "node:test";
import assert from "node:assert/strict";
import {
  MEMBERSHIP_TTL,
  PAIRING_MEMBERSHIP_TTL,
  isRelayDeviceRevoked,
  membershipTTL,
  mintClaims,
  readmitRelayDevice,
  revocationCutoff,
  revocationValue,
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

function memoryKV() {
  const values = new Map<string, string>();
  const puts: Array<{ key: string; value: string; ttl?: number }> = [];
  const kv = {
    get: async (key: string) => values.get(key) ?? null,
    put: async (key: string, value: string, opts?: { expirationTtl?: number }) => {
      values.set(key, value);
      puts.push({ key, value, ttl: opts?.expirationTtl });
    },
  } as unknown as KVNamespace;
  return { kv, values, puts };
}

test("a revocation value round-trips its cutoff; the pre-cutoff marker refuses everything", () => {
  assert.equal(revocationCutoff(null), null);
  assert.equal(revocationCutoff(revocationValue(1_767_322_245.9)), 1_767_322_245);
  assert.equal(revocationCutoff("1"), Number.POSITIVE_INFINITY);
  assert.equal(revocationCutoff("before:garbage"), Number.POSITIVE_INFINITY);
});

test("a room-scoped cutoff refuses tokens issued at or before it and admits later ones", async () => {
  const { kv, values } = memoryKV();
  values.set(roomRevocationKey("room-a", "phone"), revocationValue(1000));
  assert.equal(await isRelayDeviceRevoked(kv, "room-a", "phone", 999), true);
  assert.equal(await isRelayDeviceRevoked(kv, "room-a", "phone", 1000), true);
  assert.equal(await isRelayDeviceRevoked(kv, "room-a", "phone", 1001), false);
  // A caller that cannot see the token stays conservative.
  assert.equal(await isRelayDeviceRevoked(kv, "room-a", "phone"), true);
  assert.equal(await isRelayDeviceRevoked(kv, "room-a", "phone", Number.NaN), true);
});

test("the legacy bare marker and the operator-global key refuse tokens of any age", async () => {
  const { kv, values } = memoryKV();
  values.set(roomRevocationKey("room-a", "phone"), "1");
  assert.equal(await isRelayDeviceRevoked(kv, "room-a", "phone", 9_999_999_999), true);
  values.clear();
  values.set("revoked:phone", revocationValue(1000));
  assert.equal(await isRelayDeviceRevoked(kv, "room-a", "phone", 9_999_999_999), true);
});

// The field failure (2026-12-05): a phone removed and re-paired 11 s later kept its deviceId, so the
// bare revocation refused every fresh membership for 90 days — LAN worked, the relay never did.
test("re-pair after revoke: the host's fresh membership is admitted, pre-revocation tokens are not", async () => {
  const { kv, values, puts } = memoryKV();
  const before = mintClaims({ roomId: "room-a", deviceId: "phone", role: "client", typ: "m", ttlSeconds: MEMBERSHIP_TTL, now: T0 });
  // Unpaired at T0 + 60 s, written the way a host revoke now writes it.
  values.set(roomRevocationKey("room-a", "phone"), revocationValue((T0 + 60_000) / 1000));
  // Re-paired 11 s later: the host mints an ordinary membership, which re-admits.
  const fresh = mintClaims({ roomId: "room-a", deviceId: "phone", role: "client", typ: "m", ttlSeconds: MEMBERSHIP_TTL, now: T0 + 71_000 });
  await readmitRelayDevice(kv, "room-a", "phone", fresh.iat);

  assert.equal(await isRelayDeviceRevoked(kv, "room-a", "phone", fresh.iat), false);
  assert.equal(await isRelayDeviceRevoked(kv, "room-a", "phone", before.iat), true);
  // A cutoff already earlier than the fresh token needs no rewrite.
  assert.equal(puts.length, 0);
  // A connection token traded from the fresh membership is later still, so it passes too.
  const connection = mintClaims({ roomId: "room-a", deviceId: "phone", role: "client", typ: "c", ttlSeconds: 300, now: T0 + 72_000 });
  assert.equal(await isRelayDeviceRevoked(kv, "room-a", "phone", connection.iat), false);
});

test("re-admission converts a legacy bare revocation into a cutoff before the fresh token", async () => {
  const { kv, values, puts } = memoryKV();
  values.set(roomRevocationKey("room-a", "phone"), "1");
  await readmitRelayDevice(kv, "room-a", "phone", 5000);
  assert.equal(values.get(roomRevocationKey("room-a", "phone")), revocationValue(4999));
  // Kept for the membership lifetime, so tokens minted before the revocation stay refused until
  // every one of them has expired.
  assert.equal(puts.at(-1)?.ttl, MEMBERSHIP_TTL);
  assert.equal(await isRelayDeviceRevoked(kv, "room-a", "phone", 5000), false);
  assert.equal(await isRelayDeviceRevoked(kv, "room-a", "phone", 4999), true);
});

test("re-admission writes nothing without a revocation, or when the cutoff is already earlier", async () => {
  const { kv, values, puts } = memoryKV();
  await readmitRelayDevice(kv, "room-a", "phone", 5000);
  assert.equal(puts.length, 0);
  values.set(roomRevocationKey("room-a", "phone"), revocationValue(100));
  await readmitRelayDevice(kv, "room-a", "phone", 5000);
  assert.equal(puts.length, 0);
  assert.equal(values.get(roomRevocationKey("room-a", "phone")), revocationValue(100));
});

test("re-admission never touches the operator-global key and survives a KV failure", async () => {
  const { kv, values } = memoryKV();
  values.set("revoked:phone", "1");
  await readmitRelayDevice(kv, "room-a", "phone", 5000);
  assert.equal(values.get("revoked:phone"), "1");
  assert.equal(await isRelayDeviceRevoked(kv, "room-a", "phone", 5000), true);

  const failing = {
    get: async () => { throw new Error("kv down"); },
    put: async () => { throw new Error("kv down"); },
  } as unknown as KVNamespace;
  await readmitRelayDevice(failing, "room-a", "phone", 5000); // must not throw
});
