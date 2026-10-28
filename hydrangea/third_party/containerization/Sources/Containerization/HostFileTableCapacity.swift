//===----------------------------------------------------------------------===//
// Copyright © 2025-2026 Apple Inc. and the Containerization project authors.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//   https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//===----------------------------------------------------------------------===//

// [Nucleic vendored patch] — patch #23 (see PATCHES.md). This whole file is Nucleic's.

import Foundation
import Logging

#if canImport(Darwin)
import Darwin
#endif

/// A host-side vsock dial was refused because the host's file table is too full for
/// Virtualization to create the socket pair a connection needs.
///
/// `-[VZVirtioSocketDevice connectToPort:completionHandler:]` calls `socketpair(2)` and, on any
/// failure other than EINTR (EMFILE/ENFILE included), calls `Base::report_fixme_and_trap`: it
/// deliberately traps the whole process (EXC_BREAKPOINT), which is how the app died twice on
/// 2026-10-25 with the system table at 95-100% of `kern.maxfiles`. Refusing the dial here turns that
/// into an ordinary failed command. The error is *retryable*: the table drains once the host's
/// virtio-fs descriptors are released, and the same dial succeeds later.
public struct HostFileTableExhausted: Error, Sendable, Equatable, CustomStringConvertible, LocalizedError {
    /// Which budget was short.
    public enum Scope: String, Sendable, Equatable {
        /// The system-wide table (`kern.num_files` against `kern.maxfiles`).
        case system
        /// This process's descriptor limit (open descriptors against the effective `RLIMIT_NOFILE`).
        case process
    }

    public let scope: Scope
    /// `kern.num_files` (open files, system-wide) when measured.
    public let systemOpen: Int
    /// `kern.maxfiles` (system-wide ceiling).
    public let systemMax: Int
    /// This process's open descriptor count (an upper bound; see ``HostFileTableCapacity``).
    public let processOpen: Int
    /// This process's effective descriptor ceiling: `min(RLIMIT_NOFILE soft, kern.maxfilesperproc)`.
    public let processLimit: Int

    /// Always true: a retry after the host sheds descriptors succeeds.
    public var isRetryable: Bool { true }

    public var systemMargin: Int { systemMax - systemOpen }
    public var processMargin: Int { processLimit - processOpen }

    public var description: String {
        switch scope {
        case .system:
            return
                "host file table nearly full (\(systemOpen) of \(systemMax) open, \(systemMargin) free, need \(HostFileTableCapacity.minimumSystemMargin)); refused the VM connection to avoid a Virtualization crash — retry shortly"
        case .process:
            return
                "process file descriptors nearly exhausted (\(processOpen) of \(processLimit) used, \(processMargin) free, need \(HostFileTableCapacity.minimumProcessMargin)); refused the VM connection to avoid a Virtualization crash — retry shortly"
        }
    }

    public var errorDescription: String? { description }
}

/// Free-capacity probe run immediately before a host-initiated vsock dial.
///
/// Cost model: it runs per dial, so it is allocation-free and syscall-light — one `sysctl(2)` for
/// `kern.num_files` (fresh every time, via a cached MIB), one `getrlimit(2)`, and one
/// `proc_pidinfo(PROC_PIDLISTFDS)` size query. `kern.maxfiles` and `kern.maxfilesperproc` only change
/// through `sysctl -w`, so they are read once and cached.
///
/// Process descriptor count: `proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, nil, 0)` with no buffer
/// returns the byte size of the table up to the highest open descriptor, so `size / sizeof(proc_fdinfo)`
/// is an upper bound of the open count (exact when the table has no holes). It was chosen over reading
/// `/dev/fd`, which opens a directory descriptor and allocates; an upper bound only ever errs towards
/// refusing a dial that a later retry will accept, never towards the crash.
public enum HostFileTableCapacity {
    /// Refuse when fewer than this many entries are free in the system file table.
    ///
    /// Rationale: the table is `kern.maxfiles` = 245,760 and the Darwin engine's relief loop reacts to
    /// 40% (relief) / 70% (critical) at a 15 s sample, but guests re-cached 77k-200k inodes a minute
    /// in the 2026-10-25 crashes, so a single sample can lag by tens of thousands of files. 8,192 (~3.3%)
    /// is a floor for "the table is effectively gone": a dial needs only a handful of descriptors, so
    /// this is deliberately far above the dial's own need and well below the table's normal operating
    /// range (it never fires below ~96.7% full), keeping false refusals out of healthy hosts.
    public static let minimumSystemMargin = 8_192

    /// Refuse when fewer than this many descriptors are free under this process's own limit.
    ///
    /// Rationale: a dial needs a socket pair (2) plus the connection's fd, and the app opens
    /// descriptors concurrently (sockets, transcript files, mirrors); 1,024 leaves headroom for that
    /// burst while being small against the raised limit (the app lifts `RLIMIT_NOFILE`) and large
    /// against the dial's own few.
    public static let minimumProcessMargin = 1_024

    /// One reading of the host's descriptor budgets.
    public struct Sample: Sendable, Equatable {
        public var systemOpen: Int
        public var systemMax: Int
        public var processOpen: Int
        public var processLimit: Int

