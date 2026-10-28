# Incident 2026-10-25: Canary host crashes on a full system file table

Two app crashes, about two hours apart, with the host's file table at 95–100% of `kern.maxfiles`. Status:
fixed in `2f5f9f98d1` (see §6) but the fixes only protect an app and an agent image built from it;
open items are in §7. Related: [INCIDENT_2026-10-23_CANARY_JETSAM.md](INCIDENT_2026-10-23_CANARY_JETSAM.md)
(a separate incident, whose Resolution section records the same commit), and the earlier guardrail in
`docs/CONTAINER_STALL_REMEDIATION.md` (virtio-fs descriptor pressure, measured 2026-10-17).

**Verification key:** **V** = verified in code or reproduced by the investigator; **E** = established
from host evidence (diagnostic reports, `container.health` logs, the worktree lock log).

## 1. Summary

The app died with `EXC_BREAKPOINT` on a thread running `VZVirtualMachineInstance.connect` while the
host's system file table was nearly full. `-[VZVirtioSocketDevice connectToPort:completionHandler:]`
calls `socketpair(2)` and, on any failure but `EINTR` (`EMFILE` and `ENFILE` included), runs
`Base::report_fixme_and_trap`, which deliberately traps the whole host process inside Apple's closed
Virtualization framework. Nothing in our code can catch it, so the only defence is not to make the call
when it is likely to fail.

virtio-fs keeps one host descriptor open per file a guest has cached, and a guest with plenty of memory
never forgets. About ten guests building on the shared worktree took the table from 58% to 100% inside
60 s. The existing pressure loop saw it (`file_table pressure_critical`) and could not act in time.

## 2. What happened

| When (2026-10-25) | Event | Evidence |
|---|---|---|
| 20:26:19 | First crash: `EXC_BREAKPOINT` on the VM queue thread inside `VZVirtualMachineInstance.connect(port:deadline:deadlinePolicy:)`. | diagnostic report (E) |
| Within 60 s | `container.health` `file_table` readings: **58% → 95% → 100%** of `kern.maxfiles` (245,760). | `container.health` (E) |
| Same window | Descriptors held by the Virtualization (VM) processes: 65k, 28k and 26k open files; then 103k and 85k; then 96k and 83k. | `container.health` (E) |
| 22:25:12 | Second crash, same trap, same call chain. | diagnostic report (E) |

The trap is in `-[VZVirtioSocketDevice connectToPort:completionHandler:]` → `Base::report_fixme_and_trap`,
running on the VM queue inside `VZVirtualMachineInstance.connect(port:deadline:deadlinePolicy:)`. The
three process readings and the three table readings are given as the logs record them; this document does
not pair each with a crash.

## 3. Root cause

1. **Virtualization traps the process on any `socketpair` failure** other than `EINTR` (V: the call chain
   above). A vsock dial is therefore a potential host crash whenever the file table or the process's
   descriptor limit is nearly exhausted.
2. **The descriptors come from the guests.** virtio-fs holds one host descriptor per guest-cached file.
   The guests were the control container and the Orchestra scratch containers, running ~10 concurrent
   cold Swift builds under the worktree's `.build/<name>` on the virtiofs share, which refill 77k–200k
   inodes a minute (E). The lock log showed `.build/b1/*` (E).
3. **The build scratch redirect was bypassed.** The Makefile's virtiofs detection
   (`scripts/lib/build-scratch.sh`) redirects SwiftPM to `$HOME/.nucleic-scratch/<hash>` on the guest's
   own disk, but a build given an explicit scratch path skips it and writes into the share.

### Why the existing guardrail did not prevent it

The guardrail (`ContainerizationWorkspaceEngine+FileTablePressure.swift`) polls every 15 s and, at
critical level, still spaced reliefs 60 s apart, and between reliefs only logged a "spaced" line while
the table filled. Relief is itself an exec that dials every live guest, so it needs a vsock dial exactly
when dials are failing. After a relief the loop took a reading about 0.2 s later, which was misleading:
Virtualization closes the host descriptors some time after the guest forgets its inodes. A reading taken
at once showed VM descriptors 75,832 → 73,993 when the guest had dropped 203,956 → 966, so a relief that
worked looked as if it had not.

## 4. Fixes

Three changes, in one commit; the tests are listed under each.

### 4.1 Refuse the dial (vendored containerization patch #23, `PATCHES.md`)

`HostFileTableCapacity.checkDialCapacity(sampler:logger:)` is public, allocation-free and compiles on
Linux (the live reading is Darwin-only and reports a sample failure elsewhere). It makes one `sysctl(2)`
for `kern.num_files` through a cached MIB, one `getrlimit(2)` and one `proc_pidinfo(PROC_PIDLISTFDS)` size
query for the process's descriptor count, with `kern.maxfiles` and `kern.maxfilesperproc` cached. It
refuses when fewer than `minimumSystemMargin` (8,192) system entries are free, or fewer than
`minimumProcessMargin` (1,024) descriptors are free under `min(RLIMIT_NOFILE soft, kern.maxfilesperproc)`,
throwing the typed, retryable `HostFileTableExhausted` (scope `system` or `process`, with the measured
numbers, system reported first). A sampler failure fails open with a logged warning, so a `sysctl` hiccup
never blocks dials.

`VZVirtualMachineInstance.connect` runs the check on the VM queue immediately before `vsock.connect` and
fails the attempt with the error instead of calling Virtualization; every host dial (`exec`, `dialAgent`,
`dial`, `freshChannelPing`) goes through `connect`. `MacVMInstance.connectAgent` (`MacVMAgentClient`)
applies the same probe to the macOS-guest agent dial (importing only `HostFileTableCapacity` and
`HostFileTableExhausted` from Containerization), and a refused dial leaves the guest agent state
`.unprobed` so a later call retries instead of caching "no agent". Not upstreamed: upstream has no
capacity check and the trap is inside Virtualization.

