# Nucleic — iPhone UX (v0)

The phone is a **thin remote client** to the Mac hosts (SYNC_PROTOCOL): no local git or CLI, and
it holds no canonical state. Its core job: tell you *which session needs you* and let you answer
— from a notification, a glance, or in the app — wherever you are. Everything here is a
projection of the same authority the Mac UX renders (UX_MACOS §8).

**Status (2026-08-07):** shipped, well past the "v1 = approve-only, LAN, one Mac" framing this
doc was drafted against. What actually ships: **two scopes** (`approve` and `control` — the host
gates every control verb through `ConnectionHandler.requireControl`, and the phone reads its
granted scope off `Welcome` into `RemoteStore.canControl`), **three transports** (LAN Bonjour,
tailnet, Hydrangea relay — plus `.direct`, a runtime hole-punch upgrade of a relay session;
`SyncTransportHint`), and a **multi-host registry** (`IdentityStore.pairedHosts()`) that the
phone connects to *all at once*, merging their sessions into one list. Sections below still
carry their original v1 wording where it hasn't been corrected inline; §2, §6, §10 and §11 have.

---

## 1. Invariants

1. **Notification-first.** The primary entry point is a push, not app-launch. The app must be
   great when opened *cold from a notification straight to one approval*.
2. **Projection, not authority.** Every screen is a `subscribe` over the sync protocol; every
   action is an intent (`approvalRespond`, `sendInput`). No state is invented on-device.
3. **Glanceable.** "What needs me, and how many" must be answerable from the lock screen / a
   Live Activity / a widget — without unlocking into the app.
4. **Honest about connectivity.** The phone is often disconnected or on a flaky link; stale
   data is always labeled, and actions disable rather than silently fail.
5. **Risk-gated.** Destructive/network approvals require an extra deliberate step — today,
   opening the app (no banner action); biometric on top is still planned (§5.1, §11 Q1). Matches
   the Mac's "open detail" friction (UX_MACOS §4).
6. **Renderer parity.** iOS links `HydrangeaProjectionStore` and `NucleicProjection` and folds the
   same owner-authored host/project/session/facet rows as macOS. Phone-specific navigation and
   density may differ; project/session meaning, worker rollups, approval presentation and
   capability-derived affordances do not.
7. **No partial old-host view.** Readiness is two-part: the generic `canServeUnifiedProjection`
   bit *and* a `com.nucleic.projection` facet at an understood version. A host missing either
   contributes no projects or sessions — the generic bit alone would allow rows whose Nucleic
   fields are unknown once dual emit ends. Its device row says “Update Nucleic on <Mac>” and is the
   only route for that host until it upgrades.

---

## 2. Capabilities (by scope)

Both scopes ship. The host grants one per device at pairing (`Welcome.grantedScope`, capped at
`.control`) and enforces it per verb; the phone mirrors it into `RemoteStore.canControl` and
hides what it can't send.

| Scope | Can |
| --- | --- |
| `approve` | View the session list + status across projects and hosts; read transcript; read diff (`fetchDiff`); **answer approvals** (the point); send a **follow-up prompt** (`sendInput`) |
| `control` | Everything above **plus** start a chat (`startChat`), interrupt, integrate (merge/rebase/squash), discard, delete/rename/favorite/archive/mark-done, set a session's model / effort / Intelligence stop / Auto / auto-ship, cancel a queued message, resolve a stalled host command, capture & dispatch todos, create a project (clone + register), mint a pairing code for another device, broker agent sign-in, revoke mesh credentials, sync account settings |

`sendInput` is deliberately allowed at `approve` (SYNC §5.1) — typing the next step to unblock a
paused agent is a core mobile use.

On top of the scope check, most of the newer verbs are **capability-gated**: the phone must not
send one unless the host advertised the matching bit in `WireCapabilities`
(`Sources/NucleicProtocol/Sync/WireMessages.swift`), because an older host throws on an unknown
tag. The bits that gate phone-visible features: `canFetchDiff`, `canCreateProjects`,
`canMintPairingCode`, `canCast` / `canStreamComposer` (mesh casts + live composer typing),
`canMarkSessionDone`, `canResolveProcessStall`, `canSyncSettings`, `canBrokerAgentLogin`,
`canRevokeCredentials`, `canDelegateIntelligence` (the phone *answering* the host's intelligence
requests), `canRouteIntelligence` (the rail of §4.1), and the Live Activity/push trio
(`canPushLiveActivity`, `canPushToStartLiveActivity`, `canReceiveForegroundState`).

---

## 3. Navigation

A 2-tab `TabView` (a phone doesn't need the Mac's three columns):

