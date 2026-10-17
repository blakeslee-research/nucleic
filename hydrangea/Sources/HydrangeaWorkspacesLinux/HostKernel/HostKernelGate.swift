#if os(Linux)
import Foundation
import Glibc
import HydrangeaWorkspaces

/// The host kernel's gate, driven by this process as the boot-named writer (C1 plan §4.3.1, K2).
///
/// A microVM has a gate per guest kernel, so the coordinator's per-container plan is a full
/// replace there. On rung 2 every container shares the host kernel's one gate, so this owner keeps
/// each container's latest plan and writes their union: roots and rules merged (deduplicated,
/// capped as the kernel caps them), subjects reconciled from every container's bindings against
/// the cgroups the engine created, and the mode of the latest push (one host policy sets it for
/// every container). It does what the guest's PID 1 does in a VM: binds a cgroup the moment both
/// its binding and the cgroup exist, so an exec's first process is attributed, and pumps the
/// destructive `events` ring once, routing each record to the container whose cgroup it matched.
///
/// Rules and roots name host paths: the engine bind-mounts the worktree at its identical path, so
/// the projection's paths need no translation. Tasks outside every registered cgroup (the daemon,
/// the rest of the host) are never attributed, so they are neither reported nor denied.
///
/// One per host. The node directory and the cgroup mount are parameters, so tests drive the real
/// code against a fake securityfs directory and a temporary cgroup tree.
public final class HostKernelGate: @unchecked Sendable {
    public static let defaultDirectory = LinuxHostGateProbe.gateDirectory
    public static let defaultCgroupMount = "/sys/fs/cgroup"
    /// How often the event pump wakes to notice it has no subscribers left.
    public static let pollInterval: Int32 = 200

    public struct ApplyResult: Sendable, Equatable {
        public let supported: Bool
        /// The cgroups registered for the container that pushed.
        public let registeredSubjects: Int
        public let mode: String

        public init(supported: Bool, registeredSubjects: Int, mode: String) {
            self.supported = supported
            self.registeredSubjects = registeredSubjects
            self.mode = mode
        }
    }

    public enum GateError: Error, Equatable, CustomStringConvertible {
        case write(node: String, errno: Int32)
        case open(node: String, errno: Int32)
        case read(node: String, errno: Int32)

        public var description: String {
            switch self {
            case .write(let node, let code):
                return "gate: write \(node) failed: \(String(cString: strerror(code)))"
            case .open(let node, let code):
                return "gate: open \(node) failed: \(String(cString: strerror(code)))"
            case .read(let node, let code):
                return "gate: read \(node) failed: \(String(cString: strerror(code)))"
            }
        }
    }

    struct Key: Hashable, Comparable {
        var container: String
        /// "" binds the whole container cgroup (a scratch box).
        var execID: String

        static func < (a: Key, b: Key) -> Bool { (a.container, a.execID) < (b.container, b.execID) }
    }

    public let directory: String
    public let cgroupMount: String
    private let log: @Sendable (String) -> Void

    private let lock = NSLock()
    private var plans: [String: HydrangeaGatePlan] = [:]
    private var cgroups: [Key: String] = [:]
    private var registered: [Key: (cgroupID: UInt64, subjectID: UInt64)] = [:]
    private var subscribers: [UUID: (container: String, continuation: AsyncStream<[HydrangeaGateRawEvent]>.Continuation)] = [:]
    private var pumpRunning = false

    public init(
        directory: String = HostKernelGate.defaultDirectory,
        cgroupMount: String = HostKernelGate.defaultCgroupMount,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.directory = directory
        self.cgroupMount = cgroupMount
        self.log = log
    }

    /// The running kernel has the gate (its directory is in securityfs).
    public var isSupported: Bool { access(directory, F_OK) == 0 }

    /// The kernel's mode, or `nil` when the node cannot be read.
    public var mode: String? {
        readText("mode")
    }

    // MARK: Policy

