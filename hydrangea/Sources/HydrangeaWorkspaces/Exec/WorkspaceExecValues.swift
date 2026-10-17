import Foundation

// Moved verbatim from HydrangeaRuntime/Host/WorkspaceExec.swift (C1 W1); HydrangeaRuntime re-exports
// them, so the workspace-exec port and its adapters name them unchanged.

/// The user a process runs as inside a workspace. `nil` on `launch` means the workspace default.
public struct WorkspaceUser: Sendable, Equatable {
    public let uid: Int
    public let gid: Int
    public init(uid: Int, gid: Int) {
        self.uid = uid
        self.gid = gid
    }
}

/// One resource reading inside a workspace, for an abnormal-exit post-mortem.
public struct WorkspaceResourceSample: Sendable, Equatable {
    public let memoryUsedBytes: UInt64
    public let memoryTotalBytes: UInt64
    public init(memoryUsedBytes: UInt64, memoryTotalBytes: UInt64) {
        self.memoryUsedBytes = memoryUsedBytes
        self.memoryTotalBytes = memoryTotalBytes
    }
}

/// What the host could find out about a workspace after an agent died abnormally (SIGKILL): the
/// input a backend turns into a user-facing message.
public struct WorkspaceExitDiagnosis: Sendable, Equatable {
    /// Whether the workspace was still up when probed.
    public let running: Bool
    /// Still registered, but did not answer a probe even after a retry.
    public let probeUnanswered: Bool
    /// Kernel OOM-kill count, when the workspace exposes one.
    public let oomKills: Int?
    public let sample: WorkspaceResourceSample?

    public init(
        running: Bool, probeUnanswered: Bool = false, oomKills: Int?,
        sample: WorkspaceResourceSample?
    ) {
        self.running = running
        self.probeUnanswered = probeUnanswered
        self.oomKills = oomKills
        self.sample = sample
    }
}

/// A live run registered against a workspace, so losing the workspace settles the run.
public struct WorkspaceRunAttachment: Sendable, Hashable {
    public let id: String
    /// The `WorkspaceLease` the run is attached through (C1 D5), so attach and release correlate
    /// (C5 carries it across hosts); `nil` from a port that keeps no leases.
    public let leaseID: UUID?
    public init(id: String, leaseID: UUID? = nil) {
        self.id = id
        self.leaseID = leaseID
    }
}
