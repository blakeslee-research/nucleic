import Foundation
import HydrangeaCore
import HydrangeaNode
#if canImport(os)
import os
#endif
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Sample

/// One reading of the process, every field optional because each platform exposes a different
/// subset (and a read can fail).
public struct ProcessFootprintSample: Sendable, Equatable {
    /// Darwin: `task_vm_info.phys_footprint`, the figure jetsam and Activity Monitor count.
    /// Linux: the resident set from `/proc/self/statm`, which has no separate footprint.
    public var footprintBytes: UInt64?
    public var residentBytes: UInt64?
    public var threadCount: Int?
    public var openDescriptors: Int?
    /// Darwin `task_vm_info` split, to attribute the gap between RSS and footprint: `phys_footprint`
    /// (the same figure as `footprintBytes`), anonymous `internal` pages, file-backed `external`
    /// pages, `reusable` pages malloc has not returned, and `compressed` pages. Nil elsewhere
    /// (the line prints 0).
    public var physFootprintBytes: UInt64?
    public var internalBytes: UInt64?
    public var externalBytes: UInt64?
    public var reusableBytes: UInt64?
    public var compressedBytes: UInt64?
    /// `FileDescriptorLimit.DescriptorBreakdown.summary`, taken only when ``openDescriptors`` is
    /// at or above ``SystemProcessFootprintSampler/descriptorBreakdownThreshold``. Nil below it
    /// and where the platform has no listing; the line then carries no breakdown.
    public var descriptorBreakdown: String?

    public init(
        footprintBytes: UInt64? = nil, residentBytes: UInt64? = nil, threadCount: Int? = nil,
        openDescriptors: Int? = nil, physFootprintBytes: UInt64? = nil, internalBytes: UInt64? = nil,
        externalBytes: UInt64? = nil, reusableBytes: UInt64? = nil, compressedBytes: UInt64? = nil,
        descriptorBreakdown: String? = nil
    ) {
        self.descriptorBreakdown = descriptorBreakdown
        self.footprintBytes = footprintBytes
        self.residentBytes = residentBytes
        self.threadCount = threadCount
        self.openDescriptors = openDescriptors
        self.physFootprintBytes = physFootprintBytes
        self.internalBytes = internalBytes
        self.externalBytes = externalBytes
        self.reusableBytes = reusableBytes
        self.compressedBytes = compressedBytes
    }
}

/// The process reads, behind a protocol so a test can script them.
public protocol ProcessFootprintSampling: Sendable {
    func sample() -> ProcessFootprintSample
    /// The memory figures alone, for the 1 s peak sampler: no thread or descriptor walk. Defaults
    /// to the whole `sample()`.
    func memorySample() -> ProcessFootprintSample
}

extension ProcessFootprintSampling {
    public func memorySample() -> ProcessFootprintSample { sample() }
}

// MARK: - High-water marks

/// The largest value of each figure seen since the reporter started. Cumulative: a mark never
/// falls, so a spike between two 60 s samples that left a queue counter behind still shows.
public struct ProcessFootprintHighWater: Sendable, Equatable {
    public var footprintBytes: UInt64 = 0
    public var residentBytes: UInt64 = 0
    public var threadCount = 0
    public var openDescriptors = 0
    public var queuedBytes = 0
    public var laneOutboxBytes = 0
    public var connectionBacklogBytes = 0
    public var transportBufferedBytes = 0
    /// The active tasks (`HydrangeaActiveTasks.summary`) when `footprintBytes` was last raised;
    /// `none` when nothing was registered.
    public var footprintBy = "none"

    public init() {}

