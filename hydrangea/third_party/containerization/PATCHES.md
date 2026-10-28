# Vendored `containerization` — Nucleic patches

> Overview of *why* these patches exist (the session-isolation model) + the build/validate workflow:
> [`docs/CONTAINER_ISOLATION.md`](../../docs/CONTAINER_ISOLATION.md). This file is the per-patch detail.

This is a **vendored copy** of [apple/containerization](https://github.com/apple/containerization)
at upstream commit `6b7b42ca3efeee8c706070e4355e6a807c5336ae`, referenced by the root `Package.swift`
via `.package(path: "third_party/containerization")` instead of the github URL.

It is vendored (not pulled) because we carry a local patch upstream doesn't have. Keeping it
in-tree means the patch can't be lost to a dependency re-resolve.

## What's changed vs. upstream

1. **`Sources/Containerization/LinuxContainer.swift` — forward VM extensions.**
   `LinuxContainer.Configuration` gains a `vmExtensions: [any Sendable]` field, and
   `LinuxContainer` assigns it into `VMConfiguration.extensions` when it builds the VM config.
   Upstream already supports `VMConfiguration.extensions` + the `VZInstanceExtension` hook
   (`configureVZ`/`didCreate`), but `LinuxContainer` — the only entry point we use — never forwarded
   it, so there was no way to attach a device (e.g. a virtio memory balloon) to a container's VM.
   Search for the marker comment `[Nucleic vendored patch]` to find both edit sites.

   Nucleic uses this to attach a `VZVirtioTraditionalMemoryBalloonDeviceConfiguration` and drive its
   target at runtime for automatic VM memory reclamation — see `MemoryBalloon.swift` /
   `ContainerEngine` in NucleicCore.

2. **`Sources/Containerization/LinuxProcess.swift` — process-group kill.**
   `LinuxProcess` gains `killProcessGroup(_:)`, which signals the negative pid (`-pid`) so the
   guest's `kill(2)` targets the exec'd process's whole **process group**, not just the leader.
   Every exec is `setsid()`'d by `vmexec`, so the process is its own group leader (pgid == pid) and
   a group signal reaches the children it forked. Upstream only exposes the leader-only `kill(_:)`,
   which let a forked child survive a Stop in a long-lived shared container. Marked with
   `[Nucleic vendored patch]`; used by `ContainerizedProcessHandle.sendSignal` in NucleicCore.

3. **`Sources/Containerization/LinuxProcess.swift` — stdio-connection diagnostics (log-only).**
   `setupIO` logs (`os.Logger`, subsystem `com.nucleic`, category `container-io`) when a *configured*
   stdio stream's guest side never connects — which leaves its host `FileHandle` nil, so the relay /
   readability handler is never wired and the agent's stdin is never delivered (it hangs) or its
   stdout is never read (the "no output, just a spinner" symptom in Nucleic Control containers).
   Behavior is unchanged; it only surfaces the failing stream. Marked `[Nucleic vendored patch]`
   (the `import os`, the `nucleicIOLog` static, and the per-stream check in `setupIO`). All three are
   wrapped in `#if canImport(os)` — non-Xcode toolchains (e.g. a swiftly Swift used to cross-build the
   host framework) resolve Foundation/Virtualization but not the `os` overlay, so the diagnostic
   degrades to a no-op there instead of failing the build; Xcode (the local `make vminit-image` path)
   builds keep it.

4. **Trimmed for footprint (no behavior change).** `Tests/`, `docs/`, `examples/`, and `images/`
   were dropped, and the corresponding `.testTarget(...)` entries removed from `Package.swift`. The
   library/executable targets we build are untouched.

5. **`Sources/Containerization/LinuxProcess.swift` — non-blocking stdio relay.**
   Upstream's `setupIO` relays guest stdout/stderr with `FileHandle.availableData`, a **blocking**
   read, from inside a `readabilityHandler`. Those handlers run on Foundation's shared readability
   queue, so if one exec's guest stdout wedged mid-stream that blocking read parked the shared thread
   and head-of-line-blocked **every** other exec's stdout/stderr relay across all containers — one
   stuck session froze the others. The patch marks each connected fd `O_NONBLOCK` and drains it via a
   new `nucleicDrainNonBlocking` (returns bytes + EOF, never blocks; EAGAIN just waits for the next
   readable event). A wedged stream is now contained to its own exec. Marked `[Nucleic vendored patch]`
   (the two static helpers `nucleicSetNonBlocking`/`nucleicDrainNonBlocking` and the two rewritten
   `readabilityHandler` blocks). Requires host-side POSIX `read`/`fcntl`/`errno`.

6. **`Sources/Containerization/LinuxProcess.swift` — atomic stdio-or-abort start.**
   In `start()`, after `setupIO` returns, if a *configured* stdio stream never connected from the
   guest (its `FileHandle` is nil — patch #3's logged failure), the patch tears the just-created exec
   back down (`agent.deleteProcess`) and throws instead of calling `startProcess`. Upstream proceeds
   and runs a process with a dead stream (stdin never delivered → hangs; stdout never read → the "no
   output, just a spinner" 60s stall in Nucleic Control). Now that permanent silent stall surfaces as
   a clean, retryable start error. Marked `[Nucleic vendored patch]` (the guard block before
   `startProcess`).

7. **`Sources/Containerization/Vminitd.swift` — bounded teardown RPC.**
   `deleteProcess` now sends a 30s `CallOptions.timeout` (upstream sends none, so it can block
   forever on a wedged agent channel). Nucleic calls `LinuxProcess.delete()` after every turn to
   reclaim the per-exec vsock/gRPC connection `exec()` dials; an unbounded `deleteProcess` would let
   that reclaim hang and the connection leak. On the thrown deadline, `performDeletion` still closes
   the agent connection. Marked `[Nucleic vendored patch]` (the `callOpts` block in `deleteProcess`).
   NOTE: this pairs with a Nucleic-side change in `ContainerizedProcessHandle` (call `delete()` after
   the exec exits / on force-close) — without that caller, upstream never deletes execs at all and
   the shared control container leaks a connection + `runConnections()` task per turn.

10. **`Sources/ContainerizationOS/Socket/Socket.swift` — `acceptStream` survives transient accept
   errors.** Upstream cancelled the accept `DispatchSource` on ANY `accept(2)` failure, permanently
   ending accepting while the socket stayed **bound and listening** — a silent black hole: every
   later client `connect(2)` SUCCEEDED into the kernel backlog and hung forever unanswered. When
   the socket is the relayed control plane of a shared container, that is the "agent produced no
   output within 60s / stdio transport stalled" all-sessions wedge, fixable only by recreating the
   VM (an app restart). Transient errors — `ECONNABORTED`/`ECONNRESET` (a queued connection dying
   before accept, routine under connection churn), `EMFILE`/`ENFILE`/`ENOBUFS`/`ENOMEM` (resource
   pressure), `EINTR`/`EAGAIN` — now skip that one accept and keep listening (new
   `isTransientAcceptError`). This is SHARED code: the fix reaches the host by a normal build and
   the guest via the initfs rebuild. Marked `[Nucleic vendored patch]`.

11. **`Sources/Containerization/UnixSocketRelay.swift` — relay loops contain per-connection
   failures.** Both accept loops (`setupHostVsockListener` — the host half of a container's relayed
   control socket — and `setupHostVsockDial`) used to let ONE thrown per-connection dial/connect
   (host server rebinding, backlog momentarily full → `ECONNREFUSED`, fd pressure) propagate out of
   the loop, whose teardown then removed the vsock listener — permanently severing every session in
   the container from the host control plane. Each connection is now handled on its own task with
   its error logged and contained (mirroring the guest `VsockProxy`), and the pre-relay failure
   paths close both ends so a failed connection fails FAST for the peer and leaks no fds. Marked
   `[Nucleic vendored patch]`.

13. **`Sources/ContainerizationOS/Keychain/KeychainQuery.swift` — prompt-free registry-credential
   reads.** Upstream's `get`/`list`/`exists` call `SecItemCopyMatching` with the legacy login
   Keychain's interactive authorization panel enabled, so any process that isn't on a registry
   internet-password item's ACL raises the macOS *"'cctl' wants to use your confidential information
   stored in 'ghcr.io' in your keychain"* panel when it reads that item — e.g. a `cctl` binary
   re-signed ad-hoc by a fresh `make vminit-image` reading a GHCR token an earlier build stored, or
   any tool linking `KeychainHelper.lookup` during an image pull/push/list. Nucleic's rule is that no
   automatic credential lookup may ever raise a Keychain panel. This patch wraps the three
   `SecItemCopyMatching` reads in `withoutInteractiveUI` (`SecKeychainSetUserInteractionAllowed(false)`
   — the only switch that governs the legacy ACL/partition-list dialog; the data-protection
   `kSecUseAuthenticationUI*` flags do NOT), so an already-trusted item reads silently while anything
   else fails with `errSecInteractionNotAllowed` — which `isQuerySuccessful` now treats as "not found"
   so the caller falls back to anonymous / `REGISTRY_HOST`/`USERNAME`/`TOKEN` env auth. `save`
   (the `cctl login` write path) gains a delete-and-retry on `errSecDuplicateItem`, since the
   now-silent `exists` can under-report an unreadable pre-existing item. Mirrors
   `KeychainOwnedAccess.withoutLegacyKeychainUI` in NucleicCore. Host-side (shipped by a normal
   `swift build`). The three `SecKeychain*` symbols are formally deprecated but are the only API
   covering the legacy ACL panel; they're bound directly via `@_silgen_name` (`nucleic_SecKeychain*`,
   top of file) so the required calls compile without deprecation warnings. Marked
   `[Nucleic vendored patch]`.

14. **`Sources/Containerization/Vminitd.swift` — configure the gRPC pipeline before the channel goes
   active.** `Vminitd.init` used the now-deprecated `HTTP2ClientTransport.WrappedChannel.wrapping(
   channel:config:serviceConfig:)`, which wraps an already-connected channel best-effort and may drop
   early server frames such as SETTINGS. Migrated to `wrapping(config:serviceConfig:makeChannel:)`,
   which invokes the transport's `configure` inside the bootstrap's channel initializer — before the
   vsock channel becomes active. `init` is now `async throws` (the new overload is async); its callers
   in `VZVirtualMachineInstance` (`start`/`dialAgent`, both already async) and the integration test now
   `try await`. Marked `[Nucleic vendored patch]`.

23. **`Sources/Containerization/VsockListener.swift` — a listener a non-VZ instance can feed.**
   `LinuxProcess.start()` takes every exec's stdio through `vm.listen(port)` (the guest dials the host
   back), so any `VirtualMachineInstance` must return a `VsockListener` and push the connections the
   guest opens into it. Upstream's `init(port:stopListen:)` was `package` and the only feeder was the
   private `VZVirtioSocketListenerDelegate` conformance, so no conformer outside this package could
   implement `listen`. The init is now `public`, and `public func accept(_:) -> Bool` yields a
   connection to the stream (closing it and returning `false` once the listener is finished, as the
   VZ delegate does). The Linux host's cloud-hypervisor instance (C1 L2,
   `HydrangeaWorkspacesLinux/MicroVM`) uses both for hybrid vsock. Additive; the VZ path is
   unchanged. Host-side. Marked `[Nucleic vendored patch #23]`.

