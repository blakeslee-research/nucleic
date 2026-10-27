#if os(macOS)
import Darwin
import Foundation
import HydrangeaWorkspaces

// Host file-table guardrail for container VMs.
//
// Virtualization's virtio-fs device keeps one host file descriptor open for every file and
// directory the guest kernel has cached from a shared directory, and releases it only when the
// guest forgets the inode. A guest with plenty of memory never forgets: a Swift build over a
// shared worktree left VM processes holding 15k-38k descriptors within minutes, and the Mac's file
// table at 57% of `kern.maxfiles`. When a descriptor cannot be allocated, Virtualization's vsock
// device aborts the whole VM the next time the guest opens a connection to the host (it treats any
// `socketpair` failure other than EINTR as fatal), which took down a shared control container on
// 2026-10-16.
//
// So the engine watches the table and, when it climbs, makes each live guest drop its dentry and
// inode caches (`vm.drop_caches=2`), which forgets those inodes and lets Virtualization close the
// descriptors (measured 2026-10-17: 26,389 descriptors back to 85). It runs as one short exec per
// container, only under pressure, and only drops in guests that hold enough inodes to matter.

/// One reading of the host file table and of this user's Virtualization VM processes.
struct HostFileTableSample: Sendable, Equatable {
    var openFiles: Int
    var maxFiles: Int
    /// Open descriptors of each `com.apple.Virtualization.VirtualMachine` process this user runs,
    /// largest first. Includes macOS guests, which the engine cannot relieve; they still count
    /// toward the system figure that matters.
    var vmProcessDescriptors: [Int]

    var systemFraction: Double { maxFiles > 0 ? Double(openFiles) / Double(maxFiles) : 0 }
    var largestVMProcess: Int { vmProcessDescriptors.first ?? 0 }
}

enum HostFileTablePressure {
    enum Level: Equatable {
        case normal
        /// Worth dropping guest caches.
        case relieve
        /// Close enough to a limit that a VM may abort on its next guest connection.
        case critical
    }

    /// One VM process above this many descriptors starts relief. Far below any limit, so the relief
    /// exec (which itself opens vsock connections) always has room.
    static let vmProcessReliefDescriptors = 24_576
    static let systemReliefFraction = 0.4
    static let vmProcessCriticalDescriptors = 65_536
    static let systemCriticalFraction = 0.7

    static func level(of sample: HostFileTableSample) -> Level {
        if sample.systemFraction >= systemCriticalFraction
            || sample.largestVMProcess >= vmProcessCriticalDescriptors
        {
            return .critical
        }
        if sample.systemFraction >= systemReliefFraction
            || sample.largestVMProcess >= vmProcessReliefDescriptors
        {
            return .relieve
        }
        return .normal
    }

    /// Read the file table now. `nil` when the kernel counters cannot be read.
    static func sample() -> HostFileTableSample? {
        guard let open = sysctlInt("kern.num_files"), let max = sysctlInt("kern.maxfiles") else {
            return nil
        }
        return HostFileTableSample(
            openFiles: open, maxFiles: max,
            vmProcessDescriptors: virtualizationProcessDescriptors().sorted(by: >))
    }

    private static func sysctlInt(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return Int(value)
    }

    private static let virtualizationProcessSuffix = "/com.apple.Virtualization.VirtualMachine"

    /// Descriptor counts of this user's Virtualization VM processes (same-user `proc_pidinfo` needs
    /// no privilege). A process that exits mid-scan is skipped.
    private static func virtualizationProcessDescriptors() -> [Int] {
        let uid = getuid()
        let bytes = proc_listpids(UInt32(PROC_UID_ONLY), uid, nil, 0)
        guard bytes > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(bytes) / MemoryLayout<pid_t>.stride + 16)
        let filled = pids.withUnsafeMutableBytes {
            proc_listpids(UInt32(PROC_UID_ONLY), uid, $0.baseAddress, Int32($0.count))
        }
        guard filled > 0 else { return [] }
        var counts: [Int] = []
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        for pid in pids.prefix(Int(filled) / MemoryLayout<pid_t>.stride) where pid > 0 {
            let length = proc_pidpath(pid, &path, UInt32(path.count))
            guard length > 0,
                String(cString: path).hasSuffix(virtualizationProcessSuffix),
                let count = descriptorCount(of: pid)
            else { continue }
            counts.append(count)
        }
        return counts
    }

    private static func descriptorCount(of pid: pid_t) -> Int? {
        // With no buffer the call returns an upper bound; a second call fills what is really open.
        let estimate = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard estimate > 0 else { return nil }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(estimate) / stride + 64)
        let filled = fds.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard filled > 0 else { return nil }
        return Int(filled) / stride
    }
}

