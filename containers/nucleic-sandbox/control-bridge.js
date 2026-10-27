// Nucleic in-container control bridge.
//
// Forwards loopback TCP -> the relayed host control socket. The agent's MCP client and the
// git/gh/command interceptor shims connect to 127.0.0.1:<port> (loopback, inside the VM's own
// network namespace — invisible to macOS, so no incoming-connection / local-network prompts); we
// pipe each connection to the unix socket the containerization framework relays in from the host
// approval server (`UnixSocketConfiguration(.into)`).
//
// Launched by the container's root init when (and only when) a control socket is relayed in
// (see ContainerEngine), so it can reach the root-owned relayed socket while the non-root agent
// only ever touches loopback TCP — no socket-permission juggling. It's a pure byte forwarder: the
// HTTP/JSON-RPC framing the host server speaks flows through untouched.
//
// Defaults MUST match the Swift side: ContainerSpec.controlBridgePort (9099) and
// ContainerSpec.controlSocketGuestPath (/run/nucleic/control.sock).
//
// On Windows (docs/WINDOWS_PORT.md §5) there is no vsock-relayed unix socket: the host
// approval server listens on the WSL-facing gateway interface instead, and the engine sets
// NUCLEIC_CONTROL_HOST/NUCLEIC_CONTROL_PORT (and NUCLEIC_PROXY_HOST/NUCLEIC_PROXY_PORT for
// the opt-in token proxy). When those are present the forwarder dials that TCP endpoint
// instead of the unix socket; everything else — ports, framing, supervision — is unchanged,
// so the agent-side contract is identical on both platforms.

const net = require("net");

const MAX_TOTAL_CONNECTIONS = 256;
const UPSTREAM_CONNECT_TIMEOUT_MS = 5 * 1000;
const IDLE_LEASE_MS = 60 * 1000;
const WRITE_LOW_WATERMARK_BYTES = 64 * 1024;

const PORT = Number(process.env.NUCLEIC_BRIDGE_PORT || 9099);
const SOCK = process.env.NUCLEIC_BRIDGE_SOCKET || "/run/nucleic/control.sock";

let totalActive = 0;
let nextConnectionID = 1;
let listenersPaused = false;
const forwarders = [];

// The upstream dial target: `{ path }` (relayed unix socket, macOS) or `{ host, port }`
// (gateway TCP, Windows/WSL) — both are valid `net.connect` option objects.
function target(hostEnv, portEnv, sock) {
  const host = process.env[hostEnv] || "";
  const port = Number(process.env[portEnv] || 0);
  return host && port > 0 ? { host, port } : { path: sock };
}

const describe = (t) => (t.path ? t.path : `${t.host}:${t.port}`);

function logActiveCounts() {
  const count = (label) => forwarders.find((item) => item.label === label)?.active || 0;
  console.error(
    `nucleic-bridge: active total=${totalActive}/${MAX_TOTAL_CONNECTIONS}` +
      ` control=${count("control")} proxy=${count("proxy")}`,
  );
}

