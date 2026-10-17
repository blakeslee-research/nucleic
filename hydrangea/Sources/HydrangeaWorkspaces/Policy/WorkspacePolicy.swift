import Foundation

/// How the hydrangeaOS kernel gate treats session execs. Raw values equal the embedding app's
/// `HydrangeaGateMode`, which becomes a typealias of this type when the gate core moves (C1 plan
/// §1.1 name rule, slice W3), so a persisted setting reads back unchanged.
public enum WorkspaceGateMode: String, Sendable, Codable, CaseIterable {
    /// No policy is pushed; the gate stays idle.
    case off
    /// Rules are pushed and violations are reported, never denied.
    case observe
    /// Rules are pushed and enforced (EPERM on a write to a path another session holds).
    case enforce
}

/// The kernel-gate half of the workspace policy (C1 plan §1.7).
public struct WorkspaceGatePolicy: Sendable, Equatable {
    public var mode: WorkspaceGateMode
    /// Scratch boxes are observed and lock-enforced on their shared worktree and git mounts
    /// (owner-approved for G3), though they run as root and are otherwise unrestricted.
    public var observeScratchSharedMounts: Bool
    /// How long an exec waits for its subject binding to reach the guest before it runs anyway
    /// (fail-open).
    public var execPushBudget: Duration
    /// Coalescing window for re-pushing rules after lock changes.
    public var lockDebounce: Duration

    public init(
        mode: WorkspaceGateMode = .observe, observeScratchSharedMounts: Bool = true,
        execPushBudget: Duration = .milliseconds(1500), lockDebounce: Duration = .milliseconds(50)
    ) {
        self.mode = mode
        self.observeScratchSharedMounts = observeScratchSharedMounts
        self.execPushBudget = execPushBudget
        self.lockDebounce = lockDebounce
    }
}

/// Everything a host decides about its workspaces that is a plain value. The host passes it at
/// construction and may replace it at any time; engines and managers never read settings storage
/// (C1 plan §1.7). Decisions that need product state (which done session's VM to evict, which
/// sessions are active) are delegate calls instead.
///
/// The defaults equal the embedding app's shipped defaults, so a host that sets nothing behaves as
/// the app does out of the box.
public struct WorkspacePolicy: Sendable, Equatable {
    /// Idle stop/suspend, done-reap grace and scratch retention.
    public struct Lifecycle: Sendable, Equatable {
        /// Idle timeout per class; a class absent here uses ``defaultIdleTimeout``.
        public var idleTimeouts: [WorkspaceClass: TimeInterval]
        public var defaultIdleTimeout: TimeInterval
        /// How long a finished session's VM stays suspended before it is reaped.
        public var doneReapGrace: TimeInterval
        /// How long a quiet agent-created scratch box keeps its clone, even while its chat stays;
        /// `nil` keeps it for the chat's lifetime.
        public var scratchRetention: TimeInterval?

        public init(
            idleTimeouts: [WorkspaceClass: TimeInterval] = [:], defaultIdleTimeout: TimeInterval = 900,
            doneReapGrace: TimeInterval = 300, scratchRetention: TimeInterval? = 60 * 60
        ) {
            self.idleTimeouts = idleTimeouts
            self.defaultIdleTimeout = max(0, defaultIdleTimeout)
            self.doneReapGrace = max(0, doneReapGrace)
            self.scratchRetention = scratchRetention.map { max(0, $0) }
        }

        public func idleTimeout(for workspaceClass: WorkspaceClass) -> TimeInterval {
            idleTimeouts[workspaceClass] ?? defaultIdleTimeout
        }
    }

    /// Concurrent-guest ceilings and the admission queue.
    public struct Capacity: Sendable, Equatable {
        /// Live or booting guests of each OS that may run at once; an OS absent here is bounded
        /// only by ``maxConcurrentVMs``. macOS caps simultaneous macOS guests itself.
        public var maxConcurrentVMsByOS: [WorkspaceGuestOS: Int]
        /// Every live or booting guest together (protects host memory).
        public var maxConcurrentVMs: Int
        /// How long a boot waits on the admission queue before it fails.
        public var queueTimeout: TimeInterval

