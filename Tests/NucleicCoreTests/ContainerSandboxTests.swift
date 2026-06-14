import Foundation
import Testing

@testable import NucleicCore

@Suite("Container sandbox")
struct ContainerSandboxTests {

    // MARK: - exec argument construction

    @Test func execProcessSpecOrdersFlagsAndArgv() {
        let runtime = ContainerRuntime(executable: "container")
        let spec = runtime.execProcessSpec(
            name: "nucleic-abc12345",
            workdir: "/Users/me/repos/demo-wt",
            env: ["ANTHROPIC_API_KEY": "sk-test", "HOME": "/root"],
            argv: ["claude", "-p", "--verbose"])

        #expect(spec.executable == "container")
        // exec, --interactive, --workdir <wd>, then env (keys sorted), name, argv.
        #expect(spec.args == [
            "exec", "--interactive", "--workdir", "/Users/me/repos/demo-wt",
            "--env", "ANTHROPIC_API_KEY=sk-test",
            "--env", "HOME=/root",
            "nucleic-abc12345",
            "claude", "-p", "--verbose",
        ])
        #expect(spec.stdinMode == .pipe)
    }

    // MARK: - mount formatting

    @Test func mountArgsFormatReadWriteAndReadOnly() {
        let runtime = ContainerRuntime()
        #expect(runtime.mountArgs(.init(host: "/a", container: "/a", readOnly: false))
            == ["--volume", "/a:/a"])
        #expect(runtime.mountArgs(.init(host: "/home/.claude", container: "/staging", readOnly: true))
            == ["--volume", "/home/.claude:/staging:ro"])
    }

    // MARK: - container-list parsing (orphan reconcile)

    @Test func parseContainerNamesPicksNucleicEntries() {
        let runtime = ContainerRuntime()
        let output = """
            ID            IMAGE                 STATE     NAME
            abc           nucleic-sandbox       running   nucleic-abc12345
            def           someother:latest      running   unrelated-box
            ghi           nucleic-sandbox       stopped   nucleic-def67890
            """
        let names = Set(runtime.parseContainerNames(output))
        #expect(names == ["nucleic-abc12345", "nucleic-def67890"])
    }

    // MARK: - stable naming

    @Test func containerNameDerivesFromSessionShortID() {
        let id = SessionID(rawValue: "abcdef12-3456-7890-aaaa-bbbbbbbbbbbb")
        #expect(ContainerManager.containerName(for: id) == "nucleic-abcdef12")
    }

    /// `UUID().uuidString` is uppercase; the container name must be lowercased so it both
    /// validates as a container name and matches the reconcile parser.
    @Test func containerNameLowercasesUppercaseUUID() {
        let id = SessionID(rawValue: "E621E1F8-C36C-495A-93FC-0C247A3E6E5F")
        let name = ContainerManager.containerName(for: id)
        #expect(name == "nucleic-e621e1f8")
        #expect(ContainerRuntime.isContainerName(name))
    }

    // MARK: - sandbox config persistence

    @Test func projectSandboxRoundTripsThroughStore() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let project = Project(
            id: .generate(), name: "demo", rootPath: "/repos/demo", defaultBranch: "main",
            sandbox: ProjectSandbox(enabled: true, image: "custom:1", idleTimeoutSeconds: 600),
            createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        try await store.saveProject(project)
        let loaded = try await store.loadProjects()
        #expect(loaded == [project])
        #expect(loaded.first?.sandbox?.enabled == true)
        #expect(loaded.first?.sandbox?.image == "custom:1")
        #expect(loaded.first?.sandbox?.idleTimeoutSeconds == 600)
    }

    @Test func hostExecRoundTripsAndLegacyJSONDefaultsToFalse() async throws {
        // New field survives a round-trip.
        let sandbox = ProjectSandbox(enabled: true, idleTimeoutSeconds: 600, allowHostExec: true)
        let data = try JSONEncoder().encode(sandbox)
        #expect(try JSONDecoder().decode(ProjectSandbox.self, from: data).allowHostExec == true)

        // Rows persisted before `allowHostExec` existed decode with the default (false) rather
        // than failing the whole blob (the store decodes sandbox config with `try?`).
        let legacy = Data(#"{"enabled":true,"idleTimeoutSeconds":900}"#.utf8)
        let decoded = try JSONDecoder().decode(ProjectSandbox.self, from: legacy)
        #expect(decoded.enabled == true)
        #expect(decoded.allowHostExec == false)
    }

    @Test func projectWithoutSandboxLoadsAsNil() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let project = Project(name: "plain", rootPath: "/repos/plain", defaultBranch: "main")
        try await store.saveProject(project)
        let loaded = try await store.loadProjects()
        #expect(loaded.first?.sandbox == nil)
    }

    @Test func resolvedImageFallsBackToBundledDefault() {
        #expect(ProjectSandbox(enabled: true, image: nil).resolvedImage == ProjectSandbox.defaultImage)
        #expect(ProjectSandbox(enabled: true, image: "  ").resolvedImage == ProjectSandbox.defaultImage)
        #expect(ProjectSandbox(enabled: true, image: "x:2").resolvedImage == "x:2")
    }

    // MARK: - approval MCP URL host rewrite

    @Test func mcpConfigRewritesHostForContainerGateway() {
        let server = MCPApprovalServer()
        let host = server.mcpConfigJSON(port: 5050, token: "tok")
        #expect(host.contains("http://127.0.0.1:5050/mcp"))

        let gateway = server.mcpConfigJSON(host: "192.168.64.1", port: 5050, token: "tok")
        #expect(gateway.contains("http://192.168.64.1:5050/mcp"))
        #expect(gateway.contains("Bearer tok"))
    }
}