function listen(state) {
  if (listenersPaused || state.server) return;

  const server = net.createServer({ highWaterMark: WRITE_LOW_WATERMARK_BYTES }, (client) => {
    if (totalActive >= MAX_TOTAL_CONNECTIONS) {
      console.error(
        `nucleic-bridge[${state.label}]: connection=${nextConnectionID++}` +
          " closed reason=connection-cap lifetimeMs=0" +
          " clientToUpstreamBytes=0 upstreamToClientBytes=0",
      );
      client.destroy();
      pauseListeners();
      return;
    }

    const connectionID = nextConnectionID++;
    const startedAt = Date.now();
    const upstream = net.connect({
      ...state.upstreamTarget,
      highWaterMark: WRITE_LOW_WATERMARK_BYTES,
    });
    let clientToUpstreamBytes = 0;
    let upstreamToClientBytes = 0;
    let closed = false;
    let connectTimer;
    let idleTimer;

    state.active += 1;
    totalActive += 1;
    logActiveCounts();

    const armIdleLease = () => {
      clearTimeout(idleTimer);
      idleTimer = setTimeout(() => teardown("idle-timeout"), IDLE_LEASE_MS);
      idleTimer.unref();
    };

    const teardown = (reason) => {
      if (closed) return;
      closed = true;
      clearTimeout(connectTimer);
      clearTimeout(idleTimer);
      client.destroy();
      upstream.destroy();
      state.active -= 1;
      totalActive -= 1;
      console.error(
        `nucleic-bridge[${state.label}]: connection=${connectionID} closed reason=${reason}` +
          ` lifetimeMs=${Date.now() - startedAt}` +
          ` clientToUpstreamBytes=${clientToUpstreamBytes}` +
          ` upstreamToClientBytes=${upstreamToClientBytes}`,
      );
      logActiveCounts();
      resumeListeners();
    };

    connectTimer = setTimeout(
      () => teardown("upstream-connect-timeout"),
      UPSTREAM_CONNECT_TIMEOUT_MS,
    );
    connectTimer.unref();
    armIdleLease();

    client.on("data", (chunk) => {
      clientToUpstreamBytes += chunk.length;
      armIdleLease();
    });
    upstream.on("data", (chunk) => {
      upstreamToClientBytes += chunk.length;
      armIdleLease();
    });
    client.on("error", (err) => teardown(`client-error:${err && err.message}`));
    upstream.on("error", (err) => teardown(`upstream-error:${err && err.message}`));
    client.on("close", () => teardown("client-close"));
    upstream.on("close", () => teardown("upstream-close"));
    upstream.on("connect", () => clearTimeout(connectTimer));

    // pipe() supplies bounded streaming backpressure in both directions. Node resumes a source on
    // the destination's drain event, after queued writable bytes fall below the 64 KiB watermark.
    client.pipe(upstream);
    upstream.pipe(client);

    if (totalActive >= MAX_TOTAL_CONNECTIONS) pauseListeners();
  });

  state.server = server;
  server.on("error", (err) => {
    if (state.server === server) state.server = undefined;
    console.error(`nucleic-bridge[${state.label}]: listen error`, err && err.message);
    if (state.fatal) process.exit(1);
  });
  server.listen(state.port, "127.0.0.1", () => {
    if (listenersPaused) {
      server.close();
      if (state.server === server) state.server = undefined;
      return;
    }
    console.error(
      `nucleic-bridge[${state.label}]: 127.0.0.1:${state.port} -> ${describe(state.upstreamTarget)}`,
    );
  });
}

function pauseListeners() {
  if (listenersPaused) return;
  listenersPaused = true;
  console.error(`nucleic-bridge: pausing listeners at total cap ${MAX_TOTAL_CONNECTIONS}`);
  for (const state of forwarders) {
    const server = state.server;
    state.server = undefined;
    if (server) server.close();
  }
}

function resumeListeners() {
  if (!listenersPaused || totalActive >= MAX_TOTAL_CONNECTIONS) return;
  listenersPaused = false;
  console.error(`nucleic-bridge: resuming listeners below total cap (${totalActive})`);
  for (const state of forwarders) listen(state);
}

// A pure byte forwarder: loopback TCP `port` -> the host control endpoint `upstreamTarget`.
// One upstream connection per inbound TCP connection, dialed lazily (on first connect), by
// which point the host side is listening. `fatal` distinguishes the always-required control
// forwarder (its listen failure exits so the whole container's control plane fails visibly)
// from the optional token-proxy forwarder (a listen failure is logged but must not take the
// control plane down with it).
function forwarder(port, upstreamTarget, label, fatal) {
  const state = { port, upstreamTarget, label, fatal, active: 0, server: undefined };
  forwarders.push(state);
  listen(state);
}

// ---------------------------------------------------------------------------------------------
// Token-proxy health probe (A3 of docs/INCIDENT_2026-10-23_CANARY_JETSAM.md).
//
// One probe per container: this bridge asks the proxy's health route through its own loopback
// forwarder, i.e. guest 127.0.0.1:<proxy port> -> bridge -> relay -> host listener, the exact path
// `claude` takes. A success proves TRANSPORT health only (the listener framed a request and
// answered it); the route never reads a credential or contacts the upstream, so it says nothing of
// provider auth or the upstream. A failure says where it broke (phase) and how (code). The host's
// own probe of the listener's socket tells a relay/bridge fault from a listener fault.
//
// Exactly one timer exists for the probe at any moment: the supervision timer between probes, or
// the in-flight probe's deadline while one runs (the supervision timer is re-armed only when the
// probe settles), so probes never overlap and stop() has one thing to clear. Output is one JSON
// object per stderr line behind a fixed marker, `nucleic-proxy-health <json>` (schema v1, read by
// the host's ProxyHealthBridgeLine), and only on a state change (first failure, a new failure
// kind, recovery) and as a periodic summary, so a steady state is silent between summaries.
// Each probe is one short connection through the forwarder, so it is counted like any client.
const PROBE_HEALTH_PATH = "/__proxy/health";
const PROBE_SERVICE = "claude-token-proxy";
const PROBE_MAX_RESPONSE_BYTES = 8 * 1024;
const PROBE_MARKER = "nucleic-proxy-health ";

