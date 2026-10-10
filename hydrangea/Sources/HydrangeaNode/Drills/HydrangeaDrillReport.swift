import Foundation
import HydrangeaProtocol

/// What a drill run found (docs/AGENT_EVACUATION.md R19.6). Structural metadata only, never
/// content: roles, workload names, generations and times. Every event carries the drill's ID (I3).
public struct HydrangeaDrillReport: Codable, Sendable, Equatable {
    public enum Runner: String, Codable, Sendable {
        case pure
        case node
        case live
    }

    public enum EndedBy: String, Codable, Sendable {
        /// The timeline ran to its duration.
        case completed
        /// The hard expiry came first (I4).
        case expired
    }

    public enum ExpectationSet: String, Codable, Sendable {
        case safety
        case liveness
    }

    public enum Outcome: Codable, Sendable, Equatable {
        case pass
        case fail(String)
        /// The runner lacks a capability the expectation needs, so it was not evaluated.
        case pending(missing: [HydrangeaDrillCapability])

        public var isPass: Bool { self == .pass }
        public var isFailure: Bool {
            if case .fail = self { return true }
            return false
        }
    }

    public struct ExpectationResult: Codable, Sendable, Equatable {
        public let set: ExpectationSet
        public let expectation: HydrangeaDrillScenario.Expectation
        public let outcome: Outcome

        public init(
            set: ExpectationSet, expectation: HydrangeaDrillScenario.Expectation, outcome: Outcome
        ) {
            self.set = set
            self.expectation = expectation
            self.outcome = outcome
        }
    }

    public struct Event: Codable, Sendable, Equatable {
        public let drillID: HydrangeaDrillID
        /// Scenario seconds since the timeline started.
        public let at: Double
        public let role: String?
        public let kind: String
        public let detail: String

        public init(
            drillID: HydrangeaDrillID, at: Double, role: String?, kind: String, detail: String
        ) {
            self.drillID = drillID
            self.at = at
            self.role = role
            self.kind = kind
            self.detail = detail
        }
    }

    public let drillID: HydrangeaDrillID
    public let scenario: String
    public let runner: Runner
    public let endedBy: EndedBy
    public let capabilities: [HydrangeaDrillCapability]
    public let results: [ExpectationResult]
    public let events: [Event]

    public init(
        drillID: HydrangeaDrillID, scenario: String, runner: Runner, endedBy: EndedBy,
        capabilities: [HydrangeaDrillCapability], results: [ExpectationResult], events: [Event]
    ) {
        self.drillID = drillID
        self.scenario = scenario
        self.runner = runner
        self.endedBy = endedBy
        self.capabilities = capabilities
        self.results = results
        self.events = events
    }

    public func results(_ set: ExpectationSet) -> [ExpectationResult] {
        results.filter { $0.set == set }
    }

    /// Every safety expectation passed.
    public var safetyHolds: Bool { results(.safety).allSatisfy { $0.outcome.isPass } }

    /// No expectation failed; pending ones are not failures.
    public var passed: Bool { !results.contains { $0.outcome.isFailure } }
}