    mutating func absorb(
        _ sample: ProcessFootprintSample, _ queues: HydrangeaQueueDiagnostics?,
        activeTasks: @autoclosure () -> String = "none"
    ) {
        if let footprint = sample.footprintBytes, footprint > footprintBytes {
            footprintBy = activeTasks()
        }
        footprintBytes = max(footprintBytes, sample.footprintBytes ?? 0)
        residentBytes = max(residentBytes, sample.residentBytes ?? 0)
        threadCount = max(threadCount, sample.threadCount ?? 0)
        openDescriptors = max(openDescriptors, sample.openDescriptors ?? 0)
        guard let queues else { return }
        queuedBytes = max(queuedBytes, queues.totalQueuedBytes)
        // The outbox's own peak counts too: it was reached between two samples.
        laneOutboxBytes = max(laneOutboxBytes, queues.laneOutboxPendingBytes, queues.laneOutboxPeakBytes)
        connectionBacklogBytes = max(connectionBacklogBytes, queues.connectionBacklogBytes)
        transportBufferedBytes = max(transportBufferedBytes, queues.transportBufferedBytes)
    }
}

// MARK: - Line format

public enum ProcessFootprintLineFormat {
    /// The lines logged per sample. Sizes are bytes, an unreadable figure is `n/a`, and the
    /// queue fields are `queues=unavailable` until the Hydrangea node has started.
    ///
    /// Line 1, the core process fields (what ``render(sample:queues:highWater:)`` returns):
    ///
    ///     process footprint: footprintBytes=… rssBytes=… threads=… fds=… | outboxes=… outboxFrames=…
    ///     outboxBytes=… outboxPeakBytes=… conns=… connBacklogBytes=… transportBufferedBytes=…
    ///     shed=… paused=… queuedBytes=… topLanes=[lane>peer:BYTESB/FRAMESf,…] topPeers=[peer:BYTESB,…]
    ///     kinds=[kind=BYTES,…] outboxReservedBytes=… outboxesParked=… | highWaterBy=<tasks>
    ///     | highWater footprintBytes=… rssBytes=… threads=… fds=… queuedBytes=… outboxBytes=…
    ///     connBacklogBytes=… transportBufferedBytes=…
    ///
    /// Line 2, always, the memo and diagnostic fields:
    ///
    ///     process footprint detail: closureMemoHits=… … closureMemoMissBy=[…] … strictHeadsMemoMissBy=[…]
    ///     headsCommits=… headsCoalesced=… snapshotMemoHits=… ledgerWrites=… | fdBreakdown …
    ///     | footprintSplit physFootprintBytes=… internalBytes=… externalBytes=… reusableBytes=…
    ///     compressedBytes=…
    ///
    /// Line 3, only when a lane has reset or re-attached: `process footprint lanes: laneResets=[…]`.
    ///
    /// Every line is under ``lineLimit`` by construction (1037 K: the one line had grown to ~1000
    /// characters and the unified log cut it at `<…>` whenever `highWaterBy` named two tasks). A
    /// list field gives up trailing entries for `+N more`, longest list first, and `highWaterBy`
    /// is capped to ``highWaterByLimit`` characters; the scalar core fields are never cut.
    public static func render(
        sample: ProcessFootprintSample, queues: HydrangeaQueueDiagnostics?,
        highWater: ProcessFootprintHighWater
    ) -> String {
        renderLines(sample: sample, queues: queues, highWater: highWater)[0]
    }

    /// How many `laneResets` entries the lanes line keeps before `+N more`.
    public static let laneResetsShown = 4
    /// Every line is shorter than this.
    public static let lineLimit = 900
    /// How many characters of `highWaterBy` the core line keeps (whole task names, then `+N more`).
    public static let highWaterByLimit = 160
    /// Room the detail line holds back for `fdBreakdown` before the memo fields take the rest.
    static let breakdownReserve = 220
    /// The second line's prefix.
    public static let detailLinePrefix = "process footprint detail:"
    /// The lanes line's prefix.
    public static let lanesLinePrefix = "process footprint lanes:"

