# Structural remediation for shared control-container stalls

**Status:** Phase 1 implemented (2026-08-05); Phases 2–3 pending

**Date:** 2026-08-05

**Primary scope:** the macOS host app using Apple Containerization and its Linux `vminitd` guest.

This design addresses the recurring failure in which concurrent chats sharing one control container stop making progress together. It deliberately treats the disappearance of in-flight output as the first causal constraint: a lock used only by new RPCs cannot, by itself, stop bytes on already-established stdio connections. Linux headless and the Windows WSL implementation have analogous capacity and head-of-line risks, but different transports; they are scoped separately near the end.

The target is not another narrow repair for the latest blocking call. The target is an architecture in which:

- transient transport trouble cannot capture a resource shared by every session;
- every boundary operation settles by success or a typed timeout;
- cross-session silence is detected independently of the plane that may be wedged; and
- a confirmed-dead container generation can be replaced without waiting for hung turns to finish.

---

## 1. Symptoms and what they imply

### 1.1 Existing chats cease mid-turn

The strongest observation is that agents which were already producing output go silent during the same turn. Their raw stdout and stderr have already acquired separate vsock connections, and the host reads those established descriptors directly; those bytes do not re-enter `LinuxContainer.state`. `LinuxProcess.start()` creates three listeners and connects the resulting handles before `startProcess`, while `ContainerizedProcessHandle` exposes those streams directly to the backend. (`hydrangea/third_party/containerization/Sources/Containerization/LinuxProcess.swift:331-407`, `Sources/NucleicCore/Container/ContainerizedProcessHandle.swift:45-74`)

Therefore a wedged `LinuxContainer.state` mutex is not a sufficient initiating cause. It can prevent a later exec, statistics sample, signal, wait, or cleanup operation, but it cannot independently halt an established stdout fd. The initiating wedge must first affect something an in-flight turn still needs: the shared control/token path, the guest relay poller, the VM/vsock substrate, or a resource ceiling severe enough to stop those paths.

This symptom also rules out the weaker description “existing chats only queue on their next turn.” New turns do create new `claude -p` processes, but the reported failure includes streams which stop before the current process exits. `start` and `resume` both enter the same run builder, which constructs a new `-p --output-format stream-json` invocation. (`Sources/NucleicCore/Claude/ClaudeCodeBackend.swift:661-692`, `Sources/NucleicCore/Claude/ClaudeCodeBackend.swift:985-1011`)

### 1.2 New chats never show “Session started · &lt;model&gt;”

That transcript row is not synthesized by the host. `ClaudeStreamDecoder` emits `.sessionStarted` only after decoding the agent process's `system/init` stdout object. (`Sources/NucleicCore/Claude/ClaudeStreamDecoder.swift:73-90`)

Its absence means the end-to-end launch round trip did not deliver that first stdout line: host admission and exec, guest create/start, stdio connection, agent initialization, and the initial MCP/model path are all upstream possibilities. The current backend does not arm its first-output watchdog until after `sandbox.exec` returns, the prompt is written, and diagnostic setup completes. (`Sources/NucleicCore/Claude/ClaudeCodeBackend.swift:1174-1242`, `Sources/NucleicCore/Claude/ClaudeCodeBackend.swift:1266-1276`)

The absence does **not** justify an optimistic “Session started” placeholder. The remedy is a bounded, phase-reported spawn transaction which produces a real success or a real timeout/error. A transcript row claiming the session started before `system/init` would erase the diagnostic signal and misstate process state.

### 1.3 CPU/RAM readout pins in place

The Control panel keeps the latest sample and admits only one background usage probe. If `controlContainerUsages()` never settles, `controlUsageProbe` is never cleared and subsequent refreshes return at the guard. (`Sources/NucleicCore/AppStore.swift:1743-1753`, `Sources/NucleicCore/AppStore.swift:7574-7588`)

The pin is conditional, not literally irreversible: it persists while the original probe never completes or throws **and** runtime status continues to report the container as running. The cache is cleared when no container reports running. That conditional is exactly the observed state. (`Sources/NucleicCore/AppStore.swift:7397-7411`)

Usage sampling issues two deadline-free statistics calls separated by 200 ms, and shared-container names are sampled sequentially. One stuck container can therefore hold the entire sampling pass. (`Sources/NucleicCore/Container/ContainerEngine.swift:870-894`, `Sources/NucleicCore/Container/ContainerManager.swift:472-484`)

The pinned meters are evidence that a health round trip never settled; they are not proof that CPU or memory stopped changing.

### 1.4 The triad as a causal test

Any proposed root cause must explain all of these transitions, not merely correlate with load:

| Observation | Required affected path |
| --- | --- |
| In-flight output ceases | an established control/model dependency or established stdio/vsock delivery |
| A new chat has no `system/init` | exec/create/start/stdio, MCP initialization, or first model request |
| Meters retain the last value | the single in-flight statistics probe never settles while the container remains registered |

A guest relay-poller wedge can directly explain the first two and can provoke the deadline-free statistics/mutex failure that explains the third. Host control-service thread pressure can directly silence model/tool traffic and block initialization, while the telemetry pin is a separate perpetuator. The state mutex explains spawn, telemetry, diagnostics, and recovery paralysis only after an initiating path has wedged.

---

## 2. Shared-plane architecture

### 2.1 Control and model-token plane

Every shared-container session uses one container-scoped approval server and one relayed control socket; bearer tokens distinguish sessions. The default-on Claude token proxy is also leased once per container and receives a second relayed socket. (`Sources/NucleicCore/Claude/ApprovalServerRegistry.swift:3-18`, `Sources/NucleicCore/Claude/ApprovalServerRegistry.swift:33-60`, `Sources/NucleicCore/Project.swift:617-634`)

```text
 agent HTTP: MCP, approvals, interceptors                 Anthropic API/model stream
                 |                                                   |
                 +---------- 127.0.0.1 TCP -------------------------+
                                      |
                         Node control-bridge.js
                    control forwarder | proxy forwarder
                                      |
             /run/nucleic/control.sock | proxy.sock in guest
                                      |
                      vminitd VsockProxy relays
               (registered on one ProcessSupervisor epoll thread)
                                      |
                              virtio-vsock
                                      |
                        host UnixSocketRelay
                              /          \
                 MCPApprovalServer   ClaudeTokenProxy
                    AF_UNIX socket     AF_UNIX socket
                       |                    |
              blocking read/write   blocking read/write
                 DispatchQueue.global(.userInitiated)
```

The Node bridge opens one upstream connection for every inbound connection and pipes bytes in both directions. It has no admission counter, connection registry, handshake deadline, or idle deadline. The same Node event loop hosts the control and optional proxy forwarders. (`containers/nucleic-sandbox/control-bridge.js:39-71`, `containers/nucleic-sandbox/control-bridge.js:73-84`)

`VsockProxy` registers both directions of every established proxied connection with `ProcessSupervisor.default`; the supervisor invokes all registered handlers synchronously on one epoll thread. Exec stdio uses that same registration surface. (`hydrangea/third_party/containerization/vminitd/Sources/VminitdCore/ProcessSupervisor.swift:55-82`, `hydrangea/third_party/containerization/vminitd/Sources/VminitdCore/VsockProxy.swift:340-443`, `hydrangea/third_party/containerization/vminitd/Sources/VminitdCore/IOPair.swift:175-200`)

On the host, the approval server's AF_UNIX accept source, blocking reads, and blocking writes all target `DispatchQueue.global(qos: .userInitiated)`. Its current serve loop starts a handler and immediately reads the next keep-alive request. Thus the comment claiming an approval wait holds no read thread is false for the verified keep-alive/SSE case. (`Sources/NucleicCore/Claude/MCPApprovalServer.swift:1432-1445`, `Sources/NucleicCore/Claude/MCPApprovalServer.swift:1946-1976`, `Sources/NucleicCore/Claude/MCPApprovalServer.swift:2035-2047`, `Sources/NucleicCore/Claude/MCPApprovalServer.swift:4412-4500`)

The token proxy uses the same global queue for AF_UNIX accept, blocking reads, and blocking sends. It handles one HTTP request per connection and closes afterward; it does **not** normally park one read thread for an entire upstream stream, but its sends compete for the same pool and can block under downstream backpressure. (`Sources/NucleicCore/Claude/ClaudeTokenProxy.swift:76-105`, `Sources/NucleicCore/Claude/ClaudeTokenProxy.swift:157-180`, `Sources/NucleicCore/Claude/ClaudeTokenProxy.swift:391-399`, `Sources/NucleicCore/Claude/ClaudeTokenProxy.swift:676-724`)

