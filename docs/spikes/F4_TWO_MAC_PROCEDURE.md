# F4 two-Mac validation: owner procedure

> **Status (2026-10-08): ready to run; nothing measured yet.** This is the owner-run half of
> F4 in [HYDRANGEA_PLATFORM_PLAN](../../hydrangea/docs/HYDRANGEA_PLATFORM_PLAN.md) (validation
> spikes) and E0 in [AGENT_EVACUATION](../AGENT_EVACUATION.md). It needs two or more real Macs on a
> LAN and, for part (e), physical lid and power changes, so an agent cannot do it. The other F4
> spikes (Claude and Codex mid-turn resume) are scripted separately; see
> [scripts/spikes/README.md](../../scripts/spikes/README.md).

## What this produces

| Section | Question it answers | Decides |
|---|---|---|
| (b) LAN RTT and jitter | What do RTT, jitter and loss look like on Wi-Fi, wired, and under load? | B4's sub-second eligibility thresholds (open question 2: *p99 RTT ≤ 5 ms over 60 s on a direct LAN or wired path, both ends on AC*) and how many missed 100 ms beats are safe to tolerate |
| (c) Live two-Mac transfer | Does MESH_TRANSFER Phase 5 actually work between two physical Macs, and how long does it take? | Closing the Phase 5 "live two-Mac validation pending" item; E0 steps 1 and 3 |
| (d) Bulk hand-off of 5+ sessions | Does moving many sessions work, and what does it cost in time and bytes? | E0 step 2; the R9 budget inputs |
| (e) AGENT_EVACUATION UNVERIFIED items | What are the real OS deadlines, payload sizes and link rates? | The R3/R10 deadlines, `bridgeSeconds`, the R9 budget and the `os-*`/`slow-link` drill parameters |
| (f) Results template | | Everything above, pasted back in one shape |

**How to hand results back.** Fill in the tables in section (f), save the raw files under
`docs/spikes/results/` (CSVs, exported logs, `pmset` excerpts), and paste the filled tables back
into the chat. The raw files stay out of the chat; the tables are what the thresholds get set from.
Convention: [scripts/spikes/README.md](../../scripts/spikes/README.md).

**Two Macs, two names.** Throughout, **Mac A** is the Mac that owns the sessions (the "source",
the laptop that would leave) and **Mac B** is the Mac that stays (the "refuge"). Run the LAN
measurements in both directions where asked: the heartbeat runs both ways.

**Time.** About 3 hours with the Wi-Fi and wired runs, the transfers and the bulk hand-off; the
lid-and-power tests in (e) add another hour or two. Parts (b), (c) and (d) can each be done
alone.

---

## (a) Prerequisites

1. **Same dev build on both Macs.** On each, open **Nucleic ▸ About Nucleic** and write down the
   version and build. They must match, and be a **dev-channel** build, which has the build-channel
   banner and the Drills section in the Mesh Viewer. Record the checkout commit you built from:
   `git -C <repo> rev-parse --short HEAD`. If one Mac is older, its row shows "Update Nucleic on
   <Mac>" and it will not be offered as a transfer destination.
2. **Paired into one mesh.** Settings ▸ Hydrangea ▸ Devices holds the Mesh section: **Add
   device…** on one Mac and **Join mesh…** on the other (a Mac that is already a mesh member only
   offers Add device…). Both Macs must show each other as online.
3. **Both on AC.** Plug both in and leave them awake for the whole of (b) to (d). Confirm:
   ```sh
   pmset -g batt | head -2        # expect: Now drawing from 'AC Power'
   ```
   Also turn off Low Power Mode (System Settings ▸ Battery) and quit anything heavy (backups,
   Time Machine, large downloads, Spotlight reindexing). Wi-Fi in particular reacts to background
   load.
4. **Confirm the direct path in the Mesh Viewer.** Open **Window ▸ Hydrangea Mesh Viewer**
   (⌥⌘M) on both Macs, or Settings ▸ Hydrangea ▸ Diagnostics ▸ **Open Hydrangea Mesh Viewer**.
   In the **Hosts** list the other Mac's row must say **via Direct (LAN)** (a hole-punched
   direct path reads **via Direct**). **Via Relay** or **via Tailnet** is not the path you are
   measuring: pick the LAN connection method in Settings ▸ Hydrangea ▸ Network, reconnect, and
   check again. Screenshot the row on each Mac; it goes in the results.
5. **Get the scripts onto both Macs.** From the repo on each Mac (same commit), or copy the two
   files:
   ```sh
   scp scripts/spikes/lan-rtt.sh scripts/spikes/lan-rtt-analyze.py <user>@<other-mac>.local:~/f4/
   ```
   They need only `/usr/bin/python3` (Command Line Tools; `xcode-select --install` if missing),
   `curl`, `netstat`, `route`, `pmset`, `networksetup` and `system_profiler`, all stock macOS.
   If the copy lost the executable bit, run `chmod +x lan-rtt.sh`.
6. **Find the LAN address of each Mac** (not the tailnet `100.x` address):
   ```sh
   ipconfig getifaddr en0     # Wi-Fi on most laptops; `networksetup -listallhardwareports` lists the rest
   ```
   Note which interface carries the traffic. The script prints it and warns if the route goes via a
   tunnel or a gateway.
7. **Firewall.** The first run of `lan-rtt.sh serve` may raise the macOS "accept incoming
   connections for python3" prompt. Allow it. The ports are udp/9477 (echo) and tcp/9478 (load
   file); change them with `--port` and `--http-port`.
8. **Clocks.** Cross-Mac timestamps are not used for any number below, only durations measured on
   one Mac. Keep both on automatic time anyway (System Settings ▸ General ▸ Date & Time).

---

## (b) LAN RTT and jitter

### What the script does, and why this design

