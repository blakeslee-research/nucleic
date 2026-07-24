# macOS VM MDM provisioning — debugging log

A chronological record of the effort to make the mandatory MDM enrollment pass of the macOS 27
golden-base build complete unattended. The design and the current specification live in
`docs/MACOS_VM_MDM.md` and `docs/MACOS_VM_PROVISIONING_REPAIR_PLAN.md`; this file is the *narrative* of
what was tried, what each live run revealed, what was fixed, and — deliberately called out — what was
tried and turned out to be **wrong**.

**Status at last entry:** the GUI automation drives the whole Device Management flow unattended
(profile row → confirm → password sheet). The remaining work is CA trust: the CLI trust command could
not be driven, so CA delivery has been moved to a standalone configuration profile installed through
System Settings *before* the enrollment profile. That two-phase flow is implemented and unit-verified;
its first live run is pending.

---

## How this was approached

The scarce resource is a live macOS 27 base build (~40 min for a full build; a few minutes for the
MDM-pass-only re-run added in Workstream 0). So the method was:

1. **Instrument first.** Before chasing fixes, make one run yield a complete diagnosis. A per-attempt
   diagnostics bundle lands beside the base at `…/macvms/base/Diagnostics/MDM/run-enroll-<id>/`:
   an orchestration `transcript.log`, per-iteration approval screenshots + recognized OCR text, an
   `approval.json`, and (added later) an `mdm-server-debug.log`.
2. **Fix one confirmed blocker per run.** Read the diagnostics, fix the *proven* cause, avoid
   speculative bundles of changes. Each run then reveals the next blocker precisely.
3. **Verify off-hardware where possible.** The pure pieces (CA, PKCS#12, profile, protocol, classifier
   geometry) are unit-tested on the host; the enroll script is `bash -n`'d and emitted via `mdm-spike`;
   the profile is linted and round-tripped through `security cms -D` / `plutil`.

This worked, but the log below also shows its limit: several fixes were made on plausible *inference*
rather than evidence, and the live guest contradicted them. Those are the reversals.

---

## Summary of live runs

| # | Symptom | Root cause | Outcome |
|---|---------|-----------|---------|
| 1 | Toolchain never starts; OS setup completes | `mdm-enroll.sh` timed out | Located to the CA-trust step (next) |
| 2 | Enroll wedged after `/etc/hosts` pin | `security add-trusted-cert` blocks on an unanswerable SecurityAgent prompt | Made trust step detached + headless attempt |
| 3 | Prompt still appears | `authorizationdb … allow` does **not** suppress it on macOS 27 | Answer the prompt via computer-use instead |
| 4 | 153 frames all `unknown` while the sheet is visible | OCR line-wrapping: `"Certificate Trust Settings"` spans 3 observations | Match context on joined reading-order text |
| 5 | Sheet recognized, never dismissed | Password-field click landed **outside** the dialog (`maxX+0.18` offset) | Click the field's box center |
| 6 | Trust sheet answered but field stays empty | OCR mangled `"Password"`→`"Peseword"`, `"Update Settings"`→`"Updale Settings"` | Generic sheet detection, fuzzy field, submit with Return |
| 7 | Double-click hits the desktop | Click coords fixed at 1920×1200 while the shown monitor window was 1280×800 | Scale click by the view's live bounds |
| 8 | Enroll review sheet not confirmed | Its button is **"Enroll"**, not "Install" | Add Enroll as a confirm candidate |
| 9 | "Profile installation failed — missing ServerCapabilities" | *(my reversal)* I'd removed a **required** key | Restored `ServerCapabilities` |
| 10 | "The certificate could not be verified" | CA can't bootstrap itself from inside the profile it signs | Restored `add-trusted-cert` (detached) |
| 11 | Same cert error, after answering two sheets | Every issued cert had **serial 2** (collision); profile **unsigned** | Random serials; CMS-sign the profile |
| 12 | Final "enroll you" sheet stalls | Focus race + a single shared retry budget | Two-click focus; per-sheet budgets |
| 13 | Same cert error again | Server trace: **no connection ever arrives**; keystrokes never land (`landed=false`) | Pointer/click race → move-then-settle-then-press |
| — | (design) fixed-resolution click math | Latent: works only at 1920×1200 | Derive geometry from the captured frame |
| — | (design) CLI trust sheet can't be focused at all | Root CLI dialog never becomes key | **Deliver CA as a profile via System Settings** (current) |

Run numbers are approximate to the screenshots shared; the reversals (#9, #10, and the profile-root
attempt) are the important cautionary entries.

---

## Chronological detail

### Workstream 0 — diagnostics (before any fix)

Built the evidence layer so a failed run explains itself:

- `MDMDiagnosticsRecorder` writes one directory per attempt: transcript, per-frame screenshots +
  recognized text, `approval.json`.
- Every approval frame records its classified state and whether an action fired, so "the sheet was
  visible but we did nothing" becomes visible.
- The MDM server log sink is routed into the transcript; `awaitAgentReady` failure was re-typed from
  `.appInstallFailed` to `.agentUnavailable` (the old label sent the first investigation to the wrong
  file); a debug default holds a failed guest running for inspection.
- **`revalidateBaseMDMPolicy()`** re-runs *only* the MDM pass against an already-built base — the
  ~3-minute iteration loop that made all subsequent debugging affordable.

### Run 1 — enroll times out

Transcript: server bound, then `mdm-enroll.sh exit -1` after 60 s, stdout ending at the `/etc/hosts`
pin. The next statement — `security add-trusted-cert` — wedged. No check-ins ever reached the server.

### Run 2–3 — the trust prompt is unanswerable and unsuppressible

`add-trusted-cert` into the System keychain raises a SecurityAgent "System Certificate Trust Settings"
sheet even as root. First attempt: grant `com.apple.trust-settings.admin` via
`security authorizationdb write … allow` and run headless. **Wrong — the prompt still appeared.** So
the prompt must be *answered* by the computer-use surface, which meant backgrounding the trust step so
the exec channel returns and the approval loop can run.

### Run 4 — the sheet is visible but every frame is `unknown`

The trust sheet was on screen for 153 frames, all classified `unknown`. Vision emits **one observation
per rendered line**, so `"System Certificate Trust Settings"` came back as three lines and a per-line
`contains("Certificate Trust Settings")` matched none. Fix: match context phrases against **all lines
joined in reading order**; keep exact matching only for click targets.

### Run 5 — sheet recognized, click misses the field

The field was clicked at `box.maxX + 0.18`, a heuristic assuming "Password" was a *label* to the left.
On macOS 27 it is the *placeholder inside* a full-width field, so the offset landed past the dialog's
right edge. Fix: click the **center** of the "Password" box.

### Run 6 — field empty despite a correct click

The placeholder stayed visible (field empty), and OCR had read `"Password"`→`"Peseword"` and the
button `"Update Settings"`→`"Updale Settings"`. Keying on exact labels was the core fragility. Fix:
detect *any* Apple auth sheet by the stable phrase `"Enter your password"` + a **fuzzily** located
field; **submit with Return** so the button label is never matched.

### Run 7 — double-click lands on the desktop

Clicks were computed in a fixed 1920×1200 space, but when the diagnostic monitor is *shown* the window
is resized to 1280×800 and the VM view autoresizes. Fix: `guestPoint` scales the event location by the
view's **live bounds**.

### Run 8 — the review sheet's button is "Enroll"

The macOS 27 profile-review sheet confirms with **Enroll**, not "Install". Added it as a confirm
candidate.

### Run 9 — REVERSAL: `ServerCapabilities` is required

