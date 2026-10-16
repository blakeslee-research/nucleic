import Foundation

/// Why a scenario was refused. The first two cases are the R19.1 invariants a file can break.
public enum HydrangeaDrillScenarioError: Error, Sendable, Equatable {
    /// I1: a scenario names a session it did not create. Only a manual drill may opt a real
    /// session in, one at a time, after a confirmation.
    case namesRealSession(String)
    /// I4: every drill has a hard expiry.
    case missingExpiry
    case invalidExpiry(Double)
    /// The timeline cannot finish before the expiry at this time scale.
    case outlastsExpiry(scenarioSeconds: Double, timeScale: Double, expirySeconds: Double)
    case unsupportedFormat(String)
    case unsupportedVersion(Int)
    case invalidTimeScale(Double)
    case invalidDuration(Double)
    case unknownRole(String)
    case duplicateName(String)
    case invalidStep(index: Int, reason: String)
    case invalidExpectation(index: Int, reason: String)
    /// Safety holds on every runner, so a safety expectation cannot wait on a capability.
    case gatedSafetyExpectation(index: Int)
}

public extension HydrangeaDrillScenario {
    /// Every workload session name.
    var workloadNames: Set<String> { Set(workload.map(\.name)) }

    /// Refuses a scenario that a runner must not play. I4 and I1 come first so that a file
    /// breaking an invariant is always refused for that reason.
    func validate() throws {
        guard let expirySeconds else { throw HydrangeaDrillScenarioError.missingExpiry }
        guard expirySeconds.isFinite, expirySeconds > 0 else {
            throw HydrangeaDrillScenarioError.invalidExpiry(expirySeconds)
        }
        if let real = workload.first(where: { $0.sessionID != nil }) {
            throw HydrangeaDrillScenarioError.namesRealSession(real.sessionID ?? real.name)
        }
        let sessions = workloadNames
        let referenced = timeline.compactMap { step -> String? in
            if case .fault(let fault) = step.action { return fault.session }
            return nil
        } + expectations.safety.compactMap(\.session) + expectations.liveness.compactMap(\.session)
        if let unknown = referenced.first(where: { !sessions.contains($0) }) {
            throw HydrangeaDrillScenarioError.namesRealSession(unknown)
        }

        guard format == Self.formatIdentifier else {
            throw HydrangeaDrillScenarioError.unsupportedFormat(format)
        }
        guard version == Self.currentVersion else {
            throw HydrangeaDrillScenarioError.unsupportedVersion(version)
        }
        guard timeScale.isFinite, timeScale > 0 else {
            throw HydrangeaDrillScenarioError.invalidTimeScale(timeScale)
        }
        guard durationSeconds.isFinite, durationSeconds > 0 else {
            throw HydrangeaDrillScenarioError.invalidDuration(durationSeconds)
        }
        guard durationSeconds / timeScale <= expirySeconds else {
            throw HydrangeaDrillScenarioError.outlastsExpiry(
                scenarioSeconds: durationSeconds, timeScale: timeScale,
                expirySeconds: expirySeconds)
        }

        let hosts = roles.hosts
        var names: Set<String> = []
        for name in hosts + [roles.phone].compactMap({ $0 }) {
            guard name != Roles.relay, !name.isEmpty else {
                throw HydrangeaDrillScenarioError.unknownRole(name)
            }
            guard names.insert(name).inserted else {
                throw HydrangeaDrillScenarioError.duplicateName(name)
            }
        }
        var sessionNames: Set<String> = []
        for session in workload where !sessionNames.insert(session.name).inserted {
            throw HydrangeaDrillScenarioError.duplicateName(session.name)
        }
        let hostSet = Set(hosts)
        func requireHost(_ role: String?) throws {
            if let role, !hostSet.contains(role) {
                throw HydrangeaDrillScenarioError.unknownRole(role)
            }
        }
        for path in roles.directPaths ?? [] {
            guard path.between.count == 2, path.between[0] != path.between[1] else {
                throw HydrangeaDrillScenarioError.unknownRole(path.between.joined(separator: ","))
            }
            for role in path.between { try requireHost(role) }
        }
        for session in workload {
            // A standby is another host: the subject cannot stand by for its own session.
            try requireHost(session.standby)
            if let standby = session.standby, standby == roles.subject {
                throw HydrangeaDrillScenarioError.unknownRole(standby)
            }
        }

        var previous = 0.0
        for (index, step) in timeline.enumerated() {
            func invalid(_ reason: String) -> HydrangeaDrillScenarioError {
                .invalidStep(index: index, reason: reason)
            }
            guard step.at.isFinite, step.at >= previous else {
                throw invalid("steps must be in time order from 0")
            }
            guard step.at <= durationSeconds else { throw invalid("after the scenario ends") }
            previous = step.at
            switch step.action {
            case .set(let change):
                try requireHost(change.role)
                guard change.field.accepts(change.value) else {
                    throw invalid("\(change.value) is not a valid \(change.field.rawValue)")
                }
            case .clear(let clear):
                try requireHost(clear.role)
            case .ramp(let ramp):
                try requireHost(ramp.role)
                guard ramp.field.isNumeric, ramp.overSeconds > 0,
                      ramp.field.accepts(.number(ramp.from)), ramp.field.accepts(.number(ramp.to))
                else { throw invalid("a ramp needs a numeric field, valid ends and a duration") }
            case .announce(let announcement):
                try requireHost(announcement.role)
                guard announcement.deadlineSeconds >= 0 else { throw invalid("negative deadline") }
            case .evacuate(let evacuation):
                try requireHost(evacuation.role)
            case .wait(let wait):
                switch (wait.seconds, wait.event, wait.timeoutSeconds) {
                case (let seconds?, nil, nil) where seconds > 0: break
                case (nil, _?, let timeout?) where timeout > 0: break
                default: throw invalid("a wait is either seconds, or an event with a timeout")
                }
            case .fault(let fault):
                try validate(fault, hosts: hostSet, invalid: invalid)
            }
        }

        for (index, expectation) in expectations.safety.enumerated() {
            guard (expectation.requires ?? []).isEmpty else {
                throw HydrangeaDrillScenarioError.gatedSafetyExpectation(index: index)
            }
            try validate(expectation, index: index, hosts: hostSet)
        }
        for (offset, expectation) in expectations.liveness.enumerated() {
            try validate(
                expectation, index: expectations.safety.count + offset, hosts: hostSet)
        }
    }