`scripts/spikes/lan-rtt.sh` runs a small **UDP echo pair in Python 3** (`/usr/bin/python3`, standard
library only). The far Mac runs the echo server; the near Mac sends a 64-byte datagram every
`--interval-ms` (default **100 ms**, B4's heartbeat proposal) and times each echo in user space.

Why not `ping`: macOS refuses `ping -i` below 1 s unless root, so the 100 ms cadence needs
`sudo`. ICMP is also answered in the kernel, which hides the user-space scheduling and wake-up
jitter that a real heartbeat message would see. The echo pair measures what a 100 ms app-level
heartbeat would see, needs no root, and is the same on every Mac that builds the dev app. A Swift
script would also work but needs a compile step per Mac for no gain. (`ping` remains a fine
cross-check: `ping -c 20 <peer>` at the default 1 s interval.)

Each run writes one CSV (`seq,t_send_s,rtt_ms`; a blank `rtt_ms` is a lost sample) with `# key=value`
header lines: this Mac's name and model, the peer, the **interface**, **Wi-Fi or wired**
(from `networksetup -listallhardwareports`), the **link speed** (Wi-Fi: PHY mode, channel, transmit
rate and signal from `system_profiler SPAirPortDataType`; wired: the `ifconfig` media line, for
example `1000baseT <full-duplex>`), and the **power source of this end** (`pmset -g batt`).
Footer lines record interface byte counters before and after, so a load run also yields the
achieved link rate. Output goes to `docs/spikes/results/lan-rtt/` by default.

> **Localhost numbers are meaningless.** The script was syntax- and logic-tested against
> `127.0.0.1` in a macOS VM, where it labelled the run `loopback` and the analyzer printed a
> LOOPBACK caveat. Those RTTs (sub-millisecond p50, occasional tens of milliseconds from VM
> scheduling) say nothing about a LAN. Only runs between two real Macs count. The Wi-Fi link-detail
> parsing could not be exercised in a VM (no Wi-Fi); if the `link:` line reads `unknown (record by
> hand)`, copy the numbers from Option-click on the Wi-Fi menu bar icon (Tx Rate, Channel, PHY
> Mode, RSSI) into the results.

### Run matrix

Do these six runs, each **60 s** (the threshold is defined over 60 s). Use `--medium wifi` or
`--medium wired` only if the auto-detection is wrong.

| # | Link | Direction | Load | Command on the near Mac |
|---|---|---|---|---|
| W1 | Wi-Fi both ends | A → B probes | none | `./lan-rtt.sh probe --peer <B-ip>` |
| W2 | Wi-Fi both ends | B → A probes | none | same, swapped |
| W3 | Wi-Fi both ends | A → B probes | 1 GiB pull | `./lan-rtt.sh probe --peer <B-ip> --load` |
| E1 | Wired both ends | A → B probes | none | `./lan-rtt.sh probe --peer <B-ip>` |
| E2 | Wired both ends | B → A probes | none | same, swapped |
| E3 | Wired both ends | A → B probes | 1 GiB pull | `./lan-rtt.sh probe --peer <B-ip> --load` |

If a Mac has no Ethernet, use a USB-C or Thunderbolt Ethernet adapter. To measure wired, **turn
Wi-Fi off on both Macs** (or the OS may pick it) and re-read the Hosts row in the Mesh Viewer. A
mixed pair (one Wi-Fi, one wired) is a useful extra run; label it with `--tag mixed`.

### Steps

1. **Far Mac (B):** start the server and leave it running for all runs of that link type.
   ```sh
   cd ~/f4          # or the repo's scripts/spikes
   ./lan-rtt.sh serve
   ```
   It creates a 1 GiB `load.bin`, serves it on tcp/9478, runs the UDP echo on udp/9477 and prints
   this Mac's addresses. If it says an address is already in use, an earlier `serve` is still
   running: find it with `lsof -nP -iUDP:9477 -iTCP:9478` and `kill` it. Stop a server with
   Ctrl-C in its Terminal, not by killing only the shell, or the echo process outlives it.
2. **Near Mac (A):** idle run first.
   ```sh
   ./lan-rtt.sh probe --peer <B-lan-ip> --tag W1
   ```
   It prints the route, medium, link and power, warns about a tunnel, a gateway or battery power,
   runs for 60 s, writes the CSV and runs the analyzer.
3. **Run W2 / E2 with the roles swapped:** `serve` on A, `probe` on B. The power line in the CSV is
   for the probing end, so you need the probe from **both** Macs to cover both power sources.
4. **Under load (W3 / E3):**
   ```sh
   ./lan-rtt.sh probe --peer <B-lan-ip> --load --tag W3
   ```
   This starts back-to-back `curl` pulls of `http://<B>:9478/load.bin` one second before the
   first sample and stops them at the end. The pull loads the B → A direction. Run it once in
   each direction (swap the roles) if time allows, because a Wi-Fi uplink and downlink behave
   differently. A load run reports the interface byte counters, which give the **achieved link
   rate** (the analyzer prints average in and out Mbit/s).
5. **Analyze everything together** (any Mac; copy the CSVs to one place first):
   ```sh
   python3 scripts/spikes/lan-rtt-analyze.py --md docs/spikes/results/lan-rtt/*.csv
   ```

### What the analyzer reports

For each CSV: p50, p90, p99 and max RTT (nearest-rank percentiles); **jitter** = p99 of
|rtt[i] − rtt[i−1]| over consecutive samples; loss; the **longest gap** between received echoes
(the start and end of the run count as arrivals, so an outage at either end shows); a verdict
against the B4 proposal (**PASS** when p99 ≤ 5 ms over ≥ 60 s; **INSUFFICIENT** under 60 s; load
runs are marked informational); and, for a 100 ms heartbeat, the number of **false declarations**
that miss tolerances of **2, 3 and 5** would have produced. Tolerating K misses means the peer is
declared dead once the silence exceeds (K + 1) × 100 ms, that is 300, 400 and 600 ms. Every such
event on a healthy link is a false takeover that the generation fence would have to roll back
(AGENT_RESUSCITATION decision 7). The same block lists the total beats missed, the worst run of
consecutive missed beats, and a histogram of run lengths, so a different K can be read off.
Caveats print for a non-AC end, a tunnel or gateway route, a loopback run, loss, and sender stalls.

### Interpreting the results

The thresholds for B4 come from these runs:

- If **idle wired and idle Wi-Fi both PASS** with zero false declarations at K = 3, the proposal
  stands for both. If only wired passes, make sub-second eligibility **wired-only**.
- If the **load runs** show p99 above 5 ms or false declarations at the chosen K, the heartbeat
  needs to be prioritised (separate socket or QoS) or K raised; record the load-run p99 and the
  longest gap, because they set the margin.
- Pick K as the smallest of 2, 3, 5 with **zero false declarations in every idle run and in the
  load runs**; the detection latency is (K + 1) × 100 ms.
- If a Wi-Fi run fails, repeat it at a different time of day: neighbours' networks change the
  answer.

**Paste back** for each run: the analyzer's block (or the `--md` table row), the `link:` and
`power=` lines, and attach the CSV under `docs/spikes/results/lan-rtt/`.

---

## (c) Live two-Mac transfer (MESH_TRANSFER Phase 5)

### What Phase 5 validation requires

[MESH_TRANSFER](../MESH_TRANSFER.md) says everything in Phase 5 is built and tested but "has only
been demo-verified": the engine (2-phase commit), destination, source driver and UI, moved-session
visibility, relaunch recovery, arrived-from provenance and stranded-arrival recovery. It lists
exactly one remaining item: the **native-transcript memory-carry spike** (hand-copy a native
transcript between two Macs and try `claude --resume`), which decides whether memory carry stays
on by default or the importer forces the fresh-context fallback. AGENT_EVACUATION E0 steps 1 and 3
add a move with the **network pulled mid-way**, with recovery confirmed on both sides. The steps
below cover all of that. (`hydrangea/docs/MESH_TRANSFER.md` has the same Phase 5 text; it differs
only in a header note, file-link prefixes and an older version of the sidebar section, so there is
nothing extra to validate there.)

### What the app records, and where

| Evidence | Where | Resolution |
|---|---|---|
| Event trail (**Transfers** category) | Mesh Viewer ▸ **Events** pane (filter: category *Transfers*) | wall-clock **seconds** |
| In-flight transfer state (`offering`, `streaming`, `awaitingReady`, `tombstoned`, `staging`, `ready`; `committed` or `activated` when done) | Mesh Viewer ▸ **Session transfers** | live only; vanishes when complete |
| Rolling mesh log, survives relaunch | Settings ▸ Hydrangea ▸ Diagnostics ▸ **Mesh debug logging** (turn on first) | per event |
| Full report | Settings ▸ Hydrangea ▸ Diagnostics ▸ **Export Mesh Logs…** or **Export Detailed Hydrangea Logs…** (writes `nucleic-mesh-logs-<date>.txt` / `nucleic-hydrangea-detailed-<date>.txt`; the detailed one includes in-flight transfers) | per event |
| Live flow list | Settings ▸ Hydrangea ▸ Diagnostics ▸ **Network activity** (kind *Transfer*) | state only; **no byte counts for transfers** |
| Sub-second timestamps | Terminal: `log show --last 10m --predicate 'subsystem == "com.nucleic" AND category == "mesh"' --style compact` | milliseconds |

The viewer shows seconds only, so use the `log show` line when a step takes less than a few
seconds. **The app does not record bytes moved for a transfer** (the transfer entries in Network
activity carry no byte count); measure them from the interface counters (below).

The events to read, per side:

| Mac | Event message (Transfers) | Means |
|---|---|---|
| A | `transfer out: session <id> → <B>` | you clicked Transfer…, `moveSession` started (**t0**) |
| A | `transfer out: "<title>" detached for <B>` | session quiesced and off every list (source lease taken) |
| B | `transfer in: offer from <A>` | offer received (**t_offer**) |
| B | `transfer in: commit received` | source sent commit |
| B | `transfer in: "<title>" activated here` | session is live on B (**t_active**) |
| A | `transfer out: session <id> committed to <B>` | A saw the confirm (**t_committed**) |
| A | `transfer out: "<title>" restored here — …` | failed before the tombstone; the session lives on A |
| A | `… committed but unconfirmed — recovery finishes it` | failed after the tombstone (recovery path) |

### Helper for bytes on the wire

Define this once per Mac (replace `en0` with the interface from the Hosts row):

```sh
IF=en0
nic() { netstat -ib -I "$IF" | awk '$3 ~ /^<Link/ { print $(NF-4), $(NF-1); exit }'; }   # prints: ibytes obytes
nic > /tmp/nic.before        # before the action
# ... do the transfer ...
nic > /tmp/nic.after
paste /tmp/nic.before /tmp/nic.after | awk '{ printf "in %d B, out %d B\n", $3-$1, $4-$2 }'
```
Do it on **both** Macs and keep other network use idle. The sender's *out* and the receiver's *in*
bracket the transfer payload plus framing and encryption overhead. Divide by the seconds between
`t_offer` and `t_active` for the achieved rate.

### Steps

**C0. Set up the test project and sessions.**
1. Pick a small git project that exists on **both** Macs and is added to Nucleic on both. The
   destination matches by project UUID, root commit or normalised remote, so a clone of the same
   remote on B works. The repo must not be shallow, partial, LFS, or have submodules (the transfer
   probe rejects those shapes).
2. On A, open the project and create a chat. Have it do two real turns that make a file edit and
   leave an **uncommitted** change (the transfer snapshot-commits it as `nucleic: transfer
   snapshot`). Wait until the chat is **idle** (a session mid-turn is rejected as not quiescent).
3. Record the session's short id. It is shown in the Mesh Viewer **Session transfers** rows and in
   event lines (`session ab12cd34`).
4. On both Macs: Settings ▸ Hydrangea ▸ Diagnostics ▸ turn **Mesh debug logging** on. In the Mesh
   Viewer Events pane, filter category **Transfers**, and click the trash icon to clear the log so
   the run starts clean.
5. Run the NIC helper's "before" on both Macs.

**C1. Happy path, A → B.**
1. On A, in the sidebar **right-click the chat ▸ Transfer… ▸ <B>**. (The menu item is only
   offered when B is connected, advertises transfer support, and is projection-ready; if it is
   absent, go back to (a)4.) Start a stopwatch at the click. Write down **t0**: the time of the
   `transfer out: session …` event.
2. Watch the Mesh Viewer **Session transfers** section on both Macs and note each state change and
   its time.
3. When the chat appears on B, stop the stopwatch. Record t_offer and t_active from B's events,
   and t_committed from A's.
4. Run the NIC "after" on both Macs; compute bytes.
5. **Verify the outcome:**
   - B's sidebar shows the chat with the inbound chevron; hover it: the tooltip names A.
   - A's sidebar shows it under **Archived** as **Moved to <B>**, read-only, with the mutating
     actions suppressed.
   - On B: `git -C <B's worktree path> log --oneline -3` shows the branch with the
     `nucleic: transfer snapshot` commit and `git status` is clean.
   - On B, open the chat and send: *"What did we just change, and why?"* Record whether it answers
     from context (**memory carried**) or says it has no prior context (**fresh-context
     fallback**).
6. Export **Export Detailed Hydrangea Logs…** on both Macs into `docs/spikes/results/`.

**C2. Repeat C1 three times** (a fresh chat each time) to get a spread, ideally with payloads of
different sizes: a small edit, a chat in a repo with a few hundred MB of history, and a chat with a
long transcript. Record each run in the table.

**C3. Bring it here, B → A.** On B, in the sidebar find a chat A owns (it appears under A's host
group), **right-click ▸ Transfer… ▸ "<B> (this Mac)"**. The owner runs its own move on request, so
the Events pane on A shows `transfer requested by peer → <B>` and then the usual lines. Record the
time and verify as in C1.

**C4. Rejections (quick).** Try Transfer… on a chat that is **mid-turn** (expect no destinations
or a not-quiescent rejection), and on an archived chat (no menu). Note what the UI says. Not
timed.

**C5. Network pulled mid-way (E0 step 3).** Create a chat in a repo large enough that the
transfer takes tens of seconds (commit a ~300 MB random file on the session's branch:
`dd if=/dev/urandom of=big.bin bs=1m count=300 && git add big.bin && git commit -m big`).
1. Start the transfer as in C1. While **Session transfers** shows `streaming`, pull the network on
   **B**: unplug the cable (wired) or turn Wi-Fi off. Note the state and time.
2. Leave it for 60 s. Record what A shows (`restored here` or `committed but unconfirmed`), whether
   the chat is back and usable on A, and what B shows.
3. Restore the network. Wait for the Hosts row to return to *via Direct (LAN)*. Record what each
   side does on reconnect (the app runs `recoverInterruptedTransfers` on every peer reconnect).
4. Repeat with the cut landing later: start another transfer and cut the network as soon as the
   state reaches `tombstoned` (A has the tombstone, commit not yet confirmed). Expected: A never
   revives the session; recovery re-sends the commit when B returns.
5. Record the end state on both Macs: the chat exists exactly **once** and runs on exactly one Mac.

**C6. Relaunch recovery (stranded arrival).** Start a transfer, and as soon as B logs
`transfer in: offer`, force-quit Nucleic on B (⌥⌘Esc ▸ Force Quit, or `pkill -9 Nucleic`),
relaunch it, and look for the **Interrupted arrivals** section in Settings (it lives with the
mesh/remote-access section under Hydrangea ▸ Devices and appears only when there is one). Try
**Activate** on one and **Discard** on another. Record whether each worked and what A showed in the
meantime.

**C7. Memory-carry spike (the one open Phase 5 item).** This validates whether a transcript
hand-copied to another Mac resumes with its memory. The scripted version is the Claude mid-turn
resume spike (`scripts/spikes/claude-midturn-resume`); the by-hand check:
1. On A, in a project directory with a finished `claude` conversation, find the native transcript:
   `ls -t ~/.claude/projects/*/*.jsonl | head -3`. Its file name is the session UUID. The parent
   directory is the project path with `/` and `.` replaced by `-`.
2. Copy it to B into the directory for **B's** project path (same encoding of B's path):
   `scp <file> <B>:~/.claude/projects/<encoded-B-path>/`.
