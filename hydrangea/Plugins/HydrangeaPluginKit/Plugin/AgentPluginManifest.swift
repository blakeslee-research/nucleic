import HydrangeaProtocol

/// What an agent plugin declares to its host's backend registry: a stable name for logs, and the
/// `BackendID`s it serves (hydrangea/docs/HYDRANGEA_PLUGINS_A2_PLAN.md §4).
///
/// Plain data, so a host can register a plugin whose backend constructors still live host-side while
/// the plugin is mid-migration (A2 P9a–d). A host links it with its factory as a `LinkedAgentPlugin`
/// in an `AgentPluginRegistry` (P9e); an id no linked plugin claims answers "not installed" rather
/// than resolving to another backend.
public struct AgentPluginManifest: Sendable, Equatable {
    public let name: String
    public let backends: [BackendID]
    /// The provider sign-in the plugin's backends share, if it has one (A2 P10). A host drives it;
    /// see ``AgentLoginFlow``.
    public let loginFlow: (any AgentLoginFlow)?

    public init(name: String, backends: [BackendID], loginFlow: (any AgentLoginFlow)? = nil) {
        self.name = name
        self.backends = backends
        self.loginFlow = loginFlow
    }

    /// Two manifests are equal when they name the same plugin, ids and login credential kind.
    public static func == (lhs: AgentPluginManifest, rhs: AgentPluginManifest) -> Bool {
        lhs.name == rhs.name && lhs.backends == rhs.backends
            && lhs.loginFlow?.credentialKind == rhs.loginFlow?.credentialKind
    }
}
