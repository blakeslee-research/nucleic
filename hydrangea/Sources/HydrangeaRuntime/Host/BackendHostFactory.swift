import Foundation

/// Supplies process launch, credentials, workspace exec and the approval/tool endpoint to plugins.
/// The endpoint port avoids a Runtime → ToolServer dependency cycle.
public protocol BackendHostFactory: HydrangeaRuntimeHost {
    func makeProcessHost() -> AgentProcessHost
}
