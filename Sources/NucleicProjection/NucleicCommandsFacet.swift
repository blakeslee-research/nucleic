import Foundation
import HydrangeaProtocol

/// Which product commands a host accepts beyond the v1 `com.nucleic.command` table, published in
/// its peer facet map under ``NucleicCommandsFacet/namespace``. It is Nucleic's counterpart to the
/// capability bits in Hydrangea's welcome: a new verb, action or parameter is advertised here, so
/// product features never need a field in the SDK's capability struct.
///
/// An owner that predates a field decodes neither the new tag nor the new action raw value — it
/// would refuse the whole request — and ignores a new payload key, silently running the old
/// default. So a viewer asks ``accepts(_:)`` before offering the control or sending the parameter,
/// and an older owner simply doesn't get either.
///
/// Each field is the schema version the host accepts for that feature, or nil when it doesn't.
public struct NucleicCommandsFacet: Sendable, Codable, Equatable {
    public static let namespace = "com.nucleic.commands"

    /// What this build accepts as an owner and sends as a viewer. A field moves from nil to 1 in
    /// the same change that lands its dispatcher case and its sender.
    public static let current = NucleicCommandsFacet(
        markSessionDone: 1, pullRequestDraft: 1, contextSwitchControls: 1,
        misrouteCarryChoice: 1, fastMode: 1)

    public var version: Int
    /// `NucleicAppCommand.markSessionDone`.
    public var markSessionDone: Int?
    /// The title/body/base/draft the PR sheet collects, on `openPullRequest` and on the Autoship
    /// suggestion's `openPullRequest` action.
    public var pullRequestDraft: Int?
    /// Context Switch's `useDigest` and `cancel` actions, and the composer draft carried on
    /// `accept`/`useDigest`.
    public var contextSwitchControls: Int?
    /// The wrong-project card's "Bring my uncommitted changes over" choice on restart.
    public var misrouteCarryChoice: Int?
    /// `NucleicAppCommand.setFastMode`, and `fastMode` on a chat started from another device.
    public var fastMode: Int?

    public init(
        version: Int = 1, markSessionDone: Int? = nil, pullRequestDraft: Int? = nil,
        contextSwitchControls: Int? = nil, misrouteCarryChoice: Int? = nil,
        fastMode: Int? = nil
    ) {
        self.version = version
        self.markSessionDone = markSessionDone
        self.pullRequestDraft = pullRequestDraft
        self.contextSwitchControls = contextSwitchControls
        self.misrouteCarryChoice = misrouteCarryChoice
        self.fastMode = fastMode
    }

    private enum CodingKeys: String, CodingKey {
        case version, markSessionDone, pullRequestDraft, contextSwitchControls
        case misrouteCarryChoice, fastMode
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        markSessionDone = try? container.decodeIfPresent(Int.self, forKey: .markSessionDone)
        pullRequestDraft = try? container.decodeIfPresent(Int.self, forKey: .pullRequestDraft)
        contextSwitchControls = try? container.decodeIfPresent(Int.self, forKey: .contextSwitchControls)
        misrouteCarryChoice = try? container.decodeIfPresent(Int.self, forKey: .misrouteCarryChoice)
        fastMode = try? container.decodeIfPresent(Int.self, forKey: .fastMode)
    }

    /// Read the facet out of a host's `appFacets`. Nil when absent or malformed: such a host
    /// accepts only the v1 command table.
    public init?(facets: [String: JSONValue]?) {
        guard let facet = NucleicFacetCodec.decode(
            Self.self, from: facets, namespace: Self.namespace).value
        else { return nil }
        self = facet
    }

    /// `facets` with this facet set on it.
    public func setting(in facets: [String: JSONValue]?) -> [String: JSONValue] {
        NucleicFacetCodec.setting(self, namespace: Self.namespace, in: facets)
    }

    /// Whether a host advertising `self` accepts `feature` in the version this build sends.
    public func accepts(_ feature: KeyPath<NucleicCommandsFacet, Int?>) -> Bool {
        guard let theirs = self[keyPath: feature], let ours = Self.current[keyPath: feature] else {
            return false
        }
        return theirs == ours
    }
}