### GUEST-side patches (require rebuilding the initfs — see below)

Patches #1–#7 are host-side (the `Containerization` library), shipped by a normal `swift build`.
Patches #8+ live in `vminitd/` (the guest agent), which rides in the initfs OCI image. They are INERT
until that image is rebuilt from this source and published, and `ContainerEngine.vminitReference`
points at it. Build it with **`make vminit-image`** (root Makefile) — it builds cctl + the guest
vminitd/vmexec from this vendored tree and packages `ghcr.io/blakeslee-research/vminit:<tag>` into the local cctl
store; `make vminit-image-push` publishes it (authenticate once with `make vminit-image-login`, which
stores a GHCR token in the macOS Keychain — or set `REGISTRY_HOST`/`USERNAME`/`TOKEN`), and
`vminitReference` is pinned to that custom image. First time on a machine, run `make vminit-image-prep` once (installs
the swiftly toolchain + musl SDK the guest cross-build needs). Bump the `-nucleicN` tag suffix and
rebuild whenever a guest patch changes. Built locally, not in CI: the host framework needs the macOS
26+ Virtualization SDK that GitHub-hosted runners lack.

8. **`vminitd/Sources/VminitdCore/ManagedProcess.swift` — offload the blocking start off the event loop.**
   `ManagedProcess.start()` did synchronous, potentially slow pipe reads (waiting for `vmexec` to
   return the pid, then for the error pipe to close) while holding `state`'s Mutex, ON the calling
   task — which is the gRPC handler's event-loop thread. A slow start therefore parked the loop and
   head-of-line-blocked sibling execs' control RPCs sharing it. The patch splits the body into a
   synchronous `startBlocking()` and an async `start()` that runs it on `DispatchQueue.global` via a
   checked continuation, keeping the loop responsive. Safe because the body has no `await` and
   `ManagedProcess` is `Sendable`. Marked `[Nucleic vendored patch]`.