```
┌─────────────────────────┐        Tab 1: Sessions (attention-first home)
│        Sessions          │        Tab 2: Settings (host, device, connection)
│  ────────────────────    │
│  ⚠ NEEDS YOU (2)         │   ← pinned section, top
│  ⚠ auth-refactor  ProjA  │
│  ◔ payment-flow   ProjC  │
│  ─ RUNNING (4) ───────   │
│  ◐ flaky-tests +312/−40  │
│  ◐ graphql     +88/−12   │
│  ─ DONE (3) ──────────   │
│  ✓ docs-pass             │
│ ┌─────────────────────┐ │
│ │ ● Connected · LAN    │ │   ← persistent connection chip
│ └─────────────────────┘ │
│   [ Sessions ] [ ⚙ ]    │
└─────────────────────────┘
```

Same status glyphs/semantics as the Mac (UX_MACOS §1) so the two devices read identically.
`NEEDS YOU` is pinned and badge-counted (= app icon badge). Tapping a row pushes detail.

---

## 4. Session detail

`NavigationStack` push. A segmented control swaps three read views; the bottom is the action
area.

```
┌─────────────────────────┐
│ ‹ auth-refactor   ProjA  │
│ Claude · ⚠ awaiting      │
│ [ Transcript | Diff ]    │   (Log is power-user; behind ⋯)
│ ───────────────────────  │
│  🤖 I'll update the auth  │
│     middleware…           │
│  ▸ Bash  git status       │   tap to expand input/result
│  ▸ Edit  auth/mw.ts       │   → jumps to Diff
│  …                        │
│ ───────────────────────  │
│  ⚠ Permission requested   │   ← action area (§5)
│  Bash · destructive       │
│  $ rm -rf build/          │
│  [Deny]   [Allow ▾]       │
└─────────────────────────┘
```

- **Transcript**: streamed markdown + collapsible tool rows; verbosity defaults to
  `.coalesced` on cellular, `.full` on Wi‑Fi/foreground (SYNC §5.5) to save battery/data.
- **Diff**: read-only, unified (narrow screen), file picker, syntax highlight. Sourced from the
  host snapshot's `diffStat` + on-demand diff fetch.
- **Action area** is status-driven: `awaitingApproval`→approval card; `awaitingInput`/
  `finished`→a compact prompt composer (`sendInput`); `running`→live activity line (no
  interrupt at this scope).

---

## 4.1 The composer and the Intelligence rail

Both composers — the in-session one above and the new-chat bar (`StartChatComposer`) — are
three rows, in reach order: **context → what → how much.**

```
┌──────────────────────────────────────────┐
│ 📁 auth-refactor              ⚡Auto   ⋯  │  context (project, Auto, rare settings)
│ 📎 │ Send a follow-up…             ⏹  ⬆︎ │  the field
│ ●━━━━━━━━━━━━━━◗· ·          ⁘           │  the Intelligence rail
│ Balanced · Sonnet 5 · High            ⌄   │  the route line (also the menu)
└──────────────────────────────────────────┘
```

The rail sits **last** deliberately: it's the control most likely to be adjusted in the moment
before sending, and the bottom of the composer is the easiest place on a phone to reach. It
**replaces** the model + effort menus wherever the host routes (`WireCapabilities
.canRouteIntelligence`), exactly as the slider does on the Mac; where the host doesn't, the old
pair of menus comes back so nothing is unreachable.

**Touch, not pointer.** The Mac's `IntelligenceSlider` reveals its nub on hover and explains
itself in tooltips — neither exists here. The port therefore changes five things, and only these:

| Mac | Phone | Why |
| --- | --- | --- |
| Nub appears on hover | Nub always drawn | A finger has no hover; an invisible nub is an invisible control |
| 8pt track, 20pt nub, pointer-precise | 10/26pt, **44pt touch band** | HIG minimum, borrowed from the composer's padding so it costs no layout height |
| Level in a tooltip | Level in a **bubble above the nub** during a drag | The thumb covers the rail; a blind drag is the single worst failure of a naive port |
| ⌘⌥-arrow from the field | **Route line menu** + VoiceOver adjustable action | Every gesture needs a non-gesture twin on a device with no modifier keys |
| Two-pulse `NSHapticFeedbackManager` | Selection / soft / rigid generators | Orchestra should *feel* categorically different from the five ordinary stops |

Orchestra keeps its resisted overrun past Max — a rubber-band stretch is the one part of the Mac
control that translates *better* to touch than to a pointer — with a firmer activation threshold
(a thumb overshoots) and a generous tap radius, so the mode is reachable without a precise drag.

