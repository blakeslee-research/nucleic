import Foundation
import HydrangeaProjectionStore
import HydrangeaProtocol

/// Product half of unified-projection readiness, advertised at `com.nucleic.projection`.
public struct NucleicPeerFacet: Sendable, Codable, Equatable {
    public let version: Int
    public let sessionFacet: Int
    public let projectFacet: Int

    public init(version: Int = 1, sessionFacet: Int = 1, projectFacet: Int = 1) {
        self.version = version
        self.sessionFacet = sessionFacet
        self.projectFacet = projectFacet
    }
}

public enum NucleicProjectionReadiness {
    public enum Reason: String, Sendable, Codable, Equatable {
        case missingGenericCapability
        case missingProductFacet
        case unsupportedProductFacetVersion
        case unsupportedSessionFacetVersion
        case unsupportedProjectFacetVersion
    }

    public enum Readiness: Sendable, Equatable {
        case ready
        case requiresUpdate(Reason)
    }

    public static let supportedProductFacetVersions: Set<Int> = [1]
    public static let supportedSessionFacetVersions: Set<Int> = [1]
    public static let supportedProjectFacetVersions: Set<Int> = [1]

    public static func evaluate(
        capabilities: WireCapabilities?,
        peerFacets: [String: JSONValue]?
    ) -> Readiness {
        guard capabilities?.canServeUnifiedProjection == true else {
            return .requiresUpdate(.missingGenericCapability)
        }
        guard let facet: NucleicPeerFacet = NucleicFacetCodec.decode(
            from: peerFacets, namespace: NucleicFacetNamespace.projection).value
        else { return .requiresUpdate(.missingProductFacet) }
        guard supportedProductFacetVersions.contains(facet.version) else {
            return .requiresUpdate(.unsupportedProductFacetVersion)
        }
        guard supportedSessionFacetVersions.contains(facet.sessionFacet) else {
            return .requiresUpdate(.unsupportedSessionFacetVersion)
        }
        guard supportedProjectFacetVersions.contains(facet.projectFacet) else {
            return .requiresUpdate(.unsupportedProjectFacetVersion)
        }
        return .ready
    }
}

extension HydrangeaHostProjection {
    public var nucleicReadiness: NucleicProjectionReadiness.Readiness {
        NucleicProjectionReadiness.evaluate(capabilities: capabilities, peerFacets: peerFacets)
    }
}
