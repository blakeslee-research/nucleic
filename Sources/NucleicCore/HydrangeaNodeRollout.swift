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

        return .legacy
    }

    private static func clampToCompiledCheckpoint(
        _ resolved: HydrangeaNodeRollout,
        source: String
    ) -> HydrangeaNodeRollout {
        switch resolved {
        case .legacy, .server:
            return resolved
        case .client, .replicationProducer:
            #if canImport(os)
            hydrangeaNodeRolloutLog.warning(
                "\(source, privacy: .public)=\(resolved.rawValue, privacy: .public) is not compiled yet; clamping to server")
            #endif
            return .server
        }
    }
}
