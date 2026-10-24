import Foundation

/// What an environment could observe when an event was recorded
/// (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §6). A set of facets, not a level: a consumer that
/// needs to prove an *absence* (B7's `notObserved`) reads the one facet it needs.
///
/// A facet is listed only when the source can show that something did **not** happen. Shell
/// redirects can show a write happened but never that none did, so a shell-only environment lists
/// `shellCommands` alone, and its redirect writes ride as ordinary positive `fileWrite` events.
///
/// `facets == nil` is *unknown* coverage (a legacy import, §3.8), which is never read as empty.
/// Encodes as `{"facets":[…]}` with the facets sorted by raw value, or `{}` when unknown.
public struct HydrangeaTraceCoverage: Sendable, Hashable, Codable {
    public enum Facet: String, Sendable, Hashable, CaseIterable {
        case shellCommands
        case processExec
        case fileWrites
        case network
        case dns
        case credentialReads
    }

    /// The level derived from the facets, for the UI and C4's reporting. Never an input to B7.
    public enum Level: String, Sendable, Hashable, Codable {
        /// Shell plus the kernel's exec, write and network facets.
        case full
        /// The kernel facets without the shell (a scratch box, or an image without the shell).
        case kernelOnly
        /// The shell and no kernel facet.
        case shellOnly
        /// Some other combination (an Endpoint Security guest without network events).
        case partial
        case none
        /// Coverage was not recorded.
        case unknown
    }

    public typealias OpenFacet = HydrangeaTraceOpen<Facet>

    /// Sorted by raw value; nil is unknown coverage.
    public let facets: [OpenFacet]?

    public init(facets: [OpenFacet]?) {
        self.facets = facets.map { Self.normalized($0) }
    }

    public init(_ facets: Set<Facet>) {
        self.init(facets: facets.map { .known($0) })
    }

    public static let unknown = HydrangeaTraceCoverage(facets: nil)
    public static let none = HydrangeaTraceCoverage(Set<Facet>())
    /// A gate-active session container with the shell, before DNS capture and credential rules.
    public static let containerWithShell = HydrangeaTraceCoverage(
        [.shellCommands, .processExec, .fileWrites, .network])
    public static let shellOnly = HydrangeaTraceCoverage([.shellCommands])
    /// A macOS VM guest the host sees only through its shell drain (§6): the same facets as
    /// `shellOnly`, named for the environment so a reader of the guest path does not have to infer it.
    public static let macGuestShell = shellOnly
    /// A macOS VM guest with an active, entitled Endpoint Security client (§6): exec and file-write
    /// events as well as the shell, and never network, DNS or credential reads. Reads as `.partial`.
    public static let macGuestEndpointSecurity = HydrangeaTraceCoverage(
        [.shellCommands, .processExec, .fileWrites])

    public var isKnown: Bool { facets != nil }

    public func has(_ facet: Facet) -> Bool {
        facets?.contains(.known(facet)) ?? false
    }

    public var level: Level {
        guard let facets else { return .unknown }
        let known = Set(facets.compactMap(\.known))
        let kernel: Set<Facet> = [.processExec, .fileWrites, .network]
        if known.isEmpty { return .none }
        if kernel.isSubset(of: known) {
            return known.contains(.shellCommands) ? .full : .kernelOnly
        }
        if known == [.shellCommands] { return .shellOnly }
        return .partial
    }

    /// The facets present in both: what a slice spanning two environments can prove. Unknown on
    /// either side is unknown.
    public func intersection(_ other: HydrangeaTraceCoverage) -> HydrangeaTraceCoverage {
        guard let facets, let others = other.facets else { return .unknown }
        let keep = Set(others)
        return HydrangeaTraceCoverage(facets: facets.filter { keep.contains($0) })
    }

    private static func normalized(_ facets: [OpenFacet]) -> [OpenFacet] {
        Array(Set(facets)).sorted { $0.rawValue < $1.rawValue }
    }

    private enum CodingKeys: String, CodingKey { case facets }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(facets: try c.decodeIfPresent([OpenFacet].self, forKey: .facets))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(facets, forKey: .facets)
    }
}
