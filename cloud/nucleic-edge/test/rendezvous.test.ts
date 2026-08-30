// node --experimental-strip-types --test
import { test } from "node:test";
import assert from "node:assert/strict";
import { handleRendezvous, type RendezvousEnvelope } from "../src/rendezvous.ts";
import { sha256Hex } from "../src/relayEnroll.ts";
import { mintClaims, roomRevocationKey, signToken } from "../src/relayToken.ts";
import { Room } from "../src/room.ts";

const SECRET = "rendezvous-test-signing-secret";
const HOST_ID = "a".repeat(64);
const OTHER_HOST_ID = "b".repeat(64);
const HOST_CREDENTIAL = "owner.host-secret";

class FakeRoomState {
  id: { toString(): string };
  readonly roomID: string;
  storage = {
    map: new Map<string, unknown>(),
    alarmAt: null as number | null,
    async get(key: string): Promise<unknown> {
      return this.map.get(key);
    },
    async put(key: string, value: unknown): Promise<void> {
      this.map.set(key, value);
    },
    async delete(key: string): Promise<boolean> {
      return this.map.delete(key);
    },
    async setAlarm(when: number): Promise<void> {
      this.alarmAt = when;
    },
    async deleteAlarm(): Promise<void> {
      this.alarmAt = null;
    },
  };

  constructor(roomID: string) {
    this.roomID = roomID;
    this.id = { toString: () => roomID };
  }

  getWebSockets(): never[] {
    return [];
  }

  acceptWebSocket(): void {
    /* rendezvous tests never upgrade */
  }
}

async function harness() {
  const kvValues = new Map<string, string>();
  const kvPuts: Array<{ key: string; expirationTtl?: number }> = [];
  const kv = {
    get: async (key: string) => kvValues.get(key) ?? null,
    put: async (key: string, value: string, options?: { expirationTtl?: number }) => {
      kvValues.set(key, value);
      kvPuts.push({ key, expirationTtl: options?.expirationTtl });
    },
    delete: async (key: string) => {
      kvValues.delete(key);
    },
  } as unknown as KVNamespace;

  const roomStates = new Map<string, FakeRoomState>();
  const roomObjects = new Map<string, Room>();
  let env: Record<string, unknown>;
  const rooms = {
    idFromName: (name: string) => name,
    get: (id: string) => {
      let state = roomStates.get(id);
      if (!state) {
        state = new FakeRoomState(id);
        roomStates.set(id, state);
      }
      let object = roomObjects.get(id);
      if (!object) {
        object = new Room(state as unknown as DurableObjectState, env as never);
        roomObjects.set(id, object);
      }
      return { fetch: (request: Request) => object.fetch(request) };
    },
  };
  env = {
    NUCLEIC_RELAY_TOKENS: kv,
    RELAY_TOKEN_SECRET: SECRET,
    ROOMS: rooms,
  };

  kvValues.set("hostauth:owner", await sha256Hex(new TextEncoder().encode("host-secret")));
  kvValues.set("hostroom:owner", HOST_ID);

  return {
    env: env as never,
    kvValues,
    kvPuts,
    room(roomID = HOST_ID): Room {
      rooms.get(roomID);
      return roomObjects.get(roomID)!;
    },
    state(roomID = HOST_ID): FakeRoomState {
      rooms.get(roomID);
      return roomStates.get(roomID)!;
    },
  };
}

function envelope(
  generationID = 1,
  sequence = 1,
  expiresAtMilliseconds = Date.now() + 120_000,
): RendezvousEnvelope {
  return {
    record: Buffer.from(JSON.stringify({ endpoints: ["192.0.2.5:443"] })).toString("base64url"),
    signature: Buffer.alloc(64, 7).toString("base64url"),
    hostID: HOST_ID,
    generationID,
    sequence,
    expiresAtMilliseconds,
  };
}

async function membership(roomId: string, deviceId = "phone-1"): Promise<string> {
  return signToken(SECRET, mintClaims({
    roomId,
    deviceId,
    role: "client",
    typ: "m",
    ttlSeconds: 600,
  }));
}

function routedRequest(method: string, auth?: string, body?: string): Request {
  const headers = new Headers();
  if (auth) headers.set("authorization", `Bearer ${auth}`);
  if (body !== undefined) headers.set("content-type", "application/json");
  return new Request(`https://relay/v1/relay/rendezvous/${HOST_ID}`, {
    method,
    headers,
    body,
  });
}

async function publish(env: never, value: RendezvousEnvelope): Promise<Response> {
  return handleRendezvous(routedRequest("PUT", HOST_CREDENTIAL, JSON.stringify(value)), env, HOST_ID);
}

test("host publishes and a same-room member fetches with private no-store", async () => {
  const h = await harness();
  const value = envelope();
  assert.equal((await publish(h.env, value)).status, 204);

  const response = await handleRendezvous(
    routedRequest("GET", await membership(HOST_ID)),
    h.env,
    HOST_ID,
  );
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("cache-control"), "private, no-store");
  assert.deepEqual(await response.json(), value);
});