        public init(systemOpen: Int, systemMax: Int, processOpen: Int, processLimit: Int) {
            self.systemOpen = systemOpen
            self.systemMax = systemMax
            self.processOpen = processOpen
            self.processLimit = processLimit
        }
    }

    /// Why a live sample could not be taken.
    public struct SampleFailure: Error, Sendable, Equatable, CustomStringConvertible {
        public let what: String
        public let errnoValue: Int32
        public init(_ what: String, errno errnoValue: Int32 = 0) {
            self.what = what
            self.errnoValue = errnoValue
        }
        public var description: String { errnoValue == 0 ? what : "\(what) (errno \(errnoValue))" }
    }

    /// Throws ``HostFileTableExhausted`` when either margin is thin. A sampler failure **fails open**:
    /// it logs a warning and returns, so a sysctl hiccup can never block dials (the guardrail is a
    /// crash preventer, not a gate on correctness).
    ///
    /// - Parameters:
    ///   - sampler: injectable for tests; defaults to the live reading.
    ///   - logger: receives the fail-open warning.
    public static func checkDialCapacity(
        sampler: () throws -> Sample = { try liveSample() },
        logger: Logger? = nil
    ) throws {
        let sample: Sample
        do {
            sample = try sampler()
        } catch {
            (logger ?? Logger(label: "com.apple.containerization.HostFileTableCapacity")).warning(
                "host file-table probe failed; allowing the dial",
                metadata: ["error": "\(error)"]
            )
            return
        }
        try evaluate(sample)
    }

    /// The threshold arithmetic alone (system first: it is the one that has crashed the app).
    public static func evaluate(_ sample: Sample) throws {
        if sample.systemMax - sample.systemOpen < minimumSystemMargin {
            throw HostFileTableExhausted(
                scope: .system, systemOpen: sample.systemOpen, systemMax: sample.systemMax,
                processOpen: sample.processOpen, processLimit: sample.processLimit)
        }
        if sample.processLimit - sample.processOpen < minimumProcessMargin {
            throw HostFileTableExhausted(
                scope: .process, systemOpen: sample.systemOpen, systemMax: sample.systemMax,
                processOpen: sample.processOpen, processLimit: sample.processLimit)
        }
    }

    #if canImport(Darwin)
    /// MIB for `kern.num_files`, resolved once so each probe is a single `sysctl(2)` with no string
    /// lookup. (`kern.num_files` is read-only and its OID is stable for the life of the process.)
    private static let numFilesMIB: [Int32]? = mib(named: "kern.num_files")

    /// `kern.maxfiles` and `kern.maxfilesperproc` are root-writable sysctls that no one changes while
    /// the app runs; cache them. `nil` when unreadable (the probe then fails open).
    private static let maxFiles: Int? = readInt32(named: "kern.maxfiles")
    private static let maxFilesPerProc: Int? = readInt32(named: "kern.maxfilesperproc")

    private static func mib(named name: String) -> [Int32]? {
        var length = 4
        var mib = [Int32](repeating: 0, count: length)
        guard sysctlnametomib(name, &mib, &length) == 0 else { return nil }
        return Array(mib[0..<length])
    }

    private static func readInt32(named name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return Int(value)
    }

    /// Take a live reading. Throws ``SampleFailure`` when a value cannot be read.
    public static func liveSample() throws -> Sample {
        guard var mib = numFilesMIB else { throw SampleFailure("sysctlnametomib kern.num_files failed") }
        var open: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let mibCount = u_int(mib.count)  // read before `&mib`: overlapping access otherwise
        guard sysctl(&mib, mibCount, &open, &size, nil, 0) == 0 else {
            throw SampleFailure("sysctl kern.num_files failed", errno: errno)
        }
        guard let systemMax = maxFiles, systemMax > 0 else { throw SampleFailure("kern.maxfiles unreadable") }

        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else {
            throw SampleFailure("getrlimit RLIMIT_NOFILE failed", errno: errno)
        }
        // The kernel caps a descriptor number at min(soft rlimit, kern.maxfilesperproc); an
        // unlimited (RLIM_INFINITY, clamped here) soft limit therefore means kern.maxfilesperproc.
        var processLimit = Int(clamping: limit.rlim_cur)
        if let perProc = maxFilesPerProc, perProc > 0 { processLimit = min(processLimit, perProc) }
        // Nothing real is this large: the limit is unlimited and kern.maxfilesperproc was unreadable.
        guard processLimit < Int(Int32.max) else { throw SampleFailure("no process descriptor ceiling") }

        let bytes = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes >= 0 else { throw SampleFailure("proc_pidinfo PROC_PIDLISTFDS failed", errno: errno) }
        let processOpen = Int(bytes) / MemoryLayout<proc_fdinfo>.size

        return Sample(systemOpen: Int(open), systemMax: systemMax, processOpen: processOpen, processLimit: processLimit)
    }
    #else
    /// Descriptor budgets are only probed on Darwin (the Virtualization trap is Darwin-only); other
    /// platforms report a sample failure, which fails open.
    public static func liveSample() throws -> Sample {
        throw SampleFailure("host file-table probe is Darwin-only")
    }
    #endif
}
