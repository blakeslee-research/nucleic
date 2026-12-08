import Foundation
import Testing

@testable import HydrangeaProtocol

/// Tenancy T4 (owner decision ac, §6 item 16): `WireProject.repoKey` is a new optional field, encoded only when set. A
/// project without one writes exactly the bytes it wrote before the field existed, so no `protocol-abi` vector changes
/// (the corpus test, `ProtocolABIFixtureTests`, still holds all 545), and a frame from a host that predates the field
/// decodes with `repoKey` nil.
@Suite struct WireProjectRepoKeyCodingTests {
    /// `WireProject` as it was before T4: the same keys in the same order, no `repoKey`. What an older host sends.
    private struct LegacyWireProject: Codable, Equatable {
        let id: ProjectID
        let name: String
        let defaultBranch: String
        let sessionCount: Int
        let activeCount: Int
        let isNucleicControlled: Bool
        let nvrsionActive: Bool
        let sandboxed: Bool
        let branches: [String]
        let rootPath: String?
        let appFacets: [String: JSONValue]?
    }

    private static let legacy = LegacyWireProject(
        id: ProjectID(rawValue: "p1"), name: "Alpha", defaultBranch: "main", sessionCount: 3,
        activeCount: 1, isNucleicControlled: true, nvrsionActive: false, sandboxed: true,
        branches: ["main", "dev"], rootPath: "/Users/someone/alpha",
        appFacets: ["com.example.alpha": .string("x")])

    private static func project(repoKey: String?) -> WireProject {
        WireProject(
            id: ProjectID(rawValue: "p1"), name: "Alpha", defaultBranch: "main", sessionCount: 3,
            activeCount: 1, isNucleicControlled: true, nvrsionActive: false, sandboxed: true,
            branches: ["main", "dev"], rootPath: "/Users/someone/alpha",
            appFacets: ["com.example.alpha": .string("x")], repoKey: repoKey)
    }

    /// The bytes of a project without the key are the bytes of the pre-T4 shape: the field costs nothing where unset.
    @Test func aProjectWithoutRepoKeyEncodesToTheOldBytes() throws {
        let now = try CBOREncoder().encode(Self.project(repoKey: nil))
        let before = try CBOREncoder().encode(Self.legacy)
        #expect(now == before)
        // And the same through JSON, key by key.
        let nowJSON = try JSONEncoder().encode(Self.project(repoKey: nil))
        let beforeJSON = try JSONEncoder().encode(Self.legacy)
        let a = try #require(try JSONSerialization.jsonObject(with: nowJSON) as? NSDictionary)
        let b = try #require(try JSONSerialization.jsonObject(with: beforeJSON) as? NSDictionary)
        #expect(a == b)
        // Setting it adds bytes; it never changes the others.
        let withKey = try CBOREncoder().encode(Self.project(repoKey: "project.abc123"))
        #expect(withKey.count > now.count)
    }

}
