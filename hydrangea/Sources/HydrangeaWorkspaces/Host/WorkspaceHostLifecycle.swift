import Foundation
import HydrangeaProtocol

// The host-wide lifecycle calls an embedder makes on its workspaces (C1 plan §2.4, slice D6): disk
// reconcile, per-owner teardown, storage relocation, reclamation, the launch prefetch, the mesh
// environment profile, the inventory and background-wait pins. They are ``WorkspaceHost``
// requirements with do-nothing defaults, so a host that only configures managers (and every host
// written before them) still conforms; a host that owns its managers drives them here.

/// Which of a host's workspace families a lifecycle call covers. Each call names its families, so
/// an embedder that touches only containers at one site (or containers first, then VMs) keeps that
/// exact order.
public struct WorkspaceFamilies: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    /// Session and scratch containers.
    public static let containers = WorkspaceFamilies(rawValue: 1 << 0)
    /// macOS and Linux VM guests.
    public static let vms = WorkspaceFamilies(rawValue: 1 << 1)
    /// Both.
    public static let all: WorkspaceFamilies = [.containers, .vms]
}

/// The owners whose workspaces a disk reconcile keeps, per family. A `nil` family is not
/// reconciled at all (which differs from an empty list: that keeps nothing).
public struct WorkspaceOwnerKeep: Sendable, Hashable {
    public var containers: [SessionID]?
    public var vms: [SessionID]?

    public init(containers: [SessionID]? = nil, vms: [SessionID]? = nil) {
        self.containers = containers
        self.vms = vms
    }
}

/// What survived a per-owner teardown: the name of each workspace that could not be removed, per
/// family (`nil`: removed, absent, or not torn down).
public struct WorkspaceTeardownResidue: Sendable, Hashable {
    public var container: String?
    public var vm: String?

    public init(container: String? = nil, vm: String? = nil) {
        self.container = container
        self.vm = vm
    }

    /// Nothing survived.
    public var isEmpty: Bool { container == nil && vm == nil }
}

/// What a host runs now, per family.
public struct WorkspaceInventory: Sendable, Equatable {
    /// Every materialized container, running or stopped.
    public var containers: [WorkspaceInventoryEntry]
    /// Every live VM guest (booting, running, paused or resuming).
    public var vms: [VMEntry]

    public init(containers: [WorkspaceInventoryEntry] = [], vms: [VMEntry] = []) {
        self.containers = containers
        self.vms = vms
    }
}

/// What the embedder knows that the host's environment profile needs: which VM classes it offers
/// its agents, whether containers count, and the machine's facts.
public struct WorkspaceEnvironmentInputs: Sendable, Hashable {
    /// The host offers macOS guests to its own agents.
    public var servesMacVMs: Bool
    /// The host offers Linux guests to its own agents.
    public var servesLinuxVMs: Bool
    /// Agent containers are on, so the running-container count is published.
    public var countsContainers: Bool
    /// The architecture guests run at natively ("arm64", "x86_64").
    public var nativeArch: String
    /// The host's memory pressure now.
    public var memory: HostPressure.Level?
    /// The host's active cores.
    public var cpuCores: Int

    public init(
        servesMacVMs: Bool, servesLinuxVMs: Bool, countsContainers: Bool, nativeArch: String,
        memory: HostPressure.Level?, cpuCores: Int
    ) {
        self.servesMacVMs = servesMacVMs
        self.servesLinuxVMs = servesLinuxVMs
        self.countsContainers = countsContainers
        self.nativeArch = nativeArch
        self.memory = memory
        self.cpuCores = cpuCores
    }
}

extension WorkspaceHost {
    public func reconcile(keep: WorkspaceOwnerKeep) async {}

    public func teardown(owner: SessionID, in families: WorkspaceFamilies, waitForActive: Bool)
        async -> WorkspaceTeardownResidue
    {
        WorkspaceTeardownResidue()
    }

    public func stopAllForRelocation(_ families: WorkspaceFamilies) async {}

    public func reclaim(
        _ families: WorkspaceFamilies, keep: [SessionID], scratchRetention: TimeInterval?
    ) async {}

    public func prefetch() async {}

    public func inventory(_ families: WorkspaceFamilies) async -> WorkspaceInventory {
        WorkspaceInventory()
    }

    /// Default: the running containers from ``inventory(_:)`` (when they count) and the host's
    /// pressure; no VM class, because the default host admits no guests.
    public func environmentProfile(inputs: WorkspaceEnvironmentInputs) async -> EnvironmentProfile {
        var classes: [EnvironmentClassCapacity] = []
        if inputs.countsContainers {
            let running = await inventory(.containers).containers.filter(\.running).count
            classes.append(EnvironmentClassCapacity(
                environmentClass: .linuxContainer, nativeArches: [inputs.nativeArch], capacity: nil,
                inUse: running))
        }
        return EnvironmentProfile(
            classes: classes,
            hostPressure: HostPressure(cpuCores: inputs.cpuCores, memory: inputs.memory))
    }

    /// Default: a pin that holds nothing (the host has no idle timers to suspend).
    public func pin(_ owner: SessionID, ownerGeneration: UInt64?) async -> WorkspacePinLease {
        WorkspacePinLease(owner: owner, ownerGeneration: ownerGeneration, acquiredAt: Date())
    }

    public func releasePins(of owner: SessionID) async {}

    /// Drop `pin`. Pins are per owner, so this releases every pin `pin.owner` holds on this host
    /// (the managers' background-wait marks are sets, not counts). Idempotent.
    public func release(_ pin: WorkspacePinLease) async {
        await releasePins(of: pin.owner)
    }

    /// ``pin(_:ownerGeneration:)`` for a host-local owner.
    @discardableResult
    public func pin(_ owner: SessionID) async -> WorkspacePinLease {
        await pin(owner, ownerGeneration: nil)
    }
}