/// Spacing and cadence decisions for the pressure loop, free of the clock, the host and the guests
/// so they can be driven by a fake sampler and clock.
///
/// Guests re-cache 77k-200k inodes a minute (2026-10-25), so at critical level a 60 s relief spacing
/// let the table go 58% -> 95% -> 100% while only a "spaced" line was logged. Critical relief
/// therefore uses a short floor, warning-level relief keeps the long spacing, and the loop polls
/// faster for as long as the table is past the relief threshold.
struct FileTableReliefGovernor: Sendable, Equatable {
    enum Action: Equatable {
        /// Relieve now.
        case relieve
        /// A relief ran too recently; `remaining` is how long until the next one is allowed.
        case skipped(remaining: Duration)
    }

    /// Spacing between reliefs at the relief (warning) level.
    var warningSpacing: Duration = ContainerizationWorkspaceEngine.fileTableReliefSpacing
    /// Floor between reliefs at critical level.
    var criticalSpacing: Duration = ContainerizationWorkspaceEngine.fileTableCriticalReliefSpacing
    var normalCadence: Duration = ContainerizationWorkspaceEngine.fileTablePressureCadence
    var fastCadence: Duration = ContainerizationWorkspaceEngine.fileTablePressureFastCadence
    /// When the last relief finished (its settled reading included), so spacing counts from there.
    private(set) var lastRelief: ContinuousClock.Instant?

    /// Whether a relief at `level` may run at `now`. `nil` at `.normal`, which never relieves.
    func decide(level: HostFileTablePressure.Level, now: ContinuousClock.Instant) -> Action? {
        guard level != .normal else { return nil }
        guard let last = lastRelief else { return .relieve }
        let spacing = level == .critical ? criticalSpacing : warningSpacing
        let remaining = spacing - (now - last)
        return remaining > .zero ? .skipped(remaining: remaining) : .relieve
    }

    mutating func recordRelief(at instant: ContinuousClock.Instant) { lastRelief = instant }

    /// How long to wait before the next reading: fast while past the relief threshold, normal once
    /// back under it (or when the table could not be read).
    func nextCadence(after sample: HostFileTableSample?) -> Duration {
        guard let sample, HostFileTablePressure.level(of: sample) != .normal else { return normalCadence }
        return fastCadence
    }
}

/// One pass of the pressure loop, with every outside effect injected.
struct FileTablePressureMonitor: Sendable {
    enum Event: Equatable {
        /// Relief is starting.
        case pressure(level: HostFileTablePressure.Level, sample: HostFileTableSample)
        /// A relief was due but skipped for spacing.
        case skipped(
            level: HostFileTablePressure.Level, remaining: Duration, sample: HostFileTableSample)
        /// Relief ran. `immediate` was read right after the exec returned, before Virtualization
        /// closed the host descriptors; `settled` after the settle delay. Decisions use `settled`.
        case relieved(guests: String, immediate: HostFileTableSample?, settled: HostFileTableSample?)
        /// The settled reading is still critical.
        case stillCritical(immediate: HostFileTableSample?, settled: HostFileTableSample)
    }

    var governor = FileTableReliefGovernor()
    var settleDelay: Duration = ContainerizationWorkspaceEngine.fileTableReliefSettleDelay
    var sampler: @Sendable () -> HostFileTableSample?
    var clock: @Sendable () -> ContinuousClock.Instant
    var sleep: @Sendable (Duration) async -> Void
    /// Drops the guests' caches and returns a one-line summary of the outcome.
    var relieve: @Sendable () async -> String
    var emit: @Sendable (Event) -> Void

    /// Take a reading, relieve if due, and return how long to wait before the next pass.
    mutating func pass() async -> Duration {
        guard let sample = sampler() else { return governor.normalCadence }
        let level = HostFileTablePressure.level(of: sample)
        switch governor.decide(level: level, now: clock()) {
        case nil:
            return governor.nextCadence(after: sample)
        case .skipped(let remaining)?:
            emit(.skipped(level: level, remaining: remaining, sample: sample))
            return governor.nextCadence(after: sample)
        case .relieve?:
            emit(.pressure(level: level, sample: sample))
            let guests = await relieve()
            let immediate = sampler()
            await sleep(settleDelay)
            let settled = sampler()
            governor.recordRelief(at: clock())
            emit(.relieved(guests: guests, immediate: immediate, settled: settled))
            if let settled, HostFileTablePressure.level(of: settled) == .critical {
                emit(.stillCritical(immediate: immediate, settled: settled))
            }
            // The settled reading decides the cadence; fall back to what was read before.
            return governor.nextCadence(after: settled ?? immediate ?? sample)
        }
    }
}

