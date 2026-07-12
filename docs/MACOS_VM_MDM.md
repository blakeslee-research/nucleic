# Nucleic MDM — a host-side device-management plane for the macOS guests

**Status:** design / scoping. No code yet. This document scopes MDM as a Nucleic
platform capability; its first use case is removing the boot-time notification
banners (see `scripts/macos-notification-fix/`), but the goal is general
declarative management of the macOS golden base and its clones.

## 1. Why MDM (and why now)

The notification investigation surfaced a wall: on the sealed base **SIP is on
and there is no MDM**, and that combination makes three whole classes of guest
configuration unreachable from any shell — even root:

- **PPPC / TCC grants** (e.g. Full Disk Access for `NucleicVMAgent`) — the system
  `TCC.db` is unreadable and unwritable with SIP on, and `tccutil` can only reset.
- **Per-app notification policy** — no supported CLI; the store is TCC-protected.
- Many other privacy, security, and restriction settings.

There are exactly three ways to set those on macOS: (a) **SIP off** + direct
`sqlite3`/file writes (a per-base recoveryOS `csrutil disable` step; already
scaffolded in `provision-macos-guest.sh` Phase 7c/d), (b) **manual GUI** toggles
baked into the base, or (c) **MDM**. Only MDM is *declarative, SIP-compatible,
and scriptable at scale*. Crucially:

> **MDM-delivered PPPC is honored with SIP enabled.** This is the property that
> makes MDM the right long-term plane: we keep SIP on (the base's current, safer
> posture) and still grant the agent FDA, disable Tips notifications, etc. — all
> without touching the notification framework a tester's app relies on.

## 2. Apple realities to design around

1. **PPPC and `com.apple.notificationsettings` payloads require MDM.** A manually
   installed `.mobileconfig` is silently ignored for these payload types. So the
   two profiles in `scripts/macos-notification-fix/` are inert until delivered by
   an enrolled MDM.
2. **User-Approved MDM (UAMDM) is sufficient** for PPPC + notifications — full
   ADE/supervision is *not* required. UAMDM needs one approval click at enrollment
   (which we can drive via the host-side computer-use surface during the base
   build). Supervision (ADE via Apple Business Manager + Apple Configurator) would
   remove the click but is a much larger lift; treat it as optional/later.
3. **APNs is the one hard Apple gate — and we can mostly sidestep it.** Normally a
   server wakes `mdmclient` to poll by pushing through Apple's APNs, which needs an
   Apple **MDM push certificate** (vendor-gated). But:
   - **At enrollment**, `mdmclient` performs an immediate command poll after
     `TokenUpdate`. A server that has the profile-install commands *queued before
     enrollment finishes* delivers them in that initial burst **with no APNs at
     all**. This covers the entire build-time use case.
   - **Post-enrollment (live clone) commands** need a trigger. Instead of APNs,
     Nucleic can use its **existing vsock control plane** to tell the in-guest
     agent to nudge `mdmclient` to check in (see §4). *This is the key spike to
     validate (§8).* Only if that proves unreliable do we need a real APNs cert.
4. **Cloned identity.** Every session clone is a block-level copy of one sealed
   base, so all clones share the base's MDM enrollment identity/cert. For Nucleic
   that is often *desirable* (identical ephemeral machines, identical policy). Two
   supported stances: treat all clones as one logical device on the server, or
   re-enroll per clone at first boot with a fresh identity over vsock (cheap).

## 3. How this rides on the existing architecture

Nucleic already has every transport MDM needs:

- **Host-driven base build over a VirtioFS share** (`MacVMEngine+Provision.swift`,
  `+Provision27.swift`): the host stages `provision-macos-guest.sh` + assets under
  `/Volumes/My Shared Files/…` and reads back a STATUS file. → We stage the
  **enrollment profile** and payloads the same way.
- **Host-side computer-use surface** (1920×1200 framebuffer + injected input): →
  drives the one UAMDM **approval click** during the build, unattended.
- **vsock control plane to the in-guest agent** (`MacVMAgentClient`, port 2035;
  `docs/VSOCK_CONTROL_PLANE.md`): → the **APNs replacement** — trigger `mdmclient`
  check-ins on demand, and re-enroll clones at boot.
- **NAT networking** (guest → host reachable): → the guest reaches the host-run
  MDM HTTPS endpoint. (vsock is preferred for triggers; NAT/HTTPS carries the MDM
  protocol itself, which must be TCP/HTTP.)
- **`MacVMBaseStatus` flags** (`provisioned`, `sipDisabled`, `agentInstalled`,
  `axAgentReady`): → add `mdmEnrolled`, `profilesInstalled`.

## 4. Proposed architecture

```
        ┌─────────────────────────── HOST (NucleicCore, Swift) ────────────────────────────┐
        │  NucleicMDMServer                                                                 │
        │   • HTTPS listener (loopback + NAT-facing) speaking the MDM check-in/command      │
        │     protocol (Authenticate, TokenUpdate, CheckOut; InstallProfile, RemoveProfile) │
        │   • Local CA + device identity issuance (SCEP or pre-baked identity payload)      │
        │   • Per-device command queue (profiles to install)                                │
        │   • NO APNs: commands are drained at enrollment; live nudges come via vsock       │
        └───────▲───────────────────────────────────────────────────────────▲──────────────┘
                │ virtiofs (stage enrollment profile + payloads at build)    │ vsock :2035
                │ NAT/HTTPS (MDM protocol traffic)                           │ "check in now" / "re-enroll"
        ┌───────┴───────────────────────── GUEST (macOS 27) ─────────────────┴──────────────┐
        │  mdmclient (Apple)  ── enrolled via UAMDM (one approval, build-time) ──            │
        │  NucleicVMAgent     ── receives vsock nudge → triggers mdmclient check-in ──       │
        └───────────────────────────────────────────────────────────────────────────────────┘
```

