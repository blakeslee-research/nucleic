import Foundation

// The composed SDK runtime host (hydrangea/docs/HYDRANGEA_RUNTIME_PORT.md §3, platform plan A1).
// `AppStore` builds one at init from the services it was handed, the same instances the backend
// factory passes to each backend, and holds it as `runtimeHost`. Headless hosts (`nucleicd`) get it
// through `NucleicHeadless.makeStore`, which constructs this store. Nothing hands it to the backends
// yet; A2 swaps them over one concern at a time.
extension AppStore {
    /// The host composed over this store's services.
    ///
    /// - Parameter approvalServers: the registry the host's tool endpoint leases servers from. The
    ///   store has no registry of its own (the app and the headless entry point each build the one
    ///   their backend factory shares), so this defaults to a fresh one; it binds nothing until a
    ///   lease asks. A2 passes the factory's shared registry here, so that backends and the host
    ///   share one server per control container.
    static func makeRuntimeHost(
        containerManager: ContainerManager?,
        claudeCredentialBroker: ClaudeCredentialBroker?,
        codexSubscriptionPlanProvider: @escaping @Sendable () -> String?,
        conflictCoordinator: ConflictCoordinator?,
        approvalServers: ApprovalServerRegistry = ApprovalServerRegistry()
    ) -> NucleicRuntimeHost {
        NucleicRuntimeHost(
            approvalServers: approvalServers,
            containerManager: containerManager,
            credentials: NucleicCredentialPort(
                sources: .init(
                    claude: claudeCredentialBroker, codexPlan: codexSubscriptionPlanProvider)),
            conflictCoordinator: conflictCoordinator)
    }
}