extension ContainerizationWorkspaceEngine {
    /// How often the table is read while it is under the relief threshold.
    static let fileTablePressureCadence: Duration = .seconds(15)
    /// How often it is read while the last reading was past the relief threshold, until it drops
    /// back under. Guests refill 77k-200k files a minute, faster than the normal cadence.
    static let fileTablePressureFastCadence: Duration = .seconds(3)
    /// Minimum time between reliefs at the relief (warning) level. Spaced out so a pressure source
    /// the engine cannot relieve (a macOS guest, another app) does not turn into an exec storm.
    static let fileTableReliefSpacing: Duration = .seconds(60)
    /// Minimum time between reliefs at critical level. Short, because a critical table can fill in
    /// seconds, but not zero: each relief is an exec that dials every live guest.
    static let fileTableCriticalReliefSpacing: Duration = .seconds(10)
    /// How long after a relief the "settled" reading is taken. Virtualization closes the host
    /// descriptors some time after the guest forgets its inodes; a reading taken at once (about
    /// 0.2 s) showed VM descriptors 75,832 -> 73,993 when the guest had dropped 203,956 -> 966.
    static let fileTableReliefSettleDelay: Duration = .seconds(2)
    /// Guests caching fewer inodes than this are left alone: dropping them frees little and costs
    /// the guest its warm cache.
    static let guestInodeReliefThreshold = 8_192
    static let guestInodeReliefDeadlineSeconds: TimeInterval = 15

    /// The in-guest watcher's cap file (hydrangeaos-init, `inode_cap.rs`). The watcher drops a
    /// guest's caches by itself once the inode count passes this cap (default 16,384; `0` disables
    /// it), 5 s cooldown, 2 s floor. The host writes the file to retune a live guest; the relief
    /// script below reads it so a host-forced drop never waits for more inodes than the guest's own
    /// watcher would tolerate.
    static let guestInodeCapFile = "/run/hydrangeaos/inode-cap"

    /// Foreground only, with no loops or appends: the agent image's `/bin/sh` (hydrashell) handles
    /// this form (verified 2026-10-17) but not a backgrounded loop. Drops when the count exceeds
    /// the host floor (`guestInodeReliefThreshold`) or a non-zero guest cap. Prints
    /// `host:<before>-><after>` when the host side dropped, `kept:<before>` when it did not (no
    /// spaces, so the engine's space-to-arrow rewrite leaves it alone). The file is read only if it
    /// exists: stderr is merged into the captured output.
    static var guestInodeReliefScript: String {
        "n=$(cut -f1 /proc/sys/fs/inode-nr); c=0; "
            + "if [ -r \(guestInodeCapFile) ]; then c=$(cut -f1 \(guestInodeCapFile)); fi; "
            + "d=0; if [ \"$n\" -gt \(guestInodeReliefThreshold) ]; then d=1; fi; "
            + "if [ \"$c\" -gt 0 ]; then if [ \"$n\" -gt \"$c\" ]; then d=1; fi; fi; "
            + "if [ \"$d\" -eq 1 ]; then echo 2 > /proc/sys/vm/drop_caches; "
            + "echo \"host:$n->$(cut -f1 /proc/sys/fs/inode-nr)\"; else echo \"kept:$n\"; fi"
    }