        public init(
            maxConcurrentVMsByOS: [WorkspaceGuestOS: Int] = [.macOS: 2], maxConcurrentVMs: Int = 4,
            queueTimeout: TimeInterval = 180
        ) {
            self.maxConcurrentVMsByOS = maxConcurrentVMsByOS.mapValues { max(0, $0) }
            self.maxConcurrentVMs = max(0, maxConcurrentVMs)
            self.queueTimeout = max(0, queueTimeout)
        }

        /// Whether one more `guestOS` guest fits, given the guests already occupying slots.
        public func admits(_ guestOS: WorkspaceGuestOS, occupied: [WorkspaceGuestOS: Int]) -> Bool {
            let total = occupied.values.reduce(0, +)
            guard total < maxConcurrentVMs else { return false }
            if let limit = maxConcurrentVMsByOS[guestOS] {
                return occupied[guestOS, default: 0] < limit
            }
            return true
        }
    }

    /// Default sizes per class, and the per-exec cap inside shared containers.
    public struct Resources: Sendable, Equatable {
        public struct Size: Sendable, Equatable {
            public var cpus: Int
            public var memoryGiB: Int
            public var diskGiB: Int?
            public init(cpus: Int, memoryGiB: Int, diskGiB: Int? = nil) {
                self.cpus = max(1, cpus)
                self.memoryGiB = max(1, memoryGiB)
                self.diskGiB = diskGiB.map { max(1, $0) }
            }
        }

        public var sizes: [WorkspaceClass: Size]
        /// Memory cap for one session's execs inside a shared control container; `nil` = none.
        public var perExecMemoryCapBytes: UInt64?

        public init(
            sizes: [WorkspaceClass: Size] = Resources.defaultSizes, perExecMemoryCapBytes: UInt64? = nil
        ) {
            self.sizes = sizes
            self.perExecMemoryCapBytes = perExecMemoryCapBytes
        }

        public static let defaultSizes: [WorkspaceClass: Size] = [
            .sessionContainer: Size(cpus: ContainerSpec.defaultCPUs, memoryGiB: ContainerSpec.defaultMemoryGiB),
            .scratchContainer: Size(cpus: ContainerSpec.defaultCPUs, memoryGiB: ContainerSpec.defaultMemoryGiB),
            .controlContainer: Size(cpus: 8, memoryGiB: 8),
            .macOSVM: Size(cpus: 4, memoryGiB: 8, diskGiB: 96),
            .linuxVM: Size(cpus: 4, memoryGiB: 8),
        ]

        public func size(for workspaceClass: WorkspaceClass) -> Size? { sizes[workspaceClass] }
    }

    /// The memory balloon: how far an idle guest is squeezed back toward its working set.
    public struct MemoryReclaim: Sendable, Equatable {
        public var enabled: Bool
        /// Multiplier on the working set (always at least 1).
        public var headroom: Double
        /// Bytes always left available on top of the working set (the guest kernel and init).
        public var reserveBytes: UInt64
        /// The target never drops below this.
        public var floorBytes: UInt64
        public var cadenceSeconds: TimeInterval
        /// Changes smaller than this are not applied.
        public var hysteresisBytes: UInt64

        public init(
            enabled: Bool, headroom: Double, reserveBytes: UInt64, floorBytes: UInt64,
            cadenceSeconds: TimeInterval, hysteresisBytes: UInt64
        ) {
            self.enabled = enabled
            self.headroom = max(1, headroom)
            self.reserveBytes = reserveBytes
            self.floorBytes = floorBytes
            self.cadenceSeconds = max(1, cadenceSeconds)
            self.hysteresisBytes = hysteresisBytes
        }

