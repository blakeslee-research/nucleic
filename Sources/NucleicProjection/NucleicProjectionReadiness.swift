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

    /// Why readiness could not be decided: the evidence a verdict needs is not there. Never shown
    /// as "update Nucleic" — a Mac we cannot reach tells us nothing about its build.
    public enum UnknownReason: String, Sendable, Codable, Equatable {
        /// The host is not on a live, authenticated connection, so its capabilities and facets are
        /// absent, or left over from a connection that has since ended.
        case notConnected
    }

    public enum Readiness: Sendable, Equatable {
        case ready
        /// Authenticated metadata from a live connection proves this build cannot read the host.
        case requiresUpdate(Reason)
        /// No such proof exists (yet): the host is disconnected or still connecting, so missing or
        /// stale metadata is not evidence of an old build.
        case unknown(UnknownReason)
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

extension NucleicProjectionReadiness {
    /// `evaluate(capabilities:peerFacets:)` gated on evidence. A failing verdict only counts as
    /// `requiresUpdate` when `connectivity` says the metadata arrived on a live, authenticated
    /// connection; a disconnected or still-connecting host's metadata is missing (a disconnect
    /// clears the facets) or older than its last connection, so the outcome is `unknown`. A host
    /// that evaluates `ready` stays ready — rows held through a reconnect grace keep showing.
    public static func evaluate(
        capabilities: WireCapabilities?,
        peerFacets: [String: JSONValue]?,
        connectivity: HydrangeaProjectionConnectivity
    ) -> Readiness {
        let verdict = evaluate(capabilities: capabilities, peerFacets: peerFacets)
        guard case .requiresUpdate = verdict else { return verdict }
        guard case .connected = connectivity else { return .unknown(.notConnected) }
        return verdict
    }
}

extension HydrangeaHostProjection {
    public var nucleicReadiness: NucleicProjectionReadiness.Readiness {
        NucleicProjectionReadiness.evaluate(
            capabilities: capabilities, peerFacets: peerFacets, connectivity: connectivity)
    }
}
