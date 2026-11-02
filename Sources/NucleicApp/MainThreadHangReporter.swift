import AppKit
import Foundation
import os

/// Watches the main thread for unresponsiveness and, when it wedges, captures the evidence.
///
/// This exists because the app has beach-balled with **no artifact left behind**: on Jul 14 a
/// click on a transcript tool card blocked the main thread permanently (low CPU — a wait, not
/// a spin) until the user force-quit ~18s later. macOS wrote no spin/hang report for it, the
/// unified log only shows the main thread going silent, and by the time anyone can
/// investigate the process is gone. A watchdog that samples *from inside the hang* turns the
/// next occurrence into a definitive stack instead of another shrug.
///
/// Mechanism: a utility-QoS timer pings the main queue once a second and notes the pong.
/// When a ping has gone unanswered past ``hangThreshold``, it runs `/usr/bin/sample` against
/// our own pid (which needs no privileges for a same-user process and does not need the
/// target responsive) and writes the report under
/// `Application Support/Nucleic/hang-reports/`, then logs recovery — with the hang's
/// duration — once the main thread answers again. Reports are rate-limited per run and
/// pruned on disk, so a persistently sick machine can't fill the disk or fork `sample` in a
/// loop. The watchdog itself never touches the main thread beyond the one `async` ping.
final class MainThreadHangReporter: @unchecked Sendable {
    static let shared = MainThreadHangReporter()

    /// Seconds of main-thread silence before it counts as a responsiveness stall. The original
    /// three-second threshold caught wedges but was blind to the repeatable 1–2 second input and
    /// composer delays users actually feel under load. A captured busy stack distinguishes app
    /// work from a main thread that is runnable but simply not being scheduled.
    private static let hangThreshold: TimeInterval = 1
    /// Seconds `/usr/bin/sample` profiles once a hang is detected — long enough to prove a
    /// steady-state block, short enough to still capture a hang the user force-quits early.
    private static let sampleSeconds = 1
    /// At most this many reports per rolling hour — a machine that keeps hanging shouldn't keep
    /// forking `sample`, but a hang hours into the run (past the first three) still deserves a
    /// stack. The first hour behaves exactly as the old per-run budget did.
    private static let maxReportsPerHour = 3
    private static let reportBudgetWindow: Duration = .seconds(3600)
    /// Newest reports kept on disk; older ones are pruned after each capture.
    private static let maxReportsOnDisk = 10

    private let log = Logger(subsystem: "com.nucleic", category: "hang")
    private let queue = DispatchQueue(label: "nucleic.hang-watchdog", qos: .utility)
    private var timer: DispatchSourceTimer?
    /// The per-tick ping, built once in `start()` and re-dispatched to the main queue each
    /// heartbeat. Prebuilt because `DispatchQueue.async { … }` evaluates its defaulted
    /// `flags: []` argument (a `DispatchWorkItemFlags` SetAlgebra init) at every call site,
    /// re-entering the runtime's generic-metadata cache — the Jul 28 hang sample caught the
    /// main thread 118 samples deep in that cache's lock inside this very closure. Dispatching
    /// a prebuilt item keeps the main-thread hop free of allocation and metadata lookups.
    private var pingItem: DispatchWorkItem?

    // Heartbeat state — touched only on `queue`.
    /// When the main thread last answered a ping.
    private var lastPong = Date()
    /// Whether a ping is currently waiting for the main thread to answer.
    private var pingInFlight = false
    /// When the current hang was first detected; nil while responsive.
    private var hangStart: Date?
    private var budget = HangSampleBudget(
        limit: MainThreadHangReporter.maxReportsPerHour,
        window: MainThreadHangReporter.reportBudgetWindow)

