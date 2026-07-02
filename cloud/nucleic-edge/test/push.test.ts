// node --experimental-strip-types --test
import { test } from "node:test";
import assert from "node:assert/strict";
import { registerPushToken } from "../src/push.ts";

/** Minimal KV stub — just the put surface the register route uses. */
function kvStub() {
  const store = new Map<string, string>();
  const kv = {
    put: async (key: string, value: string) => {
      store.set(key, value);
    },
  } as unknown as KVNamespace;
  return { store, kv };
}

test("register validates deviceId and token", async () => {
  const { kv } = kvStub();
  assert.equal((await registerPushToken(kv, { deviceId: "d1" })).status, 422);
  assert.equal((await registerPushToken(kv, { token: "t1" })).status, 422);
  assert.equal((await registerPushToken(kv, null)).status, 422);
});

test("register stores the token, defaulting to the sandbox environment", async () => {
  const { kv, store } = kvStub();
  const res = await registerPushToken(kv, { deviceId: "iphone-abc", token: "feedbeef" });
  assert.equal(res.status, 200);
  assert.deepEqual(await res.json(), { registered: "iphone-abc" });
  const rec = JSON.parse(store.get("iphone-abc")!);
  assert.equal(rec.token, "feedbeef");
  assert.equal(rec.env, "sandbox");
});

test("register respects a production environment stamp", async () => {
  const { kv, store } = kvStub();
  await registerPushToken(kv, { deviceId: "d2", token: "t2", env: "production" });
  assert.equal(JSON.parse(store.get("d2")!).env, "production");
});

test("an unknown env falls back to sandbox rather than a bad APNS host", async () => {
  const { kv, store } = kvStub();
  await registerPushToken(kv, { deviceId: "d3", token: "t3", env: "prod???" });
  assert.equal(JSON.parse(store.get("d3")!).env, "sandbox");
});