Tests: `HostFileTableCapacityTests` (8: a comfortable margin passes, a thin system or process margin
throws, the exact boundaries, system reported first, a sampler failure fails open, the live sample is
sane, the constants).

### 4.2 Faster, shorter-spaced relief

`FileTableReliefGovernor` (spacing and cadence, free of the clock, the host and the guests) uses a 10 s
floor between reliefs at critical level (each relief is an exec that dials every live guest, so not zero)
and keeps the 60 s spacing at warning level. The loop polls every 3 s while the last reading was past the
relief threshold and every 15 s otherwise.

`FileTablePressureMonitor` is one pass with every outside effect injected (sampler, clock, sleep, relieve,
emit). It reads, relieves if due, takes an immediate reading right after the exec returns and a settled one
2 s later, and decisions use the settled one. It emits `pressure`, `skipped` (with the time remaining),
`relieved` (immediate and settled readings) and `stillCritical` events. `ContainerizationWorkspaceEngine`
holds the governor in place of the bare `lastFileTableRelief` instant.

The guest relief script now prints `host:<before>-><after>` when it dropped and `kept:<before>` when it did
not, and drops when the count exceeds the host floor (8,192) or a non-zero guest cap, reading
`/run/hydrangeaos/inode-cap` only if it exists, so a host-forced drop never waits for more inodes than the
guest's own watcher would tolerate.

Tests: `FileTableReliefGovernorTests` (8: spacing by level, cadence follows the reading, a pass engages
and disengages the fast cadence, the settled reading decides, critical repeats at its floor while warning
keeps the long spacing, a skip logs the remaining time).

### 4.3 In-guest inode cap

`hydrangeaos-init`'s `inode_cap.rs` spawns a best-effort thread (`main.rs` calls `inode_cap::spawn()`; it
never panics PID 1 or touches the primary command) that once a second reads the allocated-inode count from
`/proc/sys/fs/inode-nr` and, above the cap, writes `2` to `/proc/sys/vm/drop_caches` (dentries and inodes
only, never `3`, which would also discard the page cache). Enforcement needs no host round trip.

Cap sources, first match wins:

1. the kernel command line `hydrangeaos.inode_cap=<n>` (read once);
2. the file `/run/hydrangeaos/inode-cap` (re-read every tick, so the host can retune a live guest through
   the agent);
3. `DEFAULT_CAP` of 16,384, sized so ten guests at the cap hold ~164k descriptors and leave ~80k of the
   table.

`0` disables it and keeps re-reading the source. Drops are separated by a 5 s cooldown, never closer than a
2 s floor, and a drop that leaves more than half the cap behind (the inodes are pinned) warns once and
backs off. The policy (`decide`, `record_drop`, `note_sample`) is a pure function of (cap, count, now,
state).

Tests: `inode_cap.rs` carries 9 unit tests of the policy and parsing (idle at or below the cap and when
disabled, drop above the cap and respect the cooldown, a rise back above the cap is needed for the next
drop, the hard floor, an ineffective drop warns once and backs off, exactly half the cap is effective,
command-line, `inode-nr` and cap-file parsing, cap precedence).

### 4.4 Rollout requirement

**Running guests keep the old init until the agent image is rebuilt and containers are recreated.** The
`hydrangeaos` workflow builds the musl binary and stages it through
`os/packages/hydrangeaos-init/stage.sh`. Fixes 4.1 and 4.2 are host-side and take effect with the app;
4.3 does not take effect in any existing container until then.

## 5. Operational decisions (2026-10-26)

- **Fix 3 (the in-guest inode cap) is approved**, together with the worker-build throttle. The throttle is
  not part of the file-table commit.
- **Orchestra worker builds are throttled** to two concurrent, with `-j 2`, and their scratch output goes
  off the share. This addresses the load source (cause 2) rather than the trap.
- **Stopgap on the host: `sudo sysctl kern.maxfiles=524288`**, run by the owner. It raises the ceiling the
  percentages were measured against and does not survive a reboot.

## 6. Verification and landing

The three fixes landed on 2026-10-27 in `2f5f9f98d1` "Nucleic: Hydrangea Platform Conversion", which
carries the 2026-10-23 incident's waves 2–3 as one commit; the slice message for this change is its
record.

Verified: Linux builds `hydrangeaos-init` (debug, release, clippy clean) and its 9 tests pass; the watcher
was run live in a container against a real `/proc` with a cap file of 1000, 0 and absent. Darwin (owner's
Mac, `host_exec`, `--build-system native`): `HydrangeaWorkspacesDarwin` builds and its 21 file-table tests
pass (the two new suites plus `ContainerVMStopTests`), the hydrangea SDK's full suite passes 4,190 tests
serially, and `make dev` builds the app.

## 7. Open items

- **Apple Feedback Assistant report.** The trap is inside Virtualization; a report to Apple is the real
  fix, and until then the dial guard is a mitigation.
- **A per-scratch-container disk or build volume knob.** There is no way today to give a scratch
  container its own disk or build volume, and an explicit scratch path bypasses the redirect (cause 3).
  The throttle reduces the load without removing the
  mechanism.
- **Retune the 16,384 default cap from real Canary readings.** It was sized by arithmetic (ten guests at
  the cap leave ~80k of the table), not measured. `/run/hydrangeaos/inode-cap` lets the host retune a live
  guest.
- **The `UnixSocketRelay` telemetry patch (#24) has no tests.** It has no test target of its own (it is
  compiled by `make dev`); see the 2026-10-23 incident's token-proxy subsection.
- **Agent image rebuild** (§4.4): until it ships, no existing container has the in-guest cap.
