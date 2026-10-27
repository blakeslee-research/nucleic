// Tests for the bridge's token-proxy health probe (A3). Run: node --test control-bridge-health.test.js
//
// A real loopback TCP server stands in for the bridge's proxy forwarder; the clock and the timers
// are fakes the tests drive by hand, so nothing sleeps and nothing depends on wall time.

const test = require("node:test");
const assert = require("node:assert/strict");
const net = require("net");

const { createProxyHealthProbe, PROBE_MARKER, PROBE_HEALTH_PATH } = require("./control-bridge.js");

const GOOD_BODY = JSON.stringify({ service: "claude-token-proxy", version: 1, generation: 3 });

function http(status, reason, body, extra = "") {
  return `HTTP/1.1 ${status} ${reason}\r\nContent-Length: ${Buffer.byteLength(body)}\r\n${extra}Connection: close\r\n\r\n${body}`;
}

// A server that records each request and lets the test script the answer.
function startServer(handler) {
  const state = { requests: [], open: 0, maxOpen: 0, connections: 0 };
  const server = net.createServer((socket) => {
    state.connections += 1;
    state.open += 1;
    state.maxOpen = Math.max(state.maxOpen, state.open);
    let text = "";
    socket.on("data", (chunk) => {
      text += chunk.toString("latin1");
      if (text.includes("\r\n\r\n")) {
        state.requests.push(text);
        handler(socket, text);
        text = "";
      }
    });
    socket.on("error", () => {});
    socket.on("close", () => {
      state.open -= 1;
    });
  });
  return new Promise((resolve) => {
    server.listen(0, "127.0.0.1", () => {
      state.port = server.address().port;
      state.close = () => new Promise((done) => server.close(done));
      resolve(state);
    });
  });
}

function fakeTimers() {
  const pending = new Map();
  let next = 1;
  const api = {
    maxPending: 0,
    delays: [],
    setTimer(fn, ms) {
      const id = next++;
      pending.set(id, { fn, ms });
      api.delays.push(ms);
      api.maxPending = Math.max(api.maxPending, pending.size);
      return { id, unref() {} };
    },
    clearTimer(handle) {
      pending.delete(handle.id);
    },
    get count() {
      return pending.size;
    },
    // Fire the single pending timer.
    fire() {
      assert.equal(pending.size, 1, "exactly one timer must be pending to fire");
      const [[id, timer]] = [...pending];
      pending.delete(id);
      timer.fn();
    },
  };
  return api;
}

function makeProbe(port, overrides = {}) {
  const timers = fakeTimers();
  const clock = { t: 0 };
  const lines = [];
  const probe = createProxyHealthProbe({
    port,
    intervalMs: 1000,
    timeoutMs: 200,
    summaryMs: 10_000,
    jitterFraction: 0.2,
    random: () => 0.5,
    now: () => 1_800_000_000_000 + clock.t,
    mono: () => clock.t,
    setTimer: timers.setTimer,
    clearTimer: timers.clearTimer,
    emit: (line) => lines.push(line),
    ...overrides,
  });
  const events = () => lines.map((line) => {
    assert.ok(line.startsWith(PROBE_MARKER), `line lacks the marker: ${line}`);
    return JSON.parse(line.slice(PROBE_MARKER.length));
  });
  return { probe, timers, clock, lines, events };
}

async function until(condition, label) {
  const deadline = Date.now() + 5000;
  while (!condition()) {
    if (Date.now() > deadline) assert.fail(`timed out waiting for ${label}`);
    await new Promise((resolve) => setImmediate(resolve));
  }
}

// Run one probe: fire the supervision timer and wait for the probe to settle.
async function runOne({ probe, timers }) {
  timers.fire();
  await until(() => !probe.probing && probe.pendingTimer, "the probe to settle");
}

test("exactly one timer exists at any moment, and start is idempotent", async () => {
  const server = await startServer((socket) => socket.end(http(200, "OK", GOOD_BODY)));
  // Every connect must find the previous probe's socket already torn down: probes never overlap.
  const sockets = [];
  let overlaps = 0;
  const ctx = makeProbe(server.port, {
    connect: (opts) => {
      if (sockets.some((socket) => !socket.destroyed)) overlaps += 1;
      const socket = net.connect(opts);
      sockets.push(socket);
      return socket;
    },
  });
  try {
    assert.equal(ctx.timers.count, 0);
    ctx.probe.start();
    ctx.probe.start();
    assert.equal(ctx.timers.count, 1, "start twice still arms one timer");
    for (let i = 0; i < 4; i += 1) {
      await runOne(ctx);
      assert.equal(ctx.timers.count, 1);
    }
    assert.equal(sockets.length, 4);
    assert.equal(overlaps, 0, "probes never overlap");
    assert.equal(ctx.timers.maxPending, 1, "the supervision timer and a probe deadline never coexist");
    ctx.probe.stop();
    assert.equal(ctx.timers.count, 0, "stop clears the timer");
    assert.equal(ctx.probe.running, false);
  } finally {
    ctx.probe.stop();
    await server.close();
  }
});