The constrained-pool limit on current Darwin is `max(64, 5 × ncpu)`, not an invariant 64. Repository structure proves pressure, not saturation. At 20 active sessions the adversarial estimate is roughly 20–40 parked approval-server readers, plus transient proxy sends, accepts, interceptor requests, and other global-queue users. Runtime thread census is required before calling pool exhaustion proven. ([XNU `bsd/pthread/workqueue_internal.h:62-68`](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/pthread/workqueue_internal.h#L62-L68))

### 2.2 Exec stdio plane

```text
 agent child stdin/stdout/stderr pipes
                    |
              guest StandardIO
       three IOPair registrations per exec
                    |
        single ProcessSupervisor epoll poller
                    |
     three independent virtio-vsock connections
                    |
         host LinuxProcess FileHandles
                    |
          StreamWriter / LineSplitter
                    |
       per-session AsyncThrowingStreams
                    |
             Claude decode loop
```

Each non-terminal exec performs up to three synchronous guest vsock `connect()` calls while `ManagedContainer.createExec` is executing actor-isolated synchronous work. Host acceptance of those stdio connections is already bounded by three seconds, but the guest `connect()` calls themselves have no deadline. (`hydrangea/third_party/containerization/vminitd/Sources/VminitdCore/ManagedContainer.swift:201-225`, `hydrangea/third_party/containerization/vminitd/Sources/VminitdCore/StandardIO.swift:52-130`, `hydrangea/third_party/containerization/Sources/Containerization/LinuxProcess.swift:176-196`)

The guest has one NIO event-loop thread and a two-thread NIO blocking pool for its gRPC service, plus the separate epoll, memory-monitor, GCD, and Swift runtime workers. Describing the whole guest as “four threads” is incorrect. (`hydrangea/third_party/containerization/vminitd/Sources/VminitdCore/AgentCommand.swift:147-159`)

### 2.3 Turn-churn load model

Chat count is only a proxy. The direct load variable is concurrent turn churn.

Every `start` or `resume` creates a new `claude -p` run. A containerized turn performs one agent dial, one `createProcess`, up to three guest-to-host stdio connects, one `startProcess`, and later one `deleteProcess` plus connection teardown. (`Sources/NucleicCore/Claude/ClaudeCodeBackend.swift:661-692`, `Sources/NucleicCore/Container/ContainerEngine.swift:712-745`, `hydrangea/third_party/containerization/Sources/Containerization/LinuxProcess.swift:331-407`, `Sources/NucleicCore/Container/ContainerizedProcessHandle.swift:54-73`)

For `N` busy chats at `r` turns/minute, serialized setup demand is:

```text
N × r agent dials/minute
3 × N × r stdio connects/minute
N × r create/start/delete sequences/minute
+ tool, interceptor, model-proxy, and child-process traffic during each active turn
```

At 20 chats and one turn/minute, that is 20 agent dials, 60 stdio connection handshakes, and 20 create/start/delete cycles each minute. Synchronized barriers are more stressful than the same average rate spread evenly. Bash approvals add control-plane traffic and guest child processes, but ordinary Bash tool calls do not create another top-level `ContainerManager.exec`.

---

## 3. Root causes, layered

The design separates **initiators**, which can stop an in-flight turn, from **perpetuators**, which convert a transient or local stall into the permanent triad.

### 3.1 Initiator I1 — control-plane chain wedge

**Verified structure.** Model-token traffic (when the default proxy is enabled), MCP initialization, approvals, tool calls, and interceptors all cross the Node bridge and relayed socket chain described above. The host services use blocking connection I/O on a shared constrained GCD pool, and the approval server has no connection admission cap. (`Sources/NucleicCore/Project.swift:617-634`, `Sources/NucleicCore/Claude/MCPApprovalServer.swift:1918-1925`, `Sources/NucleicCore/Claude/MCPApprovalServer.swift:4412-4500`)

**Hypothesis needing measurement.** Under realistic connection churn, parked approval readers plus blocked writers may delay accepts and sends enough to black-hole tool or model streams. The repository does not prove the live thread count reaches the Darwin limit. Capture a spindump at `Sources/NucleicCore/Claude/MCPApprovalServer.swift:4469` and `Sources/NucleicCore/Claude/ClaudeTokenProxy.swift:696` before promoting this from plausible pressure to confirmed saturation.

**Symptoms produced.** An agent awaiting a model SSE chunk or tool result becomes silent mid-turn without a transport verdict. A new agent unable to complete MCP initialization or its first proxied API request never emits `system/init`. Telemetry freezes only if the same incident also hangs statistics or triggers the perpetuator layer.

### 3.2 Initiator I2 — guest poller or vminitd data-plane wedge

**Verified structure.** All exec I/O and all registered `VsockProxy` relay handlers run inline on the singleton `ProcessSupervisor` poller. Prior `-nucleic4`/`-nucleic5` incidents demonstrated both a blocking-write class and a cross-direction counter spin with exactly this container-wide blast radius. The deployed guest is `0.34.0-nucleic5`. (`hydrangea/third_party/containerization/vminitd/Sources/VminitdCore/ProcessSupervisor.swift:63-82`, `hydrangea/third_party/containerization/PATCHES.md:208-259`, `Sources/NucleicCore/Container/ContainerEngine.swift:214-231`)

The deployed fixes make normal relay work nonblocking and generation-check recycled fds, so “there is one epoll thread” is not itself a root cause. Remaining code-level hazards are:

- `IOPair` and `VsockProxy` log and continue if `fcntl(... O_NONBLOCK)` fails, leaving a valid blocking fd eligible for poller use. (`hydrangea/third_party/containerization/vminitd/Sources/VminitdCore/IOPair.swift:164-173`, `hydrangea/third_party/containerization/vminitd/Sources/VminitdCore/VsockProxy.swift:256-270`)
- `IOPair.pump` and `OSFile.relay` drain in unbudgeted loops; a continuously ready pair can monopolize the poller without blocking. (`hydrangea/third_party/containerization/vminitd/Sources/VminitdCore/IOPair.swift:203-288`, `hydrangea/third_party/containerization/vminitd/Sources/VminitdCore/OSFile+Splice.swift:72-120`)
- `VsockProxy` performs a blocking backend `connect()` before nonblocking conversion. It is not on the poller, but it can stall connection setup. (`hydrangea/third_party/containerization/vminitd/Sources/VminitdCore/VsockProxy.swift:218-270`)
- an empty poll result ends the only poller thread, while an unexpected epoll error traps PID 1. Infinite timeout makes the empty case dormant today, not safe. (`hydrangea/third_party/containerization/vminitd/Sources/VminitdCore/ProcessSupervisor.swift:63-70`, `hydrangea/third_party/containerization/Sources/ContainerizationOS/Linux/Epoll.swift:159-176`)

**Verified setting.** `vminitd` configures its own cgroup with `memory.high = 80 MiB` and `memory.low = 50 MiB`; this source establishes the configured values, not their runtime effect. (`hydrangea/third_party/containerization/vminitd/Sources/VminitdCore/AgentCommand.swift:117-145`)

**Authoritative kernel semantics.** The Linux cgroup-v2 documentation defines `memory.high` as a throttle boundary: usage above it puts the cgroup under heavy reclaim pressure, does not invoke the OOM killer, and may exceed the boundary under extreme conditions. ([Linux kernel cgroup-v2 documentation, `memory.high`](https://www.kernel.org/doc/html/latest/admin-guide/cgroup-v2.html#memory-interface-files))

**Analysis needing measurement.** The visible fixed/page-buffer components appear insufficient on their own to cross 80 MiB at 10–30 idle sessions. Active backpressure, vsock/NIO state, kernel objects, and daemon RSS could nevertheless sustain usage and reclaim pressure above it. This is a sizing hypothesis, not a source-proven footprint. Measure `/proc/1/status`, `memory.current`, `memory.stat`, `memory.events`, and PSI under 10/20/30-session load.

**Symptoms produced.** A poller block, spin, starvation, or vminitd-wide degradation stops every established stdio and control relay at once. New create/start/stdio work also fails to progress. A subsequent hung stats/dial call activates the perpetuator layer and pins telemetry.

### 3.3 Initiator I3 — resource ceilings and unbounded accumulation

These are candidates, not incident-proven causes.

**Host file descriptors.** Each active exec owns a dedicated agent connection and up to three stdio connections; each proxied control connection adds a relay pair plus the server's accepted socket. Accept failures in the approval and token-proxy servers return without logging errno or shedding load. `SOMAXCONN` increases backlog, not fd capacity. (`hydrangea/third_party/containerization/Sources/Containerization/LinuxContainer.swift:920-939`, `hydrangea/third_party/containerization/Sources/Containerization/LinuxProcess.swift:331-365`, `hydrangea/third_party/containerization/Sources/Containerization/UnixSocketRelay.swift:211-275`, `Sources/NucleicCore/Claude/MCPApprovalServer.swift:1432-1445`, `Sources/NucleicCore/Claude/ClaudeTokenProxy.swift:391-399`)

Guest `RLIMIT_NOFILE` is raised to `/proc/sys/fs/nr_open`, so a small default guest limit is refuted; leakage or kernel-wide exhaustion remains possible. Past `VsockProxy` fd leakage did reach `EMFILE`, but the current deployed patch contains that known leak. (`hydrangea/third_party/containerization/vminitd/Sources/VminitdCore/AgentCommand.swift:199-209`, `hydrangea/third_party/containerization/PATCHES.md:187-206`)

**Unbounded host buffering.** Container stdout/stderr streams use default buffering, `StreamWriter` ignores `yield` results, JSON-RPC notifications are explicitly unbounded, pending JSON-RPC requests have no timeout, and `LineSplitter` has no maximum partial-line size. (`Sources/NucleicCore/Container/ContainerEngine.swift:721-725`, `Sources/NucleicCore/Container/ContainerizedProcessHandle.swift:136-155`, `Sources/NucleicCore/JSONRPCConnection.swift:61-118`, `Sources/NucleicCore/ProcessHost.swift:430-451`)

The token proxy wraps upstream bytes in a default-buffered `AsyncThrowingStream`; if the downstream writer stalls, queued model chunks can grow without a defined high watermark. (`Sources/NucleicCore/Claude/ClaudeTokenProxy.swift:245-284`, `Sources/NucleicCore/Claude/ClaudeTokenProxy.swift:157-180`)

**Host GCD pressure.** Approval-server reads are the largest verified parked-reader population. Per-exec host stdin writes and guest `ManagedProcess.start` work also consume GCD workers when blocked. (`hydrangea/third_party/containerization/Sources/Containerization/LinuxProcess.swift:270-300`, `hydrangea/third_party/containerization/vminitd/Sources/VminitdCore/ManagedProcess.swift:160-178`)

**Symptoms produced.** At saturation these ceilings can degrade the host app, vminitd, or the affected VM sufficiently to stop both shared planes. Their current contribution must be measured with fd, buffered-byte, thread, RSS, and PSI telemetry.

### 3.4 Perpetuator P1 — async mutex across deadline-free RPC

`LinuxContainer` has one `AsyncMutex<State>`. Both exec overloads await `dialAgent()` while holding it, and `statistics()` holds it across dial, RPC, and graceful connection close. (`hydrangea/third_party/containerization/Sources/Containerization/LinuxContainer.swift:136`, `hydrangea/third_party/containerization/Sources/Containerization/LinuxContainer.swift:904-987`, `hydrangea/third_party/containerization/Sources/Containerization/LinuxContainer.swift:1031-1049`, `hydrangea/third_party/containerization/Sources/Containerization/LinuxContainer.swift:1366-1378`)

`AsyncMutex` has no deadline, cancellation handler, or canceled-waiter removal. A canceled waiter can later acquire the mutex and run its body. (`hydrangea/third_party/containerization/Sources/ContainerizationExtras/AsyncMutex.swift:17-58`)

**Symptoms produced.** Once any stats or dial operation hangs, later spawns, samples, diagnostics, and lifecycle calls queue indefinitely. Established stdio does not use the mutex, so this perpetuates rather than initiates mid-turn cessation.

### 3.5 Perpetuator P2 — no comprehensive deadlines

`containerStatistics`, `createProcess`, and `startProcess` use default gRPC call options; `Vminitd.close()` starts graceful shutdown and then waits unboundedly for `connectionTask`. `deleteProcess` has a 30-second deadline. `waitProcess` can accept a timeout, but ordinary `ContainerizedProcessHandle` waiting calls `process.wait()` with the default `nil`; only container shutdown passes five seconds. (`hydrangea/third_party/containerization/Sources/Containerization/Vminitd.swift:37-68`, `hydrangea/third_party/containerization/Sources/Containerization/Vminitd.swift:103-110`, `hydrangea/third_party/containerization/Sources/Containerization/Vminitd.swift:224-266`, `hydrangea/third_party/containerization/Sources/Containerization/Vminitd.swift:292-341`, `Sources/NucleicCore/Container/ContainerizedProcessHandle.swift:54-62`, `hydrangea/third_party/containerization/Sources/Containerization/LinuxContainer.swift:807-816`)

The VM adds a second unbounded `AsyncLock`: `dialAgent`, ordinary `dial`, and lifecycle operations await Virtualization work while holding it. A wedged VZ connect can block all later dials for that VM even after the outer mutex is narrowed. (`hydrangea/third_party/containerization/Sources/Containerization/VZVirtualMachineInstance.swift:99-140`, `hydrangea/third_party/containerization/Sources/Containerization/VZVirtualMachineInstance.swift:241-295`, `hydrangea/third_party/containerization/Sources/ContainerizationExtras/AsyncLock.swift:19-60`)

**Symptoms produced.** Boundary black holes remain immortal, retain reservations and connections, and feed P1.

### 3.6 Perpetuator P3 — watchdog fate-sharing

The first-output watchdog is armed only after exec and prompt delivery. A hang inside `sandbox.exec` has no watchdog. When the watchdog does fire, its handler first calls `diagnoseContainerKill`, whose two statistics calls have no deadline; only afterward does it signal the process and force-close streams. (`Sources/NucleicCore/Claude/ClaudeCodeBackend.swift:1174-1276`, `Sources/NucleicCore/Claude/ClaudeCodeBackend.swift:1443-1498`, `Sources/NucleicCore/Container/ContainerEngine.swift:999-1018`)

**Symptoms produced.** The exact hang that should trigger containment can also prevent the watchdog from reaching containment or from emitting a visible error.

### 3.7 Perpetuator P4 — telemetry single-flight latch

The usage probe has neither a timeout nor a `defer` reset, and one container is sampled at a time. (`Sources/NucleicCore/AppStore.swift:7574-7588`, `Sources/NucleicCore/Container/ContainerManager.swift:472-484`)

**Symptoms produced.** One hung sample retains the last CPU/RAM values and suppresses all later refreshes while the container remains reported running.

### 3.8 Perpetuator P5 — idle-gated, un-forceable recovery

Recovery waits up to about ten minutes for `active[name]` to reach zero and then refuses restart if it remains nonzero. The count decrements only during backend teardown; a turn suspended in exec or streaming never reaches it. (`Sources/NucleicCore/Container/ContainerManager.swift:293-320`, `Sources/NucleicCore/Container/ContainerManager.swift:398-401`, `Sources/NucleicCore/Container/ContainerManager.swift:509-560`, `Sources/NucleicCore/Container/ContainerManager.swift:611-621`, `Sources/NucleicCore/Claude/ClaudeCodeBackend.swift:1413-1427`)

Normal restart is not a force lane: `ContainerEngine.restart` awaits `stop`, engine stop awaits `LinuxContainer.stop`, and `LinuxContainer.stop` begins by acquiring the same state mutex. (`Sources/NucleicCore/Container/ContainerEngine.swift:780-826`, `hydrangea/third_party/containerization/Sources/Containerization/LinuxContainer.swift:760-871`)

**Symptoms produced.** Hung turns permanently veto recovery, and an attempted normal restart can join the mutex queue and become another lifecycle barrier.

### 3.9 Missing detector — no independent correlation or heartbeat

The guest starts the poller thread into a local variable and never retains, probes, or restarts it. There is no guest-to-host heartbeat from that thread. (`hydrangea/third_party/containerization/vminitd/Sources/VminitdCore/ProcessSupervisor.swift:55-82`)

Current monitors reason per process or per spawn. No component computes the defining signature “multiple sessions in the same container became output-idle at approximately the same time.” Recovery deduplicates reports by container name but does not interpret the pile-up as evidence. (`Sources/NucleicCore/Container/ContainerManager.swift:44-47`, `Sources/NucleicCore/Container/ContainerManager.swift:529-560`)

---

## 4. Why prior fixes did not stick

The intervention history is a pendulum between host shared executors and the guest shared relay. Approximately twenty distinct changes were made; four incident clusters found concrete root causes, while many others improved detection or one call site. The structural shared resources remained.

| Date | Intervention / incident | Result | Evidence |
| --- | --- | --- | --- |
| 07-09 | Revalidate a cached approval listener | Self-healed one dead-listener shape | `6ecef44a0` |
| 07-10–13 | Expansion-freeze and hang-detection tuning | Detection only | `e21e44fc0`, `d0ef4f8ba`, `e03aa8d00` |
| 07-13 | Nonblocking stdio, bounded delete, start offload | Blast-radius containment | `hydrangea/third_party/containerization/PATCHES.md:51-79`, `hydrangea/third_party/containerization/PATCHES.md:147-154` |
| 07-13 | Call `LinuxProcess.delete()` after each turn | Root cause: per-turn connection/task/guest-record leak | `Sources/NucleicCore/Container/ContainerizedProcessHandle.swift:54-73` |
| 07-13 | Per-exec cgroups and optional memory ceiling | Resource containment; runtime caveat remained | `hydrangea/third_party/containerization/PATCHES.md:156-185` |
| 07-14 | Shutdown-before-close fd lifetime | Root cause: stale read on a recycled fd | `Sources/NucleicCore/Claude/MCPApprovalServer.swift:4418-4428` |
| 07-15 | Accept-loop, relay, proxy, backlog, recovery work | Fixed black-hole listener/leak shapes; recovery still fate-shared | `hydrangea/third_party/containerization/PATCHES.md:81-101`, `hydrangea/third_party/containerization/PATCHES.md:187-206` |
| 07-17–22 | ToolSearch, chat-stall, VM-exec diagnostics | Detection/UI changes | `fcc4916c0`, `b306e3e64`, `41a6cc536`, `0960eebd8` |
| 07-28 | Move main-actor lock reconciliation work | Root cause in host responsiveness | `9828a470e` |
| 07-28 | Add guest EAGAIN backpressure | Containment that exposed the shared-counter spin | `hydrangea/third_party/containerization/PATCHES.md:208-237` |
| 07-28/29 | Per-direction splice state, lossless teardown, fd generations | Root cause for `-nucleic4` poller spin; deployed as `-nucleic5` | `hydrangea/third_party/containerization/PATCHES.md:239-299`, `Sources/NucleicCore/Container/ContainerEngine.swift:225-231` |
| 07-28 | Move Git/Transcript/stdin blocking work off cooperative executors | Root causes in shared pool starvation | `ef0a4f63a`, `e90b405da`, `hydrangea/third_party/containerization/PATCHES.md:301-308` |
| 07-28 | Replace per-VM event-loop groups with one four-thread group | Fixed thread proliferation | `Sources/NucleicCore/Container/ContainerEngine.swift:336-342` |
| 07-28–08-04 | Main-thread cost, transcript folding, alerts | Symptom relief and detection | `2fab493f8`, `b925c29df`, `f784dcea2` |
| 08-03 | Remove `.utility` QoS clamp after 3.2× slowdown | Example of a stall fix causing timeout fallout | `848a351fe`, `e756bd5a1` |

Two bug shapes repeated across layers: stale fd numbers first appeared in the host approval socket and later in guest epoll registrations; backpressure added for one incident made a latent cross-direction counter spin reachable. (`Sources/NucleicCore/Claude/MCPApprovalServer.swift:4418-4428`, `hydrangea/third_party/containerization/PATCHES.md:239-299`)

The recurring fate-sharing loop is:

```text
initiating control or data-plane wedge
        -> in-flight turns stop emitting
        -> stats/dial hangs under LinuxContainer.state
        -> new execs and telemetry queue
        -> watchdog diagnosis queues on statistics
        -> hung turns retain active counts
        -> idle-gated recovery declines to act
        -> normal restart waits on the same state mutex
        -> permanent observed triad
```

Fixing only the next blocking handler leaves this loop intact.

---

## 5. Design principles

These are implementation invariants.

1. **Mid-turn continuity is primary.** A change is insufficient if it bounds spawn but leaves established control/model or stdio traffic with container-wide fate sharing.
2. **No lock across boundary I/O.** Network, vsock, gRPC, filesystem, pipe, process, and Virtualization operations happen outside protected closures.
3. **Use reserve–perform–commit.** Reserve an operation and generation under a short lock, perform external work unlocked, then commit only if both still match.
4. **Every boundary has a deadline.** Lock acquisition, dial, RPC, framing, stream idle, process create/start/wait, and shutdown cannot be infinite.
5. **Timeout cancels underlying work.** Close the fd/channel, cancel the RPC, remove its continuation, and release its reservation.
6. **Monitoring does not share fate.** Detection must not require container state, vminitd gRPC, telemetry, the socket-service pool, or the Swift cooperative executor.
7. **Recovery does not require eventual idleness.** Idleness is a graceful opportunity, never a veto after generation death is confirmed.
8. **One exec cannot block siblings.** Startup, stdio, cancellation, accounting, and buffering are independently bounded.
9. **Control relays are separate from exec stdio.** A regression in one reactor cannot capture both planes.
10. **No parked thread per idle connection.** Human approvals suspend bounded tasks, not blocking socket reads.
11. **Every queue has a limit and overload contract.** Pause, reject retryably, or terminate explicitly; never accept into a black hole.
12. **Control work has reserved capacity.** Health, accepts, process control, and telemetry are not starved by model SSE or stdout.
13. **Failure is generation-scoped.** Late completions from an old generation are discarded and cleaned up.
14. **Cleanup owns fd identity.** Close once, carry registration generations, and test descriptor reuse.
15. **Long operations use renewable leases.** Process waits, approvals, and model streams renew bounded transport intervals while their owners remain active.
16. **Cross-session silence in one container is a first-class health signal.** Correlation is evidence, not duplicated noise.
17. **Phase and age are observable.** A spawn reports reserving, dialing, creating, connecting stdio, starting, awaiting init, or running.
18. **Overload and timeout are visible.** The user sees an accurate retryable outcome, never a false success placeholder.

---

## 6. Concrete changes

### A. Bound and isolate the control-plane chain

#### A1. Event-driven host socket services

**Files**

- `Sources/NucleicCore/Claude/MCPApprovalServer.swift`
- `Sources/NucleicCore/Claude/ClaudeTokenProxy.swift`
- preferably one new shared nonblocking HTTP transport used by both

**Mechanism**

Replace AF_UNIX blocking `read`/`send` and global-queue accept sources with nonblocking channels on a dedicated two-thread SwiftNIO event-loop group. Listening sockets must be nonblocking, accept must drain to `EAGAIN`, and event-loop handlers must perform framing only. Business logic runs outside event loops.

Maintain at most one pending read per connection. Preserve HTTP response order, but stop reading once eight requests are queued behind earlier responses. An approval handler may remain suspended; its socket state is bounded and consumes no parked thread.

Introduce explicit limits from one policy object. Every value below is an initial, tunable value:

| Limit | Initial value | Overload behavior |
| --- | ---: | --- |
| Connections per container service | 128 | accept then `503 Connection: close`, or refuse before adoption |
| Connections per bearer token | 8 | `429` with retry hint |
| In-flight handlers per token | 16 | pause reads, then `429` |
| In-flight handlers globally | 256 | `503`; emit health pressure event |
| Pipelined requests per connection | 8 | pause reads |
| Request bytes | retain 4 MiB MCP ceiling | close malformed/oversized peer |
| Buffered output per connection | 1 MiB | stop producer; close after idle deadline |
| Header idle | 15 s | close with typed timeout |
| Body idle | 30 s | close with typed timeout |

For SSE approvals, event-loop timers emit keepalives only when the output buffer is below the high watermark. Canceling a token cancels its handler tasks, releases admission reservations, and closes associated streams without waiting for a final flush.

For `ClaudeTokenProxy`, use these tunable initial limits: 64 KiB maximum request headers, 32 MiB maximum request body, 30-second upstream-header deadline, 90-second renewable SSE idle lease, 4 MiB downstream-output high watermark, and 1 MiB low watermark. Suspend upstream production at 4 MiB and resume below 1 MiB; 90 seconds without progress cancels both directions. One connection still maps to one Anthropic request. The proxy listener allows 64 connections and 64 in-flight handlers per bearer token, not the 8 and 16 in the table above: every containerized agent sends the same staged access token to the one proxy listener, so a per-token cap there is a cap on the whole app, and the 128-connection service cap, the 256-handler global cap and the buffered-input budget are what bound descriptors and memory. A request refused by one of these local limits carries a JSON body that names the local limit and the listener, so it is not mistaken for a rate limit from the model provider.

**Phase-1 acceptance:** 128 idle clients per service leave process thread count effectively flat; an indefinitely held approval consumes no blocked reader; the 129th client fails fast at the explicit per-service cap.

#### A2. Bound the in-guest Node bridge

**File**

- `containers/nucleic-sandbox/control-bridge.js`

**Mechanism**

Track active connections separately for control and proxy forwarders. Use these tunable initial values: 256 concurrent connections total, a five-second upstream-connect timeout, and a 60-second idle lease renewed by traffic. Pause the TCP listener at 256 connections. Preserve Node stream backpressure and resume a paused source only after the destination's queued writable bytes fall below the 64 KiB low watermark. Close half-open pairs as one unit; log cap, active count, lifetime, bytes, and close reason.

Keep `socket.pipe` backpressure. Do not buffer HTTP bodies in the bridge and do not multiplex unrelated clients onto one byte stream.

#### A3. Separate guest control relays from exec stdio

**Files**

- `hydrangea/third_party/containerization/vminitd/Sources/VminitdCore/ProcessSupervisor.swift`
- `IOPair.swift`
- `VsockProxy.swift`
- `OSFile+Splice.swift`
- `PATCHES.md`

**Mechanism**

Split the singleton into a process registry/reaper, one control-relay reactor, and one bounded reactor per exec. A blocked exec reactor affects only that exec; control traffic never shares an epoll loop with stdout/stderr. If an intermediate fixed reactor pool is required for rollout, shard by exec identity and reserve an exclusive control shard, but retain per-exec reactors as the final invariant.

Every pump invocation gets a byte/syscall budget, then re-arms itself so another registration runs. Treat any failure to apply `O_NONBLOCK` as fatal for that connection; close it before registration. Make proxy backend connect nonblocking with a deadline.

### B. Deadlines everywhere and lock-scope reduction

#### B1. Synchronous-only state gates

**Files**

- `hydrangea/third_party/containerization/Sources/ContainerizationExtras/AsyncMutex.swift`
- `hydrangea/third_party/containerization/Sources/ContainerizationExtras/AsyncLock.swift`
- `hydrangea/third_party/containerization/Sources/Containerization/LinuxContainer.swift`
- `hydrangea/third_party/containerization/Sources/Containerization/VZVirtualMachineInstance.swift`
- `hydrangea/third_party/containerization/Sources/Containerization/VirtualMachineInstance.swift`
- `Sources/NucleicCore/Container/ContainerEngine.swift`
- `Sources/NucleicCore/Container/ContainerManager.swift`
- `hydrangea/third_party/containerization/PATCHES.md`

Change protected closures to synchronous functions, making `await` under the lock unrepresentable. Waiters carry IDs and deadlines; cancellation removes the waiter before resuming it. Do not retain an async-lock escape hatch.

For `LinuxContainer.exec`:

1. lock: validate `.started`, reserve `(execID, operationID, generation)`, snapshot the VM;
2. unlock: dial with deadline and build `LinuxProcess`;
3. lock: commit only if reservation and generation match;
4. on stale commit: close the new agent and return `staleGeneration`.

For `statistics`, snapshot `(vm, containerID, generation)` and perform dial/RPC/close unlocked; it has no state to commit. Apply the same reserve–perform–commit shape to signal, resize, close-stdin, filesystem operations, process removal, and lifecycle transitions.

For `VZVirtualMachineInstance`, replace the async lock with a short lifecycle gate, generation, and in-flight dial leases. Dials run outside the gate. Stop first marks the generation stopping, rejects new dials, waits only a short grace for existing leases, then proceeds.

#### B2. Central deadline policy

**Files**

- `hydrangea/third_party/containerization/Sources/Containerization/Vminitd.swift`
- `hydrangea/third_party/containerization/Sources/Containerization/LinuxProcess.swift`
- `hydrangea/third_party/containerization/Sources/Containerization/VZVirtualMachineInstance.swift`
- `Sources/NucleicCore/JSONRPCConnection.swift`
- `Sources/NucleicCore/Container/ContainerEngine.swift`
- `Sources/NucleicCore/Claude/MCPApprovalServer.swift`
- `Sources/NucleicCore/Claude/ClaudeTokenProxy.swift`

Use one monotonic `DeadlinePolicy`; generated gRPC calls must be reachable only through a helper requiring an operation class and absolute deadline. Every bound below is an initial, tunable value, not a range:

| Operation | Initial bound | Expiry action |
| --- | ---: | --- |
| State-gate warning | 1 s | emit invariant warning while the waiter remains pending |
| State-gate acquisition | 5 s | remove waiter, invariant failure event |
| VZ/vsock/agent dial | 3 s | cancel connect, close fd |
| Statistics | 2 s | cancel RPC, force-close connection |
| `createProcess` | 10 s | cancel and delete reservation/partial exec |
| `startProcess` | 15 s | kill partial `vmexec`, delete exec |
| Signal/resize/close-stdin | 3 s | cancel, typed timeout |
| `deleteProcess` | retain 30 s initially | force-close agent |
| Agent graceful close | 3 s | force transport shutdown |
| `waitProcess` | 30 s renewable | deadline means still running; renew while lease lives |
| Filesystem/config RPC | 10 s | cancel, typed timeout |
| JSON-RPC request | 20 s | remove pending continuation, close peer |
| HTTP headers | 15 s | close peer |
| HTTP body | 30 s | close peer |
| Proxy upstream headers | 30 s | `502` and cancel upstream |
| Awaiting first output / `system/init` | 60 s | settle run with phase timeout; contain exec if present |
| Model/SSE idle | 90 s renewable | cancel upstream and downstream |

Timeout tests must assert that fd count, pending continuations, reservations, and guest records return to baseline. Racing timeout against success must resume each continuation exactly once.

`JSONRPCConnection.request` stores method, owner, timer ID, and deadline with each pending continuation. Timeout removes the entry before resuming. Replace the unbounded notification stream with a fixed buffer; overflow terminates explicitly rather than dropping protocol state.

### C. Guest robustness

#### C1. Asynchronous create and bounded stdio preparation

**Files**

- `hydrangea/third_party/containerization/vminitd/Sources/VminitdCore/ManagedContainer.swift`
- `ManagedProcess.swift`
- `StandardIO.swift`
- `TerminalIO.swift`
- `Server+GRPC.swift`

Reserve `ExecSlot.creating(operationID)` on the actor, then perform bundle writes, pipes, and concurrent stdio connects on a bounded blocking pool. Each connect has its own deadline. Register all I/O only after every configured stream succeeds, then commit `ExecSlot.ready` if the reservation matches. Failure closes every socket, pipe, epoll entry, cgroup, and bundle fragment.

Refactor `ManagedProcess.startBlocking` into a single-flight state machine. Do not hold the process mutex across `Command.start`, sync/ack/error pipe reads, cgroup work, or error-pipe EOF. Closing handshake fds must cancel a timed-out start.

#### C2. Fix the SIGCHLD convoy

**Files**

- `hydrangea/third_party/containerization/vminitd/Sources/VminitdCore/ProcessSupervisor.swift`
- `ManagedProcess.swift`

The present problem is an unbounded convoy, not a classical lock-order inversion: the supervisor releases its mutex before `process.start`, so no reverse cycle exists. However, a process is registered before start; SIGCHLD can hold the supervisor mutex while `proc.pid` waits for the starting process's mutex, which is held across deadline-free pipe reads. (`hydrangea/third_party/containerization/vminitd/Sources/VminitdCore/ProcessSupervisor.swift:138-180`, `hydrangea/third_party/containerization/vminitd/Sources/VminitdCore/ManagedProcess.swift:181-309`)

Replace the process array with a pid-keyed registry and bounded early-exit table:

1. start process without supervisor mutex;
2. once pid is known, consume an early exit or register `[pid: process]` under the mutex;
3. SIGCHLD reaps, removes matches or records unmatched statuses under the mutex;
4. call `setExit` outside the mutex;
5. age out unmatched statuses and log an invariant event.

#### C3. Remove self-throttling and instrument pressure

**Files**

- `hydrangea/third_party/containerization/vminitd/Sources/VminitdCore/AgentCommand.swift`
- `MemoryMonitor.swift`
- host health-message plumbing

Remove PID 1's fixed `memory.high = 80 MiB` or set it to `max`; retain meaningful `memory.low`/`memory.min`. Report memory current/events, PSI, fd count, connection count, and reactor lag to the host. Use measured warning thresholds and force replacement on sustained loss of progress, not a low hard cap.

Increase guest gRPC event-loop width only after blocking work is removed. Reserve health/ping capacity so create/start bursts cannot exclude it.

### D. Independent detection and forced recovery

#### D1. Watch the entire spawn transaction

**Files**

- `Sources/NucleicCore/Claude/ClaudeCodeBackend.swift`
- `Sources/NucleicCore/Container/ContainerManager.swift`
- `Sources/NucleicCore/Container/ContainerEngine.swift`

Create and arm `SpawnAttempt` before the first container await. Record generation, reservation ID, phase, phase start, optional handle/pid, and first-output flag. Race each phase against policy. If timeout wins before a handle exists, cancel boundary work and release the lease. If a handle exists, kill that exec and close its streams.

Settle the run with a typed, recoverable error naming the phase and duration **before** best-effort diagnostics. Statistics must never precede containment or error delivery.

#### D2. Mid-turn liveness and cross-session correlation

**Files**

- `Sources/NucleicCore/Claude/ClaudeCodeBackend.swift`
- `Sources/NucleicCore/Container/ContainerizedProcessHandle.swift`
- `Sources/NucleicCore/Container/ContainerManager.swift`

Each active turn publishes monotonic timestamps for raw stdout/stderr, decoded events, pending tool/control requests, and expected model activity. The initial, tunable expected-activity idle lease is 90 seconds. Output-idle alone is not failure, because approvals and tools may legitimately wait.

`ContainerManager` maintains a per-generation correlation window. Use an initial, tunable `K = 3`; fewer than three active sessions cannot produce a container-wide correlation signal. If at least `K` sessions in one container exhaust their expected-activity leases with silence onsets falling within a ten-second window, elevate the generation to suspect immediately. Record each session's last event type so diagnosis can distinguish control waits from raw transport cutoff.

In Phase 1 this detector runs in **error-surfacing mode**: correlation files one generation health event, displays a shared-container-stall banner on every affected run, and settles every affected in-flight run with a recoverable stall error. It also starts independent fresh-channel probes, but correlation alone cannot authorize automatic replacement. One silent exec without correlated sibling cessation remains exec-scoped.

Phase 2 may use correlation to authorize automatic replacement only after the independent poller heartbeat and fresh-channel health evidence in D3 are available. A single silent exec with a fresh heartbeat and progressing siblings still remains exec-scoped.

#### D3. Poller heartbeat and host deadman

**Files**

- `hydrangea/third_party/containerization/vminitd/Sources/VminitdCore/ProcessSupervisor.swift`
- `hydrangea/third_party/containerization/Sources/ContainerizationOS/Linux/Epoll.swift`
- guest/host vsock configuration plumbing
- `hydrangea/third_party/containerization/Sources/Containerization/VZVirtualMachineInstance.swift`
- `Sources/NucleicCore/Container/ContainerEngine.swift`

Create a dedicated, non-gRPC vsock channel at VM creation. Register a `timerfd` with a one-second periodic interval in the same epoll set used by `ProcessSupervisor`; when that fd becomes readable, the poller's normal event-dispatch path drains it and emits a fixed-size nonblocking heartbeat containing generation, sequence, loop-progress counter, active exec count, and pressure flags. Keep `epoll_wait`'s infinite timeout: changing it to a one-second timeout would expose the current empty-result termination bug on the first idle interval. (`hydrangea/third_party/containerization/vminitd/Sources/VminitdCore/ProcessSupervisor.swift:63-70`, `hydrangea/third_party/containerization/Sources/ContainerizationOS/Linux/Epoll.swift:159-176`) The heartbeat channel is not an `IOPair` or `VsockProxy` registration on the exec/control relay it monitors, and a full or broken heartbeat fd must be recorded and skipped rather than blocking the poller.

In `ProcessSupervisor.swift`, replace `events.isEmpty { return }` with `continue` and a log-once invariant event. In `Epoll.swift`, replace the `preconditionFailure` on an unexpected `epoll_wait` error with a reported error result; `ProcessSupervisor` must publish a fatal poller-health event and exit the loop cleanly, allowing the host deadman to recover the generation rather than trapping PID 1.

A dedicated host thread receives heartbeat records and owns a monotonic deadman. It does not use `DispatchQueue.global` or Swift's cooperative executor. Three missed one-second heartbeats mark the poller suspect, with explicit pause/sleep/wake grace. A separate two-second fresh-channel gRPC ping distinguishes poller-dead, gRPC-dead, and whole-VM failure.

#### D4. Emergency stop lane and generation leases

**Files**

- `hydrangea/third_party/containerization/Sources/Containerization/VZVirtualMachineInstance.swift`
- `hydrangea/third_party/containerization/Sources/Containerization/VirtualMachineInstance.swift`
- `Sources/NucleicCore/Container/ContainerEngine.swift`
- `Sources/NucleicCore/Container/ContainerManager.swift`

Retain an `EmergencyVMHandle` before exposing a live container. It owns the underlying VM reference, required VZ queue, generation, and once-state. It can request hard stop without `LinuxContainer.state`, `VZVirtualMachineInstance.lock`, vminitd, statistics, or normal engine lifecycle actors.

**Phase-1 interim replacement protocol, before turn leases and heartbeat.** Track every session attached to the generation represented by the emergency handle. Automatic replacement requires both halves of this initial, tunable evidence quorum:

1. three consecutive failures of an independent gRPC ping, each made over a newly opened agent/vsock channel with a two-second deadline and one-second spacing; and
2. phase timeouts from at least two distinct `SpawnAttempt`s in the same generation within a 30-second window.

Cross-session silence correlation starts these probes and surfaces errors but does not satisfy either half of the quorum. Once the quorum is met, freeze admission, snapshot every session attached to that generation, and deliver each an accurate, recoverable “container restarted after health failure” outcome before invoking the emergency stop. At that point the name-based active count becomes advisory: Phase 1 does not wait for `active == 0`. This accepts a small risk of interrupting a genuinely slow sibling; generation-scoped notification plus the limit of two automatic replacements per container per ten minutes bounds the impact. Emergency stop must be requested within 15 seconds after quorum.

**Phase-2 steady-state protocol.** Replace name-based integer activity with `ContainerTurnLease(container, generation, UUID)`. Completion is idempotent. Force replacement invalidates every lease in the dead generation; late teardown becomes a no-op rather than preserving a positive active count.

The Phase-2 escalation ladder is:

1. mark generation suspect and freeze new admission;
2. inspect heartbeat age and issue a deadline-bound fresh-channel ping;
3. if planes are healthy, contain only the silent exec;
4. allow a fixed five-second grace for resumed progress;
5. if heartbeat is stale, ping fails, or independent spawn failures repeat, invalidate generation leases;
6. emit a recoverable outcome to every affected session;
7. invoke emergency stop and start a replacement generation;
8. rate-limit to two automatic replacements per container per ten minutes.

`active > 0` never vetoes a confirmed replacement. In Phase 2, generation leases plus the poller heartbeat and fresh-channel evidence replace the interim spawn/probe quorum; they allow the cross-session correlator to participate in automatic replacement while protecting healthy generations. Evidence quorum and rate limiting prevent one slow probe from killing healthy work.

#### D5. Correct telemetry semantics

**Files**

- `Sources/NucleicCore/AppStore.swift`
- `Sources/NucleicCore/Container/ContainerManager.swift`
- `Sources/NucleicCore/Container/ContainerEngine.swift`

Wrap the probe in an overall timeout and clear `controlUsageProbe` in `defer` on success, error, cancellation, or timeout. Associate results with generation and request ID so late samples cannot overwrite newer ones.

Sample containers concurrently with independent deadlines. Store timestamp and state: live, stale, unavailable. Showing stale as stale is a correctness fix, not a placeholder; it accurately reports that the reading is old. Telemetry failure contributes health evidence but never restarts a container by itself.

---

## 7. What not to do

1. Do not insert an optimistic “Session started” transcript row. Only decoded `system/init` proves start.
2. Do not merely raise the 60-second first-output timeout.
3. Do not wrap another blocking call in an unbounded `Task.detached` or global-queue block.
4. Do not increase global GCD thread count or move accepts to another global QoS.
5. Do not use an unbounded overcommit queue as the final socket design.
6. Do not call statistics before a watchdog settles the affected run.
7. Do not retain `waitUntilIdle` as a hard recovery prerequisite.
8. Do not restart on one slow telemetry or spawn sample.
9. Do not cancel only the Swift task while leaving an fd, RPC, continuation, or guest operation live.
10. Do not add guest NIO threads while blocking work remains on the event loop.
11. Do not retain one guest reactor for both control and exec stdio.
12. Do not remove coarse locks without operation IDs and generations.
13. Do not leave control/data `AsyncStream`s unbounded under a “never drop” policy.
14. Do not treat a larger listen backlog as overload control.
15. Do not silently replace a generation; affected sessions need an accurate retryable outcome.
16. Do not place Nucleic recovery policy in the vendored framework; keep only generic concurrency, cancellation, and emergency-stop primitives there.

---

## 8. Sequencing and release gates

### Phase 1 — initiator-side containment and escape paths

Land these in this order:

1. event-driven, bounded MCP and token-proxy host services with accept off the global pool;
2. Node bridge connection caps, dial deadlines, and idle leases;
3. centralized deadlines on VZ dial, statistics, create, start, signal, close, and agent close;
4. move statistics fully outside `LinuxContainer.state`, then move exec dial out with generation validation;
5. arm spawn watchdog before `sandbox.exec` and emit phase-specific real errors;
6. add telemetry timeout, `defer` reset, generation checks, and stale display;
7. retain the emergency VM handle and implement D4's interim quorum: three consecutive independent fresh-channel probe failures plus timeouts from two distinct spawn attempts within 30 seconds; once met, notify every attached session, treat active count as advisory, and emergency-stop without waiting for idle;
8. activate the 90-second per-session expected-activity idle lease and the initial, tunable `K = 3` cross-session correlator in **error-surfacing mode**: correlated silence onsets within ten seconds display a stall banner, settle every affected in-flight run with a recoverable error, and file the generation health event;
9. add fd/thread/connection/buffer/phase telemetry. Automatic replacement based on the correlator remains disabled until Phase 2 heartbeat evidence is available.

**Release gate**

- A hung statistics RPC cannot delay a new exec.
- A hung dial/create/start settles with a phase timeout and releases resources.
- A held approval parks no host thread.
- Idle-connection storms hit an explicit cap without starving accepts.
- If `K` sessions exhaust the 90-second expected-activity lease with silence onsets within ten seconds, every affected run receives a visible recoverable stall outcome and the generation health event is filed; this signal alone does not restart Phase 1 containers.
- Telemetry resets after timeout and never presents stale values as live.
- When three consecutive independent fresh-channel probes fail and two distinct spawn attempts time out within 30 seconds, every attached session receives a recoverable restart outcome and emergency stop is requested within 15 seconds of quorum, without the normal mutex or an `active == 0` prerequisite.

### Phase 2 — guest structural isolation

1. complete reserve–perform–commit across container and VZ lifecycle operations;
2. introduce generation-scoped turn leases;
3. split guest control relay, per-exec stdio reactors, and process reaper;
4. make `createExec` asynchronous with bounded admission;
5. remove pipe and cgroup work from `ManagedProcess.state`;
6. replace the SIGCHLD array scan with pid registry plus early-exit table;
7. implement poller heartbeat and dedicated host deadman;
8. make `fcntl` failure fail closed and add poller fairness budgets;
9. remove the fixed PID-1 `memory.high` and add pressure telemetry;
10. publish, canary, and pin a new vminit image; document rollback in `PATCHES.md`.

**Release gate**

- Blocking one exec reactor affects exactly one exec.
- Control traffic and sibling stdio retain bounded latency.
- SIGCHLD races deliver every exit once without blocking new starts.
- Stale poller heartbeat causes bounded replacement without an idle prerequisite; heartbeat plus generation leases replace Phase 1's interim spawn/probe evidence model and permit correlated cessation to drive automatic recovery.
- A 24-hour soak has stable fd, thread, task, buffer, and vminitd-memory slopes.

### Phase 3 — preventive enforcement

1. make synchronous-only protected closures the public API;
2. require deadline arguments in gRPC and JSON-RPC wrappers;
3. forbid unbounded streams/queues on control and data paths;
4. add CI checks for direct generated gRPC calls outside the wrapper;
5. add descriptor-reuse, cancellation-race, and lock-state tests;
6. run real-container concurrency tests on required macOS hardware;
7. run nightly fault-injection and long soak jobs;
8. publish dashboards for spawn phase age, silence correlation, heartbeat age, reactor lag, fd/thread/task counts, buffered bytes, vminitd memory/PSI, and forced replacements;
9. upstream generic framework changes and reduce the local patch set when accepted.

**Release gate**

- CI rejects new deadline-free boundary calls and unbounded control queues.
- Nightly injection demonstrates bounded detection, containment, and cleanup for every shared plane.

---

## 9. Validation and incident diagnostics

### 9.1 Shared-container load harness

Use the existing `Sources/fake-claude` executable target and its real stdio/MCP contract tests as the agent. (`Package.swift:191`, `Package.swift:332`, `Sources/fake-claude/FakeClaude.swift:148`, `Tests/NucleicCoreTests/FakeClaudeContractTests.swift:7-13`)

The macOS integration harness should:

1. start one warm shared control container;
2. launch 32 fake sessions behind a barrier, then test 64 where hardware permits;
3. run multiple turns with MCP initialize/list/call, approvals, stdout/stderr, and proxy SSE;
4. sample statistics every two seconds;
5. record per-phase spawn latency, last-event type, fd/thread/task/buffer counts, and guest pressure;
6. run at least 1,000 exec lifecycles in soak mode.

Healthy assertions:

- every session emits a real `sessionStarted` event;
- warm spawn p99 is below five seconds at 32 sessions and no healthy spawn exceeds ten seconds;
- statistics settles within two seconds with no freshness gap above five seconds;
- an approval wait does not materially alter sibling spawn latency;
- the Node bridge admits at most 256 concurrent connections, expires an idle connection after 60 seconds, and resumes a paused source only below 64 KiB queued output;
- the token proxy rejects request headers above 64 KiB and bodies above 32 MiB, pauses downstream output at 4 MiB, resumes below 1 MiB, and expires a 90-second no-progress SSE lease;
- fd, thread, task, connection, buffered-byte, and vminitd-memory counts return near baseline;
- no unexplained 137, orphan exec, or missing final line remains.

### 9.2 Fault injection

Inject at the actual boundaries:

| Fault | Required assertion |
| --- | --- |
| Never-completing agent/VZ dial | one exec times out; sibling execs and stats continue; reservation/fds return |
| `waitProcess` remains pending | its 30-second lease expires as “still running”; an active owner can renew it without duplicating completion |
| JSON-RPC peer never answers | request fails at 20 seconds; pending continuation and timer are removed exactly once |
| Agent emits no `system/init` | run settles at 60 seconds with an awaiting-first-output/init phase error; no synthetic session-start event appears |
| Hung statistics RPC | sample becomes stale; latch resets; new execs are unaffected |
| Hung `createProcess` or `startProcess` | phase timeout cancels work and deletes partial guest state |
| Wedged one exec's stdin/stdout | only that exec backpressures; control, heartbeat, telemetry, siblings continue |
| Block one exec reactor | blast radius is one exec |
| Block the control reactor | Phase 1 correlation surfaces affected-run errors and files health evidence; Phase 2 heartbeat evidence permits bounded replacement |
| Fail `fcntl(O_NONBLOCK)` | connection fails closed before poller registration |
| Idle host connection storm | host thread count stays flat; cap produces fail-fast overload |
| Slow proxy downstream | upstream pauses at watermark; bytes stay bounded; siblings continue |
| Proxy SSE makes no progress | its renewable 90-second idle lease expires and both directions close |
| SIGCHLD before/during pid registration | exactly one exit, no zombie, no blocked starts |
| Rapid fd reuse | stale callbacks never affect a new channel |
| vminitd memory pressure | pressure is measured; no permanent `memory.high` throttle |

Add the initiating-plane tests explicitly:

1. stop or freeze `control-bridge.js` during active turns;
2. accept but never answer on the host MCP socket;
3. stall the token proxy's upstream model response;
4. cut raw stdio/vsock delivery independently of control traffic.

For each control-chain wedge, assert:

- after the 90-second expected-activity lease, correlated silence onsets across `K` sessions within ten seconds give each affected in-flight run a visible stall/timeout outcome rather than a silent hang;
- blast radius is bounded while evidence is gathered;
- the cross-session correlator files its generation health event within the ten-second correlation window once leases expire;
- the last-event classification points to pending control/model activity;
- in Phase 1, correlation alone never restarts the generation; three consecutive independent fresh-channel probe failures plus two distinct spawn-attempt timeouts within 30 seconds notify every attached session and request emergency stop within 15 seconds of quorum without `active == 0`;
- in Phase 2, stale heartbeat plus fresh-channel evidence can replace the generation without the interim spawn-timeout requirement.

### 9.3 Discriminating diagnostics for the next live incident

Capture before restarting where possible:

1. **Host spindump:** count threads parked in `read` at `Sources/NucleicCore/Claude/MCPApprovalServer.swift:4469` and `Sources/NucleicCore/Claude/ClaudeTokenProxy.swift:696`; record root-queue total and blocked sends.
2. **Blast radius:** test whether a second control container, a per-session sandbox, and a host-run agent still progress. Process-wide GCD pressure crosses containers; a VM/poller wedge remains generation-scoped.
3. **Guest PID 1:** collect `/proc/1/status`, `/proc/1/fd` count, `memory.current`, `memory.stat`, `memory.events`, PSI, poller-thread CPU, and reactor progress.
4. **Transport inventory:** active MCP/proxy/bridge connections, host fd soft/hard limits, relay counts, and buffered bytes.
5. **Spawn phase:** last phase and age for every pending attempt; do not collapse them into “first output.”
6. **Last-event type per stalled session:** pending tool/MCP calls or mid-message model streaming implicates the control chain; raw stdout cut in the middle of a line with no pending control call implicates the stdio/vsock plane.
7. **Guest image identity:** record `ContainerEngine.vminitReference` and the materialized initfs reference sidecar; stale guest images have occurred historically. (`Sources/NucleicCore/Container/ContainerEngine.swift:209-231`, `docs/CONTAINER_ISOLATION.md:46-60`)

Do not infer host pool saturation from session count, fd exhaustion from `EMFILE` history, or vminitd throttling from the 80 MiB setting alone. Those require the corresponding live measurements.

### 9.4 Dead, not wedged: the VM process abort (2026-10-16)

Not every "all sessions fail at once" incident is a stall. On 2026-10-16 the shared control container's `com.apple.Virtualization.VirtualMachine` process aborted (`EXC_BREAKPOINT` on queue `com.apple.virtualization.virtio.vsock-device:0`, binary offset `0x4102f4` of the macOS 27.2 26B5101f arm64e slice, UUID `3153FFAE-…`; an identical report exists for 2026-10-14). Disassembly shows the vsock device answering a guest connection request (`VIRTIO_VSOCK_OP_REQUEST`) with `socketpair(AF_UNIX, SOCK_STREAM, 0)`, retrying only `EINTR` and calling `os_crash("FIXME: \"Handle this\" line 1762")` on any other errno. A guest-to-host connection while descriptors are exhausted therefore kills the whole VM.

The descriptor pressure comes from virtio-fs: Virtualization holds one host fd per file or directory the guest has cached from a share, and a guest with free memory never forgets them. Measured 2026-10-17: a scratch VM stat'ing 26k worktree files went from 27 to 26,389 host fds, and `vm.drop_caches=2` in the guest brought it back to 85; with Swift builds running, VM processes held 15k–38k fds and `kern.num_files` was at 57% of `kern.maxfiles`.

Symptoms: the session whose next exec dials the dead VM sees `failed to dial agent` (`VZErrorDomain 3`, "The virtual machine is no longer live"); sessions mid-turn saw only exit `-1`, which is what a failed `wait()` returns. Before the fix nothing observed the stop, so `ensureRunning` kept handing out the dead VM until the app restarted, and the §6 D4 quorum never fired because a dead VM fails dials at once instead of timing out.

What the engine does now (`hydrangea/Sources/HydrangeaWorkspacesDarwin/Container/`):

- **`ContainerVMStopWatch`** becomes each container VM's `VZVirtualMachineDelegate` and can also read `VZVirtualMachine.state` directly (`probeStopped`), which `ensureRunning`, a failed exec and a failed process wait all consult. Host-requested stops (idle stop, restart, the quorum's emergency stop) disarm it first.
- **`ContainerizationWorkspaceEngine.vmStoppedUnexpectedly`** retires the generation the way `retireEmergencyGeneration` does (registry, vmnet allocation, gate; no `LinuxContainer.stop`) and publishes a `ContainerVMStopEvent` through `ContainerEmergencyLane.unexpectedStops()`. The next `ensureRunning` starts a fresh VM from the kept clone.
- **`ContainerWorkspaceManager.vmStoppedUnexpectedly`** delivers a retryable restart outcome to every run attached to that generation and acknowledges; the dead generation's process handles hold their exit (up to 5 s) until then, so runs settle on that message, not on `-1`. A handle also writes one stderr notice, which scratch-container execs show.
- **File-table guardrail** (`ContainerizationWorkspaceEngine+FileTablePressure.swift`): every 15 s while a container is live it reads `kern.num_files`/`kern.maxfiles` and each Virtualization process's descriptor count (`proc_pidinfo`). At 40% of the table or 24,576 fds in one VM process it runs `drop_caches=2` in every guest holding more than 8,192 inodes (spaced 60 s), and logs `file_table` lines to `container.health`; 70% or 65,536 fds is logged as a fault.

To diagnose a recurrence: look for `vm_stopped_unexpectedly` and `file_table` in the `com.nucleic` / `container.health` log, and for `com.apple.Virtualization.VirtualMachine-*.ips` in `~/Library/Logs/DiagnosticReports`.

---

## 10. Platform scope beyond macOS

### Linux headless

Linux disables the Apple Containerization service; controlled runs execute in the surrounding runner container and the Linux `ContainerManager` methods are stubs that throw if reached. VZ, vminitd, virtio-vsock, and `control-bridge.js` are therefore not this platform's path. (`Sources/NucleicCore/Project.swift:474-490`, `Sources/NucleicCore/LinuxSupport.swift:148-160`, `Sources/NucleicCore/LinuxSupport.swift:223-234`)

The analogous Linux work applies the same principles to `ProcessHost`, MCP/token-proxy blocking socket I/O, direct fd/pid/memory limits, and unbounded event streams. It must have its own load and failure gates; the macOS guest changes are neither necessary nor sufficient.

### Windows WSL broker

Windows funnels broker RPCs and every process's stdout/stderr notifications through one supervised `nucleic-brokerd.exe` NDJSON stdio connection. Calls use `JSONRPCConnection.request`, which has no deadline, and the broker's one stdout writer uses an unbounded channel drained by one loop. (`Sources/NucleicCore/Container/Windows/WslcBrokerClient.swift:6-16`, `Sources/NucleicCore/Container/Windows/WslcBrokerClient.swift:172-183`, `Sources/NucleicCore/JSONRPCConnection.swift:101-118`, `windows/NucleicBroker/OutboundWriter.cs:5-22`, `windows/NucleicBroker/OutboundWriter.cs:48-80`)

That platform needs bounded broker requests, bounded/coalescing output queues with backpressure, independent broker heartbeat, and a restart/replay policy. It is a real one-pipe head-of-line surface, not the macOS vsock topology.

---

## 11. Consolidated risks

| Change | Primary risk | Required mitigation |
| --- | --- | --- |
| Event-driven host sockets | HTTP/SSE framing regressions | reuse parser tests; real MCP/proxy contract and slow-peer tests |
| Connection/queue caps | visible overload during bursts | conservative limits, retry hints, watermark telemetry |
| Two-phase container state | stop/exec races | generations, operation IDs, cleanup on failed commit |
| Synchronous-only locks | broad API migration | incremental compile-enforced conversion; no async escape hatch |
| Short deadlines | false timeout on cold/loaded hosts | operation histograms, configurable conservative defaults |
| Cancellation propagation | double resume/use-after-close | close-once state, waiter IDs, channel/fd generations |
| Bounded streams | termination of an overloaded peer | never silently drop protocol state; explicit overflow errors |
| Per-exec guest reactors | thread and memory footprint | active-exec admission cap and deterministic teardown |
| Control/stdio split | ordering and teardown bugs | byte-for-byte, EOF, backpressure, and half-close tests |
| Async guest create | partial-resource leaks | inject every preparation failure and assert baseline counts |
| SIGCHLD registry rewrite | lost fast exits | bounded early-exit table and adversarial timing tests |
| Remove `memory.high` | unbounded daemon growth | RSS/PSI thresholds, incident reporting, force-replacement policy |
| Poller heartbeat | false positives on sleep/pause | monotonic time, VM-state awareness, wake grace, shadow rollout |
| Cross-session correlator | coordinated legitimate quiet misread | use expected activity and last-event type; health check before action |
| Forced recovery | interrupts healthy siblings | evidence quorum, grace, generation scope, restart rate limit |
| Emergency VM bypass | races normal lifecycle | once-only generation handle; reject stale completions |
| Turn leases | backend API churn | compatibility adapter, idempotent finish, targeted migration tests |
| Vendored guest changes | image/source drift | minimal generic patch, tag/canary/sidecar verification, rollback tag |
| Platform divergence | macOS fix assumed universal | platform-specific gates and dashboards for Linux and Windows |

The success criterion is not merely that the known reproduction disappears. It is that no single unbounded wait, socket, queue, handler, reactor, or exec can capture progress for every session, and that the detector can settle affected runs and replace a dead generation without invoking the resource that failed.

---

## 12. Phase-1 implementation notes (2026-08-05)

The Phase-1 sequence in §8 landed as follows.

1. `Sources/NucleicCore/Claude/ControlSocketServer.swift` supplies the shared bounded NIO HTTP/1.1 transport: one two-thread event-loop group, admission/limit policy, output-watermark SSE keepalives, and cancellation scoped to the bearer token. `MCPApprovalServer` now uses this single NIO path on every platform; the former blocking BSD, Network.framework, and Windows-only listener legs were deleted.
2. `ClaudeTokenProxy` now uses `ControlSocketServer` with streamed request bodies, a process-wide 64 MiB buffered-input budget, bounded output watermarks, and a renewable 90-second SSE idle lease. `containers/nucleic-sandbox/control-bridge.js` now enforces a 256-connection cap, five-second upstream dial deadline, 60-second idle lease, and 64 KiB write low watermark.
3. `DeadlinePolicy` centralizes operation classes and absolute gRPC deadlines. `Vminitd`, `LinuxContainer`, and `VZVirtualMachineInstance` route dial, statistics, lifecycle, process-control, close, and agent-close boundaries through it.
4. Statistics no longer enter `LinuxContainer.state`. `LinuxContainer` exec is reserve–perform–commit with a process-unique generation, stale-generation rejection, and `markGenerationDead()` to invalidate uncommitted reservations.
5. `ClaudeCodeBackend` arms `SpawnAttempt` before `ContainerControlPlane.bringUp`; container preparation (including downloads and unpacking) remains unbounded, while typed engine deadlines cover create/start and spawn phase deadlines cover exec, publishing `SpawnAttemptPhaseTimeoutEvents` for actual stalls.
6. `AppStore` bounds and defers telemetry probes, fences late results by request ID, and renders live, stale, and unavailable readings rather than treating cached data as live.
7. `EmergencyVMHandle` provides the independent stop lane. `ContainerManager` carries the interim D4 constants and identity-keyed `ContainerEmergencyGeneration` evidence: three consecutive fresh-channel failures plus two distinct spawn-attempt timeouts within 30 seconds trigger recoverable outcomes and a bounded 15-second emergency-stop path.
8. The D2 correlator is active in error-surfacing mode: a 90-second expected-activity lease, `K = 3`, ten-second onset clusters (including their union), generation health events, and per-run recoverable outcomes. Registration identity and activity epochs make outcome delivery idempotent; approval and tool waits suspend expected activity.
9. Attached-run registration and activity publishers are wired into all five containerized backends: Claude, Codex app-server, Codex exec, Grok ACP, and Grok build. Phase-1 host telemetry is counters/logs only; the promised fd/thread/buffer dashboards remain partial.

**2026-11-11: the correlated verdict probes before it stops anything.** On 2026-11-11 at 00:50:57 three of eight attached sessions in one shared container exhausted the 90-second lease with onsets 9.45 s apart, and the correlator stopped all three with the recoverable stall error. The fresh-channel probe it started answered 10 ms after the verdict. Spawns before and after took 0.3 s, and the main thread and the token proxy were healthy. The three turns were long-thinking workers: in stream-json mode the agent CLI emits an event only when a whole thinking, text or tool-use block completes, so a long block looks like silence. The same build logged about 25 single-run exhaustions in eight hours, with silences of 3 s to 7 minutes, and every one of them resumed. Correlation of such silences is therefore not evidence of a dead guest by itself. The new rule is that a correlated verdict starts the fresh-channel probe and waits for its result. The probe bounds itself to three attempts of two seconds each with one second of spacing. Its per-attempt timeout cannot end a call that ignores cancellation, so the verdict also waits at most 20 seconds, after which the probe counts as failed (`activity_correlation decision=probe_verdict_deadline`). If the probe fails, times out, or cannot be started, the verdict behaves as before: the affected runs receive the recoverable stall outcome. So does every run that an earlier probe found healthy and that is still silent (`decision=probed_healthy_runs_surfaced`), because the guest has now failed the probe that spared those runs. If the probe is responsive, the generation health line stays as evidence, the incident is marked probed healthy (`generation_health event=cross_session_silence_probed_healthy … action=none`), and nothing is delivered, so the runs can resume. One probe covers one incident. A run that exhausts later inside a probed-healthy incident's ten-second window is noted and not stopped. Onsets outside that window are a new incident and are probed again. A cluster that forms outside the window while the probe is in flight is judged as soon as the probe settles, under the phase it settled to. The incident ends when its last remembered run resumes, ends, or is stopped by its bound. A run held in a probed-healthy incident carries one further bound of its own: if it is still silent 20 minutes after its silence onset, that run alone receives the recoverable stall outcome and leaves correlation. The bound survives a later incident on the same generation whose runs all resume while it is being probed. What still ends a dead model stream without this watchdog is the token proxy's 300-second upstream-header deadline and its 90-second per-chunk idle lease, which the proxy applies to both reads and writes of the stream, and the user's stop. The proxy's idle lease does not end a stream that keeps delivering keepalive bytes without a completed block, which is why the 20-minute bound exists. The change deliberately does not alter what can authorize a restart: correlation still records neither ping nor spawn evidence, and the interim quorum of three consecutive fresh-channel failures plus two distinct spawn-attempt timeouts is untouched. It also does not change single-run behavior, where an exhausted lease is logged and the run is left alone, and it does not change any existing log line. It relaxes two statements above, the Phase-1 sequencing item 8 and the release-gate line on correlated silence: a responsive probe now withholds the visible stall outcome. A control-chain wedge that leaves the guest's gRPC channel answering is the case this trades away, and it is bounded by the proxy deadlines and the 20-minute bound rather than by the 90-second lease.

An adversarial review pass covered the full diff. It found and the implementation fixed: a mid-body read-pause deadlock; token-cancellation blast radius; emergency-retirement generation invalidation and the bounded old-VM stop wait; 15-second stop enforcement; generation aliasing; cross-run outcome idempotency through registration identity and activity epochs; correlation-window union; and watchdog coverage before `bringUp`.

**Explicit deferrals.**

- Renewable `waitProcess` lease: requires Phase-2 guest waiter-cancellation (§6.C1).
- `JSONRPCConnection` 20-second deadlines and bounded notifications: Windows-broker surface (§10), outside §8 Phase-1 item 3's enumeration.
- Full B1 synchronous-only state gates and cancellable `AsyncMutex`/`AsyncLock` waiter removal: Phase 2, item 1.
- Codex/Grok `SpawnAttempt`-style spawn watchdogs: follow-up work.
- fd/thread/buffer host telemetry dashboards: Phase-1 item 9 landed only counters/logs.
- Dedicated shared-container-stall banner UI: per-run recoverable errors are the current surface.
- Guest-side §6.C1–C3 work and the D3 poller heartbeat: Phase 2 by design.

Deploying the updated `control-bridge.js` requires rebuilding the sandbox image.

The line references in §§1–3 describe the pre-implementation tree and have drifted.
