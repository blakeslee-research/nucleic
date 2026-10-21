import Foundation
import HydrangeaProtocol

// The values engines report. Each is the SDK home of an app type with the same shape; the app type
// becomes a typealias when its engine moves (C1 plan §1.1 name rule, §1.10).

/// A point-in-time CPU/memory reading for a running workspace (the app's `ContainerResourceSample`
/// and `MacVMResourceSample`). Memory `total` is the configured ceiling the OOM killer enforces, so
/// `used / total` is how close the workspace is to an OOM kill.
public struct WorkspaceUsageSample: Sendable, Equatable {
    /// Aggregate CPU utilization over the sample window, clamped to 0…100.
    public let cpuPercent: Double
    public let memoryUsedBytes: UInt64
    public let memoryTotalBytes: UInt64
    /// Cumulative block-I/O bytes; `nil` when the engine does not expose the counter.
    public let ioBytes: UInt64?

    public init(
        cpuPercent: Double, memoryUsedBytes: UInt64, memoryTotalBytes: UInt64, ioBytes: UInt64? = nil
    ) {
        self.cpuPercent = min(100, max(0, cpuPercent))
        self.memoryUsedBytes = memoryUsedBytes
        self.memoryTotalBytes = memoryTotalBytes
        self.ioBytes = ioBytes
    }

    /// Memory utilization 0…100; zero when the total is unknown.
    public var memoryPercent: Double {
        memoryTotalBytes == 0 ? 0 : min(100, Double(memoryUsedBytes) / Double(memoryTotalBytes) * 100)
    }

    /// The memory-only reading an abnormal-exit diagnosis carries.
    public var resourceSample: WorkspaceResourceSample {
        WorkspaceResourceSample(memoryUsedBytes: memoryUsedBytes, memoryTotalBytes: memoryTotalBytes)
    }
}

/// Progress of acquiring an engine's on-disk artifacts (the app's `ContainerDownloadProgress`);
/// `nil` from the engine once everything is cached.
public struct WorkspaceDownloadProgress: Sendable, Equatable {
    public enum Phase: String, Sendable, Equatable {
        case kernel
        case initfs
        case image
        case unpack
    }

    public let phase: Phase
    public let receivedBytes: Int64
    /// 0 when unknown (an indeterminate bar).
    public let totalBytes: Int64

    public init(phase: Phase, receivedBytes: Int64 = 0, totalBytes: Int64 = 0) {
        self.phase = phase
        self.receivedBytes = max(0, receivedBytes)
        self.totalBytes = max(0, totalBytes)
    }

    /// 0…1 when the total is known, else `nil`.
    public var fraction: Double? {
        totalBytes > 0 ? min(1, max(0, Double(receivedBytes) / Double(totalBytes))) : nil
    }
}

/// Whether the registry serves a newer default image than the cached one (the app's
/// `ImageUpdateStatus`). `.idle` and `.checking` are UI states an engine never returns.
public enum WorkspaceImageUpdateStatus: Sendable, Equatable {
    case idle
    case checking
    case upToDate
    case updateAvailable
    case notInstalled
    /// The check could not complete; never treated as up to date.
    case unknown(String)
}

/// End-to-end health of a container's control plane, probed from inside the guest the way an agent
/// reaches it (the app's `ContainerEngine.ControlPlaneProbe`).
public enum WorkspaceControlPlaneProbe: Sendable, Equatable {
    /// Bytes came back: bridge, relay and the host endpoint all work.
    case responsive
    /// The in-guest bridge refused the connection.
    case bridgeUnreachable(String)
    /// Connected, but nothing came back before the deadline (the black-hole wedge).
    case unresponsive
    /// The probe itself could not run; no verdict.
    case probeFailed(String)
}

/// Resolving a public hostname from inside a container (the app's `SandboxDNSProbe`). Separates a
/// real lookup failure from a probe that could not run.
public enum WorkspaceDNSProbe: Sendable, Equatable {
    case responsive
    case lookupFailed(String)
    case probeFailed(String)
}

/// What an engine returns when a workspace is up.
public struct WorkspaceStarted: Sendable, Equatable {
    /// The name the engine runs it under.
    public let name: String
    /// The address at which the guest reaches the host; `nil` when the engine has none.
    public let hostGateway: String?
    /// The engine's generation for this instance; a restart bumps it.
    public let generation: UInt64

