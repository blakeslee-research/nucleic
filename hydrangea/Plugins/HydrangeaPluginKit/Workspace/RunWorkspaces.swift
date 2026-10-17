import Foundation
import HydrangeaRuntime

/// How a plugin finds the workspace port a run launches through (A2 P9 prerequisites): the host's
/// `workspaces` when the plugin was handed a host, else the port the plugin's embedder supplies for
/// hostless construction (tests, spikes). The fallback is built only when there is no host.
public enum RunWorkspaces {
    public static func resolved(
        host: (any HydrangeaRuntimeHost)?,
        fallback: () -> any HydrangeaWorkspaceExecPort
    ) -> any HydrangeaWorkspaceExecPort {
        if let host { return host.workspaces }
        return fallback()
    }
}

/// An attached run's activity feed, as a plugin's decode loop publishes to it (A2 P6): every
/// milestone goes to the workspace port's `noteRunActivity`, which only records a timestamp, so it
/// is safe on the per-line hot path.
public struct WorkspaceRunActivity: Sendable {
    public let workspaces: any HydrangeaWorkspaceExecPort
    public let attachment: WorkspaceRunAttachment

    public init(workspaces: any HydrangeaWorkspaceExecPort, attachment: WorkspaceRunAttachment) {
        self.workspaces = workspaces
        self.attachment = attachment
    }

    /// Record `kind` at `nanos` (uptime). `expectsActivity` opens (`true`) or closes (`false`) an
    /// expectation of further progress.
    public func publish(
        _ kind: ContainerTurnActivityKind,
        at nanos: UInt64 = DispatchTime.now().uptimeNanoseconds,
        expectsActivity: Bool? = nil
    ) {
        workspaces.noteRunActivity(
            attachment, kind, atUptimeNanos: nanos, expectsActivity: expectsActivity)
    }
}