    /// The core line, the detail line, and (when any lane has reset) the lanes line, in that
    /// order. The first is what ``render(sample:queues:highWater:)`` returns. `queues.laneResets`
    /// is shown in the order it arrives (the reporter ranks it by recency first).
    public static func renderLines(
        sample: ProcessFootprintSample, queues: HydrangeaQueueDiagnostics?,
        highWater: ProcessFootprintHighWater
    ) -> [String] {
        func value<T>(_ number: T?) -> String { number.map { "\($0)" } ?? "n/a" }
        let process = "footprintBytes=\(value(sample.footprintBytes)) rssBytes=\(value(sample.residentBytes)) "
            + "threads=\(value(sample.threadCount)) fds=\(value(sample.openDescriptors))"
        // The node's summary is one string; the memo fields belong on the detail line and
        // `laneResets` on its own, so both come out of the copy the core line reads.
        var coreQueues = queues
        coreQueues?.closureMemo = nil
        coreQueues?.strictHeadsMemo = nil
        coreQueues?.laneResets = []
        let queueFields = coreQueues?.summary ?? "queues=unavailable"
        let laneResets = queues.flatMap { splitLaneResets($0.summary).laneResets }

        let marks = "footprintBytes=\(highWater.footprintBytes) rssBytes=\(highWater.residentBytes) "
            + "threads=\(highWater.threadCount) fds=\(highWater.openDescriptors) "
            + "queuedBytes=\(highWater.queuedBytes) outboxBytes=\(highWater.laneOutboxBytes) "
            + "connBacklogBytes=\(highWater.connectionBacklogBytes) "
            + "transportBufferedBytes=\(highWater.transportBufferedBytes)"
        let by = cappedHighWaterBy(highWater.footprintBy)
        let core = shortenLists(
            "process footprint: \(process) | \(queueFields) | highWaterBy=\(by) | highWater \(marks)",
            to: lineLimit)

        // The split reads 0 where there is no `task_vm_info`.
        let split = "footprintSplit physFootprintBytes=\(sample.physFootprintBytes ?? 0) "
            + "internalBytes=\(sample.internalBytes ?? 0) externalBytes=\(sample.externalBytes ?? 0) "
            + "reusableBytes=\(sample.reusableBytes ?? 0) compressedBytes=\(sample.compressedBytes ?? 0)"
        let memo = [queues?.closureMemo?.summary, queues?.strictHeadsMemo?.summary]
            .compactMap { $0 }.joined(separator: " ")
        // The memo fields and the split are fixed; `fdBreakdown` (present only above the sampler's
        // descriptor threshold) takes what room is left, between them on the line.
        // A breakdown reserves up to ``breakdownReserve`` characters, so memo miss reasons never
        // crowd it out entirely.
        let reserve = sample.descriptorBreakdown.map {
            min($0.count + " | fdBreakdown ".count, breakdownReserve)
        } ?? 0
        let memoShown = shortenLists(
            memo, to: max(1, lineLimit - detailLinePrefix.count - split.count - 8 - reserve))
        func detailLine(breakdown: String?) -> String {
            var parts: [String] = []
            if !memoShown.isEmpty { parts.append(memoShown) }
            if let breakdown { parts.append("fdBreakdown \(breakdown)") }
            parts.append(split)
            return "\(detailLinePrefix) \(parts.joined(separator: " | "))"
        }
        var detail = detailLine(breakdown: nil)
        if let text = sample.descriptorBreakdown {
            let room = lineLimit - 1 - detail.count - " | fdBreakdown ".count
            let fitted = fittedBreakdown(text, room: room)
            if !fitted.isEmpty { detail = detailLine(breakdown: fitted) }
        }
        var lines = [core, detail]
        if let laneResets {
            lines.append(shortenLists("\(lanesLinePrefix) \(laneResets)", to: lineLimit))
        }
        return lines
    }

    /// `highWaterBy` (the task names active when the footprint last peaked, `, `-separated, which
    /// may already end `+N more`) kept to whole names within ``highWaterByLimit`` characters, the
    /// dropped ones folded into one `+N more`.
    static func cappedHighWaterBy(_ summary: String) -> String {
        var names = summary.components(separatedBy: ", ")
        var more = 0
        if let last = names.last, last.hasPrefix("+"), last.hasSuffix(" more"),
            let count = Int(last.dropFirst().dropLast(" more".count))
        {
            more = count
            names.removeLast()
        }
        var kept: [String] = []
        var length = 0
        for name in names {
            let added = name.count + (kept.isEmpty ? 0 : 2)
            if !kept.isEmpty, length + added > highWaterByLimit {
                more += names.count - kept.count
                break
            }
            kept.append(name)
            length += added
        }
        if let only = kept.first, kept.count == 1, only.count > highWaterByLimit {
            kept[0] = String(only.prefix(highWaterByLimit - 1)) + "…"
        }
        var result = kept.joined(separator: ", ")
        if more > 0 { result += result.isEmpty ? "+\(more) more" : ", +\(more) more" }
        return result.isEmpty ? "none" : result
    }

