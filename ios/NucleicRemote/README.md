# NucleicRemote (iPhone client)

The iOS remote client for Nucleic: a projection of the Mac hosts, with no local git or CLI — the
Mac stays the single authority. It monitors sessions, reads transcripts/diffs, **answers
approvals**, and sends follow-up input at scope `approve`; a device granted scope `control` also
starts chats, interrupts, integrates/discards, retitles and archives, sets a session's
model/effort/Intelligence stop, manages todos and projects, mints pairing codes, brokers agent
sign-in, and syncs account settings — each control verb additionally gated on the host
advertising the matching `WireCapabilities` bit, so an older Mac degrades instead of erroring.
See [`docs/UX_IOS.md`](../../docs/UX_IOS.md) and
[`docs/SYNC_PROTOCOL.md`](../../docs/SYNC_PROTOCOL.md).

## Architecture

All wire/crypto logic is shared with the Mac via the **`HydrangeaProtocol`** library of the
`hydrangea/` SwiftPM package (this Xcode project links that package locally at `../../hydrangea`,
plus the repo-root package for `NucleicLiveViews`):

- **Transports** — three, all carrying the same Noise-encrypted frames end-to-end:
  **LAN** (`NWFrameChannel` over NWConnection + `LANDiscovery`, Bonjour `_nucleic._tcp`),
  **tailnet** (an embedded `HydrangeaTailnet` node dialing the Mac's tailnet address), and the
  **cloud relay** (`RelayFrameChannel` against the Hydrangea Worker room — which is E2EE-opaque
  and forwards bytes it can't read). A relay session may upgrade to a hole-punched `direct` path.
- **Engine** — `HydrangeaProtocol.SyncClient` runs the Noise handshake (XXpsk0 to pair, IK to
  reconnect), exchanges hello/welcome, and turns `HostMsg`s into a `SyncClient.Event` stream.
- **State** — `RemoteStore` (`ObservableObject`) is the single on-device UI state, a pure
  projection of the hosts. It is **multi-host**: one `HostConnection` per entry in
  `IdentityStore.pairedHosts()`, all connected at once and merged into one session list (no host
  switcher). Identity + the paired-host registry live in `IdentityStore` (Keychain +
  UserDefaults).
- **UI** — SwiftUI: `SessionsView`/`HomeView` (attention-first list), `SessionDetailView`
  (transcript/diff + status-driven action area), `ApprovalCardView` (approve/deny, high-risk
  answered in-app), `Composer` + `IntelligenceRail`, `ProjectsView`, `TodosView`, `MeshInfoView`,
  `PairingScannerView`, `SettingsView`.
- **Push** — `PushRegistrar`/`Notifications` (APNs approval wakes, actionable for low/medium
  risk) and `LiveActivityManager` (one aggregate Live Activity, host-pushed so it stays fresh
  while locked).

## Build & run

```sh
# Resolves the local hydrangea package automatically.
xcodebuild -project ios/NucleicRemote/NucleicRemote.xcodeproj \
  -scheme NucleicRemote \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' build
```

Or open `NucleicRemote.xcodeproj` in Xcode and run. To pair, start the sync server on the Mac
(Nucleic ▸ Settings ▸ Add iPhone shows the QR), then scan it. Pairing over LAN needs both devices
on the same Wi‑Fi; the QR can also carry a tailnet or relay hint, which work from anywhere.

Which build you are running — channel (Local Development / Canary / Public Beta / Release Candidate /
Release), version and build number, and the short git commit — is in **Settings ▸ About** (`BuildInfo`
in `Views/BuildBanner.swift`). There is no build-channel banner across the top of the app.

## iPhone Duo (foldable) — build, run, test

The app lays itself out from the window it actually has (size, safe area, the system's reserved
regions), never from the device, idiom, orientation or hinge angle — so one layout covers the closed
outer display, the open inner display, half-folded poses and Split View. See `Views/Layout.swift`
(shared helpers), `Models/NavigationModel.swift` (one navigation state that survives a fold) and
`Views/SessionSidePane.swift` (the chat's side pane). Rules in force: no `UIScreen.main`, no
`horizontalSizeClass` override, no orientation lock, no `ignoresSafeArea` on interactive content,
toolbar items are `Label`s, and biometric copy is never hard-coded (the Duo has Touch ID).

Navigation is the system's. The compact shell (every iPhone, the closed Duo) is a `TabView` on the
**system tab bar** — Home, Sessions, Projects, To-dos, Settings — so the system puts it along the bottom
of an ordinary iPhone and in the vertical side column of a closed Duo; there is no custom bar. **New
chat is a toolbar item** ("New Chat", `square.and.pencil`, pinned and high priority — `NewChatToolbarItem`
in `Views/Composer.swift`) on Home, Sessions, Projects and a project page (which locks the chat to that
project), in both shells; the sidebar's button and ⌘N do the same in the split. Not in the tab bar: the HIG
keeps tab bars for navigation, not actions.

**Needs Xcode 27.1+ and the iOS 27.1 simulator runtime** (`xcodebuild -downloadPlatform iOS`; the 27.1
runtime only offers the iPhone Duo device type, so regression runs on other iPhones / iPads use the
iOS 27.0 runtime).

```sh
# Build for the simulator from a scratch copy: building inside the repo rewrites
# xcshareddata/swiftpm/Package.resolved. Keep the relative layout (the project references ../..).
rsync -a --delete --exclude .git --exclude ios/NucleicRemote/build --exclude website --exclude video \
  --exclude cloud --exclude node_modules --exclude windows --exclude ml ./ /tmp/nr-build/
cd /tmp/nr-build/ios/NucleicRemote
xcodebuild -project NucleicRemote.xcodeproj -scheme NucleicRemote \
  -destination 'generic/platform=iOS Simulator' -configuration Debug \
  -derivedDataPath /tmp/dd CODE_SIGNING_ALLOWED=NO build

xcrun simctl create "iPhone Duo" com.apple.CoreSimulator.SimDeviceType.iPhone-Duo \
  com.apple.CoreSimulator.SimRuntime.iOS-27-1          # or use the one Xcode already made
xcrun simctl boot "iPhone Duo"
open /Applications/Xcode.app/Contents/Applications/DeviceHub.app   # open / close / rotate / fold
xcrun simctl install booted /tmp/dd/Build/Products/Debug-iphonesimulator/NucleicRemote.app
# Demo mode needs no Mac. The hooks below are optional (DEBUG builds, demo mode only).
SIMCTL_CHILD_NUCLEIC_DEMO=1 xcrun simctl launch booted xyz.blakeslee.nucleic-remote
```

Demo-mode launch hooks, passed as `SIMCTL_CHILD_<NAME>=…` (they exist so a screenshot run can land on
a screen without tapping, since the simulator cannot long-press or pull-to-refresh):

| Variable | Effect |
|---|---|
| `NUCLEIC_TAB=0…4` | Open on Home / Sessions / Projects / Settings / To-dos (the compact shell's tab bar lists them Home, Sessions, Projects, To-dos, Settings; the indices are the launch flag's own). |
| `NUCLEIC_SETTINGS_PUSH=mesh` | Open Settings with Mesh info pushed, so one screenshot shows Back, the title, the new-chat action and the tab bar together (the row is below the fold, which a scripted pointer cannot scroll to). |
| `NUCLEIC_DEMO_SESSION=<id>` | Open that chat. `c1`…`c12` are the long-title chats; `c1` is "VC Agent Pitch Deck…". |
| `NUCLEIC_DETAIL_TAB=1` | Open the Changes panel (a sheet on the closed Duo; in the open shell it did not open a pane with the sidebar visible — tap Changes instead). |
| `NUCLEIC_SIDEBAR=hidden` | Start the regular shell with the sidebar collapsed. |
| `NUCLEIC_DEMO_BANNER=hidden` | Serve demo data without the grey "Demo — sample data" strip, so a screenshot shows the screen's real top edge (the strip is itself a top inset; a real, paired app never has it). |
| `NUCLEIC_DEMO_PANELS=1` | Let the demo chat serve the live Files / Terminal / Shell / Screen panels so their toolbar items appear. |

Capturing a run (what the Duo checks were done with): Device Hub's bottom bar is Closed / Half-folded /
Open (left to right) plus a rotate button next to it. `simctl io` takes the display **by UUID** — the
open inner display is the 2007×2853 `Class: Display` port in `simctl io <device> enumerate`, the closed
outer display the 1398×2034 one; the numeric `--display=0/1` aliases move between poses and one of them
is a black surface in some poses. `simctl` cannot write straight into a repo checkout (virtiofs), so render
to `/tmp` and `cp`. Appearance: `xcrun simctl ui <device> appearance dark|light`. The **app's own Text
size** (Settings ▸ Appearance ▸ Text size, key `nucleic.textSize`) overrides the system Dynamic Type
size, so `simctl ui … content_size` changes nothing: set it with
`xcrun simctl spawn <device> defaults write xyz.blakeslee.nucleic-remote nucleic.textSize xxLarge`
(`small`, `medium`, `large`, `xLarge`, `xxLarge` = "Largest") and relaunch. A draft typed into a chat
survives a relaunch, so `simctl uninstall` before taking clean shots. When scripting a build + run,
delete the old build log first (`rm -f build.log`) or you will read the previous run's `EXIT` line.

Simulator notes: the first boot / launch can take minutes; most app extensions don't run; the inactive
display is black; Device Hub's own window screenshot lags the device by several seconds, so trust
`simctl io … screenshot` instead. A scripted right-click or drag is not a long-press or a pull-to-refresh,
so the row context menus, swipe actions and pull-to-refresh need a real device. **Bugs show up DURING a fold transition, not on a cold launch**, so every row below includes
fold / unfold. Reachability and tap-target feel cannot be judged in the simulator — check on hardware.

Driving it: for the **on-screen keyboard**, untick Device Hub's Device ▸ Keyboard ▸ *Simulate Hardware
Keyboard* (while it is ticked, focusing a field shows no keyboard). Half-folded *portrait* gives a
horizontal crease; half-folded *landscape* a vertical one (and the keyboard splits around it). Toggling
Keyboard Capture (⌘K) sends the Mac's keys to the device — click its toolbar button again to release it.
A scripted pointer's scroll wheel / quick drag does not scroll the simulated screen, so content below the
fold (Settings past Mesh info, long transcripts) needs a real trackpad or a hand drag. Settings' *Agent
accounts* section only appears with a paired host (`agentAccountHosts`), so it is not in demo mode.

**Duo test matrix.** Poses: closed portrait, closed landscape, open portrait, open landscape, half-folded
book (vertical crease) and laptop (horizontal crease), Split View with another app on each side. In each:
Home, Sessions, Projects + a project, Settings + pairing screens, an open chat (transcript, composer with the
keyboard up, an approval card, a question card), the new-chat composer, the diff / files / plan / workers
panels, the rename sheet, the status sheet. Transitions (fold ⇄ unfold) with: mid-typing and the keyboard
up; a panel open; a sheet open; each tab; repeated and quick; the sidebar collapsed. After each, check the
same chat is open with its transcript (not re-fetched), draft / scroll / selection / half-answered cards are
intact, composer and keyboard are placed correctly, nothing is under the camera or on an active crease, the
bars are on the right edge, and nothing is stretched or clipped. Also run an ordinary iPhone and an iPad (the
look there must be unchanged), plus a large Dynamic Type size and a right-to-left locale on the chat flow.

## Stress harness (load testing without a Mac)

`Models/DemoStress.swift` is a load generator compiled only into DEBUG builds, or into any build given
`-D NUCLEIC_STRESS_HARNESS`. It registers one socketless `HostConnection` and feeds synthetic host events
through `HostConnection.handle`, the same entry point a live `SyncClient` stream uses. That exercises
the seq dedup, the per-host session list, open-transcript coalescing, the aggregate rebuild and every
view that observes `RemoteStore`. It skips the socket, Noise and JSON decoding, which all run off the
main actor on a device. Events are produced on a wall-clock background task and queued without a bound
for the main actor, as `SyncClient`'s stream does. When the app falls behind, the backlog grows instead
of the generator slowing down.

```sh
# Release is far more representative than Debug for SwiftUI cost. Build from the /tmp copy as above:
xcodebuild -project NucleicRemote.xcodeproj -scheme NucleicRemote -configuration Release \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO \
  'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) NUCLEIC_STRESS_HARNESS' build
SIMCTL_CHILD_NUCLEIC_STRESS=1 SIMCTL_CHILD_NUCLEIC_STRESS_STREAMING=4 SIMCTL_CHILD_NUCLEIC_STRESS_RATE=30 \
  SIMCTL_CHILD_NUCLEIC_STRESS_ROWS=500 SIMCTL_CHILD_NUCLEIC_STRESS_OPEN=1 \
  xcrun simctl launch <device> xyz.blakeslee.nucleic-remote
cat "$(xcrun simctl get_app_container <device> xyz.blakeslee.nucleic-remote data)/tmp/stress.log"
```

| Flag | Meaning (default) |
|------|-------------------|
| `NUCLEIC_STRESS=1` | Turns the harness on, replacing pairing and demo data. |
| `NUCLEIC_STRESS_SESSIONS` | Sessions in the list (40), plus 3 Orchestra workers per streaming session. |
| `NUCLEIC_STRESS_STREAMING` | Sessions streaming at once (4). |
| `NUCLEIC_STRESS_RATE` | Events/s per streaming session (30): text deltas, tool calls with 200-line outputs, subagent spawns, usage rows. |
| `NUCLEIC_STRESS_SUMMARY_RATE` | `sessionUpdated` pushes/s per streaming session (= rate). The Mac sends one per ingested batch. |
| `NUCLEIC_STRESS_ROWS` | Approximate history rows per streaming chat (300). Each turn has long Markdown, a code block and a tool block. |
| `NUCLEIC_STRESS_OPEN=1` | Opens chat `s0` after launch, through `route(to:)`. |
| `NUCLEIC_STRESS_SWITCH=<s>` | Re-routes to the next streaming chat every *s* seconds. |
| `NUCLEIC_STRESS_APPROVALS=1` | Raises an approval every ~20 s and resolves it 6 s later. |
| `NUCLEIC_STRESS_START=<s>` | Delay before streaming starts (3), so an idle window lands in the log. |
| `NUCLEIC_STRESS_NOCOALESCE=1` | A/B: applies every host update at once, the behaviour before the fix. |
| `NUCLEIC_STRESS_NOWINDOW=1` | A/B: lays out the whole transcript instead of the row window. |

Every 5 s one line goes to `tmp/stress.log` and stdout:

- `inj/s`: events applied per second.
- `store/s`: `RemoteStore` change notifications per second. Each one re-evaluates every view that observes the store.
- `main max/p99`: latency of a main-queue ping sent every 20 ms. A 2 s hang shows as one ~2000 ms ping.
- `backlog`: ticks produced but not yet applied. If it keeps growing, the app cannot keep up.
- `events`: size of the open transcript.
- `mem`: `phys_footprint`.

Profiling notes:

- `sample <pid> 5` against the simulator process (a host process) gives a main-thread call tree. It found the per-update Live Activity start retry.
- `vmmap --summary` and `heap <pid>` show where memory goes. For laid-out transcript rows it is CoreAnimation backing stores plus SwiftUI graph and gesture nodes from selectable text, about 1 MB per row.
- The simulator always refuses `Activity.request` for an unsigned build. Without the start backoff in `LiveActivityManager`, that refusal hides every other cost.
- Simulator numbers in a 4-CPU VM are roughly an order of magnitude slower than a device. Compare A/B and baseline runs; don't read absolute times as device times.

## Status

Shipped. The pair → list → subscribe → approve → reconnect path, the control-scope verbs, all
three transports, multi-host, push notifications and the Live Activity (UX_IOS §5.1/§5.3) are all
in place; the protocol/server side is covered by tests in `hydrangea/Tests/HydrangeaProtocolTests`,
`hydrangea/Tests/HydrangeaMeshTests` and `Tests/NucleicCoreTests`, and the relay/APNS Worker by `cloud/nucleic-edge/test/`.