3. On B, in that project directory: `claude --resume <uuid>` and ask about something said in the
   first conversation. Record: resumed with context (**yes/no**), any error text, and whether a
   different absolute path inside the transcript caused trouble.
Run the same check against a Nucleic transfer (C1 step 5): memory carried or fallback?

**Record** (results template, section f): per transfer, the times t0, t_offer, t_active,
t_committed (and the stopwatch click-to-visible time), bytes in/out on each Mac, the achieved rate,
the outcome checks, and for C5 and C6 the end states.

---

## (d) Bulk hand-off of 5+ sessions

### What exists today

- **There is no "Evacuate this Mac" UI.** `grep -rn Evacuate Sources/ hydrangea/Sources/` finds
  nothing. It is AGENT_EVACUATION R11 and E-phase work, not started.
- **There is a bulk hand-off engine with no UI entry point.** `AppStore.transferableSessions()` and
  `AppStore.moveSessionsToPeer(_:to:label:)` exist and are unit-tested
  (`AppStoreSyncBridgeTests.bulkHandoffListsEligibleAndRollsUpFailures`), and `HandoffSheet`
  (the select-all checklist with a "Move N chats" button) still exists in
  `Sources/NucleicApp/RemoteAccessView.swift`, but the per-peer **Hand off…** button was removed from
  the Mesh section and the sheet is "currently unwired … retained for the relocated hand-off entry
  point". MESH_TRANSFER still describes the old button; the doc is stale on this point.
