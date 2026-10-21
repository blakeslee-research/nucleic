import Foundation
import HydrangeaProtocol

// What an engine knows about a workspace that the trace wants (C1 plan §6 E1, C3 plan §3.7). The
// engines speak this vocabulary through ``WorkspaceEngineObserver``; ``WorkspaceObservationMapper``
// turns it into `HydrangeaTraceObservation`, which ``WorkspaceTraceSink`` hands to the node's ingest.
// Foundation-only and in-process: nothing here is persisted or put on the wire.

/// An attributed exec the engine started in a container.
public struct WorkspaceObservedExec: Sendable, Equatable {
    public let container: String
    /// The engine's generation of the container instance; `nil` for an engine with none.
    public let generation: UInt64?
    public let execID: String
    /// Who the exec is for (``WorkspaceExec/attribution``). The node files the event under this
    /// session and places it on the session's step clock by `atMs`; the engine never names a step.
    public let sessionID: SessionID
    public let argv: [String]
    /// The guest pid of the started process (``ProcessHandle/processID``); `nil` when unknown.
    public let pid: Int32?
    /// The backend CLI's own exec (the exec carries a spawn attempt), as opposed to a tool's.
    public let agentRuntime: Bool
    /// The guest's kernel gate reports this exec itself, so the engine's copy would be a second
    /// event for the same process.
    public let kernelReports: Bool
    public let atMs: UInt64

    public init(
        container: String, generation: UInt64?, execID: String, sessionID: SessionID,
        argv: [String], pid: Int32?, agentRuntime: Bool = false, kernelReports: Bool = false,
        atMs: UInt64
    ) {
        self.container = container
        self.generation = generation
        self.execID = execID
        self.sessionID = sessionID
        self.argv = argv
        self.pid = pid
        self.agentRuntime = agentRuntime
        self.kernelReports = kernelReports
        self.atMs = atMs
    }
}

/// A file write the engine saw by its own means (an engine whose guest has no kernel gate).
public struct WorkspaceObservedWrite: Sendable, Equatable {
    /// The operations the trace's file-write body names, in the gate's numbering.
    public enum Operation: Sendable, Equatable, CaseIterable {
        case openForWrite, truncate, create, unlink, rmdir, symlink, link, rename

        /// The kernel record's `aux` for this operation (the gate's operation numbering).
        public var aux: UInt32 {
            switch self {
            case .openForWrite: 1
            case .truncate: 2
            case .create: 3
            case .unlink: 4
            case .rmdir: 5
            case .symlink: 6
            case .link: 7
            case .rename: 8
            }
        }
    }

    public let container: String
    public let generation: UInt64?
    public let sessionID: SessionID
    public let path: String
    public let operation: Operation
    public let pid: Int32?
    public let command: String
    public let atMs: UInt64

    public init(
        container: String, generation: UInt64?, sessionID: SessionID, path: String,
        operation: Operation, pid: Int32? = nil, command: String = "", atMs: UInt64
    ) {
        self.container = container
        self.generation = generation
        self.sessionID = sessionID
        self.path = path
        self.operation = operation
        self.pid = pid
        self.command = command
        self.atMs = atMs
    }
}

/// An outbound connection the engine saw by its own means.
public struct WorkspaceObservedConnect: Sendable, Equatable {
    public enum Family: Sendable, Equatable { case tcp4, tcp6, unix }

    public let container: String
    public let generation: UInt64?
    public let sessionID: SessionID
    public let family: Family
    /// The address (or the socket path for `unix`).
    public let address: String
    public let port: UInt16?
    public let pid: Int32?
    public let command: String
    public let atMs: UInt64

    public init(
        container: String, generation: UInt64?, sessionID: SessionID, family: Family,
        address: String, port: UInt16? = nil, pid: Int32? = nil, command: String = "",
        atMs: UInt64
    ) {
        self.container = container
        self.generation = generation
        self.sessionID = sessionID
        self.family = family
        self.address = address
        self.port = port
        self.pid = pid
        self.command = command
        self.atMs = atMs
    }

    /// The kernel record's formatted address (`tcp4 1.2.3.4:443`, `tcp6 [::1]:443`, `unix /path`).
    var formatted: String {
        switch family {
        case .tcp4: "tcp4 \(address)" + (port.map { ":\($0)" } ?? "")
        case .tcp6: "tcp6 [\(address)]" + (port.map { ":\($0)" } ?? "")
        case .unix: address.isEmpty ? "unix" : "unix \(address)"
        }
    }
}

/// One engine observation.
public enum WorkspaceEngineObservation: Sendable, Equatable {
    /// An attributed exec started. Maintenance execs (no attribution) are never reported.
    case execStarted(WorkspaceObservedExec)
    /// The container's instance stopped: nothing in it is observed any more, for every session
    /// that ran an exec there.
    case containerStopped(container: String, generation: UInt64?, atMs: UInt64)
    case fileWrite(WorkspaceObservedWrite)
    case networkConnect(WorkspaceObservedConnect)
    /// The engine's own observation source dropped `count` observations. An empty `sessionIDs`
    /// means every session.
    case loss(sessionIDs: [SessionID], count: UInt64, atMs: UInt64)
}
