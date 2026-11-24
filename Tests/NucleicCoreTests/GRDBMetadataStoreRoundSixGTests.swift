// H3 landing 1, round 6g, W5 (.orchestra-notes/h3-6g-w5.md), review RD, RD6f-5 (H3-D144): the store call a move uses to
// set its new location again writes ONLY the project's two location columns, so whatever a concurrent whole-row save put
// into the row (its name, sandbox value, settings) is kept. In-memory database only: no file, no process-wide state.
import Foundation
import Testing

@testable import NucleicCore

@Suite("H3 round 6g (W5): setProjectLocation writes only the location")
struct GRDBMetadataStoreRoundSixGTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeProject() -> Project {
        Project(
            id: .generate(), name: "w5 before", rootPath: "/repos/w5-old",
            defaultBranch: "main", defaultBackend: .claudeCode,
            worktreeBase: "/bases/w5-old", setupScript: "make setup", setupPolicy: .warn, createdAt: now)
    }

    /// A whole-row save (another window's edit: a new name, a sandbox value, another setup script) lands after the move
    /// built its copy; then the location is set. The row holds the new location AND every field of that save. A pin
    /// (one `UPDATE` of two columns); it would fail if the call saved a stale whole row.
    @Test func setProjectLocationWritesOnlyTheLocation() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let original = makeProject()
        try await store.saveProject(original)

        var edited = original
        edited.name = "w5 renamed meanwhile"
        edited.setupScript = "make other"
        edited.sandbox = ProjectSandbox(enabled: true)
        try await store.saveProject(edited)

        // Round 6h (class T: the signature, Z6g-16): the call names the old place and the old base it replaces.
        #expect(try await store.setProjectLocation(
            id: original.id, expectedRoots: ["/repos/w5-old"], rootPath: "/moved/w5-new",
            worktreeBase: "/moved/bases/w5-new", previousWorktreeBase: "/bases/w5-old") == .changed)
        var expected = edited
        expected.rootPath = "/moved/w5-new"
        expected.worktreeBase = "/moved/bases/w5-new"
        #expect(try await store.loadProjects() == [expected])

        // A nil base is written as none.
        #expect(try await store.setProjectLocation(
            id: original.id, expectedRoots: ["/moved/w5-new"], rootPath: "/moved/w5-new",
            worktreeBase: nil, previousWorktreeBase: "/moved/bases/w5-new") == .changed)
        expected.worktreeBase = nil
        #expect(try await store.loadProjects() == [expected])

        // Setting the location it already has still finds the row (SQLite counts a matched row as changed).
        #expect(try await store.setProjectLocation(
            id: original.id, expectedRoots: ["/moved/w5-new"], rootPath: "/moved/w5-new",
            worktreeBase: nil, previousWorktreeBase: nil) == .changed)
    }

    /// A row that is gone: false, and nothing is created.
    @Test func aMissingRowIsNotCreated() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let other = makeProject()
        try await store.saveProject(other)
        // Round 6h (class T: the signature, Z6g-16): a gone row reads `.rowMissing`.
        #expect(try await store.setProjectLocation(
            id: .generate(), expectedRoots: ["/repos/w5-old"], rootPath: "/moved/x",
            worktreeBase: nil, previousWorktreeBase: nil) == .rowMissing)
        #expect(try await store.loadProjects() == [other])
    }
}
