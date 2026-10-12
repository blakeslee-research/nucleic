# Owner dogfood checklist, 2026-10-12

What to test and what to paste back after installing HEAD `8930e797b` on **octopus** and **atlas** (Macs) and the canary iOS app on the iPhone. The build carries: the structural cutover, the F2 switch flip (all four `HydrangeaCutoverSwitch` defaults ON), F3 repo consolidation, the two fleet-gate readout fixes (`e9b6235a`, `c4af5c042`), kernel gate G3 app wiring (observe mode, old `-nucleic5` pin), Resuscitate per-project opt-out and wording, the A1 runtime port, A4 step-boundary adapters (default-OFF flags) and the B1 SDK half.

Do the sections in order. Sections 1 and 2 are the ones that can fail loudly; 3 to 7 are regression and data gathering. Everything below was derived from the Swift and the docs named in each step; anything that could not be confirmed from the code is marked **(unverified)** and collected at the end.

## 0. Setup (once per Mac)

Paste into Terminal on each Mac. The three variables are used by every command below.

```sh
BID=xyz.blakeslee.nucleic.desktop.canary      # canary channel bundle id (scripts/package-app.sh)
SUPPORT="$HOME/Library/Application Support/Nucleic"
STORE="$SUPPORT/carbon"                        # the frozen store dir; see "Store path" below
```

**Store path.** `HydrangeaStoreLocation` keeps `carbon/` for every install that predates the flip, so the store is `$SUPPORT/carbon`. There must be **no** `$SUPPORT/hydrangea/store/` (`ls "$SUPPORT/hydrangea/store"` should fail). If you ever moved the store in Settings ▸ Storage, use that path instead of `$STORE`.

**Distinguish the builds.** `VERSION` at HEAD still reads `0.10.0 (1016)`, the same string as the previous canary, so **Nucleic ▸ About Nucleic** may not tell new from old. Record the app's modification time instead and keep it with every paste-back:

```sh
APP="/Applications/Nucleic Canary.app"
defaults read "$APP/Contents/Info" CFBundleShortVersionString; defaults read "$APP/Contents/Info" CFBundleVersion
stat -f '%Sm' "$APP"
```

Keep the 1016 DMG somewhere you can find it for section 2.

**Helper: dump what this Mac has recorded about each paired device.** Save as `~/peers.sh` on each Mac. It prints the peer's label, device id, the fingerprint of the key this Mac pinned for it, and the wire fields.

```sh
cat > ~/peers.sh <<'EOF'
#!/bin/sh
python3 -I -c '
import json, sys, base64, hashlib
for p in json.load(open(sys.argv[1]))["devices"]:
    o = p.get("wireObservation") or {}
    k = base64.b64decode(p["staticPublicKey"])
    print(p["label"], p["deviceID"][:12], "fp=" + hashlib.sha256(k).hexdigest()[:16],
          "negotiated=%s" % o.get("negotiatedWireDialect"), "maxDecodable=%s" % o.get("maxDecodableWireDialect"),
          "sealedV2=%s" % o.get("lastAdvertisedCanOpenSealedV2"), "channel=%s" % o.get("channel"),
          "observedAt=%s" % o.get("observedAt"))
' "$HOME/Library/Application Support/Nucleic/paired-devices.json"
EOF
chmod +x ~/peers.sh
```

## 1. Confirm the flip is live (highest priority)

### 1.1 Negotiated wire dialect per peer

The Mesh Viewer does **not** render `PeerWireObservation.negotiatedWireDialect` anywhere: the host rows (`MeshHostRow` in `HydrangeaMeshViewerWindow.swift`) show only transport, presence, capability badges and the sealed-v2 badge, and neither export prints it. The value is recorded in each Mac's `paired-devices.json`, so read it from there.

1. On each Mac run `~/peers.sh`. Expected, with both Macs and the iPhone online and having reconnected since the install:
   - the other Mac's line: `negotiated=2`
   - the iPhone's line: `negotiated=1` (the iPhone dials at `SyncProtocol.defaultOutboundVersion`, which the cutover did not raise; runbook §8.4 step 7)
   - every line: `maxDecodable=2` (the iPhone too; this is what the decode gate counts) and `channel=canary`
