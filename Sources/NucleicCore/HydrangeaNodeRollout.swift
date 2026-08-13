import Foundation

#if canImport(os)
import os
#endif

#if canImport(os)
private let hydrangeaNodeRolloutLog = Logger(
    subsystem: "com.nucleic", category: "hydrangea-node-rollout")
#endif

/// The highest HydrangeaNode ownership checkpoint compiled into the monorepo app.
public enum HydrangeaNodeRollout: String, Codable, Sendable {
    case legacy
    case server
    case client
    case replicationProducer

    public static let environmentKey = "NUCLEIC_HYDRANGEA_NODE_CHECKPOINT"
    public static let defaultsKey = "nucleic.hydrangea.nodeCheckpoint"

    /// Resolve once at AppStore construction. Environment overrides persisted defaults, and an
    /// invalid environment value fails closed instead of falling through to a riskier setting.
    public static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard
    ) -> HydrangeaNodeRollout {
        if let raw = environment[environmentKey] {
            guard let resolved = HydrangeaNodeRollout(rawValue: raw) else {
                #if canImport(os)
                hydrangeaNodeRolloutLog.warning(
                    "Invalid \(environmentKey, privacy: .public)=\(raw, privacy: .public); using legacy")
                #endif
                return .legacy
            }
            return clampToCompiledCheckpoint(resolved, source: environmentKey)
        }

        if let raw = defaults.string(forKey: defaultsKey) {
            guard let resolved = HydrangeaNodeRollout(rawValue: raw) else {
                #if canImport(os)
                hydrangeaNodeRolloutLog.warning(
                    "Invalid \(defaultsKey, privacy: .public)=\(raw, privacy: .public); using legacy")
                #endif
                return .legacy
            }
            return clampToCompiledCheckpoint(resolved, source: defaultsKey)
        }

        return .server
    }

    /// Resolve with an in-process override (the test task-local) taking precedence over the
    /// environment/defaults precedence chain. The override is clamped by the same compiled
    /// ceiling, so a test cannot select a checkpoint the binary does not implement.
    public static func resolve(
        override: HydrangeaNodeRollout?,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard
    ) -> HydrangeaNodeRollout {
        if let override {
            return clampToCompiledCheckpoint(override, source: "task-local override")
        }
        return resolve(environment: environment, defaults: defaults)
    }

    private static func clampToCompiledCheckpoint(
        _ resolved: HydrangeaNodeRollout,
        source: String
    ) -> HydrangeaNodeRollout {
        switch resolved {
        case .legacy, .server, .client:
            return resolved
        case .replicationProducer:
            #if canImport(os)
            hydrangeaNodeRolloutLog.warning(
                "\(source, privacy: .public)=\(resolved.rawValue, privacy: .public) is not compiled yet; clamping to client")
            #endif
            return .client
        }
    }
}
