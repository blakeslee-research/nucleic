// HydrangeaWorkspaces: the portable workspace model (hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md
// §1, platform plan C1).
//
// Where an agent's processes run, independent of the engine that serves them:
//
// - `Model/`: the workspace classes, identities, the host profile and the specs (`WorkspaceSpec`,
//   `VMSpec`); `Container/` holds `ContainerSpec`, moved down from HydrangeaRuntime.
// - `Exec/`: `WorkspaceExec`, an exec with explicit session attribution, and the exec-port values.
// - `Process/`: `ProcessHandle` and `StdinMode`, moved down because engines return them.
// - `Lease/`: local workspace leases, shaped so C5's cross-host lease can wrap them.
// - `Policy/`: `WorkspacePolicy` and the kernel-gate policy, values the host passes and replaces.
// - `Host/`: the three host-supplied values that replace product literals: `WorkspaceNaming`,
//   `WorkspaceArtifacts` and `WorkspaceGuestContract`.
// - `Engine/`: the engine protocols that generalize the app's `SandboxEngine`, and their readouts.
//
// Foundation and HydrangeaProtocol only: no platform framework, no NIO, and no product vocabulary
// (tools/hydrangea-purity applies the brand stem to every HydrangeaWorkspace* directory).
// HydrangeaRuntime depends on this module and re-exports it.
import Foundation
