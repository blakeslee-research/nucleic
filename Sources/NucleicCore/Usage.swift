import Foundation

// Value types for the sidebar "Usage" panel — the cross-session view of every virtualized
// resource Nucleic is running right now: the shared control container(s), any per-session
// sandbox containers, and the per-session guest VMs (macOS and Linux). Each carries a live
// CPU/RAM reading plus its share of the whole machine's CPU, so the panel can show a per-entity
// meter and a single combined "how much of this Mac is Nucleic using" total.
// `AppStore.usageSnapshot()` builds a `ResourceUsageSnapshot`; the view polls it.

/// One running virtualized resource under Nucleic's control, for the Usage panel. Covers a
/// container or a guest VM; `kind` selects the glyph/label and the two VM kinds read apart
/// (macOS vs. Linux). CPU/RAM come from the same best-effort probes the Control panel uses;
/// `machineCPUPercent` is the entity's share of the **whole machine** (its local `cpuPercent`
/// re-scaled by how many of the host's cores it can use), which is what sums into the total.
public struct ResourceUsageEntry: Identifiable, Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case container
        case macVM
        case linuxVM

        /// SF Symbol for the row's leading glyph.
        public var symbol: String {
            switch self {
            case .container: return "shippingbox"
            case .macVM: return "macwindow"
            case .linuxVM: return "terminal"
            }
        }
    }

    /// Stable identity — the opaque runtime name, which is unique across containers and VMs.
    public var id: String { name }
    public let kind: Kind
    /// Friendly heading — a container's type ("Shared" / "Claude"), or a VM's session title.
    public let title: String
    /// The opaque (randomized) runtime name, shown as subtext / tooltip.
    public let name: String
    /// The guest is up but not fully reachable yet (a VM still acquiring its NAT IP) — the meters
    /// read zero until the first real probe lands.
    public let booting: Bool
    /// Local CPU utilization over the sample window (0…100, relative to the entity's OWN cores).
    public let cpuPercent: Double
    public let memoryUsedBytes: UInt64
    public let memoryTotalBytes: UInt64
    /// This entity's share of the whole machine's CPU (0…100) — `cpuPercent` re-scaled by the
    /// fraction of host cores it runs on. This is what sums into the snapshot's combined total.
    public let machineCPUPercent: Double

    public init(
        kind: Kind, title: String, name: String, booting: Bool,
        cpuPercent: Double, memoryUsedBytes: UInt64, memoryTotalBytes: UInt64,
        machineCPUPercent: Double
    ) {
        self.kind = kind
        self.title = title
        self.name = name
        self.booting = booting
        self.cpuPercent = min(100, max(0, cpuPercent))
        self.memoryUsedBytes = memoryUsedBytes
        self.memoryTotalBytes = memoryTotalBytes
        self.machineCPUPercent = min(100, max(0, machineCPUPercent))
    }

    /// Memory utilization 0…100 of this entity's own ceiling. Zero when the total is unknown.
    public var memoryPercent: Double {
        memoryTotalBytes == 0 ? 0 : min(100, Double(memoryUsedBytes) / Double(memoryTotalBytes) * 100)
    }
}

/// Everything the Usage panel renders, gathered in one `@MainActor` call (`AppStore.usageSnapshot()`)
/// so the view polls a single entry point. Carries the host's logical core count (the denominator for
/// every machine-relative figure) and the per-entity entries; the combined total is derived.
public struct ResourceUsageSnapshot: Sendable, Equatable {
    /// Logical core count of the host machine — the denominator behind every `machineCPUPercent`.
    public let hostCores: Int
    /// One entry per running container / VM, containers first then VMs (each group name-sorted).
    public let entries: [ResourceUsageEntry]

    public init(hostCores: Int, entries: [ResourceUsageEntry]) {
        self.hostCores = max(1, hostCores)
        self.entries = entries
    }

    /// Combined share of the whole machine's CPU used by every Nucleic container/VM, clamped 0…100.
    /// This is the panel's headline "total usage" figure.
    public var totalMachineCPUPercent: Double {
        min(100, max(0, entries.reduce(0) { $0 + $1.machineCPUPercent }))
    }

    /// Total resident memory across every entity, and the sum of their ceilings — for the combined
    /// RAM readout.
    public var totalMemoryUsedBytes: UInt64 { entries.reduce(0) { $0 + $1.memoryUsedBytes } }
    public var totalMemoryTotalBytes: UInt64 { entries.reduce(0) { $0 + $1.memoryTotalBytes } }

    public var containers: [ResourceUsageEntry] { entries.filter { $0.kind == .container } }
    public var vms: [ResourceUsageEntry] { entries.filter { $0.kind != .container } }
}