    public init(name: String, hostGateway: String?, generation: UInt64) {
        self.name = name
        self.hostGateway = hostGateway
        self.generation = generation
    }
}

/// What disk GC must keep: exact names, plus any name carrying one of the prefixes (a live session's
/// scratch boxes, whose exact names are not knowable from persisted state after a restart). Engines
/// also keep anything running or mid-start, whatever the set says.
public struct WorkspaceKeepSet: Sendable, Equatable {
    public var names: Set<String>
    public var prefixes: Set<String>

    public init(names: Set<String> = [], prefixes: Set<String> = []) {
        self.names = names
        self.prefixes = prefixes
    }

    public func keeps(_ name: String) -> Bool {
        names.contains(name) || prefixes.contains(where: name.hasPrefix)
    }
}

/// When the guest reaches the host's control endpoint, and how (C1 plan §5.2).
public enum WorkspaceControlChannelOrder: Sendable, Equatable {
    /// The engine relays a host socket into the guest after start (VZ vsock, cloud-hypervisor
    /// hybrid vsock, the Hyper-V utility VM through the broker).
    case relayAfterStart
    /// The guest reads the endpoint from its env at create, so the host binds first (wslc).
    case bindBeforeStart
}

/// Engine-side observation for the trace (C3 E1). Nonisolated, non-blocking and bounded; drops are
/// counted and reported as `.loss`. ``WorkspaceTraceSink`` is the SDK's implementation, over a
/// ``WorkspaceTraceIngestPort``; an engine reports through a ``WorkspaceEngineObserver``.
public protocol WorkspaceObservationSink: Sendable {
    func observe(_ observation: HydrangeaTraceObservation)
}

/// A long-running exec inside a VM: the process outlives the call and is reaped by the host.
public struct VMLongRunning: Sendable, Equatable {
    /// The guest log file the process's output is redirected to.
    public let logPath: String

    public init(logPath: String) {
        self.logPath = logPath
    }
}

/// One registered VM, for the inventory and the change stream.
public struct VMEntry: Sendable, Equatable {
    public enum State: String, Sendable, Equatable {
        case booting, running, suspended, stopped
    }

    public let name: String
    public let guestOS: WorkspaceGuestOS
    public let state: State
    /// The session holding it, when the engine knows.
    public let owner: SessionID?
    /// The guest's NAT address, for display; `nil` when unknown (a vsock control plane leaves a
    /// fully ready guest without one).
    public let ipAddress: String?
    /// Suspended: paused in RAM or saved to disk.
    public let paused: Bool
    /// A resume is in flight and the guest is not live yet.
    public let resuming: Bool
    /// Saved to disk, its memory and admission slot released (``paused`` is true as well).
    public let suspendedToDisk: Bool
    /// Started, but the in-guest agent has not answered yet.
    public let booting: Bool

    public init(name: String, guestOS: WorkspaceGuestOS, state: State, owner: SessionID? = nil) {
        self.name = name
        self.guestOS = guestOS
        self.state = state
        self.owner = owner
        self.ipAddress = nil
        self.paused = state == .suspended
        self.resuming = false
        self.suspendedToDisk = false
        self.booting = state == .booting
    }

    /// An entry from a VM engine's registry flags (the Darwin engine's readout, C1 D6): booting
    /// while the agent has not answered or a resume is in flight, suspended while paused or saved
    /// to disk, else running.
    public init(
        name: String, ipAddress: String?, os: WorkspaceGuestOS = .macOS, paused: Bool = false,
        resuming: Bool = false, suspendedToDisk: Bool = false, booting: Bool = false,
        owner: SessionID? = nil
    ) {
        self.name = name
        self.guestOS = os
        self.state = booting || resuming ? .booting : paused ? .suspended : .running
        self.owner = owner
        self.ipAddress = ipAddress
        self.paused = paused
        self.resuming = resuming
        self.suspendedToDisk = suspendedToDisk
        self.booting = booting
    }

    /// ``guestOS`` under the Darwin engine's readout name.
    public var os: WorkspaceGuestOS { guestOS }
}

/// Whether an OS's base is ready to clone.
public enum VMBaseStatus: Sendable, Equatable {
    case ready
    case missing
    case building(progress: Double?)
    case stale(String)
    case unavailable(String)
}

/// A VM engine's computer-use surface (capture, input, cursor). The AppKit implementation stays in
/// the app; D4 gives this protocol its members.
public protocol VMWorkspaceSurface: Sendable {}