    /// The descriptor breakdown cut to `room` characters: its lists shortened first, then words
    /// dropped for `+N more`. Empty when there is no room to say anything.
    static func fittedBreakdown(_ text: String, room: Int) -> String {
        guard room >= 24 else { return "" }
        let shortened = droppingListEntries(text, to: room + 1)
        if shortened.count <= room { return shortened }
        let words = shortened.split(separator: " ", omittingEmptySubsequences: true)
        var kept = words.count
        while kept > 1 {
            let candidate = words.prefix(kept).joined(separator: " ") + " +\(words.count - kept) more"
            if candidate.count <= room { return candidate }
            kept -= 1
        }
        return String(shortened.prefix(room - 1)) + "…"
    }

    /// ``droppingListEntries(_:to:)``, then, if the line is still too long (no list left to give),
    /// cut with an ellipsis rather than overrun the log's limit. Under `limit` characters always.
    static func shortenLists(_ line: String, to limit: Int) -> String {
        let shortened = droppingListEntries(line, to: limit)
        if shortened.count >= limit { return String(shortened.prefix(max(0, limit - 3))) + " …" }
        return shortened
    }

    /// `line` brought under `limit` characters, if its lists allow, by dropping trailing entries
    /// from its `[a,b,c]` lists, the list with the most text first, and folding them into
    /// `+N more` (an existing `+N more` entry is added to). A list never loses its last real
    /// entry, and nothing outside the brackets is touched.
    static func droppingListEntries(_ line: String, to limit: Int) -> String {
        var line = line
        while line.count >= limit {
            var best: (range: Range<String.Index>, entries: [String], more: Int)?
            var cursor = line.startIndex
            while let open = line[cursor...].firstIndex(of: "["),
                let close = line[open...].firstIndex(of: "]")
            {
                cursor = line.index(after: close)
                let inner = line.index(after: open)
                var entries = line[inner..<close].split(
                    separator: ",", omittingEmptySubsequences: true
                ).map(String.init)
                var more = 0
                if let last = entries.last, last.hasPrefix("+"), last.hasSuffix(" more"),
                    let count = Int(last.dropFirst().dropLast(" more".count))
                {
                    more = count
                    entries.removeLast()
                }
                guard entries.count >= 2 else { continue }
                let size = line.distance(from: inner, to: close)
                let bestSize = best.map { line.distance(from: $0.range.lowerBound, to: $0.range.upperBound) } ?? 0
                if size > bestSize { best = (inner..<close, entries, more) }
            }
            guard let best else { break }
            var entries = best.entries
            entries.removeLast()
            let more = best.more + 1
            line.replaceSubrange(
                best.range, with: entries.joined(separator: ",") + ",+\(more) more")
        }
        return line
    }

    /// `summary` without its ` laneResets=[…]` field, and that field capped to
    /// ``laneResetsShown`` entries plus `+N more` (nil when the summary has none). The field is
    /// found by its bracket, so a summary without it comes back untouched.
    static func splitLaneResets(_ summary: String) -> (rest: String, laneResets: String?) {
        let key = " laneResets=["
        guard let keyRange = summary.range(of: key),
            let close = summary[keyRange.upperBound...].firstIndex(of: "]")
        else { return (summary, nil) }
        let list = summary[keyRange.upperBound..<close]
        var rest = summary
        rest.removeSubrange(keyRange.lowerBound...close)
        let entries = list.split(separator: ",", omittingEmptySubsequences: true).map(String.init)
        var shown = Array(entries.prefix(laneResetsShown))
        if entries.count > laneResetsShown { shown.append("+\(entries.count - laneResetsShown) more") }
        return (rest, "laneResets=[\(shown.joined(separator: ","))]")
    }