- **The nearest manual path is the single-session Transfer… menu, repeated.** Every session
  moves through the same `moveSession` path that `moveSessionsToPeer` calls, one chat at a time.
  This validates the engine at the mass-move level, but not the sheet or the sequencing and
  failure rollup in `moveSessionsToPeer`. Say so in the results.

### Steps

**D0. Seed six sessions on A** in one or two projects that also exist on B, of mixed sizes:
- two small (a one-line edit each),
- two medium (a few turns each, plus an uncommitted file),
- one large (a few hundred MB of repo history, or a long transcript),
- one deliberately **mid-turn** (start a long task and do not wait) to confirm it is excluded.

Record each one's short id and what makes it big. Measure its payload inputs now:
```sh
du -sk <worktree>                         # working tree size, KiB
git -C <worktree> count-objects -vH       # object store size
ls -l ~/.claude/projects/*/<uuid>.jsonl   # native transcript size (Claude)
```

**D1. Serial run (the baseline).** For each of the five idle sessions, **smallest first** (the
order R5 would use):
1. NIC "before" on both Macs.
2. Transfer… ▸ <B> from the sidebar; wait for A's `committed to <B>` event.
3. NIC "after"; record t_offer, t_active, and bytes for this one session.

Per-session bytes are what the R9 budget needs ("payload divided by measured link rate").

