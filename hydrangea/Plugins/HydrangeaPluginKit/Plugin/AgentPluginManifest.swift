import HydrangeaProtocol

/// What an agent plugin declares to its host's backend registry: a stable name for logs, and the
/// `BackendID`s it serves (hydrangea/docs/HYDRANGEA_PLUGINS_A2_PLAN.md §4).
///
/// Plain data, so a host can register a plugin whose backend constructors still live host-side while
/// the plugin is mid-migration (A2 P9a–d). The SDK's `AgentPluginRegistry`/`HydrangeaAgentPlugin`
/// (P9e) supersede it; an id no linked plugin claims answers "not installed" rather than resolving to
/// another backend.
public struct AgentPluginManifest: Sendable, Equatable {
    public let name: String
    public let backends: [BackendID]

    public init(name: String, backends: [BackendID]) {
        self.name = name
        self.backends = backends
    }
}
