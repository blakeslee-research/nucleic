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

    @Test func theCodecFixtureCoversEveryKind() throws {
        let scenario = try HydrangeaDrillScenarioCodec.decode(
            Data(contentsOf: HydrangeaDrillScenarioLibrary.codecFixture))
        var actions: Set<String> = []
        var faults: Set<Scenario.Fault.Kind> = []
        var fields: Set<HydrangeaDrillConditionField> = []
        var waits: Set<String> = []
        for step in scenario.timeline {
            switch step.action {
            case .set(let change):
                actions.insert("set")
                fields.insert(change.field)
            case .clear: actions.insert("clear")
            case .ramp(let ramp):
                actions.insert("ramp")
                fields.insert(ramp.field)
            case .announce: actions.insert("announce")
            case .fault(let fault):
                actions.insert("fault")
                faults.insert(fault.kind)
            case .evacuate: actions.insert("evacuate")
            case .wait(let wait):
                actions.insert("wait")
                waits.insert(wait.seconds == nil ? "event" : "seconds")
            }
        }
        #expect(actions == ["set", "clear", "ramp", "announce", "fault", "evacuate", "wait"])
        #expect(faults == Set(Scenario.Fault.Kind.allCases))
        #expect(fields == Set(HydrangeaDrillConditionField.allCases))
        #expect(waits == ["event", "seconds"])
        #expect(Set(scenario.workload.map(\.kind)) == Set(Scenario.WorkloadSession.Kind.allCases))
        let expectations = scenario.expectations.safety + scenario.expectations.liveness
        #expect(Set(expectations.map(\.kind)) == Set(Scenario.Expectation.Kind.allCases))
    }

    @Test func theCodecFixtureDecodesToTheModel() throws {
        let scenario = try HydrangeaDrillScenarioCodec.decode(
            Data(contentsOf: HydrangeaDrillScenarioLibrary.codecFixture))
        #expect(scenario.format == "hydrangea.drill-scenario")
        #expect(scenario.version == 1)
        #expect(scenario.timeScale == 60)
        #expect(scenario.expirySeconds == 600)
        #expect(scenario.roles.hosts == ["subject", "refuge-1", "refuge-2", "observer-1"])
        #expect(scenario.roles.phone == "phone")
        #expect(scenario.roles.directPaths?.first == Scenario.DirectPath(
            between: ["subject", "refuge-1"], medium: .lan, rttMilliseconds: 1.5,
            jitterMilliseconds: 0.25))
        #expect(scenario.timeline.contains(Scenario.Step(at: 0, .ramp(Scenario.Ramp(
            field: .batteryPercent, from: 40, to: 5, overSeconds: 7200)))))
        #expect(scenario.timeline.contains(Scenario.Step(at: 0, .set(Scenario.ConditionChange(
            field: .lowPowerMode, value: .bool(true))))))
        #expect(scenario.timeline.contains(Scenario.Step(at: 130, .fault(Scenario.Fault(
            .partition, role: "observer-1", from: ["subject", "relay"])))))
        #expect(scenario.timeline.contains(Scenario.Step(at: 80, .wait(Scenario.Wait(
            event: .ownerChanged, timeoutSeconds: 30)))))
        #expect(scenario.expectations.liveness.first == Scenario.Expectation(
            .promoted, role: "refuge-1", session: "idle-1", withinSeconds: 90,
            requires: [.automaticFailover]))
    }

    // MARK: I4

    @Test func aScenarioWithoutAnExpiryIsRefused() throws {
        var object = try fixture()
        object["expirySeconds"] = nil
        #expect(try refusal(object) == .missingExpiry)
        object["expirySeconds"] = 0
        #expect(try refusal(object) == .invalidExpiry(0))
    }

    @Test func aScenarioThatCannotFinishBeforeItsExpiryIsRefused() throws {
        var object = try fixture()
        object["timeScale"] = 1
        #expect(try refusal(object) == .outlastsExpiry(
            scenarioSeconds: 7200, timeScale: 1, expirySeconds: 600))
    }

    // MARK: I1

    @Test func aWorkloadSessionNamingARealSessionIsRefused() throws {
        var object = try fixture()
        var workload = try #require(object["workload"] as? [[String: Any]])
        workload[0]["sessionID"] = "5B0C9C49-2C37-4C1D-9E0B-3E0A3F1E2D11"
        object["workload"] = workload
        #expect(try refusal(object) == .namesRealSession("5B0C9C49-2C37-4C1D-9E0B-3E0A3F1E2D11"))
    }

    @Test func anExpectationOrFaultNamingAnotherSessionIsRefused() throws {
        var object = try fixture()
        var expectations = try #require(object["expectations"] as? [String: Any])
        expectations["safety"] = [["kind": "noTakeover", "session": "my-real-chat"]]
        object["expectations"] = expectations
        #expect(try refusal(object) == .namesRealSession("my-real-chat"))

        object = try fixture()
        var timeline = try #require(object["timeline"] as? [[String: Any]])
        timeline.append(["at": 7100, "fault": ["kind": "windDownHangs", "session": "real"]])
        object["timeline"] = timeline
        #expect(try refusal(object) == .namesRealSession("real"))
    }

    // MARK: Structure

    @Test func aSafetyExpectationCannotWaitOnACapability() throws {
        var object = try fixture()
        var expectations = try #require(object["expectations"] as? [String: Any])
        expectations["safety"] = [["kind": "exactlyOneOwner", "requires": ["automaticFailover"]]]
        object["expectations"] = expectations
        #expect(try refusal(object) == .gatedSafetyExpectation(index: 0))
    }

    @Test func anUnknownCapabilityStillDecodes() throws {
        var object = try fixture()
        var expectations = try #require(object["expectations"] as? [String: Any])
        expectations["liveness"] = [["kind": "noTakeover", "requires": ["quantumDetection"]]]
        object["expectations"] = expectations
        let scenario = try decode(object)
        #expect(scenario.expectations.liveness.first?.requires
            == [HydrangeaDrillCapability(rawValue: "quantumDetection")])
    }

    @Test func aStepHoldsExactlyOneAction() throws {
        for step: [String: Any] in [
            ["at": 1, "evacuate": [String: Any](), "wait": ["seconds": 5]],
            ["at": 1],
        ] {
            var object = try fixture()
            object["timeline"] = [step]
            #expect(throws: DecodingError.self) { try decode(object) }
        }
    }

    @Test func formatVersionRolesAndValuesAreChecked() throws {
        var object = try fixture()
        object["version"] = 2
        #expect(try refusal(object) == .unsupportedVersion(2))

        object = try fixture()
        object["format"] = "something-else"
        #expect(try refusal(object) == .unsupportedFormat("something-else"))

        object = try fixture()
        object["timeline"] = [["at": 1, "fault": ["kind": "crash", "role": "nobody"]]]
        #expect(try refusal(object) == .unknownRole("nobody"))

        object = try fixture()
        object["timeline"] = [["at": 1, "set": ["field": "batteryPercent", "value": "high"]]]
        #expect(try refusal(object) == .invalidStep(
            index: 0, reason: #"text("high") is not a valid batteryPercent"#))

        object = try fixture()
        object["timeline"] = [
            ["at": 5, "evacuate": [String: Any]()], ["at": 1, "evacuate": [String: Any]()],
        ]
        #expect(try refusal(object) == .invalidStep(
            index: 1, reason: "steps must be in time order from 0"))

        object = try fixture()
        object["timeline"] = [["at": 1, "fault": ["kind": "blackout", "role": "subject"]]]
        #expect(try refusal(object) == .invalidStep(index: 0, reason: "blackout needs seconds"))
    }

    @Test func drillSessionsAreNamedForTheirDrill() {
        let drill = HydrangeaDrillID(rawValue: "drill-1a2b3c4d")
        let id = HydrangeaDrillSessionNaming.sessionID(drill: drill, workload: "idle-1")
        #expect(id.rawValue == "drill.drill-1a2b3c4d.idle-1")
        #expect(HydrangeaDrillSessionNaming.isDrillSession(id))
        #expect(HydrangeaDrillSessionNaming.drill(of: id) == drill)
        #expect(!HydrangeaDrillSessionNaming.isDrillSession(SessionID.generate()))
        #expect(HydrangeaDrillID.generate().rawValue.hasPrefix("drill-"))
    }

    @Test func theOverlayRampsAndDerivesMinutesRemaining() {
        let start = Date(timeIntervalSince1970: 1_000)
        var overlay = HydrangeaDrillConditionOverlay()
        #expect(overlay.isEmpty)
        overlay.ramp(.batteryPercent, from: 40, to: 5, starting: start, over: 7200)
        #expect(overlay.value(of: .batteryPercent, at: start) == .number(40))
        #expect(overlay.value(of: .batteryPercent, at: start + 3600) == .number(22.5))
        #expect(overlay.value(of: .batteryPercent, at: start + 9000) == .number(5))
        // 35 points over 120 minutes: at 22.5 % there are about 77 minutes left.
        let minutes = overlay.derivedMinutesRemaining(at: start + 3600) ?? 0
        #expect(abs(minutes - 22.5 / (35.0 / 120)) < 1e-9)
        #expect(overlay.value(of: .lid, at: start) == nil)
        overlay.announce(.shutdown, at: start, deadline: start + 20)
        #expect(overlay.transitionDue(at: start + 19) == nil)
        #expect(overlay.transitionDue(at: start + 20)?.kind == .shutdown)
        overlay.removeAll()
        #expect(overlay.isEmpty && !overlay.simulatesDeparture)
    }
}