    /// The line logged when the footprint beats the last logged peak by a threshold. Sizes are
    /// bytes; `active` names the tasks registered at that instant (`HydrangeaActiveTasks`).
    ///
    ///     footprint peak: footprintBytes=… rssBytes=… active=[gc project=…, transcript-fetch session=…]
    ///     prevPeakBytes=… internalBytes=… externalBytes=… reusableBytes=… compressedBytes=…
    public static func renderPeak(
        sample: ProcessFootprintSample, previousPeakBytes: UInt64, activeTasks: String
    ) -> String {
        func value<T>(_ number: T?) -> String { number.map { "\($0)" } ?? "n/a" }
        let active = activeTasks == "none" ? "" : activeTasks
        return "footprint peak: footprintBytes=\(value(sample.footprintBytes)) "
            + "rssBytes=\(value(sample.residentBytes)) active=[\(active)] "
            + "prevPeakBytes=\(previousPeakBytes) internalBytes=\(sample.internalBytes ?? 0) "
            + "externalBytes=\(sample.externalBytes ?? 0) reusableBytes=\(sample.reusableBytes ?? 0) "
            + "compressedBytes=\(sample.compressedBytes ?? 0)"
    }
}

// MARK: - System sampler

/// Reads the real process. Darwin: `task_vm_info` (footprint and resident size), `task_threads`,
/// and the `/dev/fd` listing. Linux: `/proc/self/statm`, `/proc/self/status` and `/proc/self/fd`.
public struct SystemProcessFootprintSampler: ProcessFootprintSampling {
    public init() {}

    public func sample() -> ProcessFootprintSample {
        var result = Self.memory()
        result.threadCount = Self.threadCount()
        result.openDescriptors = FileDescriptorLimit.openDescriptorCount()
        // Once per minute line, and only when the count is worth explaining: canary 1032 saw 1,145
        // descriptors one minute after launch and nothing said what held them.
        if let open = result.openDescriptors, open >= Self.descriptorBreakdownThreshold {
            result.descriptorBreakdown = FileDescriptorLimit.descriptorBreakdown()?.summary
        }
        return result
    }

    /// The open-descriptor count from which a minute line carries a breakdown by kind. The
    /// canary's quiet figure is 80 to 200 and its busy one near 480.
    public static let descriptorBreakdownThreshold = 600

    /// One `task_info` call (Darwin) or one `/proc/self/statm` read: cheap enough for every second.
    public func memorySample() -> ProcessFootprintSample { Self.memory() }

    #if canImport(Darwin)
    private static func memory() -> ProcessFootprintSample {
        guard let info = HydrangeaProcessMemory.current() else { return ProcessFootprintSample() }
        return ProcessFootprintSample(
            footprintBytes: info.physFootprintBytes, residentBytes: info.residentBytes,
            physFootprintBytes: info.physFootprintBytes, internalBytes: info.internalBytes,
            externalBytes: info.externalBytes, reusableBytes: info.reusableBytes,
            compressedBytes: info.compressedBytes)
    }

    private static func threadCount() -> Int? {
        var threads: thread_act_array_t?
        var count = mach_msg_type_number_t(0)
        guard task_threads(mach_task_self_, &threads, &count) == KERN_SUCCESS, let threads else {
            return nil
        }
        // The call hands back one send right per thread plus the array itself.
        for index in 0..<Int(count) { mach_port_deallocate(mach_task_self_, threads[index]) }
        vm_deallocate(
            mach_task_self_, vm_address_t(UInt(bitPattern: threads)),
            vm_size_t(count) * vm_size_t(MemoryLayout<thread_t>.size))
        return Int(count)
    }
    #else
    private static func memory() -> ProcessFootprintSample {
        guard let statm = try? String(contentsOfFile: "/proc/self/statm", encoding: .utf8) else {
            return ProcessFootprintSample()
        }
        let fields = statm.split(separator: " ")
        guard fields.count > 1, let pages = UInt64(fields[1]) else { return ProcessFootprintSample() }
        let bytes = pages * UInt64(getpagesize())
        return ProcessFootprintSample(footprintBytes: bytes, residentBytes: bytes)
    }

