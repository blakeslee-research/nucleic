# macOS VM base-image provisioning repair

**Status:** implementation in progress  
**Opened:** 2026-07-23

## Objective

Make the macOS 27 golden-base build genuinely unattended: no unrecognized GUI permission sheets,
no blind keystrokes into whichever dialog happens to have focus, and no base marked ready until a
production-shaped clone can boot, mount its workspace, and execute through the in-guest agent.

The existing lightweight MDM is the policy plane for permissions macOS allows device management to
grant. Host-side display capture and virtual HID remain the default computer-use path, so guest
Screen Recording and Accessibility are not prerequisites for an ordinary usable base.

## Findings at investigation start

The implementation checkpoints below record which of these findings have since been resolved.

### 1. MDM is implemented but disconnected

`MacVMEngine+MDM.swift` contains Mode A enrollment and Mode B profile-push helpers, while
`NucleicMDM` contains a CA, enrollment profile, HTTPS server, command queue, and tests. The
production base build never calls those helpers. It runs the shell provisioner and then answers the
Network Volumes dialog with a separate OCR/click pass.

The `MacVMBaseStatus.mdmEnrolled` and `profilesInstalled` fields therefore describe planned state,
not a readiness invariant. Recipe v7 can be stamped while both remain false.

### 2. Provisioning creates policy prompts before policy exists

The bootstrap enters through Apple's VirtioFS automount, then remounts the same directory at a
custom path and executes the full provisioner there. The custom mount is treated as a network
volume, so the build touches a protected resource before any Network Volumes policy is installed.

The later consent pass repairs only `NucleicVMAgent` access. It is exact-English OCR for `Allow`,
cannot establish which dialog owns that button, and is fragile when more than one sheet is visible.

### 3. GUI fallback handling is not a state machine

When Command Line Tools are absent from the Software Update catalog, the guest launches
`xcode-select --install` and writes a sentinel. While the sentinel exists, the host sends Return
every three seconds. Return may accept the CLT sheet, an unrelated privacy sheet, or any other
focused control. Provisioning must recognize the expected UI state or stop; it must never treat all
dialogs as equivalent.

### 4. The MDM integration is still spike-grade

- UAMDM approval opens Device Management and sends one Return; Install, authentication, and
  verification are placeholders.
- The built-in FDA and notification profiles are not copied into the shipped app.
- The CA, MDM configuration, device identity, and installed profile identifiers are not persisted
  per base.
- Enrollment orchestration uses registry-based `run(name:)`, but maintenance boots hold a direct
  `MacVMInstance`.
- A drained command queue may contain errored commands, and enrollment returning false is not
  currently fatal.
- CA trust, guest-to-host TLS reachability, initial no-APNs command drain, real `mdmclient`
  signatures, and headless UAMDM approval still need a live macOS 27 validation pass.

### 5. macOS 27 narrows the policy scope

Classic MDM profiles remain appropriate for Full Disk Access, Network Volumes, and targeted
notification settings. Classic PPPC Accessibility grants are removed in macOS 27 in favor of the
declarative `com.apple.configuration.app-settings` privacy model. Screen Recording cannot be
silently granted.

This does not block the base: pixel computer use is host-side and needs no guest TCC. Semantic AX
remains optional until the lightweight MDM supports Declarative Device Management.

## Implementation plan

### P0 — deterministic bootstrap

- [x] Package the built-in MDM policy profiles in `Resources/macvm`.
- [x] Add Network Volumes to the VM-agent PPPC policy.
- [x] Resolve packaged policy assets through one tested engine helper.
- [x] Stop blindly confirming the graphical CLT installer.
- [x] Keep the unattended path headless; if CLT cannot be installed headlessly, fail with an
      actionable diagnostic rather than wait behind an unknown sheet.
- [x] Do not execute the full provisioner from a custom network-volume mount before policy exists.
- [x] Record screenshots, recognized text, frontmost UI state, and TCC attribution when an unexpected
      modal blocks progress.

### P1 — production Mode A enrollment

- [ ] Split the base build into:
  1. declarative account creation and minimal exec-agent install through the automount;
  2. MDM enrollment and required policy installation;
  3. full toolchain provisioning after policy is active.
- [x] Refactor enrollment to operate on a direct `MacVMInstance`.
- [x] Persist the MDM CA, configuration, device identity, and profile identifiers beside the base
      metadata with credential-appropriate permissions.
- [x] Replace the UAMDM placeholder with a bounded, state-aware Device Management flow that enters
      the generated guest password only in the expected authentication sheet.
- [x] Treat enrollment false, command errors, missing profile identifiers, or failed functional
      probes as fatal.
- [x] Make re-provisioning update policy without attempting a second enrollment.
- [ ] Require `mdmEnrolled`, required profiles, agent readiness, and a production-shaped workspace
      mount before stamping the provisioning recipe. The complete gate is implemented behind
      `NUCLEIC_MACVM_VALIDATE_MDM=1`; default activation awaits the P2 live checks.
- [ ] Remove `MacVMEngine+ConsentGrant.swift`'s Network Volumes click path once the MDM path is proven.