test("cross-room memberships get the same 404 as an absent record", async () => {
  const h = await harness();
  assert.equal((await publish(h.env, envelope())).status, 204);
  const crossRoom = await handleRendezvous(
    routedRequest("GET", await membership(OTHER_HOST_ID)),
    h.env,
    HOST_ID,
  );
  assert.equal(crossRoom.status, 404);
  assert.equal(await crossRoom.text(), "not found");

  const absentHarness = await harness();
  const absent = await handleRendezvous(
    routedRequest("GET", await membership(HOST_ID)),
    absentHarness.env,
    HOST_ID,
  );
  assert.equal(absent.status, 404);
  assert.equal(await absent.text(), "not found");
});

test("rendezvous rejects absent or wrong authorization", async () => {
  const h = await harness();
  assert.equal((await handleRendezvous(routedRequest("GET"), h.env, HOST_ID)).status, 401);
  assert.equal((await handleRendezvous(routedRequest("GET", "not-a-token"), h.env, HOST_ID)).status, 401);
  assert.equal((await handleRendezvous(
    routedRequest("PUT", undefined, JSON.stringify(envelope())), h.env, HOST_ID)).status, 401);
  assert.equal((await handleRendezvous(
    routedRequest("DELETE", "owner.wrong-secret"), h.env, HOST_ID)).status, 401);
});

test("expired rendezvous returns 404 and is lazily deleted", async () => {
  const h = await harness();
  assert.equal((await publish(h.env, envelope(1, 1, Date.now() - 1))).status, 204);
  assert.equal(h.state().storage.map.has("rendezvous:v1"), true);

  const response = await handleRendezvous(
    routedRequest("GET", await membership(HOST_ID)), h.env, HOST_ID);
  assert.equal(response.status, 404);
  assert.equal(h.state().storage.map.has("rendezvous:v1"), false);
  assert.equal(h.state().storage.alarmAt, null);
});

test("body over 8 KiB is rejected", async () => {
  const h = await harness();
  const response = await handleRendezvous(
    routedRequest("PUT", HOST_CREDENTIAL, "x".repeat(8 * 1024 + 1)), h.env, HOST_ID);
  assert.equal(response.status, 400);
  assert.match(await response.text(), /8 KiB/);
});

test("expiry beyond 120 seconds plus 30 seconds of skew is rejected", async () => {
  const h = await harness();
  const response = await publish(h.env, envelope(1, 1, Date.now() + 151_000));
  assert.equal(response.status, 400);
  assert.match(await response.text(), /TTL/);
});

test("envelope host binding, exact fields, and Ed25519 signature size are validated", async () => {
  const h = await harness();
  assert.equal((await publish(h.env, { ...envelope(), hostID: OTHER_HOST_ID })).status, 400);
  assert.equal((await publish(h.env, { ...envelope(), signature: "c2hvcnQ" })).status, 400);
  const withExtra = { ...envelope(), internalAddressHint: "must-not-pass" };
  assert.equal((await handleRendezvous(
    routedRequest("PUT", HOST_CREDENTIAL, JSON.stringify(withExtra)), h.env, HOST_ID)).status, 400);
});

test("same-generation sequence is monotonic while a new generation always wins", async () => {
  const h = await harness();
  assert.equal((await publish(h.env, envelope(9, 5))).status, 204);
  assert.equal((await publish(h.env, envelope(9, 4))).status, 409);
  assert.equal((await publish(h.env, envelope(9, 5))).status, 409);
  assert.equal((await publish(h.env, envelope(9, 6))).status, 204);
  assert.equal((await publish(h.env, envelope(10, 0))).status, 204);

  const response = await handleRendezvous(
    routedRequest("GET", await membership(HOST_ID)), h.env, HOST_ID);
  const stored = await response.json() as RendezvousEnvelope;
  assert.equal(stored.generationID, 10);
  assert.equal(stored.sequence, 0);
});

test("alarm removes an expired record without a read", async () => {
  const h = await harness();
  assert.equal((await publish(h.env, envelope(1, 1, Date.now() - 1))).status, 204);
  assert.equal(h.state().storage.map.has("rendezvous:v1"), true);
  await h.room().alarm();
  assert.equal(h.state().storage.map.has("rendezvous:v1"), false);
});

test("host delete is idempotent", async () => {
  const h = await harness();
  assert.equal((await publish(h.env, envelope())).status, 204);
  assert.equal((await handleRendezvous(
    routedRequest("DELETE", HOST_CREDENTIAL), h.env, HOST_ID)).status, 204);
  assert.equal((await handleRendezvous(
    routedRequest("DELETE", HOST_CREDENTIAL), h.env, HOST_ID)).status, 204);
  assert.equal(h.state().storage.map.has("rendezvous:v1"), false);
});

test("a room-scoped revoked member cannot fetch rendezvous", async () => {
  const h = await harness();
  assert.equal((await publish(h.env, envelope())).status, 204);
  h.kvValues.set(roomRevocationKey(HOST_ID, "phone-1"), "1");

  const response = await handleRendezvous(
    routedRequest("GET", await membership(HOST_ID, "phone-1")), h.env, HOST_ID);
  assert.equal(response.status, 403);
  assert.equal(await response.text(), "revoked");
});
