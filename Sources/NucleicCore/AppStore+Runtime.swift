import Foundation

// The composed SDK runtime host (hydrangea/docs/HYDRANGEA_RUNTIME_PORT.md §3, platform plan A2).
// The app and the headless entry point each build one host over the services their backend factory
// shares, and hand that same instance to both `AppStore` (as `runtimeHost`) and every backend the
// factory constructs. The store therefore reaches the brokers, endpoint and lock system the backends
// reach, not a parallel set.
extension AppStore {
    /// The host composed over a set of services.
    ///
    /// - Parameter approvalServers: the registry the host's tool endpoint leases servers from. Pass
    ///   the registry the backend factory shares, so that backends and the host share one server per
    ///   control container; the default is a fresh registry that binds nothing until a lease asks.
    /// - Parameter macVMManager: the macOS-VM orchestrator the endpoint's VM tools run on. A lease on
    ///   a host built without one advertises no VM tools.
    /// - Parameter codexSubscriptionPlanProvider: defaults to the host Codex login, like the store's
    ///   own default.
    public static func makeRuntimeHost(
        containerManager: ContainerManager?,
        claudeCredentialBroker: ClaudeCredentialBroker?,
        codexSubscriptionPlanProvider: @escaping @Sendable () -> String? = {
            CodexAuthFile.currentSubscriptionPlanType()
        },
        conflictCoordinator: ConflictCoordinator?,
        approvalServers: ApprovalServerRegistry = ApprovalServerRegistry(),
        macVMManager: MacVMManager? = nil
    ) -> NucleicRuntimeHost {
        NucleicRuntimeHost(
            approvalServers: approvalServers,
            containerManager: containerManager,
            credentials: NucleicCredentialPort(
                sources: .init(
                    claude: claudeCredentialBroker, codexPlan: codexSubscriptionPlanProvider)),
            conflictCoordinator: conflictCoordinator, macVMManager: macVMManager)
    }
}
