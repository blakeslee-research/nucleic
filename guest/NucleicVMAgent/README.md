# HydrangeaVMAgent

The **native in-guest automation agent** for Nucleic's macOS VMs — design and rationale in
[docs/MACOS_VM_NATIVE_AGENT.md](../../docs/MACOS_VM_NATIVE_AGENT.md). It runs inside the guest as a
LaunchAgent in the auto-login Aqua session, listens on **vsock port 2035**, and executes NDJSON ops
with Apple's frameworks directly:

- **AXUIElement** — semantic observe + control (`ax_dump`, `ax_action`, `ax_set_value`, `ax_focus`,
  `ax_element_at`). Framebuffer-independent by-identity control: drive the UI without pixels, and keep
  working even when screenshots are blank or unavailable.
- **ScreenCaptureKit** — in-process `screenshot`.
- **CGEvent** — raw `click`/`move`/`drag`/`type`/`key`/`scroll` (a real wheel event).

A **separate SwiftPM package** from the main Nucleic one: the host app's floor is macOS 26, but this
binary runs INSIDE the guest (supported guest is macOS 27). The package keeps a low platform floor so
the same binary builds against older SDKs; SwiftPM has no per-target platform floors.

## Build & install

```sh
# On the host (needs Swift; sign stably or TCC grants break on rebuild):
NUCLEIC_VMAGENT_SIGN_IDENTITY="Developer ID Application: …" ../../scripts/build-vm-agent.sh
# → dist/HydrangeaVMAgent.app + dist/xyz.blakeslee.hydrangea.vmagent.plist

# Stage dist/* next to scripts/provision-macos-guest.sh inside the guest and run the provisioner —
# Phase 7d installs the app, the LaunchAgent, and the three TCC grants (Accessibility, PostEvent,
# ScreenCapture). On the supported macOS 27 build these grants are written automatically.
```

The host side (`MacVMAgentClient` in `Sources/NucleicCore/MacVM/`) probes the agent with a vsock
`ping` per VM boot and transparently falls back to the SSH + cliclick path when it's absent — the
agent is strictly additive. Wire constants are mirrored between `VMAgentCore.AgentWire` (here) and
`MacVMAgentWire` (host); keep them in lockstep.

Agent log inside the guest: `/tmp/hydrangea-vmagent.log`.

## Endpoint Security (wire v4)

`HydrangeaVMAgentES` is the guest's Endpoint Security client for the C3 trace (platform plan C4): a
root LaunchDaemon in its own signed bundle, nested at `HydrangeaVMAgent.app/Contents/Helpers/`, that
records the agent's own process and file-write activity and vends it over the XPC Mach service
`xyz.blakeslee.hydrangea.vmagent.es.xpc`. The agent serves it to the host as `es-events` and reports
its state in `ping`'s `es` object. Design, limits and signing:
[docs/MACOS_VM_NATIVE_AGENT.md §15](../../docs/MACOS_VM_NATIVE_AGENT.md).

```sh
# Embed it (needs the ES provisioning profile and a real identity):
NUCLEIC_VMAGENT_SIGN_IDENTITY="Developer ID Application: …" \
NUCLEIC_VMAGENT_ES_PROFILE=/path/to/HydrangeaVMAgentES.provisionprofile \
  ../../scripts/build-vm-agent.sh
```

Daemon log inside the guest: `/var/log/hydrangea-vmagent-es.log`.