    private func validate(
        _ fault: Fault, hosts: Set<String>,
        invalid: (String) -> HydrangeaDrillScenarioError
    ) throws {
        if let role = fault.role, !hosts.contains(role) {
            throw HydrangeaDrillScenarioError.unknownRole(role)
        }
        let needsRole: Bool
        switch fault.kind {
        case .crash, .processCrash, .relaunch, .freeze, .thaw, .heal, .refugeDeparts,
            .refugeRefuses:
            needsRole = true
        case .partition:
            needsRole = true
            for target in fault.from ?? [] where target != Roles.relay && !hosts.contains(target) {
                throw HydrangeaDrillScenarioError.unknownRole(target)
            }
        case .blackout, .sigterm:
            needsRole = true
            guard let seconds = fault.seconds, seconds > 0 else {
                throw invalid("\(fault.kind.rawValue) needs seconds")
            }
        case .degrade:
            needsRole = true
            guard fault.bandwidthKbps != nil || fault.latencyMilliseconds != nil
                || fault.lossPercent != nil
            else { throw invalid("degrade needs a bandwidth, latency or loss") }
        case .cutAt:
            needsRole = false
            guard fault.step != nil else { throw invalid("cutAt needs a step") }
        case .windDownHangs:
            needsRole = false
            guard fault.session != nil else { throw invalid("windDownHangs needs a session") }
        }
        if needsRole && fault.role == nil { throw invalid("\(fault.kind.rawValue) needs a role") }
    }