9. **Per-exec cgroups (OOM/CPU/pids isolation).** Upstream puts the container init AND every exec in
   ONE cgroup (`/container/<id>`), so one session's runaway RSS trips the in-VM OOM-killer against a
   *random* sibling, and a fork bomb / CPU hog hits the whole box. This patch makes `/container/<id>`
   an intermediary: the resource ceiling stays on it, `ManagedContainer.init` moves the init into its
   own leaf (`/container/<id>/init`) which enables `cgroup.subtree_control` up the chain, and
   `ManagedProcess.start` places each exec in its OWN child (`/container/<id>/<execID>`) with
   `memory.oom.group=1` (a runaway session's OOM kills only *its* tree), a fair `cpu.weight`, and a
   `pids.max` fork-bomb backstop. New `Cgroup2Manager` helpers: `setOomGroup`/`setCpuWeight`/
   `setPidsMax`/`remove`. **Best-effort with a graceful fallback**: if any step of the per-exec setup
   fails it wipes the partial state and reverts to the flat layout, and `ManagedProcess` falls back to
   the container cgroup per exec — so a cgroup hiccup degrades to today's behavior, never a failed
   start. `ManagedContainer.execCgroupParent == nil` marks flat mode.

   Beyond scoped-OOM, a **hard host-configured per-exec `memory.max`** is also wired — WITHOUT a
   protobuf change, because the exec already ships the full OCI `Spec` and the guest just ignored
   `linux.resources`. Host: `LinuxProcessConfiguration.memoryLimitInBytes` → `LinuxContainer.exec`
   stamps it onto `spec.linux.resources.memory.limit`. Guest: `Server+GRPC.createProcess` reads that
   back and passes it to `createExec`/`ManagedProcess`, which sets `memory.max` (new
   `Cgroup2Manager.setMemoryMax`) on the exec's cgroup — so a session can't consume the whole box
   before its own OOM. Driven by Nucleic's `ContainerServiceSettings.controlPerSessionMemoryGiB`
   (default 0 = off; applied only to the shared control container, via `ContainerManager.exec`), so the
   default stays scoped-OOM-only. Marked `[Nucleic vendored patch]` across `Cgroup2Manager.swift`,
   `ManagedContainer.swift`, `ManagedProcess.swift`, `Server+GRPC.swift` (guest) and
   `LinuxProcessConfiguration.swift`, `LinuxContainer.swift` (host). **COMPILE-VERIFIED (host + musl
   cross-build); NOT yet runtime-validated** — a
   wrong cgroup-v2 hierarchy fails at runtime, so boot a container with the new image and confirm
   sessions start, `/sys/fs/cgroup/container/<id>/<execID>` exists per session, and a hog is contained,
   before pointing a shipping build at it. `vmexec/RunCommand` is unchanged: it still applies
   `linux.resources` at `linux.cgroupsPath`, which the patch repoints (init leaf) and clears
   accordingly.

12. **`vminitd/Sources/VminitdCore/VsockProxy.swift` — leak-proof, crash-proof relay connections;
   no black-hole listener.** Four fixes to the guest half of the relayed control socket (the path
   every session's MCP/approval traffic crosses in a shared container):
   - **fd leak (the root of the recurring all-sessions stall):** `cleanup` ran its two epoll
     unregisters and two `close(2)`s in one `do/catch`, so a thrown unregister SKIPPED the closes —
     leaking both connection fds. Control-plane traffic is connection-churny by design (an SSE
     `tools/call` closes its connection every gated call; every intercepted git/gh/command event is
     a short-lived connection), so the leaks accumulated until vminitd hit `EMFILE`, its accept
     path began failing, and — before patch #10 — the accept stream died with the guest socket
     still bound: every session in the container then stalled ("produced no output within 60s")
     until the VM was recreated. Each cleanup step now runs independently.
   - **double-resume crash:** both fds' epoll handlers can reach the cleanup condition; a second
     entry would resume the `CheckedContinuation` twice — a fatal trap in the VM's PID-1 agent.
     `cleanup` is now once-guarded.
   - **`try!` registrations:** an `epoll_ctl` failure crashed vminitd outright; registration
     failures now fail only that connection, releasing whatever was already set up.
   - **no black-hole listener:** if the accept loop ever ends unexpectedly, the proxy now closes
     its listener (new `listenerLoopEnded`), so peers get fail-fast refusals instead of connecting
     into a never-accepted backlog. A failed pre-relay connection is also closed explicitly.
   Marked `[Nucleic vendored patch]`.

14. **Non-blocking, non-spinning guest I/O plane (`IOPair.swift`, `OSFile+Splice.swift`,
   `VsockProxy.swift`) — the root cause of the "control plane unresponsive / all sessions stall"
   wedge.** Every exec's stdio relay (`IOPair`) and every control-plane relay connection
   (`VsockProxy`) share ONE thread: `ProcessSupervisor.default`'s epoll poller. Three defects let
   a single slow peer freeze that thread — and with it every session's stdio AND the whole
   container's control plane at once (probes then read "accepts connections but never answers";
   before the manager-side recovery rework the host restarted the container over this, SIGKILLing
   every session):
   - **`IOPair` blocking write:** only *registered* fds get `O_NONBLOCK` (set by `Epoll.add`), and
     the relay registers only its READ fd — the write fd (e.g. the vsock socket carrying an exec's
     stdout to the host) stayed blocking. One slow-drained stream parked the poller thread in
     `write(2)`. The relay now sets the write fd non-blocking up front and implements real
     backpressure: a full destination stashes the remainder in a `pending` backlog, registers the
     write fd for EPOLLOUT, and suspends reads until the flush completes (throttling the producing
     process via its own pipe, not the shared thread). The old close-on-short-write path — dead
     while the fd was blocking, live and stdio-dropping once non-blocking — is subsumed by the
     backlog; genuine write errors still close the pair.
   - **`OSFile.splice` busy-spin:** when the destination was full (EAGAIN) and the source idle,
     the outer loop had no exit — it spun the poller thread at 100% until the peer drained (or
     forever if it never did). The flush leg's EAGAIN branch now returns partial progress; the
     un-flushed bytes stay in the transfer pipe and the destination's EPOLLOUT edge resumes the
     flush (both `VsockProxy` handlers already pump both directions on both events).
   - **`VsockProxy` registration race:** the client fd's epoll handler can fire — and splice
     toward the server fd — before the second registration makes that fd non-blocking; a full
     destination made that a genuinely blocking splice on the poller thread. Both fds are now set
     non-blocking before either is registered.
   All three are guest-side and INERT until the initfs image is rebuilt (`make vminit-image`, tag
   `0.34.0-nucleic4`) and `ContainerEngine.vminitReference` is bumped after runtime validation.
   Marked `[Nucleic vendored patch]`. **NOTE:** the splice EAGAIN-return introduced a latent
   cross-direction accounting hazard fixed by patch #15.

15. **Per-direction relay state in `OSFile+Splice.swift` + `VsockProxy.swift` — fixes the
   poller-thread spin patch #14 made reachable.** The old `SpliceFile` design threaded ONE offset
   pair through BOTH directions of a proxied connection: each fd's struct served as the
   read-counter for one direction and the write-counter for the other, so the loop guards compared
   *differences of two directions' counters*. That was survivable only while every splice call
   fully drained its transfer pipe before returning. Once patch #14's EAGAIN branch let pending
   bytes persist across calls, one parked direction skewed the shared counters for the other: its
   write leg's `to.offset < from.offset` guard went false with data still in the pipe, and the
   outer `while true` then alternated read-EAGAIN/skip-write forever — a hard 100% spin on the
   single `ProcessSupervisor` poller thread (epoll never runs again, so the event that would
   un-skew the counters can never be processed). Container-wide dead control plane + frozen stdio
   until the VM is recreated; triggered in practice by host-side backpressure (any slow host
   reader), and bidirectional traffic on one connection (e.g. the control plane's SSE stream +
   requests). Replaced `SpliceFile`/`OSFile.splice` with `OSFile.RelayDirection` (each direction
   owns its OWN pipe, `bytesIn`/`bytesOut`, and `sawSourceEOF`) and `OSFile.relay`, which also
   fixes a second latent defect: source EOF is now reported only after the pipe fully drains, so
   the caller's SHUT_WR can never truncate a parked tail (the old read leg returned `.eof`
   immediately, dropping pending bytes). `VsockProxy.handleConn` now tracks two directions with
   independent done flags; a broken destination ends both. Guest-side and INERT until the initfs
   image is rebuilt and repointed (mind the `vminit.ext4.reference` cache sidecar). Marked
   `[Nucleic vendored patch]`.