    private static func threadCount() -> Int? {
        guard let status = try? String(contentsOfFile: "/proc/self/status", encoding: .utf8) else {
            return nil
        }
        for line in status.split(separator: "\n") where line.hasPrefix("Threads:") {
            return Int(line.dropFirst("Threads:".count).trimmingCharacters(in: .whitespaces))
        }
        return nil
    }
    #endif
}

// MARK: - Lane reset recency

/// Orders the `laneResets` entries by when each last *changed* and drops the stale launch-time
/// ones (1037 K). The node ranks them by cumulative weight, which keeps sticky entries from launch
/// (`end=refused:notDesignated:standby`) on top for the whole run and hides the live lane behind
/// them. A snapshot carries no timestamps, so the reporter keeps its own: the minute an entry was
/// first seen or its counters or causes last differed from the previous sample.
struct ProcessFootprintLaneResetRecency {
    /// An entry whose only content is `refused` and which has not changed for this long is
    /// dropped from the line: it is a launch-time refusal, not something still happening.
    static let quietAfter: TimeInterval = 600
    /// How many entries are remembered; the oldest changes are forgotten past it.
    static let remembered = 256

    private struct Entry {
        var fingerprint: String
        var changedAt: Date
    }

    private var entries: [String: Entry] = [:]

    private static func id(_ reset: HydrangeaLaneResetSnapshot) -> String {
        "\(reset.lane)|\(reset.serving ? ">" : "<")|\(reset.peer)"
    }

    private static func fingerprint(_ reset: HydrangeaLaneResetSnapshot) -> String {
        "\(reset.resetsSent)/\(reset.resetsRejected)/\(reset.reattaches)/\(reset.ended)/"
            + "\(reset.refused)/\(reset.lastReattachReason ?? "-")/\(reset.lastEnd ?? "-")/"
            + "\(reset.lastAttach ?? "-")"
    }

    private static func weight(_ reset: HydrangeaLaneResetSnapshot) -> Int {
        reset.resetsSent + reset.reattaches + reset.resetsRejected + reset.ended + reset.refused
    }

    /// Only a launch-time refusal: nothing was sent, rejected, re-attached or ended.
    private static func isRefusalOnly(_ reset: HydrangeaLaneResetSnapshot) -> Bool {
        reset.refused > 0 && reset.resetsSent == 0 && reset.resetsRejected == 0
            && reset.reattaches == 0 && reset.ended == 0
    }

    /// `resets` with each entry's change time updated against this sample, the quiet refusal-only
    /// ones removed, and the rest most recently changed first (ties: heavier first, then by name).
    mutating func rank(
        _ resets: [HydrangeaLaneResetSnapshot], now: Date
    ) -> [HydrangeaLaneResetSnapshot] {
        for reset in resets {
            let key = Self.id(reset)
            let fingerprint = Self.fingerprint(reset)
            if var entry = entries[key] {
                if entry.fingerprint != fingerprint {
                    entry.fingerprint = fingerprint
                    entry.changedAt = now
                    entries[key] = entry
                }
            } else {
                entries[key] = Entry(fingerprint: fingerprint, changedAt: now)
            }
        }
        if entries.count > Self.remembered {
            let keep = Set(
                entries.sorted { $0.value.changedAt > $1.value.changedAt }
                    .prefix(Self.remembered).map(\.key))
            entries = entries.filter { keep.contains($0.key) }
        }
        let times = entries
        let changed = { (reset: HydrangeaLaneResetSnapshot) -> Date in
            times[Self.id(reset)]?.changedAt ?? now
        }
        return resets
            .filter { !(Self.isRefusalOnly($0) && now.timeIntervalSince(changed($0)) >= Self.quietAfter) }
            .sorted { lhs, rhs in
                let (left, right) = (changed(lhs), changed(rhs))
                if left != right { return left > right }
                let (leftWeight, rightWeight) = (Self.weight(lhs), Self.weight(rhs))
                if leftWeight != rightWeight { return leftWeight > rightWeight }
                return (lhs.lane, lhs.peer) < (rhs.lane, rhs.peer)
            }
    }
}