2. If the other Mac reads `negotiated=1` or `None`, force a fresh handshake (quit and reopen Nucleic on that Mac, wait a minute) and rerun. A `1` that persists means a v2 offer was refused or a switch is off on one end; go to 1.5.

**Paste back:** the `~/peers.sh` output from both Macs.

### 1.2 Fleet gate reads PASS on both Macs

1. **Window ▸ Hydrangea Mesh Viewer** (⌥⌘M), or Settings ▸ Hydrangea ▸ Diagnostics ▸ **Open Hydrangea Mesh Viewer**. Scroll to the **Fleet gate** section.
2. Expected on each Mac: the capsule reads **Pass**, there are no orange reason lines, and "Unknown channel: 0" (no "never reported a release channel" note). Each of the three blocks (**Decode gate**, **Crypto floor**, **Retained restore roots**) shows a row `All channels` with `N/N confirmed` and **no `regressed:` line**. Expected counts per Mac: Decode gate 2/2 (the other Mac plus the iPhone), Crypto floor 1/1, Retained restore roots 1/1.
3. If a `regressed:` line names a device (the atlas record from the pre-fix build is the known case), the fixes make it heal on the next handshake: reconnect that device (relaunch Nucleic on it), wait for the handshake, and reopen the viewer.
4. Press **Copy summary** and paste it.

**Paste back:** the Copy summary text from octopus and from atlas. Say whether a `regressed` entry was ever seen and how long it took to clear.

### 1.3 Each dual-write activation took effect

The four switches are read once per launch (`HydrangeaCutoverActivation`). The app writes **no launch log line** for the resolved switches (see 1.4), so confirm each by its on-disk effect. Open or create a chat in a git project so a snapshot tick runs (default cadence 20 s, Settings ▸ Hydrangea ▸ Storage), wait about a minute, then check. `PROJ` is the project's repo path.

| Switch | Effect to look for | Command | Expected |
|---|---|---|---|
| `keychainDualWrite` | A second Keychain service for each project key (`HydrangeaKeyEscrow.currentService`) next to the legacy one | `security find-generic-password -s nucleic.hydrangea.projectKey` and `security find-generic-password -s nucleic.carbon.projectKey` | Both services exist; account = the project UUID; equal bytes. **(unverified)** items are written `kSecAttrSynchronizable`, which the file-keychain `security` CLI may not see; if both commands say "could not be found", search the two service names in **Keychain Access** (select the **iCloud** keychain, kind "application password") and rely on the checks below as the primary evidence |
| `refDualWrite` | Anchor refs under both spellings (`HydrangeaSnapshotter` `legacyAnchorRef`/`currentAnchorRef`) | `git -C "$PROJ" for-each-ref 'refs/nucleic/' --format='%(refname)'` | For each active session both `refs/nucleic/carbon/<sessionID>/wt` and `/idx` **and** `refs/nucleic/hydrangea/<sessionID>/wt` and `/idx`; the project root lane shows the same pair under `.../root-checkout/<PROJECT-UUID>/`. The refs are in the project's repo, not in `$STORE` |
| `scratchIndexName` | The scratch index file is `nucleic-hydrangea-index`, not `nucleic-carbon-index` | `find "$PROJ/.git" -maxdepth 3 -name 'nucleic-*-index*'` | Only `nucleic-hydrangea-index` (in `.git/` or `.git/worktrees/<name>/`); `scratchIndexPath` deletes the carbon-named file and its `.lock` on first use |
| `v2Emit` | Negotiated v2 between the Macs | 1.1 | `negotiated=2` |

The Keychain migration only logs on failure: `Hydrangea project-key migration verified N account(s), failed M account(s)`. Check there is none:

```sh
log show --last 1d --predicate 'eventMessage CONTAINS "project-key migration"'
```

Expected: no lines (a line with `failed 0` would also be fine; any `failed` > 0 is a finding).

**Paste back:** the `for-each-ref` output for one project (trim to a few lines), the `find` output, the `security` outputs (service and account lines only, never `-g` or `-w`; do not paste key bytes), and the `log show` result.

