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
}
