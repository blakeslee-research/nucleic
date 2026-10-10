import Foundation
import HydrangeaProtocol

public struct NucleicFacetDiagnostic: Sendable, Equatable {
    public enum Reason: String, Sendable, Equatable {
        case malformedPayload
    }

    public let hostID: String
    public let key: String
    public let namespace: String
    public let reason: Reason

    public init(hostID: String, key: String, namespace: String, reason: Reason) {
        self.hostID = hostID
        self.key = key
        self.namespace = namespace
        self.reason = reason
    }
}

/// Converts product-owned Codable schemas to and from Hydrangea's opaque JSON carrier.
public enum NucleicFacetCodec {
    public static func encode<Value: Encodable>(_ value: Value) -> JSONValue? {
        guard let data = try? encoder.encode(value) else { return nil }
        return try? JSONValue(parsing: data)
    }

    public static func decode<Value: Decodable>(
        _ type: Value.Type = Value.self,
        from facets: [String: JSONValue]?,
        namespace: String,
        hostID: String = "",
        key: String = ""
    ) -> (value: Value?, diagnostic: NucleicFacetDiagnostic?) {
        guard let value = facets?[namespace] else { return (nil, nil) }
        do {
            // Decoded in place. Round-tripping through `JSONEncoder` + `JSONDecoder` re-serialized
            // and re-parsed an already-parsed tree once per session, per project and per host on
            // every fold — about half the fold's main-thread cost in the 0.8.1 (999) hang samples.
            return (try decoder.decode(type, from: value), nil)
        } catch {
            return (
                nil,
                NucleicFacetDiagnostic(
                    hostID: hostID, key: key, namespace: namespace,
                    reason: .malformedPayload))
        }
    }

    public static func setting<Value: Encodable>(
        _ value: Value,
        namespace: String,
        in facets: [String: JSONValue]? = nil
    ) -> [String: JSONValue] {
        var result = facets ?? [:]
        if let encoded = encode(value) { result[namespace] = encoded }
        return result
    }

    /// Shared, not computed: these were `var`s, so every facet encode/decode in the fold allocated
    /// and configured a fresh coder before doing any work. Both are stateless once configured.
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    private static let decoder = JSONValueDecoder()
}

extension SessionSummary {
    /// Strict facet access. An absent or malformed namespace remains unknown.
    public var nucleicFacet: NucleicSessionFacet? {
        NucleicFacetCodec.decode(
            from: appFacets, namespace: NucleicFacetNamespace.session).value
    }

    /// One-release dual-emit compatibility path. Remove after the supported upgrade window.
    public func nucleicFacet(legacyFallback: Bool) -> NucleicSessionFacet? {
        guard legacyFallback else { return nucleicFacet }
        guard appFacets?[NucleicFacetNamespace.session] == nil else { return nucleicFacet }
        let legacyOrchestra = Self.isLegacyOrchestraEffort(effort)
        return NucleicSessionFacet(
            orchestra: legacyOrchestra,
            autoShip: autoShip,
            routedLevel: routedLevel,
            routedPurpose: routedPurpose)
    }

    private static func isLegacyOrchestraEffort(_ effort: String?) -> Bool {
        guard let normalized = effort?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        else { return false }
        let base = normalized.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            .first.map(String.init)
        return base == "orchestra" || base == "ultracode"
    }
}

extension WireProject {
    /// Strict facet access. An absent or malformed namespace remains unknown.
    public var nucleicFacet: NucleicProjectFacet? {
        NucleicFacetCodec.decode(
            from: appFacets, namespace: NucleicFacetNamespace.project).value
    }

    /// One-release dual-emit compatibility path. Remove after the supported upgrade window.
    public func nucleicFacet(legacyFallback: Bool) -> NucleicProjectFacet? {
        guard legacyFallback else { return nucleicFacet }
        guard appFacets?[NucleicFacetNamespace.project] == nil else { return nucleicFacet }
        return NucleicProjectFacet(
            isNucleicControlled: isNucleicControlled,
            nvrsionActive: nvrsionActive)
    }
}

extension HostInfo {
    public var nucleicFacet: NucleicPeerFacet? {
        NucleicFacetCodec.decode(
            from: appFacets, namespace: NucleicFacetNamespace.projection).value
    }
}