### P2 — live macOS 27 validation

- [ ] Validate local-CA trust without a SecurityAgent prompt.
- [ ] Validate guest-to-host gateway/TLS reachability and check whether the listener introduces host
      Local Network or incoming-connection prompts.
- [ ] Validate enrollment's initial command drain without an MDM APNs push certificate.
- [ ] Capture real `mdmclient` request signatures, then enable strict signature verification.
- [ ] Verify reboot, clone, reprovision, and app-update behavior.
- [ ] Test a non-English guest and reject any automation dependent on English-only button matching.

### P3 — optional semantic AX policy

- [ ] Implement Declarative Device Management enablement and declaration endpoints.
- [ ] Deliver macOS 27 app-settings privacy defaults for Accessibility/PostEvent only when semantic AX
      is enabled.
- [ ] Keep Screen Recording and semantic AX out of ordinary base readiness.

## Release gate

A base is releasable only when a clean macOS 27 build proves:

- no unrecognized GUI sheets from restore through shutdown;
- required MDM enrollment and exact profile identifiers survive reboot;
- the first production-shaped workspace mount succeeds without a prompt;
- VM-agent FDA works without a Data Access Blocked notification;
- Tips/BTM noise is suppressed without disabling arbitrary app notifications;
- re-provisioning performs no duplicate enrollment;
- a fresh clone boots, mounts, executes, and shuts down unattended.

## Implementation checkpoint — bounded UAMDM approval

- The single blind Return has been replaced with an OCR-driven state machine. It acts only on the
  exact Nucleic enrollment row, an exact Install control in Nucleic/Device Management context, or a
  SecurityAgent sheet containing both expected system-modification phrases, the expected account,
  an exact Password label, and an exact submit control.
- Credentials are submitted at most once. Repeated, foreign, incomplete, or non-English screens
  receive no speculative input and eventually fail the bounded operation.
- Failure writes a private `Diagnostics/MDM` bundle beside the base: the last JPEG, recognized text,
  `lsappinfo front` state, and the recent `com.apple.TCC` log tail. Password contents are never
  included.
- Re-provisioning now branches on the guest's actual enrollment status: enrolled bases use the
  direct-instance policy push/verification path and never reopen the enrollment profile. An enrolled
  guest without `mdm-state.json` fails as orphaned before any replacement CA can be created.
- The state labels and field geometry still require the P2 macOS 27 live-validation pass before the
  production provisioning call site is enabled.

## Implementation checkpoint — persisted Mode A state

- `mdm-state.json` now retains a versioned CA, configuration, device certificate/private key,
  PKCS#12 password, and the profile identifiers verified in the guest. It is mode `0600`, remains in
  the golden-base directory, and is deliberately excluded by the explicit clone copier.
- Mode A accepts a direct maintenance `MacVMInstance` and uses the existing bounded vsock/nash exec
  channel instead of requiring the base to appear in the ordinary session registry.
- A drained MDM queue is no longer sufficient: every UUID from the current policy batch must report
  `Acknowledged`, enrollment must report User Approved, and the guest's XML profile inventory must
  contain the exact top-level identifiers before they are persisted.
- The production provisioning call site remains disabled by default until the macOS 27 UAMDM UI
  labels/geometry and guest-to-host listener binding are validated. The explicit live-validation
  switch below can exercise it without turning an unvalidated UI path into every build's default.

## Implementation checkpoint — opt-in live Mode A validation

- `NUCLEIC_MACVM_VALIDATE_MDM=1` inserts a dedicated `base-mdm-policy` maintenance boot after the
  exec agent lands and before the existing production-shaped Network Volumes/readiness gate. Any
  other value, including an unset variable, leaves the production build path unchanged.
- The maintenance boot attaches only the `nucleic-provision` automount (`recreateHostPath: false`),
  so it can stage enrollment artifacts without touching the protected custom-mount path before MDM
  policy exists.
- The listener bind address is discovered from the running guest's default route. The response must
  be exactly one ordinary, non-loopback IPv4 address; whitespace-separated values, shell fragments,
  unspecified, loopback, multicast, malformed, and IPv6 values fail closed.
- The pass uses the direct `MacVMInstance` to enroll a clean base or update an already-enrolled base,
  persists only verified state, and then shuts the writable base down cleanly. The normal consent
  pass still follows it: this deliberately preserves the proven fallback and turns that pass into a
  functional check that the new Network Volumes policy actually works.
- When enabled, the recipe cannot be stamped until MDM reports User Approved, every built-in policy
  command is acknowledged, the guest inventory contains both exact profile identifiers, and the
  subsequent production-shaped workspace/agent readiness check passes. The switch must remain
  opt-in until the P2 macOS 27 UI, TLS-listener, and no-APNs checks succeed on a real guest.

## Verification notes

- The two existing policy files parse as configuration-profile plists.
- `scripts/provision-macos-guest.sh` and `scripts/build-macos-base.sh` pass `bash -n`.
- The MDM protocol unit tests cover generated artifacts and a synthetic TLS command drain, but do not
  exercise a real macOS guest or `mdmclient`.