function createProxyHealthProbe(options) {
  const config = {
    host: "127.0.0.1",
    port: 0,
    intervalMs: 30 * 1000,
    timeoutMs: 2 * 1000,
    summaryMs: 5 * 60 * 1000,
    jitterFraction: 0.2,
    now: () => Date.now(),
    mono: () => Number(process.hrtime.bigint() / 1000000n),
    random: Math.random,
    setTimer: (fn, ms) => setTimeout(fn, ms),
    clearTimer: (handle) => clearTimeout(handle),
    connect: (opts) => net.connect(opts),
    emit: (line) => console.error(line),
    ...options,
  };

  let timer; // the one timer: supervision between probes, the deadline while one is in flight
  let started = false;
  let stopped = false;
  let inFlight = null;
  let seq = 0;
  let streak = 0;
  let streakKey = "";
  let firstFailureTs;
  let firstFailureMono = 0;
  let lastRecoveryTs;
  let window = freshWindow();
  let windowStartedMono = config.mono();

  function freshWindow() {
    return { ok: 0, failure: 0, timeout: 0, durationMax: 0, durationSum: 0, skipped: 0 };
  }

  function emit(event, outcome, fields) {
    const record = {
      v: 1,
      event,
      outcome,
      ts: new Date(config.now()).toISOString(),
      mono_ms: config.mono(),
      probe_seq: seq,
      ...fields,
    };
    try {
      config.emit(PROBE_MARKER + JSON.stringify(record));
    } catch (_) {
      // Logging must never take the bridge down.
    }
  }

  function arm(delayMs) {
    if (stopped || timer !== undefined) return;
    timer = config.setTimer(onTimer, delayMs);
    if (timer && typeof timer.unref === "function") timer.unref();
  }

  function nextDelay() {
    const spread = Math.max(0, Math.min(1, config.jitterFraction));
    const factor = 1 + spread * (config.random() * 2 - 1);
    return Math.max(1, Math.round(config.intervalMs * factor));
  }

  function onTimer() {
    timer = undefined;
    if (stopped) return;
    if (inFlight) {
      // Cannot happen while the single timer discipline holds; counted rather than overlapped.
      window.skipped += 1;
      return;
    }
    runProbe();
  }

  // Parse as much of the response as has arrived: null while incomplete, else the verdict.
  function evaluate(buffer, eof) {
    const text = buffer.toString("latin1");
    const split = text.indexOf("\r\n\r\n");
    if (split < 0) return eof ? { code: "eof", phase: "response" } : null;
    const lines = text.slice(0, split).split("\r\n");
    if (!/^HTTP\/1\.[01] \d{3}( |$)/.test(lines[0])) return { code: "bad-response", phase: "http" };
    const status = Number(lines[0].slice(9, 12));
    if (status !== 200) return { code: `http-${status}`, phase: "http" };
    let length;
    for (const line of lines.slice(1)) {
      const at = line.indexOf(":");
      if (at > 0 && line.slice(0, at).trim().toLowerCase() === "content-length") {
        length = Number(line.slice(at + 1).trim());
      }
    }
    const body = buffer.subarray(split + 4); // latin1 decoding is one char per byte
    if (Number.isInteger(length) && body.length < length) {
      return eof ? { code: "eof", phase: "body" } : null;
    }
    if (!Number.isInteger(length) && !eof) return null;
    let parsed;
    try {
      parsed = JSON.parse(body.toString("utf8"));
    } catch (_) {
      return { code: "bad-body", phase: "body" };
    }
    const keys =
      parsed && typeof parsed === "object" && !Array.isArray(parsed) ? Object.keys(parsed).sort() : [];
    if (keys.join(",") !== "generation,service,version" || !Number.isInteger(parsed.generation) || parsed.generation < 0) {
      return { code: "bad-body", phase: "body" };
    }
    if (parsed.service !== PROBE_SERVICE || parsed.version !== 1) {
      return { code: "service-mismatch", phase: "body" };
    }
    return { code: "ok", phase: "body", generation: parsed.generation };
  }

  function runProbe() {
    seq += 1;
    const startedMono = config.mono();
    let phase = "connect";
    let received = Buffer.alloc(0);
    let settled = false;
    const socket = config.connect({ host: config.host, port: config.port });
    inFlight = { socket };

    const settle = (verdict) => {
      if (settled) return;
      settled = true;
      if (timer !== undefined) config.clearTimer(timer);
      timer = undefined;
      inFlight = null;
      try {
        socket.destroy();
      } catch (_) {}
      if (stopped) return;
      record(verdict, Math.max(0, config.mono() - startedMono));
      arm(nextDelay());
    };

    // The in-flight deadline replaces the supervision timer; both never exist together.
    timer = config.setTimer(() => {
      timer = undefined;
      settle({ code: "timeout", phase });
    }, config.timeoutMs);
    if (timer && typeof timer.unref === "function") timer.unref();

    socket.on("connect", () => {
      phase = "request";
      socket.write(
        `GET ${PROBE_HEALTH_PATH} HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept: application/json\r\n` +
          "Connection: close\r\n\r\n",
        () => {
          if (!settled && phase === "request") phase = "response";
        },
      );
    });
    socket.on("data", (chunk) => {
      if (settled) return;
      phase = "response";
      received = Buffer.concat([received, chunk]);
      if (received.length > PROBE_MAX_RESPONSE_BYTES) {
        settle({ code: "response-too-large", phase: "response" });
        return;
      }
      const verdict = evaluate(received, false);
      if (verdict) settle(verdict);
    });
    socket.on("end", () => {
      if (settled) return;
      settle(evaluate(received, true) || { code: "eof", phase: "response" });
    });
    socket.on("close", () => {
      if (settled) return;
      settle(evaluate(received, true) || { code: "eof", phase });
    });
    socket.on("error", (err) => {
      const code = err && err.code;
      if (code === "ECONNRESET" || code === "EPIPE") settle({ code: "reset", phase });
      else if (code === "ECONNREFUSED") settle({ code: "connect-refused", phase: "connect" });
      else settle({ code: phase === "connect" ? "connect-error" : "read-error", phase });
    });
  }

  function record(verdict, durationMs) {
    const ok = verdict.code === "ok";
    const duration = Math.round(durationMs);
    window.durationMax = Math.max(window.durationMax, duration);
    window.durationSum += duration;
    if (ok) {
      window.ok += 1;
      if (streak > 0) {
        const failures = streak;
        const downMs = Math.max(0, config.mono() - firstFailureMono);
        lastRecoveryTs = new Date(config.now()).toISOString();
        emit("probe-recovery", "recovered", {
          generation: verdict.generation,
          duration_ms: duration,
          num: { failures, down_ms: downMs },
          first_failure_ts: firstFailureTs,
          last_recovery_ts: lastRecoveryTs,
        });
        streak = 0;
        streakKey = "";
      }
    } else {
      window.failure += 1;
      if (verdict.code === "timeout") window.timeout += 1;
      const key = `${verdict.phase}/${verdict.code}`;
      const first = streak === 0;
      if (first) {
        firstFailureTs = new Date(config.now()).toISOString();
        firstFailureMono = config.mono();
      }
      streak += 1;
      // The first failure, and a failure of a new kind, are events; repeats are in the summary.
      if (first || key !== streakKey) {
        streakKey = key;
        emit("probe-failure", "failure", {
          phase: verdict.phase,
          code: verdict.code,
          duration_ms: duration,
          num: { consecutive_failures: streak },
          first_failure_ts: firstFailureTs,
        });
      }
    }
    maybeSummarize();
  }

  function maybeSummarize() {
    const now = config.mono();
    if (now - windowStartedMono < config.summaryMs) return;
    emitSummary(now);
  }

  function emitSummary(now) {
    if (window.ok + window.failure + window.skipped > 0) {
      emit("probe-summary", "info", {
        num: {
          ok: window.ok,
          failure: window.failure,
          timeouts: window.timeout,
          skipped: window.skipped,
          duration_max_ms: window.durationMax,
          duration_sum_ms: window.durationSum,
          window_ms: Math.max(0, now - windowStartedMono),
          consecutive_failures: streak,
        },
        first_failure_ts: firstFailureTs,
        last_recovery_ts: lastRecoveryTs,
      });
    }
    window = freshWindow();
    windowStartedMono = now;
  }

  return {
    // Begin probing (idempotent): at most one supervision timer is ever armed.
    start() {
      if (started || stopped) return;
      started = true;
      windowStartedMono = config.mono();
      emit("probe-start", "info", { phase: "lifecycle" });
      arm(Math.max(1, Math.min(nextDelay(), 5000)));
    },
    // Cleanup on shutdown: clear the timer, abandon an in-flight probe, say so once.
    stop() {
      if (stopped) return;
      stopped = true;
      if (timer !== undefined) config.clearTimer(timer);
      timer = undefined;
      if (inFlight) {
        try {
          inFlight.socket.destroy();
        } catch (_) {}
        inFlight = null;
      }
      if (started) {
        emitSummary(config.mono());
        emit("probe-stop", "info", { phase: "lifecycle" });
      }
    },
    get running() {
      return started && !stopped;
    },
    get pendingTimer() {
      return timer !== undefined;
    },
    get probing() {
      return inFlight !== null;
    },
  };
}