    /// Starts the watchdog; safe to call once at launch. (Idempotent — a second call is a no-op.)
    func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            lastPong = Date()
            // The pong runs on `queue`; the ping runs on main and only re-dispatches the pong.
            // Both are reused across every tick — see `pingItem`.
            let pong = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pingInFlight = false
                self.lastPong = Date()
                if let start = self.hangStart {
                    self.hangStart = nil
                    let seconds = Date().timeIntervalSince(start)
                    self.log.error(
                        "Main thread recovered after \(seconds, format: .fixed(precision: 1))s hang")
                }
            }
            pingItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.queue.async(execute: pong)
            }
            let source = DispatchSource.makeTimerSource(queue: queue)
            // Four inexpensive preallocated pings per second give a one-second threshold enough
            // resolution to catch short stalls before the main thread recovers.
            source.schedule(deadline: .now() + 0.25, repeating: 0.25)
            source.setEventHandler { [weak self] in self?.tick() }
            source.resume()
            timer = source
        }
    }

    /// One heartbeat: send a ping if none is outstanding; otherwise measure the silence and
    /// capture once it crosses the threshold. Runs on `queue`.
    private func tick() {
        if pingInFlight {
            let silentFor = Date().timeIntervalSince(lastPong)
            if silentFor >= Self.hangThreshold, hangStart == nil {
                hangStart = lastPong
                captureHang(silentFor: silentFor)
            }
            return
        }
        pingInFlight = true
        if let pingItem { DispatchQueue.main.async(execute: pingItem) }
    }

    /// Samples our own process into a timestamped report file. Runs on `queue`; the `sample`
    /// child does the profiling, so the watchdog stays free to notice recovery.
    private func captureHang(silentFor: TimeInterval) {
        guard budget.admit(now: ContinuousClock.now) else { return }
        let dir = Self.reportsDirectory()
        let stamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let file = dir.appendingPathComponent("hang-\(stamp).txt")
        log.error(
            "Main thread unresponsive for \(silentFor, format: .fixed(precision: 1))s — sampling to \(file.path, privacy: .public)")
        let sample = Process()
        sample.qualityOfService = .utility
        sample.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
        sample.arguments = [
            String(ProcessInfo.processInfo.processIdentifier),
            String(Self.sampleSeconds), "-file", file.path,
        ]
        sample.standardOutput = FileHandle.nullDevice
        sample.standardError = FileHandle.nullDevice
        sample.terminationHandler = { [weak self] process in
            guard let self else { return }
            self.queue.async {
                if process.terminationStatus == 0 {
                    let signatures = HangSignature.annotate(reportAt: file)
                    let suffix = signatures.isEmpty
                        ? "" : " — signatures: " + signatures.map(\.rawValue).joined(separator: ", ")
                    self.log.error(
                        "Hang sample written to \(file.path, privacy: .public)\(suffix, privacy: .public)")
                } else {
                    self.log.error("Hang sample failed (exit \(process.terminationStatus))")
                }
                Self.pruneReports(in: dir)
            }
        }
        do {
            try sample.run()
        } catch {
            log.error("Could not launch /usr/bin/sample: \(String(describing: error), privacy: .public)")
        }
    }

    /// `Application Support/Nucleic/hang-reports`, created on demand.
    private static func reportsDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Nucleic", isDirectory: true)
            .appendingPathComponent("hang-reports", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Keeps only the newest ``maxReportsOnDisk`` reports.
    private static func pruneReports(in dir: URL) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey])
        else { return }
        let sorted = files.sorted { lhs, rhs in
            let l = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            let r = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            return l > r
        }
        for stale in sorted.dropFirst(maxReportsOnDisk) {
            try? FileManager.default.removeItem(at: stale)
        }
    }
}

/// Rolling-window sample budget: at most `limit` admissions inside any `window`-long span. An
/// admission ages out `window` after it was taken, so a process that hangs again hours later gets
/// a stack instead of staying silent for the rest of the run. Time is `ContinuousClock`'s:
/// monotonic, sleep included, so a wall-clock change can neither pin the budget shut nor refill
/// it early.
struct HangSampleBudget: Sendable {
    let limit: Int
    let window: Duration
    private var taken: [ContinuousClock.Instant] = []

    init(limit: Int, window: Duration) {
        self.limit = limit
        self.window = window
    }

    /// Takes one slot if any is free at `now`; false means the budget is spent.
    mutating func admit(now: ContinuousClock.Instant) -> Bool {
        taken.removeAll { $0.duration(to: now) >= window }
        guard taken.count < limit else { return false }
        taken.append(now)
        return true
    }
}