        /// The balloon target for a live guest: the larger of `headroom` times the working set and
        /// the working set plus ``reserveBytes``, but never below ``floorBytes`` nor above the guest's
        /// configured `ceilingBytes`. Saturating, so a huge product clamps to the ceiling.
        public func target(workingSetBytes: UInt64, ceilingBytes: UInt64) -> UInt64 {
            let scaledDouble = Double(workingSetBytes) * headroom
            let scaled = scaledDouble >= Double(UInt64.max) ? UInt64.max : UInt64(scaledDouble)
            let reserved = workingSetBytes.addingReportingOverflow(reserveBytes)
            let withReserve = reserved.overflow ? UInt64.max : reserved.partialValue
            return min(max(max(scaled, withReserve), floorBytes), ceilingBytes)
        }

        /// The live working set behind a cgroup usage reading: usage minus reclaimable page cache
        /// (`inactive_file`), saturating at zero so a skewed sample never underflows.
        public func workingSet(usageBytes: UInt64, reclaimableBytes: UInt64) -> UInt64 {
            usageBytes > reclaimableBytes ? usageBytes - reclaimableBytes : 0
        }

        /// The balloon target straight from a cgroup usage reading, discounting reclaimable cache
        /// first; ``floorBytes`` still bounds it from below.
        public func target(usageBytes: UInt64, reclaimableBytes: UInt64, ceilingBytes: UInt64)
            -> UInt64
        {
            target(
                workingSetBytes: workingSet(usageBytes: usageBytes, reclaimableBytes: reclaimableBytes),
                ceilingBytes: ceilingBytes)
        }

        private static let gibibyte: UInt64 = 1_073_741_824
        private static let mebibyte: UInt64 = 1_048_576

        /// The app's three levels, with the same parameters.
        public static let conservative = MemoryReclaim(
            enabled: true, headroom: 2.0, reserveBytes: 3 * gibibyte / 2, floorBytes: 2 * gibibyte,
            cadenceSeconds: 30, hysteresisBytes: 256 * mebibyte)
        public static let balanced = MemoryReclaim(
            enabled: true, headroom: 1.5, reserveBytes: gibibyte, floorBytes: gibibyte,
            cadenceSeconds: 10, hysteresisBytes: 128 * mebibyte)
        public static let aggressive = MemoryReclaim(
            enabled: true, headroom: 1.25, reserveBytes: 3 * gibibyte / 4, floorBytes: 512 * mebibyte,
            cadenceSeconds: 5, hysteresisBytes: 64 * mebibyte)
    }

    /// Privilege of agent execs, per class.
    public struct Privilege: Sendable, Equatable {
        /// Agent execs in session and control containers run with no capabilities and
        /// `no_new_privs` (AgentContainerPrivilege).
        public var dropAgentCapabilities: Bool
        /// Scratch boxes run their execs as root.
        public var scratchRunsAsRoot: Bool

        public init(dropAgentCapabilities: Bool = true, scratchRunsAsRoot: Bool = true) {
            self.dropAgentCapabilities = dropAgentCapabilities
            self.scratchRunsAsRoot = scratchRunsAsRoot
        }
    }

    /// Image maintenance.
    public struct Images: Sendable, Equatable {
        /// Check the registry for a newer default image at launch.
        public var autoCheckUpdates: Bool
        /// Pull the default image at launch so a first session does not wait for it.
        public var prefetchOnLaunch: Bool

        public init(autoCheckUpdates: Bool = true, prefetchOnLaunch: Bool = true) {
            self.autoCheckUpdates = autoCheckUpdates
            self.prefetchOnLaunch = prefetchOnLaunch
        }
    }

    public var lifecycle: Lifecycle
    public var capacity: Capacity
    public var resources: Resources
    public var memory: MemoryReclaim
    public var privilege: Privilege
    public var gate: WorkspaceGatePolicy
    public var images: Images

    public init(
        lifecycle: Lifecycle = Lifecycle(), capacity: Capacity = Capacity(),
        resources: Resources = Resources(), memory: MemoryReclaim = .conservative,
        privilege: Privilege = Privilege(), gate: WorkspaceGatePolicy = WorkspaceGatePolicy(),
        images: Images = Images()
    ) {
        self.lifecycle = lifecycle
        self.capacity = capacity
        self.resources = resources
        self.memory = memory
        self.privilege = privilege
        self.gate = gate
        self.images = images
    }
}