### 1.4 Log lines for the switch resolution at launch

There are none. `HydrangeaCutoverSwitch.swift` and `HydrangeaCutoverActivation` contain no logger, and no caller logs the resolved values, so there is no subsystem/category to query. Read the **device setting** instead, and treat 1.1 and 1.3 as the proof of the resolved state:

```sh
for k in v2Emit keychainDualWrite refDualWrite scratchIndexName; do
  printf '%s: ' $k; defaults read "$BID" nucleic.hydrangea.$k 2>&1 | head -1
done
env | grep NUCLEIC_HYDRANGEA_ || echo "no NUCLEIC_HYDRANGEA_* in this shell"
```

Expected: every key reads "does not exist" (unset means the compiled default, which is ON for all four). Any `off`/`0`/`false`/`no` there means that switch is off on this Mac.

For general Hydrangea logging that does exist, all of it is under subsystem `com.nucleic` (categories seen in the SDK: `mesh`, `locks`, `storage`, `cast`, `push`, `gate`). Add `--info` or info-level lines are hidden:

```sh
log show --last 30m --info --predicate 'subsystem == "com.nucleic"' --style compact > ~/nucleic-subsystem.log
```

**Paste back:** the `defaults read` loop output.

### 1.5 Per-device kill switch

Switch names and spellings (`HydrangeaCutoverSwitch`):

| Switch | `defaults` key (domain `$BID`) | Env var |
|---|---|---|
| `v2Emit` | `nucleic.hydrangea.v2Emit` | `NUCLEIC_HYDRANGEA_V2_EMIT` |
| `keychainDualWrite` | `nucleic.hydrangea.keychainDualWrite` | `NUCLEIC_HYDRANGEA_KEYCHAIN_DUAL_WRITE` |
| `refDualWrite` | `nucleic.hydrangea.refDualWrite` | `NUCLEIC_HYDRANGEA_REF_DUAL_WRITE` |
| `scratchIndexName` | `nucleic.hydrangea.scratchIndexName` | `NUCLEIC_HYDRANGEA_SCRATCH_INDEX` |

Turn one off, then **quit and relaunch** (the switches are read once per process):

```sh
defaults write "$BID" nucleic.hydrangea.v2Emit off      # also accepts 0, false, no
defaults delete "$BID" nucleic.hydrangea.v2Emit         # back to the compiled default (ON)
```

Environment wins over `defaults`. Env only reaches the app if it is launched from that shell with the variable set, for example `NUCLEIC_HYDRANGEA_V2_EMIT=off "$APP/Contents/MacOS/<executable>"` **(unverified: the executable name in `Contents/MacOS`; prefer `defaults`)**. Writing `on` is a no-op (it is already the default). Turning `v2Emit` off on **either** end of a link forces that link to v1; the off Mac also refuses v2 offers at the host.

## 2. Two-Mac upgrade, downgrade, upgrade drill

Reproduces `hydrangea/docs/HYDRANGEA_CUTOVER_RUNBOOK.md` §8.4. Both Macs are already on NEW, so steps 1 to 4 of the runbook are folded into a baseline and the drill proper is steps 5 and 6. **OLD** is the previous canary, v0.10.0 build 1016 (`b2b9a5956`, which predates the structural cutover and the switches). **NEW** is the current build. **Mac A** is the one you downgrade; **Mac B** stays on NEW. Pick A so that it has at least one project with snapshots and one session that has been mirrored to B.

Back up first, on A: quit Nucleic, then `cp -R "$SUPPORT" ~/Nucleic-backup-2026-10-12` (it can be large; at minimum copy `nucleic.sqlite*` and `paired-devices.json`). No GRDB migration was added between 1016 and HEAD (`git diff b2b9a5956 HEAD` adds no `registerMigration`), so the database should open under OLD unchanged.

### 2.1 Baseline on A and on B (still NEW, after section 1 passed)