### Two operating modes

- **Mode A — build-time, baked (covers the notification fix; ship first).**
  During the base build: stand up the MDM server, queue `InstallProfile` for the
  FDA + notifications profiles, install the enrollment profile via virtiofs,
  approve UAMDM via the computer-use surface, let `mdmclient` drain the queue at
  enrollment (**no APNs**), verify, then seal. Every clone inherits the installed
  profiles from the snapshot — **no runtime MDM contact required**.
- **Mode B — runtime management of live clones (later).** For pushing/removing
  profiles or running commands on a *running* session clone, the host queues a
  command and sends a vsock nudge; the agent triggers `mdmclient` to check in and
  drain it. Enables declarative reconfig without rebuilding the base.

## 5. Integration points (concrete)

| Concern | Where |
|---|---|
| MDM server + CA + queue | new `Sources/NucleicCore/MDM/` (host) |
| Stage enrollment profile + payloads | `MacVMEngine+Provision.swift` (new phase, after the agent install) |
| Guest-side enroll + approve | `provision-macos-guest.sh` (new phase) + computer-use click for UAMDM |
| vsock "check-in now" / "re-enroll" op | `MacVMAgentClient` + the in-guest agent (`guest/NucleicVMAgent`) |
| Base status | extend `MacVMBaseStatus` / STATUS file (`mdmEnrolled`, `profilesInstalled`) |
| First payloads | `scripts/macos-notification-fix/*.mobileconfig` |

## 6. First use case — the notification fix

Delivered as Mode A payloads, already authored and `plutil`-clean:

- `nucleic-vmagent-fda.mobileconfig` — Full Disk Access for
  `xyz.blakeslee.nucleic.vmagent` (Team `L7UDTQ6F5W`, designated requirement
  embedded) → removes **Data Access Blocked**, and keeps SIP on.
- `nucleic-suppress-notifications.mobileconfig` — disables notifications for
  `com.apple.tips` and `com.apple.BTMNotificationAgent` only → removes **Tips**
  and **Multiple Extensions Added**, leaving all other apps' notifications intact.

Plus the non-MDM hygiene already done: the `killall NotificationCenter` sweeper
is removed from provisioning (ineffective + it would dismiss a tester's own
notifications), and the base must still be **sealed with any pending alert
dismissed** so the snapshot doesn't replay it.

## 7. Phased plan

- **P0 — spike (de-risk the two load-bearing assumptions).** (a) Confirm a local
  MDM drains queued `InstallProfile` commands at enrollment with **no APNs** on
  macOS 27. (b) Confirm a **vsock-triggered `mdmclient` check-in** works for
  live, post-enrollment delivery. (c) Confirm **UAMDM PPPC grants FDA with SIP
  on**. Smallest possible server (or NanoMDM) against one throwaway guest.
- **P1 — Mode A in provisioning.** Host MDM server + local CA, enrollment staged
  over virtiofs, UAMDM approved via computer-use, the two profiles installed and
  verified, base sealed. Ship the notification fix through this path.
- **P2 — Mode B runtime.** vsock nudge → `mdmclient` check-in; per-clone
  re-enroll policy; host API to push/remove profiles on a live clone.
- **P3 — broaden.** Declarative Device Management (DDM) status subscriptions,
  restriction/config payloads, an operator UI for "base policy," optional ADE
  supervision, optional real APNs if a use case needs Apple-initiated push.

## 8. Open questions / spikes to validate

1. **No-APNs enrollment drain** on macOS 27 — reliable, or timing-sensitive?
2. **vsock-triggered `mdmclient` check-in** — which trigger is stable and
   supported enough to depend on (vs. undocumented debug invocations)?
3. **UAMDM without a human** — can the approval be fully driven by the
   computer-use surface during the build, or does macOS 27 gate it further?
4. **Cloned enrollment identity** — do N clones sharing one identity behave on the
   server, or must we re-enroll per clone at boot?
5. **Trust boundary** — an MDM that can install arbitrary profiles is a powerful
   primitive; scope the local CA and lock the server to this host's guests.

## 9. Alternatives considered

- **Lane A (SIP-off build):** cheapest for the notification fix (FDA = one line in
  Phase 7d), but requires a per-base recoveryOS `csrutil disable`, flips the base
  to SIP-off, and doesn't generalize to declarative policy.
- **Lane B (GUI baked into base):** zero infra, but manual per-build clicks and
  no general capability.
- **Full APNs MDM:** the "correct" enterprise form, but the Apple push-cert gate
  and ongoing cert upkeep buy nothing over the vsock-triggered design for guests
  we already own end-to-end.

The chosen path — **host-side MDM + vsock-as-push, SIP stays on** — gets the
targeted notification fix *and* a general management plane, without the Apple
push-cert dependency, at the cost of the P0 spike.
