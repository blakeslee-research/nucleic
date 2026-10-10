import Foundation
import HydrangeaProtocol

/// The live-view namespaces Nucleic serves over Hydrangea (docs/REMOTE_LIVE_VIEWS.md §5.2).
/// Hydrangea only checks their grammar; what each one means is decided here and in the host's
/// `NucleicLiveViewService`.
public enum NucleicLiveViewNamespace {
    /// A session's hydrashell rows: a snapshot `replace`, then `append` deltas.
    public static let shell = "com.nucleic.view.shell"
    /// One row's full redacted preview, fetched when the viewer expands it. One-shot.
    public static let shellPayload = "com.nucleic.view.shell-payload"
    /// A VM guest's screen.
    public static let vmScreen = "com.nucleic.view.vm-screen"
    /// A shared interactive terminal.
    public static let terminal = "com.nucleic.view.terminal"
    /// A worktree listing or one file's content.
    public static let files = "com.nucleic.view.files"
}

/// Which view schemas a host serves, published in its peer facet map under
/// ``NucleicViewsFacet/namespace`` (docs/REMOTE_LIVE_VIEWS.md §5.1). A viewer treats a panel as
/// live only when the Welcome's `canServeLiveViews` bit is set *and* this facet names a schema
/// version it understands, which keeps product names out of Hydrangea's capability struct.
///
/// Each field is the schema version the host speaks for that panel, or nil when it serves none.
public struct NucleicViewsFacet: Codable, Sendable, Equatable {
    public static let namespace = "com.nucleic.views"

    /// The schema versions this build understands, as a viewer, and serves, as a host. A field
    /// moves from nil to 1 in the same change that lands its producer and its viewer.
    public static let current = NucleicViewsFacet(shell: 1, vmScreen: 1, terminal: 1, files: 1)

    /// What a host publishes: ``current`` minus the panels this machine can't produce or won't
    /// share. A host without the VM service or a hardware encoder names no screen, and one whose
    /// owner turned terminal sharing off names no terminal, so no viewer offers either.
    public static func hosting(vmScreen: Bool, terminal: Bool) -> NucleicViewsFacet {
        var facet = current
        if !vmScreen { facet.vmScreen = nil }
        if !terminal { facet.terminal = nil }
        return facet
    }

    public var version: Int
    public var shell: Int?
    public var vmScreen: Int?
    public var terminal: Int?
    public var files: Int?

    public init(
        version: Int = 1, shell: Int? = nil, vmScreen: Int? = nil, terminal: Int? = nil,
        files: Int? = nil
    ) {
        self.version = version
        self.shell = shell
        self.vmScreen = vmScreen
        self.terminal = terminal
        self.files = files
    }

    /// Read the facet out of a host's `appFacets`. Nil when absent or malformed: a host that
    /// doesn't publish it serves no Nucleic views, whatever its Welcome says.
    public init?(facets: [String: JSONValue]?) {
        guard let value = facets?[Self.namespace],
            let facet = try? LiveViewJSON.decode(Self.self, from: value)
        else { return nil }
        self = facet
    }

    /// `facets` with this facet set on it.
    public func setting(in facets: [String: JSONValue]?) -> [String: JSONValue] {
        var result = facets ?? [:]
        if let value = try? LiveViewJSON.encode(self) { result[Self.namespace] = value }
        return result
    }

    /// Whether a host advertising `self` serves `panel` in a version this build can read.
    public func serves(_ panel: KeyPath<NucleicViewsFacet, Int?>) -> Bool {
        guard let theirs = self[keyPath: panel], let ours = Self.current[keyPath: panel] else {
            return false
        }
        return theirs == ours
    }
}

/// `JSONValue` ⇄ `Codable` for the small params and facets that ride as `JSONValue`.
public enum LiveViewJSON {
    public static func encode<Value: Encodable>(_ value: Value) throws -> JSONValue {
        try JSONValue(parsing: encoder.encode(value))
    }

    public static func decode<Value: Decodable>(
        _ type: Value.Type = Value.self, from value: JSONValue
    ) throws -> Value {
        try decoder.decode(type, from: value)
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static let decoder = JSONValueDecoder()
}
