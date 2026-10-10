import Foundation
import HydrangeaProtocol

// This host's environment profile on its mesh presence card: which containers and VMs it runs and
// how full they are (HYDRANGEA_RUNNER §4.1, phase 1 of the 2026-10-03 amendment). Dispatch and
// rebalance on every peer read it to place chats that need a VM on a host with a free slot.

@MainActor
extension AppStore {
    /// The profile this host publishes now. Reads the VM admission state fresh; the container
    /// count is a runtime probe, which is acceptable because presence publishes on change and is
    /// debounced by the node, never on a timer.
    func localEnvironmentProfile() async -> EnvironmentProfile {
        let admission = await macVMManager?.admission()
        let containers: Int?
        if let containerManager, ContainerServiceSettings.agentContainersEnabled {
            containers = await containerManager.materializedContainers().filter(\.running).count
        } else {
            containers = nil
        }
        return Self.environmentProfile(
            admission: MacVMManager.isSupported ? admission : nil,
            servesMacVMs: MacVMSettings.exposeByDefault,
            servesLinuxVMs: MacVMSettings.linuxExposeByDefault,
            runningContainers: containers,
            nativeArch: Self.hostArch,
            memory: HostMemoryPressure.shared.level,
            cpuCores: ProcessInfo.processInfo.activeProcessorCount)
    }

    /// The profile as a pure function of what the host reports, so its rules are testable.
    ///
    /// - A VM class is listed only when this host offers it to its own agents (the same settings
    ///   that expose `mac_vm_exec` / `linux_vm_exec`) and the VM runtime is supported.
    /// - Each VM class reports its own guests as in use and its own waiters as queued, and a
    ///   capacity of those plus ``MacVMAdmission/freeSlots(for:)``. That folds in both ceilings: a
    ///   macOS slot needs room under the macOS cap and the total, a Linux slot only the total, so
    ///   a host full of Linux guests correctly shows no free macOS slot either.
    /// - Containers have no fixed count; memory pressure is their limit.
    nonisolated static func environmentProfile(
        admission: MacVMAdmission?, servesMacVMs: Bool, servesLinuxVMs: Bool,
        runningContainers: Int?, nativeArch: String, memory: HostPressure.Level?, cpuCores: Int
    ) -> EnvironmentProfile {
        var classes: [EnvironmentClassCapacity] = []
        if let admission, admission.totalLimit > 0 {
            func slots(
                _ environmentClass: EnvironmentClass, _ os: GuestOS
            ) -> EnvironmentClassCapacity {
                let inUse = admission.occupied[os, default: 0]
                return EnvironmentClassCapacity(
                    environmentClass: environmentClass, nativeArches: [nativeArch],
                    capacity: inUse + admission.freeSlots(for: os), inUse: inUse,
                    queued: admission.waiting[os, default: 0])
            }
            if servesMacVMs, admission.macOSLimit > 0 { classes.append(slots(.macVM, .macOS)) }
            if servesLinuxVMs { classes.append(slots(.linuxVM, .linux)) }
        }
        if let runningContainers {
            classes.append(EnvironmentClassCapacity(
                environmentClass: .linuxContainer, nativeArches: [nativeArch], capacity: nil,
                inUse: runningContainers))
        }
        return EnvironmentProfile(
            classes: classes, hostPressure: HostPressure(cpuCores: cpuCores, memory: memory))
    }

    /// The mesh-diagnostics suffix for a peer's profile, e.g. ` · macVM 2/2 (+1 queued) · memory
    /// high`. Empty for a peer that publishes none.
    nonisolated static func environmentDiagnostic(_ profile: EnvironmentProfile?) -> String {
        guard let profile else { return "" }
        var parts: [String] = profile.classes.compactMap { entry in
            guard let capacity = entry.capacity else { return nil }
            let queued = entry.queued > 0 ? " (+\(entry.queued) queued)" : ""
            return "\(entry.environmentClass.rawValue) \(entry.inUse)/\(capacity)\(queued)"
        }
        if let memory = profile.hostPressure?.memory, memory != .low {
            parts.append("memory \(memory.rawValue)")
        }
        return parts.map { " · " + $0 }.joined()
    }

    nonisolated static var hostArch: String {
        #if arch(arm64)
        "arm64"
        #else
        "x86_64"
        #endif
    }

    // MARK: - Session demand (rebalance) and project hints (dispatch)

    /// For one session: the VM classes it is waiting for here, and whether it holds VM state a
    /// transfer would leave behind. Pure, so the rules are testable.
    ///
    /// A class is demanded when the session's guest of that OS met a full pool on its last
    /// admission and is not running now. A guest that waited and then booted is running, so it
    /// is no longer waiting. A suspended guest is not running, so a session whose VM was
    /// reclaimed while the pool was full does count as waiting for a slot to come back to.
    nonisolated static func sessionEnvironmentFacts(
        macVMName: String, linuxVMName: String, contended: [String: GuestOS],
        running: Set<String>, holdingState: Set<String>
    ) -> (demand: Set<EnvironmentClass>, holdsState: Bool) {
        var demand: Set<EnvironmentClass> = []
        if contended[macVMName] != nil, !running.contains(macVMName) { demand.insert(.macVM) }
        if contended[linuxVMName] != nil, !running.contains(linuxVMName) {
            demand.insert(.linuxVM)
        }
        let holds = holdingState.contains(macVMName) || holdingState.contains(linuxVMName)
        return (demand, holds)
    }