    /// `container`'s plan replaces its previous one, and the union of every container's plan is
    /// written: roots, then subjects, then rules, then mode, so a newly enforcing table never
    /// meets a subject it cannot attribute (the guest's order).
    public func apply(container: String, plan: HydrangeaGatePlan) throws -> ApplyResult {
        guard isSupported else {
            return ApplyResult(supported: false, registeredSubjects: 0, mode: "unsupported")
        }
        return try lock.withLock {
            plans[container] = plan
            try writeTablesLocked(mode: plan.mode)
            let subjects = registered.keys.filter { $0.container == container }.count
            return ApplyResult(
                supported: true, registeredSubjects: subjects, mode: readText("mode") ?? "")
        }
    }

    /// The union the kernel holds, for diagnostics and tests.
    public func mergedPlan() -> HydrangeaGatePlan {
        lock.withLock { mergedLocked(mode: plans.values.first?.mode ?? .off) }
    }

    private func mergedLocked(mode: WorkspaceGateMode) -> HydrangeaGatePlan {
        let ordered = plans.sorted { $0.key < $1.key }.map(\.value)
        var roots = Array(Set(ordered.flatMap(\.roots))).sorted()
        var dropped: [String] = []
        if roots.count > HydrangeaGateProjection.maxRoots {
            dropped = Array(roots.dropFirst(HydrangeaGateProjection.maxRoots))
            roots = Array(roots.prefix(HydrangeaGateProjection.maxRoots))
        }
        let all = Set(ordered.flatMap(\.rules))
        // Report rules are few and must survive the cap, as the projection keeps them.
        let report = all.filter { $0.read && !$0.write }.sorted()
        let lock = all.filter { !($0.read && !$0.write) }.sorted()
            .prefix(max(0, HydrangeaGateProjection.maxRules - report.count))
        var bindings: [HydrangeaGateBinding] = []
        var seen = Set<Key>()
        for plan in ordered {
            for binding in plan.bindings {
                let key = Key(container: binding.containerID, execID: binding.execID ?? "")
                if seen.insert(key).inserted { bindings.append(binding) }
            }
        }
        return HydrangeaGatePlan(
            mode: mode, roots: roots, rules: Array(lock) + report, bindings: bindings,
            droppedRoots: Array(Set(dropped + ordered.flatMap(\.droppedRoots))).sorted())
    }

    private func writeTablesLocked(mode: WorkspaceGateMode) throws {
        let merged = mergedLocked(mode: mode)
        let rules = try HostKernelGateWire.encodeRules(merged.rules)
        try writeNode("roots", HostKernelGateWire.encodeRoots(merged.roots))
        try reconcileLocked(merged)
        try writeNode("rules", rules)
        try writeNode("mode", Array(mode.rawValue.utf8))
    }

    /// Bring the kernel's subjects in line with the bindings that have a created cgroup.
    private func reconcileLocked(_ merged: HydrangeaGatePlan) throws {
        var desired: [Key: UInt64] = [:]
        for binding in merged.bindings {
            desired[Key(container: binding.containerID, execID: binding.execID ?? "")] =
                binding.subjectID
        }
        var records: [HostKernelGateWire.SubjectRecord] = []
        var next = registered
        for (key, entry) in registered.sorted(by: { $0.key < $1.key })
        where desired[key] != entry.subjectID || cgroups[key] == nil {
            records.append(.init(op: .del, cgroupID: entry.cgroupID, subjectID: entry.subjectID))
            next[key] = nil
        }
        for (key, subject) in desired.sorted(by: { $0.key < $1.key }) where next[key] == nil {
            guard let group = cgroups[key], let cgroupID = cgroupID(of: group) else { continue }
            records.append(.init(op: .add, cgroupID: cgroupID, subjectID: subject))
            next[key] = (cgroupID, subject)
        }
        guard !records.isEmpty else { return }
        try writeNode("subjects", HostKernelGateWire.encodeSubjects(records))
        registered = next
    }

    // MARK: Cgroup lifecycle (the engine calls these)

    /// A container's own cgroup exists (`group` relative to the cgroup mount).
    public func containerCgroupCreated(container: String, group: String) {
        cgroupCreated(Key(container: container, execID: ""), group: group)
    }

    /// An exec's cgroup exists. Called before the exec's first process joins it.
    public func execCgroupCreated(container: String, execID: String, group: String) {
        cgroupCreated(Key(container: container, execID: execID), group: group)
    }