/// The main-thread shapes this app has actually stalled on, named so a hang report says which one
/// it is on its first line instead of after someone has read a `sample` call graph by hand. Each
/// case is a signature that was diagnosed from a real report; add one when a new class of stall
/// is understood, never speculatively.
enum HangSignature: String, CaseIterable, Sendable {
    /// A Security-framework keychain read on the main thread. The 0.8.1 (996) sidebar stall:
    /// `castOriginID` fell through to `SecItemCopyMatching` once per projection row per render.
    case keychainOnMainThread = "keychain-on-main-thread"
    /// A synthesized `==` running inside a property setter — the `@Observable` macro comparing an
    /// `Equatable` value to decide whether to notify. 0.8.1 (996) paid it on every projection
    /// publish; large observed values want hand-rolled accessors (see `AppStore.projection`).
    case equalityInSetter = "synthesized-equality-in-setter"
    /// The 2026-07-28 lock reconcile hang: quadratic path overlap under `reconcileLocks`.
    case lockReconcile = "reconcile-locks"

    /// Which signatures a `sample` report exhibits. Pure text matching on symbol names, so it is
    /// cheap, deterministic and testable without a live process.
    ///
    /// Matched against the main thread's block only, never the whole file. `sample` captures every
    /// thread, and all three shapes below are perfectly legitimate off the main thread — the *fix*
    /// for `keychainOnMainThread` is a keychain read on a background queue, and that read still
    /// appears in the report. Scanning the whole file would keep naming a signature after it was
    /// fixed, and would blame a hang on work that never touched the main thread.
    static func classify(sampleReport text: String) -> [HangSignature] {
        guard let main = mainThreadBlock(ofSampleReport: text) else { return [] }
        var found: [HangSignature] = []
        if main.contains("SecItemCopyMatching") || main.contains("SecItemAdd")
            || main.contains("SecItemUpdate")
        {
            found.append(.keychainOnMainThread)
        }
        // Two frames, not one: the setter is an ancestor of the comparison it invokes, so they are
        // separate lines of the same stack. Both being in this thread's block is the claim.
        if main.contains("__derived_struct_equals"), main.contains(".setter") {
            found.append(.equalityInSetter)
        }
        if main.contains("reconcileLocks") { found.append(.lockReconcile) }
        return found
    }

    /// The main thread's own block of a `sample` call graph, its header line included.
    ///
    /// Returns nil when there is no recognisable main-thread block — a truncated capture, or another
    /// tool's format. Callers treat that as "no signature" rather than widening back to the whole
    /// file, which is the failure mode this exists to prevent.
    static func mainThreadBlock(ofSampleReport text: String) -> String? {
        var block: [Substring] = []
        var inside = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if isThreadHeader(line) {
                if inside { break }             // the next thread's header ends this one's block
                guard line.contains("com.apple.main-thread") || line.contains("Main Thread")
                else { continue }
                inside = true
            } else if inside, let first = line.first, first != " ", first != "\t" {
                // `Total number in stack:` and `Binary Images:` sit at column zero, and every line
                // of the graph itself is indented — so an unindented line means the graph is over.
                // Needed because the main thread can be the last block `sample` prints.
                break
            }
            if inside { block.append(line) }
        }
        return inside ? block.joined(separator: "\n") : nil
    }

    /// `    562 Thread_1: Main Thread` / `    1000 Thread_8e21   DispatchQueue_1: com.apple.main-thread`
    /// — the one line per thread that `sample` indents least. Frames inside a thread carry a `+`
    /// tree marker or a symbol where the thread id would be, so the prefix shape alone finds the
    /// boundaries without parsing indentation depth.
    private static func isThreadHeader(_ line: Substring) -> Bool {
        guard line.hasPrefix(" ") else { return false }
        let count = line.drop { $0 == " " }
        guard count.first?.isNumber == true else { return false }
        let label = count.drop { $0.isNumber }
        guard label.hasPrefix(" Thread_") else { return false }
        // A frame named `Thread_local_…` would otherwise read as a header; a real one is numbered.
        return label.dropFirst(" Thread_".count).first?.isHexDigit == true
    }

    /// Reads a written report, classifies it, and rewrites it with a one-line verdict on top so
    /// the signature is the first thing anyone opening the file sees. Returns what it found.
    @discardableResult
    static func annotate(reportAt file: URL) -> [HangSignature] {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        let signatures = classify(sampleReport: text)
        guard !signatures.isEmpty else { return [] }
        let header = "Nucleic signatures: "
            + signatures.map(\.rawValue).joined(separator: ", ") + "\n\n"
        try? (header + text).write(to: file, atomically: true, encoding: .utf8)
        return signatures
    }
}
