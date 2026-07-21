import { test } from "node:test";
import assert from "node:assert/strict";
import { buildContainerEnv, NUCLEICD_CONTROL_PORT } from "../src/container.ts";

test("buildContainerEnv carries the full instance contract", () => {
  const env = buildContainerEnv({
    poolId: "p1",
    instanceId: "runner-2",
    epoch: "7",
    instanceToken: "tok",
    controlPlaneURL: "https://runner.example",
    relayURL: "https://relay.example",
    intelligenceMode: "agent",
  });
  assert.deepEqual(env, {
    NUCLEIC_RUNNER_POOL_ID: "p1",
    NUCLEIC_RUNNER_INSTANCE_ID: "runner-2",
    NUCLEIC_RUNNER_EPOCH: "7",
    NUCLEIC_RUNNER_INSTANCE_TOKEN: "tok",
    NUCLEIC_RUNNER_CONTROL_URL: "https://runner.example",
    NUCLEIC_RUNNER_NAME: "Cloud Runner",
    NUCLEIC_RELAY_URL: "https://relay.example",
    NUCLEIC_RUNNER_INTELLIGENCE_MODE: "agent",
  });
});

test("relay URL and intelligence mode are optional (defaults live in nucleicd)", () => {
  const env = buildContainerEnv({
    poolId: "p1",
    instanceId: "runner-1",
    epoch: "1",
    instanceToken: "tok",
    controlPlaneURL: "https://runner.example",
  });
  assert.equal("NUCLEIC_RELAY_URL" in env, false);
  assert.equal("NUCLEIC_RUNNER_INTELLIGENCE_MODE" in env, false);
});

test("nucleicd control port is pinned (pairing proxy contract)", () => {
  assert.equal(NUCLEICD_CONTROL_PORT, 9200);
});
