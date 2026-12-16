import Foundation

// The JSON document of a run: `{ "meta": {...}, "metrics": [...] }`, keys sorted so two runs diff.

struct RunMeta: Codable {
    var tool = "hydrangea-wire-bench"
    var build: String
    var platform: String
    var arch: String
    var os: String
    var cpus: Int
    var quick: Bool
    var dialect: String
    var loadAverageStart: [Double]
    var loadAverageEnd: [Double]
    var allocProbe: String
    var startedAt: String
    var scenarios: [String]
}

struct RunDocument: Codable {
    var meta: RunMeta
    var metrics: [Metric]
}

enum Output {
    static func json(_ document: RunDocument) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = (try? encoder.encode(document)) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    static let debugWarning =
        "WARNING: DEBUG BUILD. These numbers are meaningless; build with `swift build -c release`."
}

// MARK: - The run itself

/// The whole program, so that the smoke test can run it in-process (a testable executable is
/// linked into the test bundle but is not built as a binary). `emit` receives what the program
/// prints on stdout: with `--json`, the one JSON document. Returns the exit code.
func runBenchmark(arguments: [String], emit: (String) -> Void) async -> Int32 {
    AllocProbe.install()
    guard let options = Options.parse(arguments) else {
        FileHandle.standardError.write(Data((Options.usage + "\n").utf8))
        return 2
    }

    let scenarios: [Scenario] =
        CodecScenarios.scenarios(options) + NoiseScenarios.scenarios(options)
        + LatencyScenarios.scenarios(options) + FanOutScenarios.scenarios(options)

    if options.list {
        for s in scenarios { emit("\(s.id)\t\(s.summary)") }
        return 0
    }

    let selected = scenarios.filter { s in
        options.filters.isEmpty || options.filters.contains { s.id.contains($0) }
    }
    guard !selected.isEmpty else {
        FileHandle.standardError.write(Data("no scenario matches the filter; try --list\n".utf8))
        return 2
    }

    let reporter = Reporter(options: options)
    let startedAt = ISO8601DateFormatter().string(from: Date())
    let loadStart = Environment.loadAverage()
    if Environment.buildConfiguration == "debug" {
        FileHandle.standardError.write(Data((Output.debugWarning + "\n").utf8))
        reporter.note(Output.debugWarning)
    }
    reporter.note(
        "hydrangea-wire-bench \(Environment.buildConfiguration) \(Environment.platform)/\(Environment.arch) "
            + "cpus=\(Environment.cpuCount) load=\(loadStart.map { String(format: "%.2f", $0) }.joined(separator: ",")) "
            + "dialect=v\(options.dialect.rawValue) allocProbe=\(AllocProbe.description) quick=\(options.quick)")

    var failed = false
    for scenario in selected {
        reporter.note("scenario \(scenario.id): \(scenario.summary)")
        do {
            try await scenario.run(reporter)
        } catch {
            failed = true
            FileHandle.standardError.write(Data("scenario \(scenario.id) failed: \(error)\n".utf8))
        }
    }

    let document = RunDocument(
        meta: RunMeta(
            build: Environment.buildConfiguration, platform: Environment.platform,
            arch: Environment.arch, os: Environment.osVersion, cpus: Environment.cpuCount,
            quick: options.quick, dialect: "v\(options.dialect.rawValue)",
            loadAverageStart: loadStart, loadAverageEnd: Environment.loadAverage(),
            allocProbe: AllocProbe.description, startedAt: startedAt,
            scenarios: selected.map(\.id)),
        metrics: reporter.metrics)
    if let path = options.jsonOut {
        try? Data(Output.json(document).utf8).write(to: URL(fileURLWithPath: path))
    }
    if options.json {
        emit(Output.json(document))
    } else {
        reporter.note("load average at end: \(Environment.loadAverage().map { String(format: "%.2f", $0) }.joined(separator: ","))")
    }
    return failed ? 1 : 0
}