1. **Host-key fingerprint.** No Settings screen shows it persistently **(unverified: runbook §8.4 says "Settings → Remote Access or the pairing QR"; the code shows a fingerprint only in the "Let ... join?" pairing alert)**. Use these instead; the fingerprint is the first 16 hex characters of SHA-256 of the host static key, and the full hash is the host id:
   - Own id: Settings ▸ Hydrangea ▸ Diagnostics ▸ **Export Mesh Logs…**, save, then `grep '^Room:' <file>`. The `Room:` value is the full host id; its first 16 characters are the fingerprint.
   - The other Mac's key as pinned here: `~/peers.sh` prints `fp=` (same 16 characters). A's own `Room:` prefix must equal the `fp=` B shows for A, and vice versa.
2. **Paired-device list:** `~/peers.sh` output (label, id, fp per peer).
3. **Store listing:** `ls "$STORE"` (project UUID directories) and `ls "$SUPPORT/hydrangea/store" 2>&1` (must fail).
4. **Refs:** `git -C "$PROJ" for-each-ref 'refs/nucleic/'` in one project (expect both spellings, per 1.3).
5. **Keychain accounts** of both services (1.3 command, accounts only).
6. Note one session's title and its last message on both Macs, and the Fleet gate result.

### 2.2 Downgrade A to OLD (runbook step 5)

1. Quit Nucleic on A. Install the 1016 build over `/Applications/Nucleic Canary.app` (from the DMG). Decline any update prompt. Launch it.
2. Expected on A:
   - it launches and opens `carbon/` (`ls "$STORE"` unchanged); sessions, transcripts and projects are all present
   - fingerprint unchanged (the `Room:` prefix from a fresh **Export Mesh Logs…**, compare to 2.1)
   - paired-device list intact (Settings ▸ Hydrangea ▸ Devices ▸ **Peers**, or `~/peers.sh`)
   - restoring a snapshot of one of the sessions from before the downgrade works (the legacy refs resolve and the v1-sealed shards open). Use whichever restore path you normally use; the Hydrangea Viewer (Settings ▸ Hydrangea ▸ Diagnostics ▸ **Open Hydrangea Viewer**) shows the project's durability
   - the legacy Keychain item still unlocks the project key (a snapshot or restore that succeeds proves it)
3. Expected on B (NEW): connects to A **at v1**. Run `~/peers.sh` on B: A's line reads `negotiated=1` (A is OLD with no v2 support). B's Fleet gate may show A as `unattested` or `regressed` while A is on OLD; that is expected and is the reason for the drill. Record what it shows.
4. On A, create a snapshot tick (work in a chat for a minute), transfer one session A→B and B→A, and check the mirror updates both ways.

### 2.3 Upgrade A to NEW again (runbook step 6)