    /// An exec's cgroup is gone (the exec ended).
    public func execCgroupRemoved(container: String, execID: String) {
        forget(planOf: nil) { $0 == Key(container: container, execID: execID) }
    }

    /// The container stopped: its cgroups and its plan leave the tables.
    public func containerStopped(_ container: String) {
        forget(planOf: container) { $0.container == container }
    }

    /// The cgroup id the gate keys subjects by: the cgroup2 directory's inode number.
    public func cgroupID(of group: String) -> UInt64? {
        var info = stat()
        guard stat(cgroupMount + group, &info) == 0 else { return nil }
        return UInt64(info.st_ino)
    }

    private func cgroupCreated(_ key: Key, group: String) {
        let failure: String? = lock.withLock {
            cgroups[key] = group
            guard isSupported, !plans.isEmpty else { return nil }
            do {
                try reconcileLocked(mergedLocked(mode: .off))
            } catch {
                return "subject registration for \(key.container)/\(key.execID) failed: \(error)"
            }
            return nil
        }
        if let failure { log(failure) }
    }

    private func forget(planOf container: String?, _ match: (Key) -> Bool) {
        let failure: String? = lock.withLock {
            let gone = cgroups.keys.filter(match)
            for key in gone { cgroups[key] = nil }
            var removedPlan = false
            if let container {
                removedPlan = plans.removeValue(forKey: container) != nil
            }
            guard isSupported, !gone.isEmpty || removedPlan else { return nil }
            do {
                if removedPlan, let mode = plans.values.first?.mode {
                    try writeTablesLocked(mode: mode)
                } else if removedPlan {
                    // The last container left: clear the tables, keep the kernel's mode.
                    try writeNode("roots", HostKernelGateWire.encodeRoots([]))
                    try reconcileLocked(HydrangeaGatePlan(mode: .off))
                    try writeNode("rules", HostKernelGateWire.encodeRules([]))
                } else {
                    try reconcileLocked(mergedLocked(mode: .off))
                }
            } catch {
                return "subject removal failed: \(error)"
            }
            return nil
        }
        if let failure { log(failure) }
    }

    /// The registered cgroups, for diagnostics and tests.
    public func registeredSubjects() -> [(container: String, execID: String, cgroupID: UInt64, subjectID: UInt64)] {
        lock.withLock {
            registered.sorted { $0.key < $1.key }.map {
                ($0.key.container, $0.key.execID, $0.value.cgroupID, $0.value.subjectID)
            }
        }
    }

    // MARK: Events