    private func validate(_ expectation: Expectation, index: Int, hosts: Set<String>) throws {
        func invalid(_ reason: String) -> HydrangeaDrillScenarioError {
            .invalidExpectation(index: index, reason: reason)
        }
        if let role = expectation.role, !hosts.contains(role) {
            throw HydrangeaDrillScenarioError.unknownRole(role)
        }
        if let within = expectation.withinMilliseconds, !(within.isFinite && within > 0) {
            throw invalid("withinMilliseconds must be positive")
        }
        switch expectation.kind {
        case .exactlyOneOwner, .noResuscitationFromSimulatedDeparture, .noTakeover:
            break
        case .nothingSeizedBy, .neverConfirmsGone, .intactOnReturn, .stepsDown,
            .evacuationStarted:
            guard expectation.role != nil else { throw invalid("needs a role") }
        case .promoted:
            guard expectation.role != nil, let within = expectation.withinSeconds, within > 0
            else { throw invalid("promoted needs a role and withinSeconds") }
        case .presenceShows:
            let presenceFields: Set<String> = [
                "powerSource", "batteryBucket", "alwaysOn", "hostStrain", "failureDomain",
                "drill", "departing",
            ]
            guard expectation.role != nil, let field = expectation.field,
                  presenceFields.contains(field), expectation.value != nil
            else { throw invalid("presenceShows needs a role, a presence field and a value") }
        case .noDispatchTo:
            guard expectation.role != nil else { throw invalid("needs a role") }
            if let within = expectation.withinSeconds, within <= 0 {
                throw invalid("noDispatchTo needs a positive withinSeconds")
            }
        case .evacuationOutcome:
            guard expectation.role != nil, let outcome = expectation.outcome,
                  Expectation.evacuationOutcomes.contains(outcome)
            else { throw invalid("evacuationOutcome needs a role and a known outcome") }
            if let refuge = expectation.refuge, !hosts.contains(refuge) {
                throw HydrangeaDrillScenarioError.unknownRole(refuge)
            }
        case .standbyLive:
            guard expectation.role != nil, let within = expectation.withinSeconds, within > 0
            else { throw invalid("standbyLive needs a role and withinSeconds") }
        case .standbyCoverage:
            guard expectation.role != nil else { throw invalid("needs a role") }
            if let within = expectation.withinSeconds, within <= 0 {
                throw invalid("standbyCoverage needs a positive withinSeconds")
            }
        case .promotedFromLane:
            guard expectation.role != nil, expectation.withinMilliseconds != nil else {
                throw invalid("promotedFromLane needs a role and withinMilliseconds")
            }
        }
    }
}

/// Reads and writes scenario files. Decoding validates, so a runner never sees a scenario that
/// breaks an invariant. Encoding is canonical (sorted keys, two-space pretty printing, a trailing
/// newline), which lets the library's files double as pinned fixtures.
public enum HydrangeaDrillScenarioCodec {
    public static func decode(_ data: Data) throws -> HydrangeaDrillScenario {
        let scenario = try JSONDecoder().decode(HydrangeaDrillScenario.self, from: data)
        try scenario.validate()
        return scenario
    }

    public static func encode(_ scenario: HydrangeaDrillScenario) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(scenario) + Data("\n".utf8)
    }
}

/// A drill's identity (I3). Every simulated value, fault, run record and event a drill causes
/// carries it.
public struct HydrangeaDrillID: RawRepresentable, Codable, Sendable, Hashable,
    CustomStringConvertible
{
    public let rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }

    public static func generate() -> HydrangeaDrillID {
        HydrangeaDrillID(rawValue: "drill-" + UUID().uuidString.lowercased().prefix(8))
    }
}

/// Drill sessions are named so that anything can tell them from real ones (I1, I3).
public enum HydrangeaDrillSessionNaming {
    public static let prefix = "drill."

    public static func sessionID(drill: HydrangeaDrillID, workload name: String) -> SessionID {
        SessionID(rawValue: "\(prefix)\(drill.rawValue).\(name)")
    }

    public static func isDrillSession(_ id: SessionID) -> Bool {
        id.rawValue.hasPrefix(prefix)
    }

    /// The drill that created `id`, or nil for a real session.
    public static func drill(of id: SessionID) -> HydrangeaDrillID? {
        guard isDrillSession(id) else { return nil }
        let rest = id.rawValue.dropFirst(prefix.count)
        guard let dot = rest.firstIndex(of: ".") else { return nil }
        return HydrangeaDrillID(rawValue: String(rest[..<dot]))
    }
}