    /// Start the pressure loop if it isn't running. It stops itself once no container is live and
    /// restarts with the next start. Idempotent.
    func startFileTablePressureLoopIfNeeded() {
        guard fileTablePressureLoop == nil else { return }
        fileTablePressureLoop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let next = await self.checkFileTablePressure() else { return }
                try? await Task.sleep(for: next)
            }
        }
    }

    /// One pass. Returns how long to wait before the next one, or `nil` (and clears the loop) when
    /// nothing is live.
    private func checkFileTablePressure() async -> Duration? {
        if live.isEmpty {
            fileTablePressureLoop = nil
            return nil
        }
        var monitor = FileTablePressureMonitor(
            governor: fileTableReliefGovernor,
            sampler: { HostFileTablePressure.sample() },
            clock: { ContinuousClock.now },
            sleep: { _ = try? await Task.sleep(for: $0) },
            relieve: { [weak self] in
                guard let self else { return "engine-gone" }
                let results = await self.relieveGuestInodeCaches()
                return results.map { "\($0.name):\($0.result)" }.joined(separator: ",")
            },
            emit: { [log = configuration.log] in Self.logFileTable($0, to: log) })
        let next = await monitor.pass()
        fileTableReliefGovernor = monitor.governor
        return next
    }

    /// Drop each live guest's dentry and inode caches when it holds more than the threshold, all
    /// guests at once, each bounded so a wedged guest cannot hold the pass. The guests are not
    /// ordered: the cached-file count is only known inside the guest, and running them together
    /// finishes sooner than any ordering would.
    private func relieveGuestInodeCaches() async -> [(name: String, result: String)] {
        let names = Array(live.keys).sorted()
        let script = Self.guestInodeReliefScript
        return await withTaskGroup(of: (String, String).self) { group in
            for name in names {
                group.addTask {
                    let outcome = await withCancellingTimeout(Self.guestInodeReliefDeadlineSeconds) {
                        await self.runCapturing(name: name, argv: ["/bin/sh", "-c", script])
                    }
                    guard let outcome else { return (name, "timeout-or-stopped") }
                    guard outcome.exitCode == 0 else { return (name, "exit \(outcome.exitCode)") }
                    let counts = outcome.output.trimmingCharacters(in: .whitespacesAndNewlines)
                    return (name, counts.replacingOccurrences(of: " ", with: "->"))
                }
            }
            var results: [(name: String, result: String)] = []
            for await (name, result) in group { results.append((name, result)) }
            return results.sorted { $0.name < $1.name }
        }
    }

    private static func logFileTable(_ event: FileTablePressureMonitor.Event, to log: WorkspaceLog) {
        switch event {
        case .pressure(let level, let sample):
            logFileTable(level == .critical ? "pressure_critical" : "pressure_relieve", sample, to: log)
        case .skipped(let level, let remaining, let sample):
            let name = level == .critical ? "critical" : "relieve"
            let message: WorkspaceLog.Message =
                "file_table relief_skipped level=\(name, privacy: .public) remaining_s=\(seconds(remaining), privacy: .public) percent=\(percent(sample), privacy: .public) open=\(sample.openFiles, privacy: .public) largest_vm=\(sample.largestVMProcess, privacy: .public)"
            if level == .critical { log.error(message) } else { log.notice(message) }
        case .relieved(let guests, let immediate, let settled):
            let settle = seconds(fileTableReliefSettleDelay)
            log.notice(
                "file_table relief guests=\(guests, privacy: .public) settle_s=\(settle, privacy: .public) open_immediate=\(immediate?.openFiles ?? -1, privacy: .public) percent_immediate=\(immediate.map(percent) ?? -1, privacy: .public) largest_vm_immediate=\(immediate?.largestVMProcess ?? -1, privacy: .public) open_settled=\(settled?.openFiles ?? -1, privacy: .public) percent_settled=\(settled.map(percent) ?? -1, privacy: .public) largest_vm_settled=\(settled?.largestVMProcess ?? -1, privacy: .public)"
            )
        case .stillCritical(let immediate, let settled):
            let vmsSettled = settled.vmProcessDescriptors.map(String.init).joined(separator: ",")
            let vmsImmediate =
                immediate.map { $0.vmProcessDescriptors.map(String.init).joined(separator: ",") } ?? ""
            log.error(
                "file_table pressure_critical_after_relief open_immediate=\(immediate?.openFiles ?? -1, privacy: .public) percent_immediate=\(immediate.map(percent) ?? -1, privacy: .public) open_settled=\(settled.openFiles, privacy: .public) max=\(settled.maxFiles, privacy: .public) percent_settled=\(percent(settled), privacy: .public) vm_process_fds_immediate=\(vmsImmediate, privacy: .public) vm_process_fds_settled=\(vmsSettled, privacy: .public)"
            )
        }
    }

    private static func percent(_ sample: HostFileTableSample) -> Int {
        Int((sample.systemFraction * 100).rounded())
    }

    private static func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    private static func logFileTable(
        _ event: String, _ sample: HostFileTableSample, to log: WorkspaceLog
    ) {
        let vms = sample.vmProcessDescriptors.map(String.init).joined(separator: ",")
        let message: WorkspaceLog.Message =
            "file_table \(event, privacy: .public) open=\(sample.openFiles, privacy: .public) max=\(sample.maxFiles, privacy: .public) percent=\(percent(sample), privacy: .public) vm_process_fds=\(vms, privacy: .public)"
        if event.hasPrefix("pressure_critical") {
            log.fault(message)
        } else {
            log.error(message)
        }
    }
}
#endif
