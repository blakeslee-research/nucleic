// HydrangeadCore: the testable core of the `hydrangead` daemon (platform plan D1,
// hydrangea/docs/HYDRANGEA_HYDRANGEAD_D1_PLAN.md). The `hydrangead` executable is a thin argument
// parser over this module, so everything it does runs under `swift test` too.
//
// - `Configuration/`: the JSON configuration file (version 1) and its defaults.
// - `Workspaces/`: the daemon's own `WorkspaceHost` (naming and policy from the configuration, a
//   delegate over its session table, no gate on the shell-only rung) and its host process launcher.
// - `Runtime/`: the `HydrangeaRuntimeHost` a plugin backend reaches: per-session approval brokers,
//   the generic approval policy, credentials (static keys in the rooted secrets directory), process
//   supervision, the workspace adapter and the SDK tool endpoint; the `BackendHostFactory` built on
//   it; the session controller that runs a backend per session and serves its event log.
// - `Plugins/`: the backend registry keyed by `BackendID`, linking the four plugin targets with a
//   per-session constructor each; an id nothing serves is "not installed on this host".
// - `Node/`: the headless node's observation and control delegates, the pending pairing requests,
//   and the durability source.
// - `Check/`: the host ladder and profile `hydrangead --check` prints.
// - `Control/`: the local control socket (API v1 over `HydrangeadControl`, peer-credential auth),
//   and the slice-1 v0 API behind `control.legacyV0`.
//
// Linux first: the ladder probe is `HydrangeaWorkspacesLinux`, and on every other platform the
// daemon reports itself shell-only without probing.
