import Foundation
import Testing

@testable import HydrangeaWireBenchScenarios

/// Keeps the wire benchmark (`hydrangea/Benchmarks/HydrangeaWireBench`, product
/// `hydrangea-wire-bench`) from rotting: runs the whole program once in-process with
/// `--quick --json` and checks the SHAPE of what it reports: every scenario ran, the metric
/// families are there, every value is finite. It asserts nothing about how fast anything is (a
/// quick run in a debug build is not a measurement).
///
/// In-process, against the scenario LIBRARY (`HydrangeaWireBenchScenarios`): the executable is
/// `main.swift` alone and holds the allocation probe, which defines `malloc` and `free` on Linux and
/// must not be linked into the package's test binary. Without the probe the allocation metrics are
/// left out of this run (the scenarios say so); the executable's run reports them.
@Suite("Wire benchmark smoke") struct WireBenchmarkSmokeTests {
    private static let expectedScenarios = [
        "codec.fixtures", "codec.large", "codec.json", "pipeline.copies", "noise.throughput",
        "noise.floor", "misc.qualifier", "latency.load", "fanout",
    ]

    @Test(.timeLimit(.minutes(5))) func aQuickRunReportsEveryScenario() async throws {
        var printed = ""
        let exitCode = await runBenchmark(
            arguments: ["--quick", "--json"], emit: { printed += $0 + "\n" })
        #expect(exitCode == 0, "the benchmark exited with \(exitCode)")

        let document = try #require(
            try JSONSerialization.jsonObject(with: Data(printed.utf8)) as? [String: Any],
            "the benchmark did not print one JSON document")
        let meta = try #require(document["meta"] as? [String: Any])
        #expect(meta["quick"] as? Bool == true)
        let scenarios = (meta["scenarios"] as? [String]) ?? []
        for id in Self.expectedScenarios { #expect(scenarios.contains(id), "scenario \(id) did not run") }

        let metrics = try #require(document["metrics"] as? [[String: Any]])
        let names = metrics.compactMap { $0["name"] as? String }
        for prefix in [
            "encode.fixture.", "decode.fixture.", "encode.large.", "decode.large.", "decode.json.",
            "pipeline.", "noise.seal.", "noise.floor.", "misc.qualifier.", "latency.idle.",
            "latency.load.", "fanout.",
        ] {
            #expect(names.contains { $0.hasPrefix(prefix) }, "no metric starts with \(prefix)")
        }
        for metric in metrics {
            let name = metric["name"] as? String ?? "?"
            let value = metric["value"] as? Double ?? .nan
            #expect(value.isFinite && value >= 0, "\(name) is \(value)")
            #expect((metric["unit"] as? String)?.isEmpty == false, "\(name) has no unit")
            #expect((metric["iterations"] as? Int ?? -1) >= 0, "\(name) has no iteration count")
        }
        #expect(
            names.contains { $0.hasPrefix("encode.fixture.v1.client.") },
            "the corpus produced no client message")
    }
}