    /// ``sessionEnvironmentFacts(macVMName:linuxVMName:contended:running:holdingState:)`` read
    /// live from the VM engine, for each of `sessions`.
    func sessionEnvironmentFacts(
        for sessions: [SessionID]
    ) async -> [SessionID: (demand: Set<EnvironmentClass>, holdsState: Bool)] {
        guard let manager = macVMManager, MacVMManager.isSupported else { return [:] }
        let contended = await manager.contendedVMs()
        var facts: [SessionID: (demand: Set<EnvironmentClass>, holdsState: Bool)] = [:]
        for id in sessions {
            let names = [MacVMManager.vmName(for: id), MacVMManager.linuxVMName(for: id)]
            var running: Set<String> = []
            var holding: Set<String> = []
            for name in names {
                if await manager.isRunning(name: name) { running.insert(name) }
                if await manager.holdsRestorableState(name: name) { holding.insert(name) }
            }
            facts[id] = Self.sessionEnvironmentFacts(
                macVMName: names[0], linuxVMName: names[1], contended: contended,
                running: running, holdingState: holding)
        }
        return facts
    }

    /// The VM classes a new chat in `project` is expected to need: those any of its sessions
    /// ran on this host within ``EnvironmentUsageLog/window``.
    func projectEnvironmentDemand(_ project: ProjectID) -> Set<EnvironmentClass> {
        EnvironmentUsageLog.recent(project: project, now: now())
    }

    /// The composer's line about VMs for a Hydrangea dispatch of this project, or nil when it has
    /// nothing to say: the project has not used VMs lately, it belongs to a peer (the owner ranks),
    /// or the host the dispatch would pick publishes no profile. Ranks exactly as the send would,
    /// and only does so for a project with recent VM use, so other projects pay nothing.
    public func meshDispatchEnvironmentNote(for summary: ProjectSummary) -> String? {
        guard !summary.isRemote else { return nil }
        // Cheapest check first: most projects never use a VM, and this runs as the menu renders.
        let demand = projectEnvironmentDemand(summary.id)
        guard !demand.isEmpty,
              let project = projects.first(where: { $0.id == summary.id })
        else { return nil }
        let descriptor = descriptor(for: project)
        let pin = hydrangeaDispatchPinCache[project.id]
        let candidates = meshDispatchCandidates(facts: meshDispatchPreviewFacts(pin: pin))
        guard let pick = MeshDispatchScorer.rank(
            candidates: candidates, project: descriptor, backend: nil,
            excluding: [castOriginID], cloneURL: descriptor.cloneURL, pin: pin, mode: .dispatch,
            demand: demand).first,
            let presence = candidates.first(where: { $0.hostID == pick.hostID })?.presence
        else { return nil }
        return Self.environmentNoteText(
            demand: demand, presence: presence, hostName: meshHostLabel(pick.hostID))
    }

    /// Copy for ``meshDispatchEnvironmentNote(for:)``. Pure, so the wording is pinnable.
    nonisolated static func environmentNoteText(
        demand: Set<EnvironmentClass>, presence: RunnerPresence, hostName: String
    ) -> String? {
        guard presence.environmentProfile != nil else { return nil }
        let short = MeshDispatchScorer.classesShort(on: presence, demand: demand)
        if short.isEmpty {
            return "\(hostName) has room for this project's \(classList(demand))."
        }
        // The pick already prefers room, so a pick without it means no free host has any.
        return "No free host has room for this project's \(classList(short)) right now, so its "
            + "first VM may wait for a slot on \(hostName)."
    }

    /// "macOS VMs", "macOS and Linux VMs", in a stable order; `noun` replaces "VMs" (e.g. "VM" for
    /// "a free macOS VM slot").
    nonisolated static func classList(
        _ classes: Set<EnvironmentClass>, noun: String = "VMs"
    ) -> String {
        let names: [String] = classes.sorted().compactMap {
            switch $0 {
            case .macVM: "macOS"
            case .linuxVM: "Linux"
            case .windowsVM: "Windows"
            case .android: "Android"
            case .linuxContainer: nil
            }
        }
        switch names.count {
        case 0: return "containers"
        case 1: return "\(names[0]) \(noun)"
        default: return names.dropLast().joined(separator: ", ") + " and \(names.last!) \(noun)"
        }
    }

    /// Record which projects' sessions are running which VM classes, from a registry snapshot.
    func recordEnvironmentUsage(_ entries: [MacVMEntry]) {
        let running = entries.filter { !$0.suspendedToDisk && !$0.booting }
        guard !running.isEmpty else { return }
        var byName: [String: (ProjectID, EnvironmentClass)] = [:]
        for summary in summaries {
            byName[MacVMManager.vmName(for: summary.id)] = (summary.projectID, .macVM)
            byName[MacVMManager.linuxVMName(for: summary.id)] = (summary.projectID, .linuxVM)
        }
        let at = now()
        for entry in running {
            guard let (project, environmentClass) = byName[entry.name] else { continue }
            EnvironmentUsageLog.record(project: project, environmentClass: environmentClass, at: at)
        }
    }

