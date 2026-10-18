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

extension ContainerizationWorkspaceEngine {
    static let fileTablePressureCadence: Duration = .seconds(15)
    /// Relief is spaced out so a pressure source the engine cannot relieve (a macOS guest, another
    /// app) does not turn into an exec storm.
    static let fileTableReliefSpacing: Duration = .seconds(60)
    /// Guests caching fewer inodes than this are left alone: dropping them frees little and costs
    /// the guest its warm cache.
    static let guestInodeReliefThreshold = 8_192
    static let guestInodeReliefDeadlineSeconds: TimeInterval = 15

    /// Foreground only, with no loops or appends: the agent image's `/bin/sh` (hydrashell) handles
    /// this form (verified 2026-10-17) but not a backgrounded loop. Prints "<before> <after>".
    static var guestInodeReliefScript: String {
        "n=$(cut -f1 /proc/sys/fs/inode-nr); "
            + "if [ \"$n\" -gt \(guestInodeReliefThreshold) ]; then echo 2 > /proc/sys/vm/drop_caches; fi; "
            + "echo \"$n $(cut -f1 /proc/sys/fs/inode-nr)\""
    }

    /// Start the pressure loop if it isn't running. It stops itself once no container is live and
    /// restarts with the next start. Idempotent.
    func startFileTablePressureLoopIfNeeded() {
        guard fileTablePressureLoop == nil else { return }
        fileTablePressureLoop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, await self.checkFileTablePressure() else { return }
                try? await Task.sleep(for: Self.fileTablePressureCadence)
            }
        }
    }

    /// One pass. Returns `false` (and clears the loop) when nothing is live.
    private func checkFileTablePressure() async -> Bool {
        if live.isEmpty {
            fileTablePressureLoop = nil
            return false
        }
        guard let sample = HostFileTablePressure.sample() else { return true }
        let level = HostFileTablePressure.level(of: sample)
        guard level != .normal else { return true }
        if let last = lastFileTableRelief, ContinuousClock.now - last < Self.fileTableReliefSpacing {
            if level == .critical { logFileTable("pressure_critical_spaced", sample) }
            return true
        }
        lastFileTableRelief = .now
        logFileTable(level == .critical ? "pressure_critical" : "pressure_relieve", sample)

        let results = await relieveGuestInodeCaches()
        let summary = results.map { "\($0.name):\($0.result)" }.joined(separator: ",")
        let after = HostFileTablePressure.sample()
        configuration.log.notice(
            "file_table relief guests=\(summary, privacy: .public) open_after=\(after?.openFiles ?? -1, privacy: .public) largest_vm_after=\(after?.largestVMProcess ?? -1, privacy: .public)")
        if let after, HostFileTablePressure.level(of: after) == .critical {
            logFileTable("pressure_critical_after_relief", after)
        }
        return true
    }

    /// Drop each live guest's dentry and inode caches when it holds more than the threshold, all
    /// guests at once, each bounded so a wedged guest cannot hold the pass.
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

    private func logFileTable(_ event: String, _ sample: HostFileTableSample) {
        let percent = Int((sample.systemFraction * 100).rounded())
        let vms = sample.vmProcessDescriptors.map(String.init).joined(separator: ",")
        let message: WorkspaceLog.Message =
            "file_table \(event, privacy: .public) open=\(sample.openFiles, privacy: .public) max=\(sample.maxFiles, privacy: .public) percent=\(percent, privacy: .public) vm_process_fds=\(vms, privacy: .public)"
        if event.hasPrefix("pressure_critical") {
            configuration.log.fault(message)
        } else {
            configuration.log.error(message)
        }
    }
}
#endif
