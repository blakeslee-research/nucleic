import Foundation
import HydrangeaRuntime

/// App environment policy over the portable SDK launcher. Login-shell discovery remains a host
/// concern; explicit environment removals are applied by the SDK after this underlay.
public actor ProcessHost {
    private let core: AgentProcessHost

    public init() {
        core = Self.makeCore()
    }

    public init(core: AgentProcessHost) { self.core = core }

    static func makeCore() -> AgentProcessHost {
        AgentProcessHost { LoginShellPATH.augment(LoginShellEnv.inject(into: $0)) }
    }

    public func launch(_ spec: ProcessSpec) async throws -> any ProcessHandle {
        try await core.launch(spec)
    }
}

extension NucleicRuntimeHost: BackendHostFactory {
    public func makeProcessHost() -> AgentProcessHost { ProcessHost.makeCore() }
}

#if os(macOS) || os(Linux) || os(Windows)
extension ChildProcess {
    /// The Windows broker's synchronous construction keeps the same app environment policy.
    convenience init(spec: ProcessSpec) throws {
        try self.init(spec: spec, environment: { LoginShellPATH.augment(LoginShellEnv.inject(into: $0)) })
    }
}
#endif
