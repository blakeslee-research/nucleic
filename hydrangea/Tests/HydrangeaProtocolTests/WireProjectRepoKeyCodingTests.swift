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

    private static func jsonKeys(_ project: WireProject) throws -> Set<String> {
        let data = try JSONEncoder().encode(project)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return Set(object.keys)
    }

    @Test func repoKeyIsAbsentWhenNil() throws {
        let keys = try Self.jsonKeys(Self.project(repoKey: nil))
        #expect(!keys.contains("repoKey"))
        #expect(keys.isSuperset(of: ["id", "name", "defaultBranch", "sessionCount", "activeCount", "rootPath"]))
    }

    @Test func repoKeyIsPresentWhenSet() throws {
        let keys = try Self.jsonKeys(Self.project(repoKey: "project.abc123"))
        #expect(keys.contains("repoKey"))
        let wire = try CBOREncoder().encode(Self.project(repoKey: "project.abc123"))
        let back = try CBORDecoder().decode(WireProject.self, from: wire)
        #expect(back.repoKey == "project.abc123")
        #expect(back == Self.project(repoKey: "project.abc123"))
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

    @Test func anOldFrameDecodesWithNoRepoKey() throws {
        let oldFrame = try CBOREncoder().encode(Self.legacy)
        let decoded = try CBORDecoder().decode(WireProject.self, from: oldFrame)
        #expect(decoded.repoKey == nil)
        #expect(decoded == Self.project(repoKey: nil))
        // The same for JSON written by an older host.
        let oldJSON = try JSONEncoder().encode(Self.legacy)
        let fromJSON = try JSONDecoder().decode(WireProject.self, from: oldJSON)
        #expect(fromJSON == Self.project(repoKey: nil))
    }

    /// A dashboard carries the field inside its projects and nowhere else changes: a snapshot of unset projects round-trips
    /// to the same value, and one with a key keeps it.
    @Test func aDashboardCarriesTheKeyOnItsProjects() throws {
        let snapshot = DashboardSnapshot(
            counts: .empty, activity: [],
            projects: [Self.project(repoKey: nil), Self.project(repoKey: "project.abc123")], todos: [])
        let back = try CBORDecoder().decode(
            DashboardSnapshot.self, from: CBOREncoder().encode(snapshot))
        #expect(back.projects.map(\.repoKey) == [nil, "project.abc123"])
        #expect(back == snapshot)
    }
}
