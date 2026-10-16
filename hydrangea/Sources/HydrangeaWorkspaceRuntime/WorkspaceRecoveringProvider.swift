import Foundation
import HydrangeaRuntime
import HydrangeaWorkspaces

/// A provider that can probe and repair its workspaces (A2 P9 prerequisites): the adapter forwards
/// ``WorkspaceExecAdapter/probeControlPlane(_:)`` and ``WorkspaceExecAdapter/requestRecovery(_:_:)``
/// to it by workspace identity, so a run reaches the host's recovery policy without holding the
/// host's workspace service. Both answer after the run's lease was released.
public protocol WorkspaceRecoveringProvider: WorkspaceExecProvider {
    /// End-to-end probe of the workspace's control channel. Pure lookup; nil = no verdict.
    func probeControlPlane(of workspace: WorkspaceID) async -> WorkspaceControlPlaneProbe?
    /// Repair the workspace, under the provider's own drain and re-probe policy.
    func requestRecovery(of workspace: WorkspaceID, _ recovery: WorkspaceRecovery) async
}