// MARK: - Reporter

/// Logs one public line a minute with the process footprint and the Hydrangea node's queue
/// totals, so the next growth is visible while it is happening (WS7 of
/// docs/INCIDENT_2026-10-23_CANARY_JETSAM.md: the jetsam at 91–93 GB left no in-app memory
/// telemetry). Always on and lightweight: a handful of syscalls and an actor hop per minute, and
/// nothing it reads is changed. Threshold-triggered captures (vmmap, memgraph) are a separate,
/// opt-in follow-up.
///
/// A second, 1 s sampler reads only the memory figures and logs a `footprint peak:` line, naming
/// the `HydrangeaActiveTasks` in flight, each time the footprint beats the last logged peak by
/// 64 MB: a seconds-long spike falls between two minute samples.
public final class ProcessFootprintReporter: @unchecked Sendable {
    public static let shared = ProcessFootprintReporter()
    public static let defaultInterval: TimeInterval = 60
    /// The peak sampler's cadence, and how far the footprint must beat the last logged peak
    /// (64 MB) for it to log another `footprint peak:` line.
    public static let peakInterval: TimeInterval = 1
    public static let peakThresholdBytes: UInt64 = 64 * 1024 * 1024

    /// The queue totals source: nil result while the node is not running.
    public typealias QueuesProvider = @Sendable () async -> HydrangeaQueueDiagnostics?

    #if canImport(os)
    private let osLog = Logger(subsystem: "com.nucleic", category: "footprint")
    private func logLine(_ line: String) { osLog.notice("\(line, privacy: .public)") }
    #else
    private func logLine(_ line: String) {
        FileHandle.standardError.write(Data("[com.nucleic:footprint] \(line)\n".utf8))
    }
    #endif

    private let sampler: any ProcessFootprintSampling
    private let emit: (@Sendable (String) -> Void)?
    private let activeTasks: HydrangeaActiveTasks
    private let now: @Sendable () -> Date
    private let queue = DispatchQueue(label: "nucleic.process-footprint", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var peakTimer: DispatchSourceTimer?

    private let lock = NSLock()
    private var highWater = ProcessFootprintHighWater()
    /// The footprint of the last `footprint peak:` line (0 before the first).
    private var loggedPeakBytes: UInt64 = 0
    /// The queue totals of the last minute sample; nil until one has seen a running node.
    private var latestQueues: HydrangeaQueueDiagnostics?
    /// When each `laneResets` entry last changed, across minute samples (1037 K).
    private var laneRecency = ProcessFootprintLaneResetRecency()

    /// - Parameters:
    ///   - sampler: the process reads; the system one by default.
    ///   - emit: replaces the log (tests); receives the finished line.
    ///   - activeTasks: the registry whose names attribute a peak; the process-wide one by default.
    ///   - now: the clock `laneResets` recency is measured on; tests inject one.
    public init(
        sampler: any ProcessFootprintSampling = SystemProcessFootprintSampler(),
        emit: (@Sendable (String) -> Void)? = nil,
        activeTasks: HydrangeaActiveTasks = .shared,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.sampler = sampler
        self.emit = emit
        self.activeTasks = activeTasks
        self.now = now
    }

    /// Starts the timer on a background queue; idempotent. The first line comes one `interval`
    /// after the start, so launch is not slowed by it.
    public func start(interval: TimeInterval = defaultInterval, queues: @escaping QueuesProvider) {
        // The plugins' lifecycle lines (control sockets, token proxy) name no host: this is the
        // first startup call that can give them the app's subsystem.
        LifecycleLog.subsystem = "com.nucleic"
        queue.async { [self] in
            guard timer == nil else { return }
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(deadline: .now() + interval, repeating: interval)
            source.setEventHandler { [weak self] in
                Task.detached(priority: .utility) { [weak self] in
                    let diagnostics = await queues()
                    self?.report(queues: diagnostics)
                }
            }
            source.resume()
            timer = source

            // The 1 s peak sampler runs on the serial queue itself: it is one syscall. A little
            // leeway lets the system coalesce its wakeup with others instead of waking the
            // process on the dot every second.
            let peak = DispatchSource.makeTimerSource(queue: queue)
            peak.schedule(
                deadline: .now() + Self.peakInterval, repeating: Self.peakInterval,
                leeway: .milliseconds(250))
            peak.setEventHandler { [weak self] in self?.samplePeak() }
            peak.resume()
            peakTimer = peak
        }
    }

    public func stop() {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            peakTimer?.cancel()
            peakTimer = nil
        }
    }