1. Quit Nucleic on A and reinstall the NEW build. Launch it.
2. Expected: fingerprint unchanged; Settings ▸ Hydrangea ▸ Diagnostics ▸ **Export Detailed Hydrangea Logs…** shows no persistence re-import failure **(unverified: the report's exact wording for the §6 persistence sources; look for "verified" and for any "failed"/"error" lines)**; after the next snapshot tick the ref and Keychain dual-writes reconverge (1.3 commands); `ls "$SUPPORT/hydrangea/store"` still fails; A↔B is back to `negotiated=2` (`~/peers.sh` after a minute); Fleet gate PASS again on both Macs.

### 2.4 Optional (runbook step 4): exercise the kill switch on NEW

On B: `defaults write "$BID" nucleic.hydrangea.v2Emit off`, relaunch, wait a minute: `~/peers.sh` on both shows `negotiated=1` for the A↔B link whichever side dialed. Then `defaults delete "$BID" nucleic.hydrangea.v2Emit`, relaunch, and it returns to `negotiated=2`.

**Pass** means: every check holds, the fingerprints are identical across every leg, and OLD read every store after the downgrade.

**Paste back:** the 2.1 baseline (fingerprints, `~/peers.sh`, ls, refs); after 2.2 the same set from A plus B's `~/peers.sh` and Fleet gate Copy summary; after 2.3 the same set again plus the Detailed export from A. Note any prompt, error banner or missing session at each leg.

## 3. Normal-use regression pass

Run on the post-2.3 state (both Macs on NEW). Note anything odd; there is nothing specific to paste unless it fails.

1. **Session transfer.** In the sidebar on Mac 1, right-click a live, idle chat ▸ **Transfer…** (submenu with the other Mac's name) ▸ pick the other Mac. Expected: the chat appears on Mac 2 with a small inbound arrow beside the title; on Mac 1 the row shows "Moved to <Mac 2>". Hover the arrow: tooltip reads **Arrived from <Mac 1>**. Window ▸ Hydrangea Mesh Viewer ▸ **Session transfers** shows it in flight, then gone. Then Transfer… it back. **Menu items:** `Transfer…` is offered only for a live chat and only if a destination exists.
2. **Live view from the iPhone.** On the canary iOS app open a chat owned by a Mac. Use the chat's **Shell**, **Terminal** and **Files** items. Expected: the panel loads and updates live; the iPhone's `~/peers.sh` line stays `negotiated=1` and the Fleet gate decode count stays 2/2 **(unverified: iOS menu path; the labels `Shell`, `Terminal`, `Files` come from the iOS sources)**.
3. **Transcript mirror catch-up after reconnect.** On Mac 1 disable Wi-Fi for about 30 seconds while a chat on Mac 2 receives a few messages (send them from the iPhone or from Mac 2), then re-enable. Expected: Mac 1's mirrored copy of the chat catches up to the same last message without a manual refresh. Check **Export Detailed Hydrangea Logs…** section `== Hydrangea session mirrors ==` for the session and its `refreshed` age.
4. **Manual Resuscitate** (Mac 2 goes away, Mac 1 rebuilds its chat).
   - Prerequisites on Mac 1: the project is added on Mac 1, Mac 1 holds a mirror of the chat, and the project's resuscitation switch is on (step 5).
   - Quit Nucleic on Mac 2 (⌘Q). On Mac 1 open Settings ▸ Hydrangea ▸ Diagnostics ▸ **Open Hydrangea Viewer**. The **Sessions on Macs that went offline** card must first read "Asking the relay…", then **Gone, confirmed by the relay**. Until it reads that, the **Resuscitate on This Mac…** button must be **disabled** (while the Mac still answers it reads "Still online, just not reachable from here"; if the relay is down it reads "Couldn't reach the relay to confirm"). **Check Again** re-asks.
   - Click **Resuscitate on This Mac…** on the chat, read the dialog "Resuscitate “<title>” on this Mac?", and confirm with **Resuscitate on This Mac**.
   - Expected: the chat appears on Mac 1; hovering the inbound arrow in the sidebar shows **Resuscitated from <Mac 2>**; the Activity feed (bell in the main window toolbar) has an entry headed **Resuscitated from <Mac 2>**; the Mesh Viewer **Events** pane (category *Transfers*) shows "Resuscitated here" **(unverified: exact event text; the code summary is "Resuscitated here" at `AppStore.swift` `summary:`)**.
   - Relaunch Nucleic on Mac 2. Expected: the session is handed back and stops on one Mac only (the dialog promises "If <Mac> comes back, it hands the session over and stops"). Check for a duplicated chat on either Mac.
5. **Per-project opt-out.** On Mac 2 open the project page ▸ **Settings** (gear button in the project header) ▸ the sheet titled "<project> Settings" ▸ toggle **Let other Macs resuscitate this project's chats** off ▸ **Save**. Expected on Mac 1 within a few seconds: with Mac 2 offline the card either lists no chat for that project or the row reads "<project> · Resuscitation is turned off for this project on this Mac" and the button stays disabled **(unverified which: the opt-out stops Mac 2 advertising the chat, so Mac 1 should drop the candidate while Mac 2 is connected; the "turned off ... on this Mac" text is Mac 1's own setting)**. Turn it back on and confirm the chat is offered again.

## 4. Kernel gate G3 in observe mode (old pin)

1. Start a chat in a project with the sandbox on (project Settings ▸ **Run sessions in a sandbox container**), send one message, and let the container come up.
2. Check the log:

```sh
log show --last 30m --info --predicate 'subsystem == "com.nucleic" AND category == "gate"' --style compact
```

Expected, once per container per app launch (`loggedUnavailable`), a notice-level line of the form
`GATETRACE <container logical name>: gate: unavailable — vminit lacks the gate RPCs; running ungated`
because the pinned vminit is `0.34.0-nucleic5`. The same line with `kernel has no hydrangeaos_gate` instead of `vminit lacks the gate RPCs` is also acceptable (stock kernel). There must be no `policy push failed` and no `event stream failed` lines.
3. The container must otherwise behave normally: the chat answers, a tool call runs inside the container, and a second message in the same session does not add another `unavailable` line.
4. The mode setting is `defaults read "$BID" nucleic.container.kernelGateMode` (unset means the default, `observe`; `off` is the kill switch).

**Paste back:** the `gate` log output and one line saying the container worked.

**The real observe-mode dogfood has not started.** It starts only after you publish `nucleic-kernel` (hydrangeaOS build) and `vminit:0.34.0-nucleic6` to GHCR and bump both pins (`docs/HYDRANGEAOS_KERNEL_GATE.md`, remaining owner actions):
- `ProjectSandbox.kernelImage` in `Sources/NucleicCore/Project.swift:149` (currently `ghcr.io/blakeslee-research/nucleic-kernel:6.18.15-186`)
- `ContainerEngine.vminitReference` in `Sources/NucleicCore/Container/ContainerEngine.swift:329` (currently `ghcr.io/blakeslee-research/vminit:0.34.0-nucleic5`)

The Makefile's `NUCLEIC_VMINIT_REF` (`Makefile:259`) already names `-nucleic6`; it is the build/push tag, not the app's pin. After the bump, a week of observe mode: read the `GATEEVENT … WOULD_DENY` lines in the same `gate` category.

## 5. F4 two-Mac measurements

Run `docs/spikes/F4_TWO_MAC_PROCEDURE.md`. Its prerequisite is a **dev-channel** build on both Macs (it uses the dev banner and the Mesh Viewer Drills section), so this cannot be done on the canary build installed today. Paste back the section (f) result tables, which set the B4 sub-second thresholds:

- **(b) LAN RTT, jitter and loss**, runs W1 to W3 (Wi-Fi idle both directions, Wi-Fi under a 1 GiB pull) and E1 to E3 (wired, same), with the load-rate table and the "Conclusions to propose for B4" line (wired and Wi-Fi idle p99, load p99, smallest K with zero false declarations, proposed p99 and jitter thresholds).
- **(c) Live two-Mac transfer** runs C1 to C3 timing table (t0, t_offer, t_active, t_committed, offer → active seconds, bytes, rate) and the C4 to C7 failure-injection table.
- **(d) Bulk hand-off** per-session table and the D1/D2 totals.
- **(e) UNVERIFIED deadlines** table U1 to U8 and A1 to A5, ending with the "Deadlines to set in AGENT_EVACUATION" line (will-sleep window, `bridgeSeconds`, Imminent budget, idle pre-staged size bound, wired and Wi-Fi link rates).
- The Environment table at the top of (f).

## 6. Optional, for B2: A4 step boundaries on a real session

**Can the flags be enabled without a code change? No.** `ClaudeCodeBackend.Configuration.stepBoundaries` and `CodexAppServerBackend.Configuration.stepBoundaries` are plain `Bool`s defaulting to `false`; no `defaults` key and no environment variable reads either (`grep` finds no other reader). A dev-build change is needed: pass `stepBoundaries: true` where the app builds the backend.
- Claude: `Sources/NucleicApp/NucleicApp.swift` `case .claudeCode`, `configuration: .init(closeStdinAfterPrompt: true)` becomes `.init(closeStdinAfterPrompt: true, stepBoundaries: true)`.
- Codex (`CodexAppServerBackend`): the equivalent `configuration:` argument at its construction site in the same function. It also needs the session's rollout file readable on the host (see `CodexStepBoundary.swift` header) or no `stepCompleted` appears.
- Standalone alternative: `Sources/nucleic-spike/Spike.swift:54` builds a `ClaudeCodeBackend.Configuration` and writes `transcript.jsonl`; adding `stepBoundaries: true` there needs no app rebuild, but the spike does not host the control server the hook posts to, so the real-app route below is the one B2 needs.

If you make that change in a dev build, the 5-minute real-CLI check:
1. Run a Claude chat in a project and ask it to make two tool calls (for example "read README.md, then list the top-level directory").
2. Expected events in the session's `transcript.jsonl` (`$SUPPORT/sessions/<session id>/transcript.jsonl`, the default sessions root): `stepStarted` for call 1, `stepCompleted` for call 1 when call 2 starts, `stepStarted` for call 2, `stepCompleted` for call 2 at the turn's end. Check with `grep -c '"stepStarted"\|"stepCompleted"' <file>` (expect 4) **(unverified: exact JSON key spelling; the kind names are `stepStarted` and `stepCompleted` in `AgentEvent`)**.
3. Do not look for them in the UI or in **ConversationExport**: it deliberately renders both kinds as an empty string, and `SessionController`, the render index and the transcript row all ignore them.
4. The hook route is `POST /claude-pre-tool-use` (`ClaudeStepBoundary.hookPath`) on the run's control server. No log line is written for a hit **(unverified: no logger in `handleClaudePreToolUse`)**; the transcript events above are the evidence that it was hit, and the tool calls still being approved as usual shows the answer was `{}` (proceed). The mechanism was verified against Claude Code CLI `2.1.293` only (`ClaudeStepBoundary.verifiedCLIVersion`); record `claude --version`.

**Paste back:** the event count, the CLI version, and whether the two tool calls still prompted for approval normally.

## 7. What to gather after a day of use

On **both** Macs, after about 24 hours of normal use:

1. **Settings ▸ Hydrangea ▸ Diagnostics ▸ Export Detailed Hydrangea Logs…** (save as `nucleic-hydrangea-detailed-<date>.txt`). Turn on **Mesh debug logging** in the same pane beforehand if you want the on-disk trail to survive relaunches.
2. **Window ▸ Hydrangea Mesh Viewer ▸ Fleet gate ▸ Copy summary**.
3. `~/peers.sh` output.
4. `log show` extracts, last 24 hours:

```sh
log show --last 1d --info --predicate 'subsystem == "com.nucleic" AND category == "gate"'  --style compact > ~/gate.log
log show --last 1d --info --predicate 'subsystem == "com.nucleic" AND category == "mesh"'  --style compact > ~/mesh.log
log show --last 1d --predicate 'eventMessage CONTAINS "project-key migration"'              --style compact > ~/migration.log
```

There is no `HydrangeaCutoverSwitch` category to extract (see 1.4); include the 1.4 `defaults read` loop output instead.
5. Anything that looks wrong, with the time it happened: decode errors, a transfer stuck in **Session transfers**, a duplicate chat on two Macs, a Fleet gate that flips to Fail, a Keychain access prompt that appears unprompted, or a snapshot that stops ticking.

## Could not confirm from the code

- **Dialect display.** The Mesh Viewer shows no negotiated-dialect column; the value is only in `paired-devices.json` (`wireObservation.negotiatedWireDialect`), read with `~/peers.sh`. The expected `2` between the Macs and `1` for the iPhone are derived from `HydrangeaClientLifecycle`, `SyncHost` and the runbook, not observed.
- **No launch log for the switches.** There is no subsystem/category/predicate for `HydrangeaCutoverSwitch` resolution.
- **Synchronizable Keychain items** may not be visible to `security find-generic-password`; Keychain Access (iCloud keychain) may be required.
- **Host-key fingerprint in the UI.** Only the pairing alert shows it; this checklist derives it from the `Room:` line of **Export Mesh Logs…** and from `~/peers.sh`.
- **Build identification.** HEAD's `VERSION` equals the previous canary's string, so About may not distinguish them.
- **Section 3 texts** marked above (Transfers event text for Resuscitate, which of two opt-out presentations appears, the iOS panel menu path), the Detailed export's persistence-source wording, the `Contents/MacOS` executable name, and the transcript JSON key spelling.
- **Section 5** requires dev builds, which this install is not.
