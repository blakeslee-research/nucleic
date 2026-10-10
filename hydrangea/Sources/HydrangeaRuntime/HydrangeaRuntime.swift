// HydrangeaRuntime: the agent-runtime port (hydrangea/docs/HYDRANGEA_RUNTIME_PORT.md, platform
// plan A1).
//
// The vocabulary a coding-agent backend and the host that runs it share, independent of any one
// embedding product:
//
// - `Backend/`: the `AgentBackend` protocol, its capabilities, approval policy and errors.
// - `Specs/`: `RunSpec` / `ResumeSpec`, and `RunExtensions`, the typed bag a host uses to carry
//   its own per-run values through a spec without the runtime naming their types.
// - `Process/`: `ProcessSpec`, `ProcessHandle` and the stall-detection thresholds.
// - `Workspace/`: `ContainerSpec`, the request to run an agent inside a container.
// - `Host/`: `HydrangeaRuntimeHost`, the port a backend reaches its host through (approvals and
//   policy, credentials, workspace exec, the tool endpoint, process supervision, the edit gate).
//
// The wire vocabulary a backend emits (`AgentEvent`, the approval DTOs, the identifiers) stays in
// `HydrangeaProtocol`, the leaf this module depends on. This module depends on nothing else: no
// mesh, no node, no NIO and no Apple framework, so an app, a headless daemon and a test can each
// host a runtime.
