# macOS VM base-image provisioning repair

**Status:** implementation complete; live macOS 27 validation pending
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

- [x] Split the base build into:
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
- [x] Require `mdmEnrolled`, required profiles, agent readiness, and a production-shaped workspace
      mount before stamping the provisioning recipe.
- [x] Remove `MacVMEngine+ConsentGrant.swift`'s Network Volumes click path entirely. Base publication
      performs a bounded validation-only custom-mount touch after MDM policy installation.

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
- The state labels and field geometry still require the P2 macOS 27 live-validation pass. The
  production path is enabled fail-closed: an unrecognized screen receives no input and blocks recipe
  publication with a diagnostic rather than falling back to a permissive action.

## Implementation checkpoint — persisted Mode A state

- `mdm-state.json` now retains a versioned CA, configuration, device certificate/private key,
  PKCS#12 password, and the profile identifiers verified in the guest. It is mode `0600`, remains in
  the golden-base directory, and is deliberately excluded by the explicit clone copier.
- Mode A accepts a direct maintenance `MacVMInstance` and uses the existing bounded vsock/nash exec
  channel instead of requiring the base to appear in the ordinary session registry.
- A drained MDM queue is no longer sufficient: every UUID from the current policy batch must report
  `Acknowledged`, enrollment must report User Approved, and the guest's XML profile inventory must
  contain the exact top-level identifiers before they are persisted.
- The production provisioning call site is enabled unconditionally in recipe v8. Its remaining
  uncertainty is confined to the P2 live macOS 27 checks below; failures stop publication and retain
  diagnostics rather than falling back to speculative input or optimistic status.

## Implementation checkpoint — production Mode A activation

- Recipe v8 runs three ordered writable-base boots: (1) declarative account creation plus only nash,
  durable sudo, auto-login, and `NucleicVMAgent`; (2) mandatory MDM enrollment/policy verification;
  (3) the complete toolchain, apps, packages, and optional SIP-off semantic-AX work. No protected
  custom mount or heavyweight provisioning occurs before policy exists.
- The Mode A boot attaches only the `nucleic-provision` automount (`recreateHostPath: false`), so it
  can stage enrollment artifacts without touching the protected custom-mount path before MDM policy.
- The listener bind address is discovered from the running guest's default route. The response must
  be exactly one ordinary, non-loopback IPv4 address; whitespace-separated values, shell fragments,
  unspecified, loopback, multicast, malformed, and IPv6 values fail closed.
- The pass uses the direct `MacVMInstance` to enroll a clean base or update an already-enrolled base,
  persists only verified state, and then shuts the writable base down cleanly.
- Before queuing policy, the host derives the designated requirement from the exact staged agent and
  rewrites both PPPC service entries. Release Developer ID and ad-hoc development builds therefore
  authorize the binary actually installed; packaging now fails if the mandatory agent cannot build.
- Base publication no longer invokes the interactive Network Volumes Allow-click fallback. Its final
  custom-mount touch is validation-only: if the MDM PPPC payload is acknowledged but non-functional,
  the prompt remains unanswered, the probe fails boundedly, and the recipe stamp is withheld.
- The recipe cannot be stamped until MDM reports User Approved, every built-in policy command is
  acknowledged, the guest inventory contains both exact profile identifiers, metadata records the
  account/agent/toolchain/MDM invariants, and the production-shaped workspace/agent probe passes.

## Implementation checkpoint — first live provisioning retry

- The first live retry exposed an unexplained `Shutdown NOW` immediately after the visible bootstrap.
  That message is the intended phase-boundary shutdown; the actual failure occurred earlier and was
  hidden because the guest log lived only in a temporary staging directory.
- Minimal-agent launch readiness now uses the final `launchctl print` state. A concurrent automatic
  `/Library/LaunchAgents` load can make an explicit `launchctl bootstrap` return nonzero even though
  the service is healthy; that benign race no longer rejects the base.
- The new preflight had also promoted `sysadminctl -autologin set` from the old provisioner's
  best-effort refresh into a fatal command. Declarative macOS 27 first boot already requests
  auto-login, and `sysadminctl` may return nonzero when reapplying existing state. It is best-effort
  again; the following boot's bounded agent probe remains the authoritative readiness gate.
- The captured live error showed the next synchronous blocker: the packaged app could not derive the
  staged agent's designated requirement by spawning and scraping `/usr/bin/codesign`, so Mode A
  aborted before its VM boot. Requirement extraction now uses Security.framework directly
  (`SecStaticCodeCreateWithPath` → `SecCodeCopyDesignatedRequirement` →
  `SecRequirementCopyString`), eliminating the subprocess and stderr-format dependency.
- Both minimal and full passes label their shutdown outcome, include a bounded guest-log tail in the
  surfaced error, and copy `STATUS` plus `provision.log` with private permissions into
  `Diagnostics/Provisioning` before deleting the staging directory. No password or staged binary is
  retained.
- A second macOS 27 live run is still required to establish the next release-gate result. The focused
  macOS Swift test invocation was requested but not approved; materialized bootstrap scripts pass
  `bash -n` in the Linux build environment.

## Verification notes

- The two existing policy files and generated minimal-agent LaunchAgent parse as plists.
- `scripts/provision-macos-guest.sh`, `scripts/build-macos-base.sh`, `scripts/package-app.sh`, and the
  materialized minimal-agent bootstrap pass `bash -n`.
- Focused unit coverage now pins the three-pass boundary, PPPC requirement rewriting, gateway parser,
  UAMDM classifier, persisted-status/recipe gate, clone admission, and production-shaped mount probe.
- The Swift suites still require an approved macOS toolchain run. The MDM protocol's synthetic TLS
  drain does not substitute for the P2 real macOS guest/`mdmclient` release gate.