"Profile installation failed — MDM payload is missing 'ServerCapabilities' key…". Two runs earlier I
had **removed** `ServerCapabilities` on the theory (old finding #7) that advertising the per-user
channel would draw check-ins we don't implement. That was **backwards**: macOS 27 *requires* the key.
Restored it, and relied on the Workstream-2.2 change (ack unmodeled check-ins with an empty 200) to
make the per-user channel harmless.

### Run 10 — REVERSAL: the in-profile root can't bootstrap trust

"The certificate could not be verified." I had removed `add-trusted-cert` and bet on carrying the CA
root *inside* the enrollment profile. **Wrong** — the identity/check-in TLS is validated *before* that
payload takes effect (exactly `docs/MACOS_VM_MDM.md` §2.3). Restored `add-trusted-cert`, detached so
the surface can answer its sheet.

### Run 11 — duplicate serials + unsigned profile

Both password sheets answered, Enroll clicked, still the cert error. Two real defects:

- **Every issued certificate carried serial 2.** `signLeaf` stamped `nextSerial`, a `let` on a value
  type that never advanced — so the device identity and the TLS leaf shared `(issuer, serial)`, which
  is exactly how the keychain identifies a cert. This was **finding #9 from the very first
  investigation, flagged and then not fixed for nine runs** — the biggest process miss here. Fixed to
  a random 16-byte serial per leaf.
- **The profile was unsigned** ("Nucleic — Not Signed"). Certificate payloads in an unsigned profile
  are installed without being trusted. CMS-signed the enrollment profile with a CA-issued leaf;
  verified `security cms -D` recovers the exact plist.

### Run 12 — focus race and a shared retry budget

The whole GUI sequence ran unattended for the first time (trust sheet → Enroll → enrollment sheet),
then stalled on the final sheet. Two causes: a SecurityAgent sheet often isn't key, and the first
click on a non-key window is consumed activating it (so the caret never lands); and `maxAuthAttempts`
was a **single global** counter, so retrying the unfocused first sheet burned the budget the last sheet
needed. Fixes: two clicks (foreground, then place caret) and **per-sheet** budgets keyed to each
sheet's wording.

### Run 13 — the server trace answers it: nothing ever connects

Added a dense, file-backed server trace (`MDMDebugLog`): listener lifecycle, **every accepted
connection and its state transitions**, raw bytes, parsed requests, signatures, queue movement. Proven
against the real server — an untrusted client shows `conn FAILED: -9831 unknown Cert Authority`, a
trusted one shows a full 200 round-trip.

The run's trace: `listener LISTENING on 192.168.65.1:8443`, then **no `ACCEPTED` line at all** — the
guest never opened a connection. So this was never a server/TLS fault. The transcript showed
`"certificate-trust" attempt N: password landed in field=false` five times: keystrokes never reached
the sheet → CA never trusted → the profile's certs couldn't validate → `mdmclient` never connected. One
root cause presenting as a "certificate" error three layers up. A cropped diagnostic frame confirmed
the click point `(880,466)` was **inside** the field, but the sheet was inactive and System Settings
was frontmost. Cause: the pointer-move and button-press were posted back-to-back, so the guest could
press while its pointer was still at the previous location. Fix: post the move, **settle ~180 ms**,
then press. (This also explains the operator's "sometimes works if lucky".)

### Design fix — remove the fixed-resolution assumption

Independent latent bug surfaced while reviewing the click path: `clickPoint` multiplied Vision's
normalized box through a hardcoded 1920×1200. Now geometry is measured from the captured frame
(`imageSize(ofJPEG:)`), so clicks stay correct at any panel size. The placeholder matcher was also
loosened to `password`/`passcode`/`pin` with word-scaled tolerance.

### Current change — CA via System Settings, not the CLI

Even with the pointer-settle fix, the CLI trust sheet is owned by a root process with **no GUI app**,
so it never becomes key and could not be driven. Rather than keep fighting focus on a window macOS will
not activate, the CA is now delivered the normal interactive way: a standalone `com.apple.security.root`
configuration profile ("Nucleic MDM Root CA"), installed through System Settings **before** the
enrollment profile. The approval loop was generalized to `installProfileViaComputerUse`, keyed to a
target profile and a completion predicate asked of the guest (not the pixels), so the same proven loop
installs the root profile then the enrollment profile. This also sidesteps the run-10 chicken-and-egg:
as a separate, earlier install the CA is fully trusted before the enrollment profile is opened.

Unit-verified (root profile unsigned + single-payload, enroll script opens only the root profile, no
CLI trust, enrollment profile still CMS-signed). **Live run pending.**

---

## What is now known to be TRUE (confirmed on the live guest)

- Declarative first boot + auto-login work; the console user is the agent account.
- The whole Device Management GUI flow can be driven unattended: pane navigation, profile-row
  double-click, the "Enroll" review confirmation, and the password sheet (autofill + Return).
- `ServerCapabilities` is **mandatory** on macOS 27.
- The CA root cannot be trusted from *inside* the enrollment profile it validates.
- The MDM server itself is healthy: a CA-trusting client completes a check-in with HTTP 200.
- The remaining wall is CA trust — specifically, focus/activation of the trust dialog — which is why it
  was moved to the profile-install flow.

## Reversals, kept on the record

1. Removed `ServerCapabilities` (it is required).
2. Made the in-profile root the sole trust mechanism (the CA can't bootstrap itself).
3. Detached CLI `add-trusted-cert` and tried to drive its sheet (the dialog can't be focused;
   superseded by the profile approach).

The lesson, recorded plainly: changes made on inference about macOS behavior were wrong more than once.
Finding #9 (duplicate serials) also sat unfixed for nine runs despite being flagged on day one. The
durable corrections were (a) always ask the guest, not the screen (completion predicates, reachability
and CA-trust probes, keystroke-landing checks), and (b) instrument the layer that is actually silent
(the server connection trace).

## Open questions for the next run

- Does the root-profile install sheet confirm with a different button label than the enrollment sheet?
- Does a profile-delivered root satisfy the check-in TLS (it should, unlike the in-*enrollment*-profile
  case, because it installs first and separately)?
- With the pointer-settle fix, does `landed=true` hold consistently for the profile-install password
  sheet?
- Once the guest connects: does the no-APNs `TokenUpdate` drain the queued FDA + notification profiles
  (the last unexercised step)?