16. **Loss-free stdio teardown (`IOPair.swift`, `ManagedProcess.swift`, `VsockProxy.swift`,
   `StandardIO.swift`, `TerminalIO.swift`) — the truncated-final-output class.** Four related
   defects dropped the tail of a stream at teardown, plus two fd leaks:
   - `IOPair`'s relay handler closed on a bare EPOLLHUP even with a backpressure flush in
     flight, dropping the parked remainder (the CLI's final result line) when the
     destination was momentarily full at process exit. It now returns instead; the
     destination's EPOLLOUT flushes the backlog, the pump then reads EOF and closes
     loss-free.
   - `ManagedProcess.setExit` force-closed ALL stdio on SIGCHLD, racing the poller thread's
     final EPOLLIN drain (`drain()` silently ignores short writes). It now closes only
     stdin; stdout/stderr self-close on EOF (loss-free per the previous fix), with an 8s
     delayed full close as a backstop for pipe-inheriting grandchildren. `ManagedProcess.IO`
     is now `Sendable` for that delayed capture.
   - `VsockProxy` full-hangup teardown dropped bytes already read off the dead peer that
     were parked toward the SURVIVING peer; it now makes one best-effort relay pass toward
     the survivor before cleanup.
   - `VsockProxy` leaked the `relayTo` fd (closeOnDeinit: false) on a failed backend
     `connect()`; `StandardIO.start`/`TerminalIO.start`/`attach` leaked live pairs/sockets
     (retained forever by the supervisor's handler map) on partial setup failure — all
     paths now close what they created before rethrowing.
   Marked `[Nucleic vendored patch]`.

17. **Epoll registration integrity (`Epoll.swift` in ContainerizationOS, `ProcessSupervisor.swift`,
   `IOCloser.swift`, `TerminalIO.swift`).**
   - **Registration generations:** epoll events now carry the registration's generation in
     `epoll_data` (high 32 bits), and the supervisor dispatches only when it matches the
     live entry — a stale event queued for a closed registration of a RECYCLED fd number
     can no longer fire the new registration's handler (it could tear down a brand-new
     healthy connection mid-batch).
   - **Non-clobbering `registerFd`:** registering an already-registered fd now fails fast
     (EEXIST) instead of overwriting the existing handler and then, on the epoll EEXIST,
     deleting the map entry — which left the fd armed with NO handler (a silently dead
     relay).
   - **`TerminalIO` shared-fd collision:** the stdin relay's write destination is now a
     `dup(2)` of the terminal fd (`DupIOCloser`), so its EPOLLOUT backpressure registration
     can't collide with the stdout relay's read registration on the same number — one bulk
     paste used to permanently kill the terminal's stdout relay.
   - `Epoll.add` now ORs `O_NONBLOCK` into existing flags instead of replacing the flag set.
   Marked `[Nucleic vendored patch]`.

18. **Host-side stdin relay off the Swift cooperative pool (`LinuxProcess.swift`).** The
   stdin fd is blocking (only the read fds get `O_NONBLOCK`), and `startStdinRelay`'s
   `FileHandle.write` parked a width-limited cooperative-pool thread — non-cancellably —
   whenever the guest stopped reading with the vsock buffer full (large prompt lines). A
   few wedged sessions starved the whole Swift concurrency runtime (every decode loop and
   watchdog: an app-wide stall). Writes are now offloaded to a per-process GCD queue via a
   checked continuation; a wedged write costs one expendable GCD thread, and process
   deletion closing the fd still unwedges it. Marked `[Nucleic vendored patch]`.

19. **Monotonic boundary deadlines and generation-scoped exec admission (`DeadlinePolicy.swift`,
   `Vminitd.swift`, `VZVirtualMachineInstance.swift`, `LinuxContainer.swift`, `LinuxProcess.swift`).**
   A central, tunable operation-class policy now supplies absolute monotonic deadlines to Phase-1
   generated vminitd gRPC calls: statistics (2s), create (10s), start (15s), process control (3s),
   delete (30s), and agent graceful close (3s), with bounded filesystem/config calls and explicit
   process-wait timeouts. RPC expiry cancels the call; create/start timeout races schedule bounded
   deletion of any partially committed guest record. Agent close force-cancels `runConnections()`
   after its grace period, closing the transport, and `LinuxProcess` teardown inherits that bound.

   A nil-timeout `waitProcess` remains the one intentionally greppable generated-call exception:
   renewable leases are deferred until guest `ManagedProcess.wait()` removes cancelled waiters;
   renewing today would leak one checked continuation per deadline.

   VZ vsock connects now have a three-second exactly-once callback/deadline arbiter. Timeout or task
   cancellation settles the continuation once; a Virtualization connection delivered after that is
   immediately closed. The same absolute deadline covers waiting for the existing VM `AsyncLock`;
   a timed-out waiter is cancelled and checks cancellation before it can connect after eventually
   acquiring the lock. The lock remains in place pending the lifecycle-gate migration. Container
   statistics snapshots VM/ID/generation under `LinuxContainer.state` and
   performs dial/RPC/close entirely unlocked. Exec now reserves `(exec ID, operation UUID,
   generation)`, dials unlocked, and commits only if the reservation and public `generation` still
   match; stale completions close their new agent and throw
   `LinuxContainerOperationError.staleGeneration`. Generation values now come from a process-wide
   atomic sequence rather than restarting at zero per object, and public `markGenerationDead()`
   lets an independent retirement lane invalidate old reservations before normal state cleanup.
   Stop invokes the same invalidation before boundary cleanup; reservations are removed on dial
   failure, stale commit, pause, or state replacement.

20. **Independent emergency VM stop handle (`EmergencyVMHandle.swift`,
   `VZVirtualMachineInstance.swift`).** A retained, generation-labelled handle captures the raw
   `VZVirtualMachine` and its required dispatch queue before higher layers expose a live container.
   Its once-only `requestStop()` enqueues Virtualization's hard stop directly, without entering
   `LinuxContainer.state`, the VZ instance lifecycle lock, vminitd RPCs, statistics, or the normal
   engine lifecycle actor. `waitUntilStopped(deadline:)` provides a separately bounded completion
   signal by observing Virtualization state on the VM queue, so callers can defer rootfs/network
   reuse until the old VM is stopped and make any deadline-expiry force path explicit.
   `VZVirtualMachineInstance.dialFreshAgent(deadlinePolicy:)` similarly
   supplies a newly opened, caller-deadlined vsock/gRPC channel for independent health checks; it
   never adopts a pooled channel or enters the instance lifecycle lock. These are generic framework
   concurrency/escape primitives only; replacement quorum, admission, notification, and rate-limit
   policy remain in NucleicCore.

21. **hydrangeaos_gate control plane (guest + host; ships in `-nucleic6`).** Nucleic's own guest
   kernel carries a built-in LSM, `hydrangeaos_gate` (`os/kernel/`, docs/HYDRANGEAOS_KERNEL_GATE.md),
   that reports a session's activity and enforces file locks. The module accepts control writes and
   event reads only from init-ns PID 1 — vminitd — so this patch makes vminitd its client:
   - **Proto** (`SandboxContext.proto`): `SetGatePolicy` (mode, watched roots, rules, session
     bindings; answers `supported=false` on a stock kernel) and server-streaming `GateEvents`. The
     generated stubs were regenerated from the `Package.resolved` pins with protoc 26.1 (that
     swift-protobuf emits `nonisolated` declarations; the license header is re-prepended as
     `update-licenses` would).
   - **Guest** (`vminitd/…/HydrangeaGate.swift`, Foundation + libc only): encodes the kernel's
     subjects/rules/roots tables (wire contract `os/kernel/hydrangeaos_gate/README.md`), keeps
     host bindings `(containerID, execID?) → subjectID`, and registers a bound cgroup the moment it
     exists. `ManagedProcess.start` calls it between the per-exec cgroup's `create()` and
     `addProcess(pid)` — while the exec is still parked on the ack pipe — so nothing a session runs
     goes unattributed; `ManagedContainer.init` does the same for whole-container bindings (scratch
     containers). `deleteProcess` drops the exec's/container's subjects. One reader thread drains
     the (destructively read) event ring and fans out to every `GateEvents` subscriber. In flat
     cgroup mode (#9 fallback) execs share the container cgroup, so per-exec bindings register
     nothing. `Server+GRPC` adds the two handlers; `Server.serve` routes gate diagnostics to the log.
   - **Host** (`HydrangeaGate.swift`, `Vminitd.swift`, `VirtualMachineAgent.swift`,
     `LinuxContainer.swift`): public `GatePolicy`/`GateRule`/`GateBinding`/`GateEvent` types (proto
     types stay internal), `VirtualMachineAgent.setGatePolicy`/`gateEvents` (default: unsupported),
     and `LinuxContainer.setGatePolicy(_:)` / `gateEvents(onBatch:)`. `gateEvents` streams on its own
     agent connection with no deadline (it is a subscription); `setGatePolicy` is bounded like
     process control. Host-side code is inert until NucleicCore calls it.
   - **Tests:** `os/kernel/test/vminitd-gate/` compiles the guest file with the production toolchain
     (Swift 6.3 + static-linux SDK) and runs it as PID 1 under QEMU on the locally built kernel.

22. **Resolver shim and binding report on the `GateEvents` stream (guest + host; ships in
   `-nucleic7`, NOT built into any published image yet).** The trace (C3, `docs/HYDRANGEA_TRACE_C3_PLAN.md`
   §5, §2.3) needs two things the kernel gate cannot see: the DNS answer behind a `connect`, and which
   exec a cgroup belongs to. Both ride the existing stream as additive messages; nothing changes
   unless the host asks.
   - **Network namespace (resolved):** session containers share vminitd's network namespace (their
     OCI namespaces are cgroup, ipc, mount, pid and uts — no network), so the shim binds directly;
     there is no `setns`.
   - **Proto** (`SandboxContext.proto`, additive, new field numbers only): `ConfigureDnsRequest.capture`
     (`optional bool = 6`), messages `GateResolverRecord` and `GateBindingRecord`, and
     `GateEventsResponse.resolvers = 2` / `bindings = 3`. Stubs regenerated with protoc 26.1 and
     swift-protobuf 1.38.1 (rev `55d7a1c`, the `Package.resolved` pin); the same tooling reproduces the
     committed pre-patch file byte for byte, so the diff is additive only. `.grpc.swift` is unchanged
     (no new RPC).
   - **Guest resolver shim** (`vminitd/…/HydrangeaResolverShim.swift`, new; Foundation + libc only so
     the QEMU suite compiles it standalone): a stub resolver on `127.0.0.53:53`, UDP plus TCP for
     truncated answers, forwarding to the nameservers the host passed (the vmnet gateway today). It
     parses the question and the A, AAAA and CNAME answers (compression pointers, loop guard,
     cut-off messages) and calls `emit` BEFORE writing the reply to the client. When no upstream
     answers it returns SERVFAIL and records that too (rcode 2). A truncated reply with no usable
     answers is not recorded (the client's TCP retry is). At most 64 queries are in flight; excess UDP
     queries are dropped (clients retry).
   - **`configureDns` capture path** (`Server+GRPC.swift`): with `capture` set AND a gate-capable
     kernel, starts the shim, makes `nameserver 127.0.0.53` the only nameserver (domain, search and
     options are kept), and the host's nameservers become its upstreams. Any failure (no usable
     upstream, bind error, no gate) logs a warning and writes the plain config. One shim serves the
     VM; a later `capture` call only replaces the upstreams. With `capture` unset nothing changes:
     the shim is never started and `resolv.conf` is byte-identical to before.
   - **Record fan-out** (`vminitd/…/HydrangeaGate.swift`): a second, ordered subscriber stream
     (`records()`: kernel batches, resolver records and binding records in production order;
     `events()` is unchanged). `emitResolver` stamps each record with `afterSeq`, the highest kernel
     event seq already handed to the stream, under a lock shared with the pump, so a kernel event
     with a larger seq can have used the answer and one with a smaller-or-equal seq cannot (the host
     joins on `afterSeq < connect.seq`). A binding record is emitted when `reconcileLocked`
     registers a cgroup — i.e. between the cgroup's `create()` and the exec's `addProcess(pid)`, so it
     precedes the exec's first event — and a new subscriber is first replayed every subject already
     registered (a host that subscribes late never misses a binding). Subscriber ids are a counter,
     not `UUID()` (a bare initramfs has no entropy and `UUID()` repeats). The record stream buffers
     4,096 messages per subscriber (newest kept); kernel loss is still reported by `dropped`.
   - **`GateEvents` handler** (`Server+GRPC.swift`): maps each record to its own
     `GateEventsResponse` message (events, or one resolver, or one binding).
   - **Host** (`HydrangeaGate.swift`, `Vminitd.swift`, `VirtualMachineAgent.swift`,
     `LinuxContainer.swift`, `DNSConfiguration.swift`): public `GateResolverRecord`,
     `GateBindingRecord` and `GateStreamRecord`; `DNS.capture` (default false; sent only when set);
     one new method each in `Vminitd` and `LinuxContainer`, `gateRecords(onRecord:)`, delivering the
     whole ordered stream; the `VirtualMachineAgent` requirement has a default that throws
     `.unsupported`. `gateEvents(onBatch:)` keeps its signature and sees exactly the kernel batches
     it saw before: a message that carries only resolver or binding records is skipped there, never
     delivered as an empty batch.
   - **Tests:** `os/kernel/test/vminitd-gate/run-resolver-qemu.sh` (also run at the end of
     `run-qemu.sh`; `RESOLVER=0` skips it) builds `resolver_main.swift` with the shim and the gate
     (production toolchain) and runs it as PID 1 under QEMU on the locally built kernel, with a fake
     upstream and a `getent hosts` stand-in in a registered cgroup: 32 checks — answer emitted before its
     connect on one stream with `afterSeq` below the connect's seq, CNAME chain and minimum TTL, TCP
     fallback, NXDOMAIN and SERVFAIL recorded, binding record at registration and before the exec's
     first event, late-subscriber replay, and capture-off (nothing listening, shim refuses its own
     address, a refused start binds nothing). Run it in a scratch container with root.
   - **Not published.** `ContainerEngine.vminitReference` still points at `-nucleic5`/`-nucleic6`;
     `-nucleic7` needs the owner's publish and a brand-neutral tag.

23. **Host file-table guard before every vsock dial (`HostFileTableCapacity.swift` new,
   `VZVirtualMachineInstance.swift`; host side).** `-[VZVirtioSocketDevice connectToPort:completionHandler:]`
   calls `socketpair(2)` and, on any failure but EINTR (EMFILE/ENFILE included), runs
   `Base::report_fixme_and_trap` — it deliberately traps the **whole host process** (EXC_BREAKPOINT).
   virtio-fs holds one host descriptor per guest-cached file, so a busy guest can fill the system
   table (`kern.maxfiles` = 245,760) in under a minute; the app died twice on 2026-10-25 (20:26:19 and
   22:25:12) with the table at 95-100%, on a thread running `VZVirtualMachineInstance.connect`.
   - **`HostFileTableCapacity.checkDialCapacity(sampler:logger:)`** (public, allocation-free; one
     `sysctl(2)` for `kern.num_files` through a cached MIB, one `getrlimit(2)`, one
     `proc_pidinfo(PROC_PIDLISTFDS)` size query for the process's descriptor count; `kern.maxfiles` and
     `kern.maxfilesperproc` cached). Refuses when fewer than `minimumSystemMargin` = 8,192 system
     entries are free or fewer than `minimumProcessMargin` = 1,024 descriptors are free under
     `min(RLIMIT_NOFILE soft, kern.maxfilesperproc)`. Throws the typed, retryable
     `HostFileTableExhausted` (scope, measured numbers); a sampler failure **fails open** with a logged
     warning so a sysctl hiccup never blocks dials. Compiles on Linux (the live reading is Darwin-only
     and reports a sample failure elsewhere).
   - **`connect(port:deadline:deadlinePolicy:)`** runs the check on the VM queue immediately before
     `vsock.connect`, failing the attempt with the error instead of calling Virtualization. Every host
     dial (exec, `dialAgent`, `dial`, `freshChannelPing`) goes through `connect`. HydrangeaWorkspacesDarwin's
     `MacVMInstance.connectAgent` (`MacVMAgentClient.swift`) applies the same probe to the macOS-guest
     agent dial.
   - **Upstream status:** not upstreamed; upstream has no capacity check and the trap is inside Apple's
     closed Virtualization framework. A report to Apple (Feedback Assistant) is the real fix.
   - **Tests:** `hydrangea/Tests/HydrangeaWorkspacesDarwinTests/HostFileTableCapacityTests.swift` (the
     vendored package carries no test target).

24. **`Sources/Containerization/UnixSocketRelay.swift` — relay pressure telemetry (observation only;
   host side).** The relay is the host half of the guest -> host control and token-proxy path, so a
   connect that fails here is the "Unix connect failure" the app-side admission counters never see.
   Nothing in this patch changes what the relay accepts, dials or retries; it counts and logs.
   - **`UnixSocketRelayTelemetry`** (new `package` type in the same file, owned by each relay as
     `telemetry`): failure counters keyed by a closed set of kinds (`dial-failure`,
     `socket-create-failure`, `connect-failure`, `relay-start-failure`); a `kind:errno` table capped at
     `errnoCapacity` = 16 keys plus an `overflow` bucket (the errno comes from the error value —
     `SocketError.withErrno`, `POSIXError`, or an `NSPOSIXErrorDomain` `NSError` — never from the
     thread's `errno`); fixed-bound histograms (`boundsMs`, 1 ms to 300 s) for connect latency and relay
     lifetime; started / completed / active / peak-active relay counts. `snapshot()` returns an
     `Equatable` `UnixSocketRelayTelemetrySnapshot`.
   - **Failure log line:** `relay-telemetry kind= phase= conn= vport= error_domain= errno=
     elapsed_ms= active_relays=` at warning level, at most 5 lines per kind per 60 s window; the next
     window's first line carries `suppressed_before=` when the previous one dropped lines.
   - **Hooks:** `handleHostUnixConn` (guest dial), `handleGuestVsockConn` (host socket create, host
     connect, `relay.start()`), and the relay-completion task (active count, lifetime).
   - **Upstream status:** not upstreamed; additive. **Tests:** none yet — the vendored package carries
     no test target, and the type is compile-checked by the macOS build only (parses on Linux).

## Re-vendoring a newer upstream commit

1. `git clone` upstream (or copy `.build/checkouts/containerization` after bumping the URL pin
   temporarily), check out the desired commit.
2. `rsync -a --exclude=.git --exclude=.build --exclude=.swiftpm --exclude=Tests/ --exclude=docs/ \
   --exclude=images/ <upstream>/ third_party/containerization/`
3. Remove the `.testTarget(...)` blocks from `third_party/containerization/Package.swift`.
4. Re-apply patch #1 (the `vmExtensions` field + the `vmConfig.extensions = …` forward), patch #2
   (`LinuxProcess.killProcessGroup(_:)`), patch #3 (the `setupIO` stdio-connection log + its
   `import os` / `nucleicIOLog`), patch #5 (the non-blocking stdio relay: `nucleicSetNonBlocking` /
   `nucleicDrainNonBlocking` + the rewritten `readabilityHandler` blocks), and patch #6 (the atomic
   stdio-or-abort guard in `start()`), patch #7 (the bounded `deleteProcess` timeout in
   `Vminitd.swift`), and patch #8 (the `ManagedProcess.start` event-loop offload in `vminitd/`). Grep
   for `[Nucleic vendored patch]` to find every site, and patch #9 (per-exec cgroups) across
   `Cgroup2Manager.swift` / `ManagedContainer.swift` / `ManagedProcess.swift`, patch #10
   (`Socket.acceptStream` transient-error tolerance + `isTransientAcceptError`), patch #11 (the
   `UnixSocketRelay` per-connection containment + fail-fast closes), patch #12 (the `VsockProxy`
   cleanup/`try!`/listener hardening in `vminitd/`), patch #13 (the prompt-free
   `KeychainQuery` reads: `withoutInteractiveUI` + the `errSecInteractionNotAllowed` handling +
   the `save` duplicate retry), and patch #14 (the non-blocking/non-spinning guest I/O plane:
   `IOPair` backpressure, the `OSFile.splice` EAGAIN return, and the `VsockProxy` pre-registration
   non-blocking fds — all in `vminitd/`), patch #15 (the per-direction
   `OSFile.RelayDirection`/`OSFile.relay` rewrite + the two-direction `VsockProxy.handleConn`,
   which supersede the upstream `SpliceFile`/`splice` shapes entirely — in `vminitd/`),
   patch #16 (loss-free stdio teardown: the `IOPair` HUP-with-pending return, the
   `setExit` stdin-only close + grace pass, the `VsockProxy` hangup flush + connect-leak
   close, and the `StandardIO`/`TerminalIO` partial-failure cleanup — in `vminitd/`),
   patch #17 (epoll registration generations in `ContainerizationOS/Linux/Epoll.swift` +
   the generation-checked, non-clobbering `ProcessSupervisor` handler table + `DupIOCloser`
   and the `TerminalIO` dup destination — spans `Sources/` AND `vminitd/`), and patch #18
   (the `startStdinRelay` GCD write offload in `Sources/Containerization/LinuxProcess.swift`
   — host side), and patch #21 (hydrangeaos_gate: the two `SandboxContext.proto` RPCs +
   regenerated stubs, both `HydrangeaGate.swift` files, the `ManagedProcess`/`ManagedContainer`/
   `Server+GRPC`/`Server` hooks, and the `Vminitd`/`VirtualMachineAgent`/`LinuxContainer`
   client — spans `Sources/` AND `vminitd/`), and patch #23 (the new
   `Sources/Containerization/HostFileTableCapacity.swift` + the capacity check in
   `VZVirtualMachineInstance.connect` — host side; the matching guard in
   `MacVMInstance.connectAgent` in `HydrangeaWorkspacesDarwin` lives outside this tree), and patch #24
   (the `UnixSocketRelayTelemetry` type + its call sites in `UnixSocketRelay.swift`). After
   re-applying any `vminitd/` patch, rebuild + publish the custom init image
   with `make vminit-image` + `make vminit-image-push`, and bump `ContainerEngine.vminitReference`.
5. Update the commit hash above and in the root `Package.swift` comment.
6. `swift build` and run the balloon tests.