    /// Republish presence whenever VM admission or memory pressure changes, and log which
    /// projects use which VM classes. Idempotent. The node debounces publication (2 s) and drops
    /// content-identical cards, so a burst of admission changes costs one cast.
    func startEnvironmentProfileObservation() {
        guard environmentProfileObservation.isEmpty else { return }
        if let manager = macVMManager {
            environmentProfileObservation.append(Task { [weak self] in
                for await _ in await manager.admissionChanges() {
                    guard let self else { return }
                    self.publishRunnerPresence()
                }
            })
            environmentProfileObservation.append(Task { [weak self] in
                for await entries in await manager.vmChanges() {
                    guard let self else { return }
                    self.recordEnvironmentUsage(entries)
                }
            })
        }
        environmentProfileObservation.append(Task { [weak self] in
            for await _ in HostMemoryPressure.shared.changes() {
                guard let self else { return }
                self.publishRunnerPresence()
            }
        })
    }
}

/// When each project last ran each VM class on this host, so a new chat in it can be placed
/// where that class has room (the project environment-class hint in HYDRANGEA_RUNNER §4.1).
/// Kept in the app's defaults as `[projectID: [class: secondsSince1970]]`; an entry older than
/// ``window`` is ignored and pruned on the next write.
enum EnvironmentUsageLog {
    static let key = "nucleic.environmentUsage.v1"
    static let window: TimeInterval = 7 * 24 * 60 * 60
    /// How stale an entry may get before a sighting rewrites it, so a running VM does not write
    /// defaults on every registry change.
    static let refreshInterval: TimeInterval = 60 * 60

    private static var defaults: UserDefaults { ContainerServiceSettings.defaults }

    private static func load() -> [String: [String: Double]] {
        defaults.dictionary(forKey: key) as? [String: [String: Double]] ?? [:]
    }

    static func record(project: ProjectID, environmentClass: EnvironmentClass, at: Date) {
        var log = load()
        let stamp = at.timeIntervalSince1970
        if let last = log[project.rawValue]?[environmentClass.rawValue],
           stamp - last < refreshInterval {
            return
        }
        log[project.rawValue, default: [:]][environmentClass.rawValue] = stamp
        let cutoff = stamp - window
        for (projectKey, classes) in log {
            let kept = classes.filter { $0.value >= cutoff }
            log[projectKey] = kept.isEmpty ? nil : kept
        }
        defaults.set(log, forKey: key)
    }

    static func recent(project: ProjectID, now: Date) -> Set<EnvironmentClass> {
        let cutoff = now.timeIntervalSince1970 - window
        let classes = load()[project.rawValue] ?? [:]
        return Set(classes.compactMap { raw, stamp in
            stamp >= cutoff ? EnvironmentClass(rawValue: raw) : nil
        })
    }
}

/// The host's memory pressure as the kernel reports it, mapped onto ``HostPressure/Level``. Event
/// driven (a dispatch memory-pressure source on Darwin), so presence republishes only when the
/// level changes. Unknown (`nil`) where no source exists.
final class HostMemoryPressure: @unchecked Sendable {
    static let shared = HostMemoryPressure()

    private let lock = NSLock()
    private var current: HostPressure.Level?
    private var subscribers: [UUID: AsyncStream<HostPressure.Level?>.Continuation] = [:]
    #if canImport(Darwin)
    private let source: DispatchSourceMemoryPressure
    #endif

    private init() {
        #if canImport(Darwin)
        current = .low
        source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.normal, .warning, .critical], queue: .global(qos: .utility))
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.update(Self.level(for: self.source.data))
        }
        source.activate()
        #endif
    }

    var level: HostPressure.Level? {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    /// Level changes, primed with the current level.
    func changes() -> AsyncStream<HostPressure.Level?> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            lock.lock()
            subscribers[id] = continuation
            let now = current
            lock.unlock()
            continuation.yield(now)
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.lock()
                self.subscribers[id] = nil
                self.lock.unlock()
            }
        }
    }

    private func update(_ level: HostPressure.Level) {
        lock.lock()
        guard level != current else {
            lock.unlock()
            return
        }
        current = level
        let targets = Array(subscribers.values)
        lock.unlock()
        for continuation in targets { continuation.yield(level) }
    }

    #if canImport(Darwin)
    /// The kernel has three states. `warning` already means the system is compressing and
    /// swapping, which is where a new VM would hurt, so it maps to `high`; the scorer still ranks
    /// a `high` host above a full one.
    static func level(for event: DispatchSource.MemoryPressureEvent) -> HostPressure.Level {
        if event.contains(.critical) { return .critical }
        if event.contains(.warning) { return .high }
        return .low
    }
    #endif
}
