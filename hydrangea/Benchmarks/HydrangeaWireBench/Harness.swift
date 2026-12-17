import Foundation

// The measurement harness: options, the metric record, timing with calibration, the reporter.
// Plain Foundation only, so the same code runs on Linux and macOS.

/// One measured number. `name` is dotted and stable: later runs are compared by name.
struct Metric: Codable, Sendable {
    var name: String
    var value: Double
    var unit: String
    /// Operations (or pings, or broadcasts) the value is drawn from, across all samples.
    var iterations: Int
    /// Lowest and highest per-sample value (a sample is one timed batch, or one round).
    var spreadMin: Double?
    var spreadMax: Double?
    var samples: Int?
    /// Companion numbers for the same measurement (bytes, counts); never the headline.
    var extras: [String: Double] = [:]
    var note: String?

    var spreadText: String {
        guard let lo = spreadMin, let hi = spreadMax else { return "n/a" }
        let rel = value != 0 ? ((hi - lo) / abs(value)) * 100 : 0
        return "\(fmt(lo))..\(fmt(hi))(\(String(format: "%.0f", rel))%,n=\(samples ?? 0))"
    }
}

func fmt(_ v: Double) -> String {
    if v == 0 { return "0" }
    let a = abs(v)
    if a >= 1_000_000 { return String(format: "%.0f", v) }
    if a >= 1000 { return String(format: "%.1f", v) }
    if a >= 10 { return String(format: "%.2f", v) }
    return String(format: "%.3f", v)
}

enum DialectChoice: String { case v1 = "1", v2 = "2" }

struct Options {
    var quick = false
    var json = false
    /// Also write the JSON document to this path (text lines still go to stdout).
    var jsonOut: String?
    var list = false
    var filters: [String] = []
    var dialect: DialectChoice = .v1
    var fixturesDir: String?
    /// Link rates (Mbit/s) for the latency scenario; 0 is an unlimited in-memory pipe.
    var linkMbps: [Double] = [0, 1000]
    var oneWayLatencyMicros = 100
    var pings = 1000
    var rounds = 3
    var pingIntervalMillis = 5

    static func parse(_ args: [String]) -> Options? {
        var o = Options()
        var i = 0
        func value(_ flag: String) -> String? {
            i += 1
            guard i < args.count else {
                FileHandle.standardError.write(Data("missing value for \(flag)\n".utf8))
                return nil
            }
            return args[i]
        }
        while i < args.count {
            let a = args[i]
            switch a {
            case "--quick": o.quick = true
            case "--json": o.json = true
            case "--list": o.list = true
            case "--json-out":
                guard let v = value(a) else { return nil }
                o.jsonOut = v
            case "--filter":
                guard let v = value(a) else { return nil }
                o.filters += v.split(separator: ",").map(String.init)
            case "--dialect":
                guard let v = value(a), let d = DialectChoice(rawValue: v) else { return nil }
                o.dialect = d
            case "--fixtures":
                guard let v = value(a) else { return nil }
                o.fixturesDir = v
            case "--link-mbps":
                guard let v = value(a) else { return nil }
                o.linkMbps = v.split(separator: ",").compactMap { Double($0) }
            case "--latency-us":
                guard let v = value(a), let n = Int(v) else { return nil }
                o.oneWayLatencyMicros = n
            case "--pings":
                guard let v = value(a), let n = Int(v) else { return nil }
                o.pings = n
            case "--rounds":
                guard let v = value(a), let n = Int(v) else { return nil }
                o.rounds = n
            case "--ping-interval-ms":
                guard let v = value(a), let n = Int(v) else { return nil }
                o.pingIntervalMillis = n
            case "-h", "--help":
                print(usage)
                exit(0)
            default:
                FileHandle.standardError.write(Data("unknown argument \(a)\n\(usage)\n".utf8))
                return nil
            }
            i += 1
        }
        if o.quick {
            // The smoke run: every scenario, a few iterations, no claim about the numbers.
            o.pings = min(o.pings, 40)
            o.rounds = 1
            o.pingIntervalMillis = 2
            o.linkMbps = [0]
        }
        return o
    }

    static let usage = """
        hydrangea-wire-bench: wire-path benchmark (OPT-1.1 baseline harness)

        usage: hydrangea-wire-bench [--quick] [--json] [--json-out <file>] [--filter id[,id...]] [--list]
               [--dialect 1|2] [--fixtures <protocol-abi dir>] [--link-mbps 0,1000]
               [--latency-us 100] [--pings 1000] [--rounds 3] [--ping-interval-ms 5]

          --quick      smoke run (tiny iteration counts; for a test, not for numbers)
          --json       one JSON document on stdout instead of text lines
          --filter     run only scenarios whose id contains one of the comma-separated tokens
          --list       print the scenario ids and exit
          --dialect    wire dialect for corpus and pipeline (default 1: what connections negotiate
                       today, SyncProtocol.defaultOutboundVersion)
          --fixtures   the fixtures/protocol-abi directory (default: found from the source path)
          --link-mbps  link rates for latency.load, Mbit/s each; 0 = unlimited in-memory pipe
          --latency-us one-way propagation delay of the modelled link (default 100)

        Run it from a RELEASE build: debug numbers are meaningless.
        Text output, one line per metric:
          <name>  <value> <unit>  iters=<n>  spread=<min>..<max>(<width>%,n=<samples>)  [key=value ...]
        """
}

