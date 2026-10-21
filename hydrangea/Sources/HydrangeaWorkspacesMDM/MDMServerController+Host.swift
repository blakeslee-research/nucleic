import Foundation
import HydrangeaWorkspaces

// The pipeline's entry points through a ``WorkspaceHost`` (C1 M3 routing): the branding comes from
// the host's ``WorkspaceHost/macOSBaseImageBranding`` instead of being passed by the caller, so a
// host that builds no macOS base (no branding) is refused rather than written with someone else's
// strings. The branding-taking forms remain; these only resolve it.
extension MDMServerController {
    public enum HostRoutingError: Error, Equatable, CustomStringConvertible {
        /// The host supplies no ``MacOSBaseImageBranding``: it builds no macOS base.
        case noBaseImageBranding

        public var description: String {
            switch self {
            case .noBaseImageBranding:
                return "this workspace host builds no macOS base image (it supplies no branding)"
            }
        }
    }

    /// ``makeFresh(branding:config:now:)`` with `host`'s branding.
    public static func makeFresh(
        for host: some WorkspaceHost, config: MDMConfiguration? = nil, now: Date = Date()
    ) throws -> MDMServerController {
        try makeFresh(branding: branding(of: host), config: config, now: now)
    }

    /// ``loadPersistedState(from:branding:queue:)`` with `host`'s branding. The persisted
    /// configuration still wins over it, as there.
    public static func loadPersistedState(
        from url: URL, for host: some WorkspaceHost, queue: MDMCommandQueue = MDMCommandQueue()
    ) throws -> MDMServerController {
        try loadPersistedState(from: url, branding: branding(of: host), queue: queue)
    }

    private static func branding(of host: some WorkspaceHost) throws -> MacOSBaseImageBranding {
        guard let branding = host.macOSBaseImageBranding else {
            throw HostRoutingError.noBaseImageBranding
        }
        return branding
    }
}