    /// Stream `container`'s events until cancelled. The ring is read once for every container
    /// (reads are destructive), and a record goes to the container that registered its cgroup.
    public func events(
        container: String, onBatch: @Sendable @escaping ([HydrangeaGateRawEvent]) async -> Void
    ) async throws {
        let node = directory + "/events"
        // Open once up front so a non-writer learns it at once (the kernel answers EPERM).
        let probe = open(node, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard probe >= 0 else { throw GateError.open(node: "events", errno: errno) }
        close(probe)

        let id = UUID()
        let (stream, continuation) = AsyncStream<[HydrangeaGateRawEvent]>.makeStream(
            bufferingPolicy: .bufferingNewest(256))
        let start: Bool = lock.withLock {
            subscribers[id] = (container, continuation)
            defer { pumpRunning = true }
            return !pumpRunning
        }
        if start {
            let thread = Thread { [weak self] in self?.pump() }
            thread.name = "host-kernel-gate-events"
            thread.start()
        }
        await withTaskCancellationHandler {
            for await batch in stream { await onBatch(batch) }
        } onCancel: {
            continuation.finish()
        }
        _ = lock.withLock { subscribers.removeValue(forKey: id) }
    }

    private func pump() {
        let node = directory + "/events"
        let fd = open(node, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            log("event pump: open events failed: \(String(cString: strerror(errno)))")
            finishAll()
            return
        }
        defer { close(fd) }
        var buffer = [UInt8](repeating: 0, count: HostKernelGateWire.eventSize * 64)
        var carry: [UInt8] = []
        while true {
            let active: Bool = lock.withLock {
                if subscribers.isEmpty { pumpRunning = false }
                return pumpRunning
            }
            guard active else { return }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, Self.pollInterval)
            if ready < 0, errno != EINTR {
                log("event pump: poll failed: \(String(cString: strerror(errno)))")
                finishAll()
                return
            }
            guard ready > 0 else { continue }
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EAGAIN || errno == EINTR { continue }
                log("event pump: read failed: \(String(cString: strerror(errno)))")
                finishAll()
                return
            }
            if count == 0 {
                // A regular file (a fake node) at EOF, or a FIFO with no writer: wait for more.
                usleep(useconds_t(Self.pollInterval) * 1000)
                continue
            }
            carry += buffer[0..<count]
            let whole = carry.count - carry.count % HostKernelGateWire.eventSize
            let batch = HostKernelGateWire.decodeEvents(Array(carry[0..<whole]))
            carry.removeFirst(whole)
            route(batch)
        }
    }

    private func route(_ batch: [HydrangeaGateRawEvent]) {
        guard !batch.isEmpty else { return }
        let targets: [(String, AsyncStream<[HydrangeaGateRawEvent]>.Continuation)] = lock.withLock {
            subscribers.values.map { ($0.container, $0.continuation) }
        }
        let owners: [UInt64: String] = lock.withLock {
            Dictionary(registered.map { ($0.value.cgroupID, $0.key.container) }) { first, _ in first }
        }
        var byContainer: [String: [HydrangeaGateRawEvent]] = [:]
        for event in batch {
            guard let owner = owners[event.cgroupID] else { continue }
            byContainer[owner, default: []].append(event)
        }
        for (container, continuation) in targets {
            if let events = byContainer[container] { continuation.yield(events) }
        }
    }

    private func finishAll() {
        let all = lock.withLock {
            defer {
                subscribers.removeAll()
                pumpRunning = false
            }
            return subscribers.values.map(\.continuation)
        }
        for continuation in all { continuation.finish() }
    }

    // MARK: Nodes

    /// securityfs nodes take one table per write(2) and always report size 0; a fake directory
    /// holds regular files with content, which a shorter table must truncate. Never truncating a
    /// zero-size node leaves the real kernel's open exactly as the guest's client does it.
    private func holdsContent(_ path: String) -> Bool {
        var info = stat()
        return stat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG && info.st_size > 0
    }

    private func writeNode(_ name: String, _ bytes: [UInt8]) throws {
        let path = directory + "/" + name
        let fd = open(path, O_WRONLY | O_CLOEXEC | (holdsContent(path) ? O_TRUNC : 0))
        guard fd >= 0 else { throw GateError.write(node: name, errno: errno) }
        defer { close(fd) }
        // The kernel parses a table from exactly one write(2).
        let written = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard written == bytes.count else {
            throw GateError.write(node: name, errno: written < 0 ? errno : EIO)
        }
    }

    private func readText(_ name: String) -> String? {
        guard let data = FileManager.default.contents(atPath: directory + "/" + name) else {
            return nil
        }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// The host kernel's gate as one container's ``HydrangeaGateTransport`` (C1 plan §4.3.1): what
/// ``HostKernelContainerEngine/gateTransport(name:)`` hands out, so the portable coordinator drives
/// rung 2 exactly as it drives a microVM. The generation is the engine's start count for the
/// container, so a restart re-pushes and resubscribes.
public struct HostKernelGateTransport: HydrangeaGateTransport {
    public let gate: HostKernelGate
    public let container: String
    public let generationID: String

    public init(gate: HostKernelGate, container: String, generationID: String) {
        self.gate = gate
        self.container = container
        self.generationID = generationID
    }

    public func apply(_ plan: HydrangeaGatePlan) async throws -> HydrangeaGateApplyResult {
        let result = try gate.apply(container: container, plan: plan)
        return HydrangeaGateApplyResult(
            supported: result.supported, registeredSubjects: result.registeredSubjects,
            mode: result.mode)
    }

    public func events(onBatch: @Sendable @escaping ([HydrangeaGateRawEvent]) async -> Void)
        async throws
    {
        try await gate.events(container: container, onBatch: onBatch)
    }
}
#endif