/// A scenario: a named group of metrics. `id` is what `--filter` and `--list` match.
struct Scenario {
    let id: String
    let summary: String
    let run: (Reporter) async throws -> Void
}

/// Collects metrics, printing each as it arrives in text mode.
final class Reporter: @unchecked Sendable {
    let options: Options
    private let lock = NSLock()
    private(set) var metrics: [Metric] = []

    init(options: Options) { self.options = options }

    func add(_ metric: Metric) {
        lock.withLock { metrics.append(metric) }
        guard !options.json else { return }
        var line = metric.name.padding(
            toLength: max(metric.name.count + 2, 60), withPad: " ", startingAt: 0)
        line += "\(fmt(metric.value)) \(metric.unit)"
        line += "  iters=\(metric.iterations)  spread=\(metric.spreadText)"
        for key in metric.extras.keys.sorted() { line += "  \(key)=\(fmt(metric.extras[key]!))" }
        if let note = metric.note { line += "  # \(note)" }
        print(line)
        fflush(stdout)
    }

    /// Context that is not a metric: stderr in JSON mode so stdout stays one document.
    func note(_ text: String) {
        if options.json {
            FileHandle.standardError.write(Data((text + "\n").utf8))
        } else {
            print("# " + text)
            fflush(stdout)
        }
    }

    func timing(
        _ name: String, _ t: Timing, unit: String = "ns/op", extras: [String: Double] = [:],
        note: String? = nil
    ) {
        add(Metric(
            name: name, value: t.nsPerOp, unit: unit, iterations: t.iterations,
            spreadMin: t.minNs, spreadMax: t.maxNs, samples: t.samples, extras: extras,
            note: note))
    }
}

// MARK: - Timing

@inline(never) func blackHole<T>(_ value: T) { withExtendedLifetime(value) {} }

@inline(__always) func nowNanos() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

struct Timing {
    var nsPerOp: Double
    var minNs: Double
    var maxNs: Double
    var iterations: Int
    var samples: Int
}

/// Times `op`: calibrates a batch so one batch lasts at least `minBatchSeconds`, then takes
/// `samples` batches. The headline is the median per-op time; the spread is the fastest and the
/// slowest batch. One untimed call comes first, so lazy initialisation is not in the number.
func timeOp(
    minBatchSeconds: Double, samples: Int, maxBatch: Int = 1 << 22, _ op: () throws -> Void
) rethrows -> Timing {
    try op()
    var batch = 1
    while true {
        let start = nowNanos()
        for _ in 0..<batch { try op() }
        let elapsed = Double(nowNanos() - start) / 1e9
        if elapsed >= minBatchSeconds || batch >= maxBatch { break }
        let scale = elapsed > 0 ? min(16.0, max(2.0, minBatchSeconds / elapsed * 1.2)) : 16.0
        batch = min(maxBatch, Int(Double(batch) * scale) + 1)
    }
    var perOp: [Double] = []
    for _ in 0..<samples {
        let start = nowNanos()
        for _ in 0..<batch { try op() }
        perOp.append(Double(nowNanos() - start) / Double(batch))
    }
    perOp.sort()
    return Timing(
        nsPerOp: perOp[perOp.count / 2], minNs: perOp.first!, maxNs: perOp.last!,
        iterations: batch * samples, samples: samples)
}

func percentile(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return 0 }
    let rank = Int((p / 100 * Double(sorted.count)).rounded(.up)) - 1
    return sorted[min(sorted.count - 1, max(0, rank))]
}

func median(_ values: [Double]) -> Double {
    let s = values.sorted()
    return s.isEmpty ? 0 : s[s.count / 2]
}

// MARK: - Environment

enum Environment {
    static var buildConfiguration: String {
        #if DEBUG
        return "debug"
        #else
        return "release"
        #endif
    }

    static var platform: String {
        #if os(Linux)
        return "linux"
        #elseif os(macOS)
        return "macos"
        #elseif os(Windows)
        return "windows"
        #else
        return "other"
        #endif
    }

    static var arch: String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "other"
        #endif
    }

    static func loadAverage() -> [Double] {
        var loads = [Double](repeating: 0, count: 3)
        #if !os(Windows)
        _ = getloadavg(&loads, 3)
        #endif
        return loads
    }

    static func processCPUSeconds() -> Double {
        #if os(Windows)
        return 0
        #else
        var usage = rusage()
        getrusage(rusageSelf, &usage)
        let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1e6
        let sys = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1e6
        return user + sys
        #endif
    }

    /// Process high-water resident set, bytes (monotonic over the run).
    static func peakRSSBytes() -> Int {
        #if os(Windows)
        return 0
        #else
        var usage = rusage()
        getrusage(rusageSelf, &usage)
        #if os(Linux)
        return Int(usage.ru_maxrss) * 1024  // kilobytes
        #else
        return Int(usage.ru_maxrss)  // bytes on Darwin
        #endif
        #endif
    }

    static var osVersion: String { ProcessInfo.processInfo.operatingSystemVersionString }
    static var cpuCount: Int { ProcessInfo.processInfo.activeProcessorCount }
}

#if os(Windows)
#elseif os(Linux)
private let rusageSelf = __rusage_who_t(RUSAGE_SELF.rawValue)
#else
private let rusageSelf = RUSAGE_SELF
#endif