function numberEnv(name, fallback) {
  const value = Number(process.env[name]);
  return Number.isFinite(value) && value > 0 ? value : fallback;
}

function main() {
  console.error(
    `nucleic-bridge: configured maxTotalConnections=${MAX_TOTAL_CONNECTIONS}` +
      ` upstreamConnectTimeoutMs=${UPSTREAM_CONNECT_TIMEOUT_MS}` +
      ` idleLeaseMs=${IDLE_LEASE_MS}` +
      ` writeLowWatermarkBytes=${WRITE_LOW_WATERMARK_BYTES}`,
  );

  // The control forwarder is always required (MCP + git/gh/command interception).
  forwarder(PORT, target("NUCLEIC_CONTROL_HOST", "NUCLEIC_CONTROL_PORT", SOCK), "control", true);

  // The Claude token-proxy forwarder is opt-in: present only when the host relayed a proxy socket
  // (or, on Windows, exposed a proxy TCP endpoint) and set these env vars (see ContainerEngine).
  // Its failure must not sever the control plane.
  const PROXY_PORT = Number(process.env.NUCLEIC_PROXY_BRIDGE_PORT || 0);
  const PROXY_SOCK = process.env.NUCLEIC_PROXY_BRIDGE_SOCKET || "";
  const proxyTarget = target("NUCLEIC_PROXY_HOST", "NUCLEIC_PROXY_PORT", PROXY_SOCK);
  if (PROXY_PORT > 0 && (proxyTarget.path || proxyTarget.host)) {
    forwarder(PROXY_PORT, proxyTarget, "proxy", false);

    // One probe per container, only where there is a proxy forwarder to probe.
    if (process.env.NUCLEIC_PROXY_PROBE !== "off") {
      const probe = createProxyHealthProbe({
        port: PROXY_PORT,
        intervalMs: numberEnv("NUCLEIC_PROXY_PROBE_INTERVAL_MS", 30 * 1000),
        timeoutMs: numberEnv("NUCLEIC_PROXY_PROBE_TIMEOUT_MS", 2 * 1000),
        summaryMs: numberEnv("NUCLEIC_PROXY_PROBE_SUMMARY_MS", 5 * 60 * 1000),
      });
      probe.start();
      const shutdown = () => {
        probe.stop();
        process.exit(0);
      };
      process.once("SIGTERM", shutdown);
      process.once("SIGINT", shutdown);
      process.once("exit", () => probe.stop());
    }
  }
}

if (require.main === module) main();

module.exports = { createProxyHealthProbe, PROBE_MARKER, PROBE_HEALTH_PATH, PROBE_SERVICE };
