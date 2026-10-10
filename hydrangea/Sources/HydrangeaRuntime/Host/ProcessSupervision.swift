import Foundation
import HydrangeaProtocol

// MARK: - Process supervision (HYDRANGEA_RUNTIME_PORT §3.5)

/// One suspected hang.
public struct ProcessStallReport: Sendable, Equatable {
    public let stallID: String
    /// Command summary for the alert.
    public let label: String
    /// How long the process had produced no output.
    public let idleNanos: UInt64

    public init(stallID: String, label: String, idleNanos: UInt64) {
        self.stallID = stallID
        self.label = label
        self.idleNanos = idleNanos
    }
}

/// A supervision registration, passed back to `end`.
public struct SupervisionToken: Sendable, Hashable {
    public let id: String
    public init(id: String) { self.id = id }
}

/// Hang detection and signal escalation the host owns.
public protocol HydrangeaProcessSupervisionPort: Sendable {
    /// Watch `handle`; `onStall` fires once per suspected hang until `end`.
    func supervise(
        _ handle: any ProcessHandle, session: SessionID, label: String, config: ProcessStallConfig,
        onStall: @escaping @Sendable (ProcessStallReport) async -> Void
    ) async -> SupervisionToken
    /// Stop watching; no report fires after this returns.
    func end(_ token: SupervisionToken) async
    /// SIGTERM (the whole process tree when `tree`), then SIGKILL after `graceNanos`.
    func terminate(_ handle: any ProcessHandle, tree: Bool, graceNanos: UInt64) async
    /// SIGINT first, then escalate after `graceNanos`.
    func interruptThenKill(_ handle: any ProcessHandle, graceNanos: UInt64) async
}