test("a healthy path is silent between summaries, sends no credential, and asks only the health route", async () => {
  const server = await startServer((socket) => socket.end(http(200, "OK", GOOD_BODY)));
  const ctx = makeProbe(server.port);
  ctx.probe.start();
  await runOne(ctx);
  await runOne(ctx);
  const names = ctx.events().map((e) => e.event);
  assert.deepEqual(names, ["probe-start"], "no per-probe success line");
  assert.equal(server.requests.length, 2);
  for (const request of server.requests) {
    assert.ok(request.startsWith(`GET ${PROBE_HEALTH_PATH} HTTP/1.1\r\n`));
    assert.ok(!/authorization|x-api-key|cookie/i.test(request), "no credential header");
  }
  ctx.probe.stop();
  await server.close();
});

test("a 503 is one failure event with phase http; repeats only reach the summary; recovery is reported", async () => {
  let mode = "503";
  const server = await startServer((socket) => {
    if (mode === "503") socket.end(http(503, "Service Unavailable", "Service Unavailable"));
    else socket.end(http(200, "OK", GOOD_BODY));
  });
  const ctx = makeProbe(server.port);
  ctx.probe.start();
  ctx.clock.t = 100;
  await runOne(ctx);
  ctx.clock.t = 1100;
  await runOne(ctx);
  ctx.clock.t = 2100;
  await runOne(ctx);
  let events = ctx.events().filter((e) => e.event !== "probe-start");
  assert.equal(events.length, 1, "one failure line for three identical failures");
  assert.equal(events[0].event, "probe-failure");
  assert.equal(events[0].outcome, "failure");
  assert.equal(events[0].phase, "http");
  assert.equal(events[0].code, "http-503");
  assert.equal(events[0].num.consecutive_failures, 1);
  assert.ok(events[0].first_failure_ts);

  mode = "ok";
  ctx.clock.t = 5100;
  await runOne(ctx);
  events = ctx.events().filter((e) => e.event === "probe-recovery");
  assert.equal(events.length, 1);
  assert.equal(events[0].outcome, "recovered");
  assert.equal(events[0].num.failures, 3);
  assert.equal(events[0].num.down_ms, 5100 - 100);
  assert.equal(events[0].first_failure_ts, ctx.events().find((e) => e.event === "probe-failure").first_failure_ts);
  assert.ok(events[0].last_recovery_ts);
  assert.equal(events[0].generation, 3);
  ctx.probe.stop();
  await server.close();
});

test("a connection reset is a reset failure", async () => {
  const server = await startServer((socket) => socket.resetAndDestroy());
  const ctx = makeProbe(server.port);
  ctx.probe.start();
  await runOne(ctx);
  const failure = ctx.events().find((e) => e.event === "probe-failure");
  assert.ok(failure, "a failure was reported");
  assert.ok(["reset", "eof"].includes(failure.code), `unexpected code ${failure.code}`);
  assert.ok(["request", "response"].includes(failure.phase));
  ctx.probe.stop();
  await server.close();
});

test("a silent listener times out, bounded by one deadline timer", async () => {
  const server = await startServer(() => {});
  const ctx = makeProbe(server.port);
  ctx.probe.start();
  ctx.timers.fire();
  await until(() => server.requests.length === 1, "the request to arrive");
  assert.equal(ctx.timers.count, 1, "only the probe deadline is pending while a probe runs");
  assert.equal(ctx.probe.probing, true);
  ctx.clock.t += 200;
  ctx.timers.fire(); // the deadline
  await until(() => !ctx.probe.probing, "the probe to time out");
  const failure = ctx.events().find((e) => e.event === "probe-failure");
  assert.equal(failure.code, "timeout");
  assert.ok(["request", "response"].includes(failure.phase));
  assert.equal(ctx.timers.count, 1, "the supervision timer is re-armed after the deadline");
  ctx.probe.stop();
  await server.close();
});

test("nothing listening is a connect-refused failure", async () => {
  const server = await startServer(() => {});
  const port = server.port;
  await server.close();
  const ctx = makeProbe(port);
  ctx.probe.start();
  await runOne(ctx);
  const failure = ctx.events().find((e) => e.event === "probe-failure");
  assert.equal(failure.code, "connect-refused");
  assert.equal(failure.phase, "connect");
  ctx.probe.stop();
});