    /// The marks reached so far. Read by tests.
    var currentHighWater: ProcessFootprintHighWater { lock.withLock { highWater } }

    /// Whether the mesh is idle as of the last minute sample: nothing queued in the lane outboxes
    /// and no write backlog on any connection. True while no node has reported (nothing mesh-side
    /// can be burning CPU then). The CPU reporter's low tier reads this to tell a quiet process
    /// that burns CPU from one that is busy serving the mesh.
    public var meshIsIdle: Bool {
        lock.withLock {
            guard let latestQueues else { return true }
            return latestQueues.laneOutboxPendingBytes == 0 && latestQueues.connectionBacklogBytes == 0
        }
    }

    /// Takes one sample, folds it into the high-water marks, logs the line, and returns it.
    /// Internal so tests drive it with a fake sampler instead of a timer.
    @discardableResult
    func report(queues: HydrangeaQueueDiagnostics?) -> String {
        let sample = sampler.sample()
        let at = now()
        let lines = lock.withLock { () -> [String] in
            highWater.absorb(sample, queues, activeTasks: activeTasks.summary)
            latestQueues = queues
            // The lanes line shows what changed most recently, not what has cost most since
            // launch, and not the launch-time refusals that never changed again.
            var ranked = queues
            if let resets = queues?.laneResets {
                ranked?.laneResets = laneRecency.rank(resets, now: at)
            }
            return ProcessFootprintLineFormat.renderLines(
                sample: sample, queues: ranked, highWater: highWater)
        }
        // The core line, the detail line, then (only when a lane has reset) the lanes line.
        for line in lines { if let emit { emit(line) } else { logLine(line) } }
        return lines[0]
    }

    /// Takes one memory-only sample, folds it into the high-water marks (so `highWaterBy` names a
    /// task even when the minute sample misses the spike), and logs a `footprint peak:` line when
    /// the footprint beats the last logged peak by `peakThresholdBytes`. Returns the line, if any.
    /// Internal so tests drive it with a fake sampler instead of a timer.
    @discardableResult
    func samplePeak() -> String? {
        let sample = sampler.memorySample()
        guard let footprint = sample.footprintBytes else { return nil }
        let line = lock.withLock { () -> String? in
            let active = activeTasks.summary
            highWater.absorb(sample, nil, activeTasks: active)
            guard footprint >= loggedPeakBytes + Self.peakThresholdBytes else { return nil }
            let previous = loggedPeakBytes
            loggedPeakBytes = footprint
            return ProcessFootprintLineFormat.renderPeak(
                sample: sample, previousPeakBytes: previous, activeTasks: active)
        }
        guard let line else { return nil }
        if let emit { emit(line) } else { logLine(line) }
        return line
    }
}

// MARK: - App wiring

extension AppStore {
    /// The Hydrangea node's queue totals for the footprint line, or nil while no node is running.
    /// Hops to the main actor only to read the node reference; the aggregation runs on the node.
    public func hydrangeaQueueDiagnostics() async -> HydrangeaQueueDiagnostics? {
        guard let node = hydrangeaNode else { return nil }
        return await node.queueDiagnostics()
    }
}
