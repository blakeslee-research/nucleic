import Foundation
import HydrangeaProtocol

@testable import HydrangeaTrace

/// Builds a session's events the way a producer would: agent signals through a step clock, every
/// other body placed against it, sequenced from 1.
struct TraceTestEvents {
    static let session = SessionID(rawValue: "5E55-0000-4000-8000-00000000C3C3")
    static let container = HydrangeaTraceEnvironmentRef(.container, id: "ctr-1")

    var clock = HydrangeaTraceStepClock()
    var events: [HydrangeaTraceEvent] = []
    var coverage: HydrangeaTraceCoverage = .containerWithShell
    var environment = TraceTestEvents.container

    mutating func agent(_ signal: HydrangeaTraceAgentSignal, at: UInt64) {
        let placed = clock.apply(signal, atMs: at)
        append(at: at, turn: placed.turn, step: placed.step, source: .agent, body: .agentStep(placed.body))
    }

    mutating func attach(_ coverage: HydrangeaTraceCoverage, at: UInt64) {
        self.coverage = coverage
        let placed = clock.place(atMs: at)
        append(
            at: at, turn: placed.turn, step: placed.step, source: .ingest,
            body: .environment(HydrangeaTraceEnvironment(
                environment: environment, coverage: coverage, gate: "active")))
    }

    @discardableResult
    mutating func observe(
        _ body: HydrangeaTraceBody, at: UInt64, shellID: String? = nil,
        source: HydrangeaTraceAttribution.Source = .kernel,
        verdict: HydrangeaTraceAttribution.Verdict? = nil,
        role: HydrangeaTraceProcess.Role? = nil
    ) -> HydrangeaTraceEvent {
        let placed = clock.place(atMs: at, shellID: shellID)
        return append(
            at: at, turn: placed.turn, step: placed.step, source: source, body: body,
            verdict: verdict, role: role)
    }

    @discardableResult
    mutating func append(
        at: UInt64, turn: Int?, step: HydrangeaTraceStepRef,
        source: HydrangeaTraceAttribution.Source, body: HydrangeaTraceBody,
        verdict: HydrangeaTraceAttribution.Verdict? = nil, role: HydrangeaTraceProcess.Role? = nil
    ) -> HydrangeaTraceEvent {
        let event = HydrangeaTraceEvent(
            seq: UInt64(events.count + 1), generation: 1, atMs: at, sessionID: Self.session,
            attribution: HydrangeaTraceAttribution(
                turn: turn, step: step, host: "host-a", environment: environment,
                process: role.map { HydrangeaTraceProcess(pid: 42, comm: "x", role: .known($0)) },
                source: .known(source), coverage: coverage, verdict: verdict.map { .known($0) }),
            body: body)
        events.append(event)
        return event
    }

    static func write(_ path: String, _ scope: HydrangeaTraceFileWrite.Scope) -> HydrangeaTraceBody {
        .fileWrite(HydrangeaTraceFileWrite(path: path, op: .known(.create), scope: .known(scope)))
    }

    static func connect(_ scope: HydrangeaTraceNetworkConnect.Scope) -> HydrangeaTraceBody {
        .networkConnect(HydrangeaTraceNetworkConnect(
            family: .known(.tcp4), address: "93.184.216.34", port: 443, scope: .known(scope)))
    }
}