**D2. Rapid run.** Create five more sessions (or move D1's sessions back with C3), then click
Transfer… on all five within about 10 seconds without waiting. This exercises concurrent moves to
one refuge; AGENT_EVACUATION's design is "one at a time per refuge". Record whether they ran in
parallel, serialised, or failed, any error text, and the total time from the first click to the
fifth `activated here` on B. Record NIC totals for the whole run.

**D3. Verify.** On both Macs check each session exists exactly once and runs on one Mac, the
mid-turn one stayed on A, and A shows five **Moved to <B>** tombstones. Export the detailed logs
from both Macs.

**D4. If the real bulk path should be tested.** It needs a dev-only entry point for `HandoffSheet`
(for example a button in Settings ▸ Hydrangea ▸ Devices). That is a code change outside this spike;
ask for it and rerun D1 with the sheet.

---

## (e) AGENT_EVACUATION UNVERIFIED items

`grep -n UNVERIFIED docs/AGENT_EVACUATION.md` finds six marked lines (238, 246, 501, 518, 525,
1017); lines 238 and 1017 are the rule and the E0 task, and 246, 501, 518 and 525 carry the
items. Alongside them are the deadline, payload and link-rate assumptions that E0 steps 5 and 6 say
must be measured before a trigger depends on them. **Some need hardware this spike cannot reach:**
a Windows PC, a Linux host with logind, and a cloud runner. They are listed so nothing is dropped;
mark any you cannot run *not run*.

### The items

| ID | Source | Item | Platform |
|---|---|---|---|
| U1 | R3 sleep row (line 246) | `kIOMessageSystemWillSleep` "must be acknowledged within ~30 s (UNVERIFIED on current macOS)": the **will-sleep acknowledgement window** | macOS |
| U2 | R10 table (line 501) | "**Dark Wake** keeps the mesh reachable (AC-only, UNVERIFIED)" | macOS |
| U3 | R10 (line 518) | Whether taking the helper's `disablesleep` **lease after the lid closes cancels a sleep that has already begun** | macOS |
| U4 | R10 (line 518) | Whether **clamshell mode works on battery** | macOS |
| U5 | R3 sleep row, Windows (line 246) | `PBT_APMSUSPEND`: "about 2 s to react (UNVERIFIED)" | Windows |
| U6 | R10 (line 525) | Whether `ES_SYSTEM_REQUIRED` **holds off lid sleep** | Windows |
| U7 | E0 step 5 | The logind delay (`InhibitDelayMaxSec`, 5 s by default; R3 Linux sleep row) | Linux |
| U8 | E0 step 5, R3 runner row | **Runner SIGTERM grace** (CLOUD_RUNTIME §10 Phase 2 spike) | cloud runner |
| A1 | R19 `os-shutdown`/`-restart`/`-logout` | The assumed **20-second** OS deadline for shutdown, restart and logout (R9 Imminent) | macOS |
| A2 | R4/R10, setting `bridgeSeconds` | The default **90 s** bridge must fit a real evacuation | macOS |
| A3 | R19 `slow-link` | The drill's **1 Mbit/s, 300 ms, 2 % loss** link is an assumption, not a measured case | any |
| A4 | R9, E0 step 6 | **Typical payload sizes** per session and the "size bound" an Advisory pre-staged **idle** session streams on Imminent | macOS |
| A5 | R9, E0 step 6 | **Link rates** to a refuge (LAN, Wi-Fi, wired, hotspot) | macOS |

U1 to U4 and A1 to A5 are in scope for the Mac pair. U5 to U8 are listed with the measurement
someone with that hardware would take.

### Measurement tool: the power logger

E0 step 7 calls for a drill recorder that logs each OS power callback with timing; that tool is not
built. Until it is, use this single-file Swift logger. It logs every system power message, the
lid state and the power source with millisecond timestamps, can **hold the will-sleep
acknowledgement** for N seconds, and (with `--tick`) prints an "alive" line once a second so the
last line before a forced kill shows when the process died. Save as `powerlog.swift` on the Mac
under test (type-checked against the macOS SDK):

```swift
// F4 power-event logger (docs/spikes/F4_TWO_MAC_PROCEDURE.md, section e).
//   swift powerlog.swift [--hold SECONDS] [--tick]
import Foundation
import IOKit
import IOKit.pwr_mgt
import IOKit.ps

var hold: Double = 0
var tick = false
var argv = Array(CommandLine.arguments.dropFirst())
while !argv.isEmpty {
    let a = argv.removeFirst()
    if a == "--hold", !argv.isEmpty, let v = Double(argv.removeFirst()) { hold = v }
    if a == "--tick" { tick = true }
}

let stampFormat = ISO8601DateFormatter()
stampFormat.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
func log(_ s: String) {
    print("\(stampFormat.string(from: Date())) \(s)")
    fflush(stdout)
}

var rootPort: io_connect_t = 0
var notifier: io_object_t = 0

let powerCallback: IOServiceInterestCallback = { _, _, messageType, messageArgument in
    let token = Int(bitPattern: messageArgument)
    switch messageType {
    case 0xE000_0270:
        log("kIOMessageCanSystemSleep (idle sleep) - allowing")
        IOAllowPowerChange(rootPort, token)
    case 0xE000_0280:
        log("kIOMessageSystemWillSleep - holding the ack for \(hold) s")
        if hold <= 0 {
            IOAllowPowerChange(rootPort, token)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + hold) {
                log("acknowledging WillSleep now (held \(hold) s)")
                IOAllowPowerChange(rootPort, token)
            }
        }
    case 0xE000_0290: log("kIOMessageSystemWillNotSleep")
    case 0xE000_0320: log("kIOMessageSystemWillPowerOn")
    case 0xE000_0300: log("kIOMessageSystemHasPoweredOn")
    case 0xE000_0240: log("kIOMessageCanSystemPowerOff - allowing"); IOAllowPowerChange(rootPort, token)
    case 0xE000_0250, 0xE000_0310:
        log(messageType == 0xE000_0250 ? "kIOMessageSystemWillPowerOff" : "kIOMessageSystemWillRestart")
        IOAllowPowerChange(rootPort, token)
    default: log(String(format: "power message 0x%08X", messageType))
    }
}

var port: IONotificationPortRef?
rootPort = IORegisterForSystemPower(nil, &port, powerCallback, &notifier)
guard rootPort != 0, let port else { log("IORegisterForSystemPower failed"); exit(1) }
CFRunLoopAddSource(CFRunLoopGetCurrent(),
                   IONotificationPortGetRunLoopSource(port).takeUnretainedValue(), .commonModes)

func lidClosed() -> Bool? {
    let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    guard svc != 0 else { return nil }
    defer { IOObjectRelease(svc) }
    let v = IORegistryEntryCreateCFProperty(svc, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)
    return (v?.takeRetainedValue() as? Bool)
}
func powerSource() -> String {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let t = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return "unknown" }
    return t as String
}

// Shutdown and logout send SIGTERM before SIGKILL: log it, then keep running so the last "alive"
// line shows when the process was actually killed.
var signalSources: [DispatchSourceSignal] = []
for sig in [SIGTERM, SIGHUP] {
    signal(sig, SIG_IGN)
    let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    s.setEventHandler { log("signal \(sig) received") }
    s.resume()
    signalSources.append(s)
}

var lastLid: Bool? = nil
var lastSrc = ""
var ticks = 0
Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
    let lid = lidClosed(), src = powerSource()
    if lid != lastLid { log("lid " + (lid.map { $0 ? "CLOSED" : "open" } ?? "unknown")); lastLid = lid }
    if src != lastSrc { log("power source: \(src)"); lastSrc = src }
    ticks += 1
    if tick && ticks % 4 == 0 { log("alive") }
}
log("powerlog started (hold=\(hold) s); Ctrl-C to stop")
CFRunLoopRun()
```

Compile once (`swiftc powerlog.swift -o powerlog`) and run `./powerlog --hold 0 | tee powerlog.txt`,
or run it with `swift powerlog.swift`. It must be running before the lid closes, so start it in a
Terminal on the Mac under test and leave the Terminal open. The Mac's own record of the same events
is `pmset -g log` (the `Sleep`, `Wake`, `DarkWake`, `Clamshell Sleep` and `Assertions` lines with
their timestamps); `pmset -g log | grep -E 'Sleep|Wake|Clamshell'` is the cross-check for every
test below.

**Setup common to U1 to U4.** Use a Mac laptop that is safe to disturb (nothing unsaved).
Settings ▸ General ▸ Power ▸ **Smart Sleep** is a variable in U2 to U4: set it as each test says.
Note the current power settings first: `pmset -g`. **Restore the lease after every test:**
`sudo pmset -a disablesleep 0` (the Smart Sleep helper uses the same `pmset -a disablesleep 1`/`0`).

For U2 to U4 the *other* Mac watches the sleeping one. On the laptop under test run
`./lan-rtt.sh serve`; on the other Mac run `./lan-rtt.sh probe --peer <laptop-ip> --duration 300
--tag <test-id>`. The probe's CSV shows exactly when the laptop answered and when it did not, and
the analyzer's "longest gap" is the time asleep. Set `--duration` to cover the test. The probing
Mac must stay awake and on AC.

### U1. Will-sleep acknowledgement window (macOS)

Goal: how long after `kIOMessageSystemWillSleep` the system actually sleeps if the ack is
withheld (documented as about 30 s).
1. On the Mac under test: `./powerlog --hold <N> | tee powerlog-hold<N>.txt`. Try **N = 5, 20, 35,
   60** in four runs.
2. Trigger sleep without the lid: Apple menu ▸ **Sleep** (or `pmset sleepnow`). Wake it with a key
   or the power button after ten seconds.
3. From `powerlog`: the time of `kIOMessageSystemWillSleep` (T_will). From `pmset -g log`: the
   time of the `Entering Sleep` line (T_sleep).
4. **Record** T_sleep − T_will for each N. If it equals N up to some limit and then stays at that
   limit for larger N, the plateau is the **acknowledgement window**. Also record whether the
   "acknowledging now" line printed at all for the large N (it will not if the system slept first).

### U2. Dark Wake: reachable on AC only? (macOS)

Goal: with the lid closed and no turn running, does the Mac keep waking (Dark Wake) so it stays
reachable on the mesh, and is that AC-only?
1. Smart Sleep **on** (its caption: "uses DarkWake when no agents are running"). Start
   `./lan-rtt.sh serve` on the laptop, `powerlog` in a Terminal, and the 300 s probe on the other
   Mac.
2. **On AC:** close the lid and leave it 5 minutes. Open it. Record the share of probes answered
   (the analyzer's loss), the longest gap and the number of `DarkWake` entries in `pmset -g log`.
3. **On battery:** repeat (unplug, then close the lid, then wait 5 minutes).
4. Repeat both with Smart Sleep **off**, as the control.
5. **Record** loss % and longest gap per case, and DarkWake counts. "AC-only" holds if the AC case
   shows frequent Dark Wake windows and the battery case does not.

### U3. Does a lease taken after the lid closes cancel a sleep already begun? (macOS)

Goal: decides whether the bridge needs the **pre-arm** variant (R10).
1. Smart Sleep **off**, on **battery**, `serve` on the laptop, long probe from the other Mac.
2. Enable Remote Login on the laptop (System Settings ▸ General ▸ Sharing ▸ Remote Login), and for
   the duration of the test only, allow `pmset` without a password:
   `echo "$USER ALL=(root) NOPASSWD: /usr/bin/pmset" | sudo tee /etc/sudoers.d/f4-pmset`. **Delete
   that file when done:** `sudo rm /etc/sudoers.d/f4-pmset`.
3. On the other Mac, arm a delayed lease command with a chosen delay D, then close the lid
   immediately after you press Return:
   ```sh
   sleep <D>; ssh <user>@<laptop-ip> 'sudo pmset -a disablesleep 1'
   ```
   Try **D = 0 (as fast as you can), 1, 2, 5, 10** seconds. Re-open and run
   `sudo pmset -a disablesleep 0` between attempts. Note that SSH needs the laptop reachable: if
   the sleep has already taken the network down, the command fails, which is itself the answer for
   that D.
4. **Record** for each D: whether the laptop kept answering (probe loss and longest gap), or slept
   and answered again only after wake. The largest D that still saves the session is the latest
   the lease may arrive.

### U4. Clamshell mode on battery (macOS)

Goal: whether a laptop with the lease held keeps running with the lid closed **on battery**.
1. On battery, lid open, `serve` on the laptop, probe from the other Mac, `powerlog` running.
   `sudo pmset -a disablesleep 1`.
2. Close the lid and leave it for 3 minutes.
3. **Record**: answered for the whole 3 minutes (yes/no), loss %, any sleep entries in
   `pmset -g log`, and whether the closed laptop got warm. Then `sudo pmset -a disablesleep 0`.
4. Control: the same with an external display and keyboard attached (the traditional clamshell
   case), also on battery.

### A1. OS shutdown, restart and logout deadlines (macOS)

AGENT_EVACUATION's `os-*` drills assume 20 s. Measure what a user process actually gets:
1. Run `./powerlog --tick | tee shutdown.txt` in a Terminal and keep Nucleic running.
2. Choose **Apple menu ▸ Restart…** (confirm). Repeat for **Shut Down…** and **Log Out…**.
3. After the Mac is back, read `shutdown.txt`: the time of the first `CanSystemPowerOff` /
   `WillRestart` / `WillPowerOff` line or `signal 15 received`, and the time of the **last**
   `alive` line. **Record** last-alive − first-message for each action. This is how long a
   cooperating process keeps running after the OS starts the transition. It approximates the app:
   Nucleic is quit by `applicationShouldTerminate`, not a signal, so also note whether the system
   showed a "Nucleic is preventing …" dialog and how long it waited
   (`log show --last 10m --predicate 'process == "loginwindow"' | grep -i prevent`). The product
   measurement waits for the E0 step 7 recorder.

### A2. Bridge duration (macOS)

With U3 and U4 known: the default 90 s bridge has to carry a real evacuation. No evacuation exists
yet, so use section (d): sum D1's per-session `offer → active` times for the sessions you would
expect to move on lid close. **Record** the total and whether it fits in 90 s.

### A3. Slow-link drill parameters

Not a measurement by itself: from the (b) runs, record the **worst** observed RTT, loss and
achieved throughput on Wi-Fi and under load, plus a phone-hotspot run if available (`lan-rtt.sh
probe` between two Macs on a hotspot). **Record** whether `1 Mbit/s, 300 ms, 2 % loss` is realistic
or too harsh, and what a more typical bad link looks like.

### A4 and A5. Payload sizes and link rates

- **Payload sizes:** use section (d) D1 bytes-in/bytes-out per session, plus the inputs
  (transcript, native memory, worktree, git objects). Compute the median and the largest. For the
  "size bound after Advisory pre-stage" question, measure the **idle-session** transfer of a
  session that has been idle for a few minutes (the Hydrangea shard layer keeps its transcript and
  a worktree snapshot warm on peers; Settings ▸ Hydrangea ▸ Storage shows the snapshot cadence)
  against the bytes of a first transfer of a fresh session.
- **Link rates:** from the (b) load runs, the achieved Mbit/s per link type (Wi-Fi, wired, mixed).
  Divide each (d) payload by it to get the seconds the R9 budget would have to fit.

### Windows, Linux and runner items (not runnable on the Mac pair)

- **U5 `PBT_APMSUSPEND` window:** on a Windows laptop register for `WM_POWERBROADCAST` (a
  few lines of C or PowerShell), close the lid, and time from the message to the suspend. The doc
  estimates 2 s.
- **U6 `ES_SYSTEM_REQUIRED` vs the lid:** on Windows, call `SetThreadExecutionState(ES_CONTINUOUS
  | ES_SYSTEM_REQUIRED)` in a process, close the lid on AC and on battery, and note whether it
  sleeps. Windows has no power helper (WINDOWS_PORT D4), so this decides whether Windows strands
  everything at lid close.
- **U7 logind delay:** on a Linux host, `systemd-inhibit --what=sleep --mode=delay sleep 600 &`,
  then `systemctl suspend`, and time from the request to the suspend. Compare to
  `InhibitDelayMaxSec` in `/etc/systemd/logind.conf` (5 s default).
- **U8 runner SIGTERM grace:** the CLOUD_RUNTIME Phase 2 spike measures it on the runner pool;
  nothing to do here.

---

## (f) Results template

Copy this section to `docs/spikes/F4_TWO_MAC_RESULTS.md`, fill it in, and paste it back. Leave a
cell blank if not run and write *not run* in the notes.

### Environment

| Field | Mac A | Mac B |
|---|---|---|
| Name / model / chip | | |
| macOS version | | |
| Nucleic version and build | | |
| Source commit | | |
| Interface and link (Wi-Fi: PHY, channel, Tx rate, RSSI; wired: media) | | |
| On AC for (b) to (d) | | |
| Mesh Viewer row says | | |
| Router / switch / AP model, other traffic | | |

### (b) LAN RTT, jitter and loss (60 s each; paste the analyzer `--md` rows)

| Run | Link | Probing end | Load | p50 ms | p90 ms | p99 ms | max ms | jitter p99 ms | loss % | longest gap ms | false decl. K=2 / 3 / 5 | verdict |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| W1 | Wi-Fi | A→B | none | | | | | | | | | |
| W2 | Wi-Fi | B→A | none | | | | | | | | | |
| W3 | Wi-Fi | A→B | 1 GiB pull | | | | | | | | | |
| E1 | wired | A→B | none | | | | | | | | | |
| E2 | wired | B→A | none | | | | | | | | | |
| E3 | wired | A→B | 1 GiB pull | | | | | | | | | |

| Run | Achieved rate in / out Mbit/s (load runs) | Probing end on AC? | CSV file |
|---|---|---|---|
| W3 | | | |
| E3 | | | |

**Conclusions to propose for B4** (fill after the runs): wired idle p99 ___ ms; Wi-Fi idle p99
___ ms; load p99 ___ ms; smallest K with zero false declarations in all idle and load runs: ___;
sub-second eligible on: ☐ wired ☐ Wi-Fi ☐ neither; proposed p99 threshold ___ ms; proposed jitter
threshold ___ ms.

### (c) Live two-Mac transfer

| Run | Session / what is big | t0 (A click) | t_offer (B) | t_active (B) | t_committed (A) | click → visible (stopwatch) s | offer → active s | A out bytes / B in bytes | Rate Mbit/s | Memory carried? | Verified (chevron, Moved-to, branch, snapshot commit) |
|---|---|---|---|---|---|---|---|---|---|---|---|
| C1 | | | | | | | | | | | |
| C2a | | | | | | | | | | | |
| C2b | | | | | | | | | | | |
| C2c | | | | | | | | | | | |
| C3 (B→A) | | | | | | | | | | | |

| Test | What I did | A showed | B showed | End state (exactly once, on one Mac?) |
|---|---|---|---|---|
| C4 mid-turn / archived rejection | | | | |
| C5a network cut during `streaming` | | | | |
| C5b network cut at `tombstoned` | | | | |
| C6 B force-quit after offer; Activate | | | | |
| C6 B force-quit after offer; Discard | | | | |
| C7 `claude --resume` on a hand-copied transcript | | | | |

Notes (any error text, anything that surprised you; attach the exported logs):

### (d) Bulk hand-off of 5+ sessions

| # | Session | Size inputs (worktree KiB, objects, transcript B) | Order | offer → active s | A out / B in bytes | Outcome |
|---|---|---|---|---|---|---|
| 1 | | | | | | |
| 2 | | | | | | |
| 3 | | | | | | |
| 4 | | | | | | |
| 5 | | | | | | |
| mid-turn (excluded?) | | | | | | |

| Run | Total time first click → last `activated` s | Parallel / serialised / failed | Total bytes (A out / B in) | Error text |
|---|---|---|---|---|
| D1 serial | | | | |
| D2 rapid (5 clicks in ~10 s) | | | | |

Bulk UI note: ☐ confirmed no Evacuate UI and no bulk entry point (so only single-session Transfer…
was run).

### (e) UNVERIFIED items and assumptions

| ID | Measurement | Field to record | Value | Notes |
|---|---|---|---|---|
| U1 | will-sleep ack withheld N = 5 / 20 / 35 / 60 s | T_sleep − T_will for each N; plateau = window (s) | | |
| U2 | Dark Wake, lid closed, Smart Sleep on/off | probe loss % and longest gap; DarkWake count; on AC vs battery | | |
| U3 | lease after lid close, D = 0 / 1 / 2 / 5 / 10 s | stayed awake (y/n) per D; latest D that works | | |
| U4 | clamshell on battery, lease held | stayed awake 3 min (y/n); loss %; with external display (y/n) | | |
| U5 | Windows `PBT_APMSUSPEND` | seconds to react | | |
| U6 | Windows `ES_SYSTEM_REQUIRED` vs lid | stayed awake on AC / battery | | |
| U7 | logind delay | seconds before suspend | | |
| U8 | runner SIGTERM grace | seconds | | |
| A1 | restart / shut down / log out | last-alive − first-message (s); "preventing" dialog wait (s) | | |
| A2 | 90 s bridge | total (d) time for the sessions expected to move; fits? | | |
| A3 | slow-link drill | worst RTT / loss / rate seen; is 1 Mbit/s, 300 ms, 2 % realistic? | | |
| A4 | payload sizes | median and largest bytes per session; idle pre-staged size bound | | |
| A5 | link rates | achieved Mbit/s: Wi-Fi / wired / mixed / hotspot | | |

**Deadlines to set in AGENT_EVACUATION from these:** macOS will-sleep window ___ s;
`bridgeSeconds` default ___ s; Imminent budget for OS shutdown ___ s; size bound for an idle
pre-staged session ___ MB; link rate used by the R9 budget: wired ___ / Wi-Fi ___ Mbit/s.