**Who routes.** The phone sends the rail's **stop**, never a concrete pair
(`StartChatRequest.intelligence`, `ClientMsg.setSessionIntelligence`); the host classifies the
real prompt and picks the model. The phone previews locally by running the shared
`HeuristicPurposeClassifier` over the draft and looking the answer up in the host's projected
`WireIntelligenceCatalog` — no round trip per keystroke, and no second copy of the routing
matrix on-device. See SYNC_PROTOCOL §5.2 and `Sources/NucleicCore/Sync/RemoteIntelligence.swift`.

---

## 5. The approval interaction (the defining feature)

Three entry paths, one resolution model (first-responder-wins, SYNC §5.4 — "Approved on Mac"
collapses the card if someone beats you).

### 5.1 From a notification (primary path)

```
Lock screen / banner:
┌─────────────────────────────────┐
│ Nucleic · auth-refactor          │
│ ⚠ Bash wants to run: rm -rf build│
│ [ Deny ]            [ Allow ]    │   ← actionable (low/medium risk only)
└─────────────────────────────────┘
```

- **Low/medium risk** (`readOnly`/`write`/`execute`): inline notification actions resolve
  directly via a background task — no unlock needed beyond the OS's own auth on the action.
- **High risk** (`destructive`/`network`): the notification has **no inline Allow** — it uses the
  action-less category, so the only path is opening the app to the approval card. Deliberate
  friction mirrors the Mac. (The extra **Face ID/Touch ID** gate on the card is *planned, not
  built*: nothing in the app uses LocalAuthentication today — §11 Q1.)
- Payload is minimal (title + reason, no code/diff — SYNC §6); the app pulls the real
  `ApprovalRequest` over the E2EE channel on open.

### 5.2 In-app approval card

```
┌─ ⚠ Permission requested ──────┐
│ Bash · execute · network      │
│   $ npm publish               │   tap → full input sheet
│                               │
│ [   Deny   ] [   Allow   ]    │
│ Allow always ▾                │
│  ├ this command, this session │
│  ├ any Bash, this session     │
│  └ Bash matching `npm *`      │
│ 🔒 Face ID required (planned) │
└───────────────────────────────┘
```

- `Allow always` writes the same `always_rule` the Mac would (RUNTIME §5) at the chosen scope.
  **Not offered on `destructive` requests** — each destructive action must be a deliberate,
  one-off `Allow`, mirroring the Mac.
- **Modify-and-allow** appears only if `BackendCapabilities.canModifyToolInput` (Claude) — the
  card reads capabilities just like the Mac, so Codex hides it.

### 5.3 Live Activity / Dynamic Island

For a session that's `running` or has a pending approval, a Live Activity keeps it on the lock
screen / Island:

```
Dynamic Island (expanded):
  ◐ auth-refactor   ·   ⚠ 1 approval waiting   [ Open ]
```

Glance = status + pending-approval count; tap routes straight to the card. (Apple Watch
approve-from-wrist is a natural later add; same intent.)

---

## 6. Connectivity states (must be unambiguous)

The connection chip (and detail action area) reflect transport truth:

| State | Chip | Behavior |
| --- | --- | --- |
| Connected · Direct (LAN) | ● green "Direct (LAN)" | full interactivity, `.full` verbosity allowed |
| Connected · Tailnet | ● green "Tailnet" | full interactivity; works off the local network |
| Connected · Relay | ● green "Relay" | full interactivity, default `.coalesced` |
| Connected · Direct (hole-punched) | ● green "Direct" | a relay session upgraded to a peer-to-peer path (SYNC §3.3) |
| Reconnecting | ◐ amber | last snapshot shown, **stamped "as of HH:MM"**, actions disabled |
| Disconnected | ○ gray | read-only stale view; actions disabled with "reconnect to act" |
| Host asleep / unreachable | ○ "Mac offline" | explains the Mac must be awake (LAN) / relay needed |

- **No optimistic actions.** An approval/`sendInput` requires a live channel; if it drops
  mid-send, the UI shows it failed and the request is still pending on the host (idempotent
  re-send on reconnect, deduped on the host).
- **Reconnect is automatic** with `sinceSeq` catch-up (SYNC §7); the user sees a brief "catching
  up…" then live state.

---

## 7. Pairing & security UX

- **Pair:** Settings → "Add this iPhone" shows instructions; the **Mac displays a QR**, the
  phone scans it (SYNC §4.2). Success → "Paired with <Mac name>." Identity keys live in the
  Secure Enclave.
- **Biometric gate (planned):** Face ID/Touch ID on high-risk approvals (§5.1) and, optionally,
  on *all* approvals / app launch. Not built — today the banner's inline `Allow` relies on the
  OS's `.authenticationRequired` unlock, and high-risk approvals are gated by having to open the
  app instead.
- **Revoke:** either side can unpair; the phone shows "This device was removed on the Mac" and
  drops to the pairing screen.
- **Privacy posture surfaced:** a short note that code/diffs are end-to-end encrypted and the
  relay can't read them — trust is part of the UX for a tool touching proprietary source.