test("a body that is not exactly service/version/generation is not healthy", async () => {
  const bodies = [
    ["{not json", "bad-body"],
    [JSON.stringify({ service: "claude-token-proxy", version: 1, generation: 1, extra: "x" }), "bad-body"],
    [JSON.stringify({ service: "other", version: 1, generation: 1 }), "service-mismatch"],
    [JSON.stringify({ service: "claude-token-proxy", version: 2, generation: 1 }), "service-mismatch"],
    [JSON.stringify({ service: "claude-token-proxy", version: 1, generation: -1 }), "bad-body"],
  ];
  for (const [body, code] of bodies) {
    const server = await startServer((socket) => socket.end(http(200, "OK", body)));
    const ctx = makeProbe(server.port);
    ctx.probe.start();
    await runOne(ctx);
    const failure = ctx.events().find((e) => e.event === "probe-failure");
    assert.equal(failure && failure.code, code, body);
    ctx.probe.stop();
    await server.close();
  }
});

test("a failure of a new kind is a new event, and a summary retains the first failure and the recovery", async () => {
  let mode = "503";
  const server = await startServer((socket) => {
    if (mode === "503") socket.end(http(503, "Service Unavailable", "x"));
    else if (mode === "reset") socket.resetAndDestroy();
    else socket.end(http(200, "OK", GOOD_BODY));
  });
  const ctx = makeProbe(server.port, { summaryMs: 3000 });
  ctx.probe.start();
  ctx.clock.t = 100;
  await runOne(ctx);
  mode = "reset";
  ctx.clock.t = 1100;
  await runOne(ctx);
  mode = "ok";
  ctx.clock.t = 2100;
  await runOne(ctx);
  ctx.clock.t = 3500; // past the summary window
  await runOne(ctx);
  const names = ctx.events().map((e) => e.event);
  assert.deepEqual(names.filter((n) => n === "probe-failure").length, 2, "two kinds, two events");
  const summary = ctx.events().find((e) => e.event === "probe-summary");
  assert.ok(summary, "a summary was written");
  assert.equal(summary.outcome, "info");
  assert.equal(summary.num.ok, 2);
  assert.equal(summary.num.failure, 2);
  assert.ok(summary.first_failure_ts && summary.last_recovery_ts, "first failure and recovery are retained");
  ctx.probe.stop();
  await server.close();
});

test("the interval is jittered within the configured fraction", async () => {
  const server = await startServer((socket) => socket.end(http(200, "OK", GOOD_BODY)));
  for (const [random, expected] of [
    [0, 800],
    [1, 1200],
    [0.5, 1000],
  ]) {
    const ctx = makeProbe(server.port, { random: () => random });
    ctx.probe.start();
    await runOne(ctx);
    const delays = ctx.timers.delays;
    // delays: first start delay, the probe deadline, then the re-armed interval.
    assert.equal(delays[delays.length - 1], expected, `random ${random}`);
    ctx.probe.stop();
  }
  await server.close();
});

test("stop abandons an in-flight probe, records nothing more, and says so once", async () => {
  const server = await startServer(() => {});
  const ctx = makeProbe(server.port);
  ctx.probe.start();
  ctx.timers.fire();
  await until(() => server.requests.length === 1, "the request to arrive");
  ctx.probe.stop();
  ctx.probe.stop();
  assert.equal(ctx.timers.count, 0);
  assert.equal(ctx.probe.probing, false);
  await until(() => server.open === 0, "the probe connection to close");
  const names = ctx.events().map((e) => e.event);
  assert.equal(names.filter((n) => n === "probe-stop").length, 1);
  assert.equal(names.filter((n) => n === "probe-failure").length, 0, "an abandoned probe is not a failure");
  await server.close();
});

test("every emitted line fits the host's strict schema", async () => {
  let mode = "503";
  const server = await startServer((socket) => {
    if (mode === "503") socket.end(http(503, "Service Unavailable", "x"));
    else socket.end(http(200, "OK", GOOD_BODY));
  });
  const ctx = makeProbe(server.port, { summaryMs: 1 });
  ctx.probe.start();
  ctx.clock.t = 10;
  await runOne(ctx);
  mode = "ok";
  ctx.clock.t = 20;
  await runOne(ctx);
  ctx.probe.stop();
  const events = new Set(["probe-failure", "probe-recovery", "probe-summary", "probe-start", "probe-stop"]);
  const phases = new Set(["connect", "request", "response", "http", "body", "lifecycle"]);
  for (const line of ctx.lines) {
    assert.ok(Buffer.byteLength(line) <= 4096);
    const record = JSON.parse(line.slice(PROBE_MARKER.length));
    assert.equal(record.v, 1);
    assert.ok(events.has(record.event), record.event);
    assert.ok(["ok", "failure", "recovered", "info"].includes(record.outcome));
    assert.match(record.ts, /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$/);
    if (record.phase !== undefined) assert.ok(phases.has(record.phase), record.phase);
    if (record.code !== undefined) assert.match(record.code, /^[a-z0-9-]{1,32}$/);
    for (const [name, value] of Object.entries(record.num || {})) {
      assert.match(name, /^[a-z][a-z0-9_]{0,31}$/);
      assert.ok(Number.isInteger(value), `${name} must be an integer`);
    }
  }
  await server.close();
});
