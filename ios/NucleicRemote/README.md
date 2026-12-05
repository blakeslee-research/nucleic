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

## iPhone Duo (foldable) — build, run, test

The app lays itself out from the window it actually has (size, safe area, the system's reserved
regions), never from the device, idiom, orientation or hinge angle — so one layout covers the closed
outer display, the open inner display, half-folded poses and Split View. See `Views/Layout.swift`
(shared helpers), `Models/NavigationModel.swift` (one navigation state that survives a fold) and
`Views/SessionSidePane.swift` (the chat's side pane). Rules in force: no `UIScreen.main`, no
`horizontalSizeClass` override, no orientation lock, no `ignoresSafeArea` on interactive content,
toolbar items are `Label`s, and biometric copy is never hard-coded (the Duo has Touch ID).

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
# Demo mode needs no Mac. NUCLEIC_TAB=<n>, NUCLEIC_DEMO_SESSION=<id>, NUCLEIC_DETAIL_TAB=1 are optional.
SIMCTL_CHILD_NUCLEIC_DEMO=1 xcrun simctl launch booted xyz.blakeslee.nucleic-remote
```

Simulator notes: the first boot / launch can take minutes; most app extensions don't run; the inactive
display is black. Device Hub's bottom bar has Closed / Half-folded / Open and a rotate button; screenshot
a display with `xcrun simctl io <device> screenshot --display=<n>` (`simctl io <device> enumerate` lists
them). **Bugs show up DURING a fold transition, not on a cold launch**, so every row below includes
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

## Status

Shipped. The pair → list → subscribe → approve → reconnect path, the control-scope verbs, all
three transports, multi-host, push notifications and the Live Activity (UX_IOS §5.1/§5.3) are all
in place; the protocol/server side is covered by tests in `hydrangea/Tests/HydrangeaProtocolTests`,
`hydrangea/Tests/HydrangeaMeshTests` and `Tests/NucleicCoreTests`, and the relay/APNS Worker by `cloud/nucleic-edge/test/`.