---

## 8. Ambient surfaces

- **App icon badge / Dock-equivalent:** count of `NEEDS YOU` sessions.
- **Home/Lock-screen widget:** attention count + the top waiting session; tap → that approval.
- **Focus/notification tuning:** per-project notification levels (e.g. only `destructive`
  approvals break through a Focus) — set on the phone, scoped to this device.

---

## 9. Mapping to sync + runtime

| iOS surface | Sync message | Notes |
| --- | --- | --- |
| Sessions home | `listSessions` → wholesale `sessionList`; live `sessionUpdated` upsert → projection store | workers hidden from top level; supervisors show derived rollups |
| Open a session | host-qualified projection + `subscribe(sessionID, sinceSeq, verbosity)` → `snapshot` + `events` → session-content store | same `fold`/`foldContent` split as Mac; verbosity by transport/foreground |
| Workers screen | generic `workerParentSessionID`/`workerRootSessionID` tree + Nucleic batch/sequence facets | grouped queued/running/monitoring/blocked/done/failed rows; open worker detail |
| Approval card / notification | tree snapshot/live `approvalRequested`; `approvalRespond(id, Decision)` | supervisor shows descendant worker approvals; request `sessionID` routes the answer; first-responder-wins |
| Prompt composer | projected affordances → owner router → `sendInput(sessionID, AgentInput)` | scope ≥ approve; no origin branch |
| Diff view | snapshot `diffStat` + on-demand diff fetch | read-only |
| Connection chip | `SecureChannel` transport state | drives action enablement |
| Host update notice | generic `canServeUnifiedProjection` **or** the `com.nucleic.projection` peer facet missing | sole row for that host; no projects/sessions admitted |

`HostConnection` feeds each host's events into the shared projection store; disconnect clears that
host's payload and reconnect begins a fresh generation. The phone never holds canonical state —
identical to the Mac (UX_MACOS §8). Two renderers, one host authority. The current source has no
worker-tree model and links only the protocol/tailnet products
(`ios/NucleicRemote/NucleicRemote.xcodeproj/project.pbxproj:96–97,157–158`); Phase 5 of
HYDRANGEA_SDK_DESIGN §10.14 adds both projection targets and the Workers navigation.

> **Owner decision (2026-09-03).** iOS hides child workers from the ordinary Sessions list but
> exposes supervisor rollups, descendant approvals and a Workers screen. A host below the unified
> projection capability is hard-blocked, not heuristically rendered from its legacy summaries.

---

## 10. Differences from the Mac (by design)

- **Scope, not platform, is the limit.** Create / merge / discard / interrupt are *not* missing
  from the phone — they're `control`-scope verbs, so an `approve`-scope device hides them and an
  `approve` device that sends one anyway gets `unauthorized` back. A `control` phone does them.
- **Notification-first, not window-first**; Live Activity + widget carry the ambient count. (The
  Mac has no menu-bar item to replace — UX_MACOS §7 — so today the phone is the *only* surface
  with a real notification.)
- **Verbosity defaults down** (battery/data) and gates up only when foregrounded on a fast link.
- **Biometric** on risky approvals; the Mac uses open-detail friction instead.

---

## 11. Open questions

Mostly settled by the shipped push / Live Activity / mesh work; kept here with their answers so
the reasoning isn't lost.

1. **High-risk on mobile** — *settled: approve in-app, never from the banner.* `destructive`/
   `network` requests use the action-less notification category, so the only path is opening the
   app and tapping on the card (`Notifications.swift`, `ApprovalCardView.swift`). The
   **biometric** half is *not* built — nothing in `ios/` uses LocalAuthentication. What ships
   instead: the banner's inline `Allow` carries `.authenticationRequired` (the OS's own unlock)
   for low/medium risk, and high risk gets the open-the-app friction. A true Face ID gate on the
   card remains open.
2. **Follow-up input scope** — *settled: kept at `approve`* (`ConnectionHandler` requires only
   `>= .approve` for `sendInput`), as the leaning predicted.
3. **Multi-host** — *settled: merged cross-host list, no switcher.* `RemoteStore` keeps one
   `HostConnection` per entry in `IdentityStore.pairedHosts()`, connects to them all at once, and
   rebuilds a single aggregate session list; host identity shows on the row and in Mesh info.
4. **Live Activity budget** — *settled: one aggregate Activity.* `LiveActivitySnapshot` carries a
   capped `lines` array of the active sessions plus rolled-up diffstat, and the host pushes it
   (including push-to-start when the app is backgrounded) so the glance stays fresh while locked.
5. **Offline approval queueing** — *still the design, still enforced:* never queue an approval to
   auto-send on reconnect; the UI refuses without a live channel.
