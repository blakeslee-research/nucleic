import Foundation
import Testing
import HydrangeaProtocol

/// The scenario files: the six library scenarios and the codec fixture. They are pinned byte for
/// byte against the codec's canonical encoding. After an intentional format change, rewrite them
/// with `NUCLEIC_UPDATE_DRILL_SCENARIOS=1 swift test --filter HydrangeaDrill`.
enum HydrangeaDrillScenarioLibrary {
    static let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Scenarios", isDirectory: true)

    static let names = [
        "sudden-death",
        "asleep-in-bag",
        "observer-partition",
        "battery-lies",
        "lan-blip-false-positive",
        "sub-second-path-takeover",
        "wired-cut-needs-confirmation",
        "process-crash-takeover",
        "blackout-reconnect",
        "cut-at-offering",
        "cut-at-tombstoned",
        "low-battery-presence",
        "strain-repels-dispatch",
        "explicit-evacuate",
        "refuge-vanishes",
        "battery-drain",
        "lid-then-unplug",
        "os-shutdown",
        "runner-sigterm",
    ]

    static let codecFixture = directory.appendingPathComponent("Codec/every-kind.json")

    static func url(_ name: String) -> URL { directory.appendingPathComponent("\(name).json") }

    static func load(_ name: String) throws -> HydrangeaDrillScenario {
        try HydrangeaDrillScenarioCodec.decode(Data(contentsOf: url(name)))
    }

    /// Decodes `url`, rewrites it canonically when asked to, and returns both the file's bytes and
    /// the canonical encoding of what it decoded to.
    static func pin(_ url: URL) throws -> (file: Data, canonical: Data, HydrangeaDrillScenario) {
        let scenario = try HydrangeaDrillScenarioCodec.decode(Data(contentsOf: url))
        let canonical = try HydrangeaDrillScenarioCodec.encode(scenario)
        if ProcessInfo.processInfo.environment["NUCLEIC_UPDATE_DRILL_SCENARIOS"] == "1" {
            try canonical.write(to: url, options: .atomic)
        }
        return (try Data(contentsOf: url), canonical, scenario)
    }
}

@Suite struct HydrangeaDrillScenarioCodecTests {
    private typealias Scenario = HydrangeaDrillScenario

    private func fixture() throws -> [String: Any] {
        let data = try Data(contentsOf: HydrangeaDrillScenarioLibrary.codecFixture)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func decode(_ object: [String: Any]) throws -> Scenario {
        try HydrangeaDrillScenarioCodec.decode(JSONSerialization.data(withJSONObject: object))
    }

    private func refusal(_ object: [String: Any]) throws -> HydrangeaDrillScenarioError? {
        do {
            _ = try decode(object)
            return nil
        } catch let error as HydrangeaDrillScenarioError {
            return error
        }
    }

    @Test func theCodecFixtureRoundTripsByteForByte() throws {
        let (file, canonical, scenario) = try HydrangeaDrillScenarioLibrary.pin(
            HydrangeaDrillScenarioLibrary.codecFixture)
        #expect(canonical == file)
        #expect(try HydrangeaDrillScenarioCodec.decode(canonical) == scenario)
    }

    // MARK: I4

    // MARK: I1

    @Test func aWorkloadSessionNamingARealSessionIsRefused() throws {
        var object = try fixture()
        var workload = try #require(object["workload"] as? [[String: Any]])
        workload[0]["sessionID"] = "5B0C9C49-2C37-4C1D-9E0B-3E0A3F1E2D11"
        object["workload"] = workload
        #expect(try refusal(object) == .namesRealSession("5B0C9C49-2C37-4C1D-9E0B-3E0A3F1E2D11"))
    }

    // MARK: Structure

}
