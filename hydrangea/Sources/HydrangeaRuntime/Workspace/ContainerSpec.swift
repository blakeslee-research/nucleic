// `ContainerSpec`, `ProcessHandle`, `StdinMode` and the workspace values the exec port names moved
// down into HydrangeaWorkspaces (hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md §1.1, slice W1).
// Re-exported here so every importer of HydrangeaRuntime, and every file of this module, sees them
// unchanged.
//
// The guest-side half of the container control plane (where the relayed control and proxy sockets
// appear in the guest, and the loopback ports the in-guest bridge exposes for them) used to be four
// statics on `ContainerSpec` here. They are the embedding product's image ABI, so since slice D5
// they exist only as the host's `WorkspaceGuestContract` (C1 plan §1.8).
@_exported import HydrangeaWorkspaces
