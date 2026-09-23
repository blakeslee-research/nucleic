import Foundation
import Testing

@testable import NucleicCore

@Suite("ACPMCPServers")
struct ACPMCPServersTests {
    @Test func sessionDescriptorsIncludeBridgedAndContainerLocalServers() throws {
        let launch = MCPLaunchSpec(
            bridged: [Self.bridgedServer("team-tools")],
            containerLocal: [
                MCPContainerServer(
                    id: "local-id", name: "local-db", command: "/usr/bin/local-mcp",
                    args: ["--stdio", "two words"], env: ["TOKEN": "secret"]),
                MCPContainerServer(
                    id: "cwd-id", name: "cwd-server", command: "/opt/bin/server",
                    args: ["--flag"], env: ["B": "two", "A": "one"],
                    cwd: "/repo/a path/with \"quotes\" and $variables"),
            ])

        let value = ACPBackend.mcpServers(
            serverURL: "http://127.0.0.1:9099/mcp", token: "token", launchSpec: launch)
        let entries = try #require(value.arrayValue)
        let byName = Dictionary(uniqueKeysWithValues: entries.compactMap { entry in
            entry["name"]?.stringValue.map { ($0, entry) }
        })

        #expect(Set(byName.keys) == ["nucleic", "team-tools", "local-db", "cwd-server"])
        #expect(byName["nucleic"]?["type"]?.stringValue == "http")
        #expect(byName["nucleic"]?["url"]?.stringValue == "http://127.0.0.1:9099/mcp")
        #expect(Self.authorization(in: byName["nucleic"]) == "Bearer token")

        #expect(byName["team-tools"]?["type"]?.stringValue == "http")
        #expect(
            byName["team-tools"]?["url"]?.stringValue
                == "http://127.0.0.1:9099/mcp/servers/team-tools")
        #expect(Self.authorization(in: byName["team-tools"]) == "Bearer token")

        #expect(byName["local-db"]?["type"] == nil)
        #expect(byName["local-db"]?["command"]?.stringValue == "/usr/bin/local-mcp")
        #expect(Self.strings(in: byName["local-db"]?["args"]) == ["--stdio", "two words"])
        #expect(Self.environment(in: byName["local-db"]) == ["TOKEN": "secret"])

        // ACP has no stdio `cwd` field, so the directory rides in the shared `shellLaunch` wrapper
        // every harness now uses rather than a hand-rolled `cd "$0" && exec "$@"` one.
        #expect(byName["cwd-server"]?["command"]?.stringValue == "/bin/sh")
        #expect(Self.strings(in: byName["cwd-server"]?["args"]) == [
            "-c",
            """
            cd '/repo/a path/with "quotes" and $variables' || exit 127
            exec '/opt/bin/server' '--flag'
            """,
        ])
        #expect(Self.environment(in: byName["cwd-server"]) == ["A": "one", "B": "two"])
    }

    /// H1 — the descriptors go over the ACP wire, so a resolved secret must not be in them. It rides
    /// in the agent process's own environment, which the agent passes down to the server it spawns.
    @Test func secretsAreNamedInTheDescriptorAndCarriedByTheAgentEnvironment() throws {
        let server = MCPContainerServer(
            id: "secret-id", name: "secretive", command: "/opt/bin/server",
            args: ["--go"], env: ["PLAIN": "visible"],
            secretEnv: ["API_KEY": "s3cr3t-value"])
        let launch = MCPLaunchSpec(containerLocal: [server])
        // Derived, not spelled out: the holder carries a hash suffix so two server names that fold
        // to the same shell identifier cannot share one variable.
        let holder = server.harnessSecretEnvPrefix + "_API_KEY"

        let value = ACPBackend.mcpServers(
            serverURL: "http://127.0.0.1:9099/mcp", token: "token", launchSpec: launch)
        let rendered = value.canonicalString()
        let entry = try #require(value.arrayValue?.first { $0["name"]?.stringValue == "secretive" })

        #expect(!rendered.contains("s3cr3t-value"))
        #expect(entry["command"]?.stringValue == "/bin/sh")
        #expect(Self.strings(in: entry["args"]) == [
            "-c",
            "export API_KEY=\"$\(holder)\"\nexec '/opt/bin/server' '--go'",
        ])
        #expect(Self.environment(in: entry) == ["PLAIN": "visible"])
        #expect(ACPBackend.mcpHarnessEnvironment(for: launch) == [holder: "s3cr3t-value"])
    }

    /// M4 — ACP's harness environment used to be a last-write-wins dictionary merge, so two servers
    /// claiming one holder meant the later one's credential reaching both commands. Names that fold
    /// to the same shell identifier now get distinct holders, and a genuine clash keeps the first.
    @Test func collidingServerNamesKeepDistinctHarnessHolders() {
        let first = MCPContainerServer(
            id: "a", name: "github-api", command: "/opt/a", secretEnv: ["TOKEN": "value-a"])
        let second = MCPContainerServer(
            id: "b", name: "github_api", command: "/opt/b", secretEnv: ["TOKEN": "value-b"])
        let env = ACPBackend.mcpHarnessEnvironment(
            for: MCPLaunchSpec(containerLocal: [first, second]))

        #expect(env.count == 2)
        #expect(env[first.harnessSecretEnvPrefix + "_TOKEN"] == "value-a")
        #expect(env[second.harnessSecretEnvPrefix + "_TOKEN"] == "value-b")

        // The same name twice is one holder, and it is the first definition's value — not whichever
        // the loop happened to reach last.
        let duplicate = ACPBackend.mcpHarnessEnvironment(
            for: MCPLaunchSpec(containerLocal: [
                first,
                MCPContainerServer(
                    id: "c", name: "github-api", command: "/opt/c",
                    secretEnv: ["TOKEN": "value-c"]),
            ]))
        #expect(duplicate == [first.harnessSecretEnvPrefix + "_TOKEN": "value-a"])
    }

    @Test func localServersRemainAvailableWithoutTheNucleicHTTPRoute() throws {
        let launch = MCPLaunchSpec(containerLocal: [
            MCPContainerServer(id: "local", name: "local", command: "local-mcp")
        ])
        let entries = try #require(ACPBackend.mcpServers(
            serverURL: nil, token: nil, launchSpec: launch).arrayValue)
        #expect(entries.count == 1)
        #expect(entries[0]["name"]?.stringValue == "local")
    }

    @Test func onlyNucleicAndRunBridgedServersSkipTheSecondPrompt() {
        let bridged: Set<String> = ["team-tools"]
        #expect(ACPBackend.concernsNucleicMCP(
            .object(["serverName": .string("nucleic")]), bridgedServerNames: bridged))
        #expect(ACPBackend.concernsNucleicMCP(
            .object(["server": .string("team-tools")]), bridgedServerNames: bridged))
        #expect(ACPBackend.concernsNucleicMCP(
            .object(["toolName": .string("mcp__team-tools__create_issue")]),
            bridgedServerNames: bridged))
        // M4: `title` is free-form prose the agent writes, so only the unambiguous qualified form
        // counts there — the bare `<name>__` form is an identity only on a tool-name field.
        #expect(ACPBackend.concernsNucleicMCP(
            .object(["title": .string("mcp__team-tools__create_issue")]),
            bridgedServerNames: bridged))
        #expect(!ACPBackend.concernsNucleicMCP(
            .object(["title": .string("team-tools__create_issue")]),
            bridgedServerNames: bridged))
        #expect(ACPBackend.concernsNucleicMCP(
            .object(["name": .string("team-tools__create_issue")]),
            bridgedServerNames: bridged))

        #expect(!ACPBackend.concernsNucleicMCP(
            .object(["server": .string("local-db")]), bridgedServerNames: bridged))
        #expect(!ACPBackend.concernsNucleicMCP(
            .object(["toolName": .string("mcp__team-tools-extra__write")]),
            bridgedServerNames: bridged))
        #expect(!ACPBackend.concernsNucleicMCP(
            .object(["toolName": .string("create_issue")]), bridgedServerNames: bridged))
    }

    /// M4 — a server named `git` is a word that turns up in ordinary prose, so the `<name>.` and
    /// `<name>:` separators the matcher used to accept made every `git`-ish title skip its approval.
    @Test func aShortServerNameDoesNotSwallowUnrelatedTitles() {
        let bridged: Set<String> = ["git"]
        #expect(!ACPBackend.concernsNucleicMCP(
            .object(["title": .string("git: push")]), bridgedServerNames: bridged))
        #expect(!ACPBackend.concernsNucleicMCP(
            .object(["title": .string("git.push")]), bridgedServerNames: bridged))
        #expect(!ACPBackend.concernsNucleicMCP(
            .object(["kind": .string("git: push")]), bridgedServerNames: bridged))
        #expect(!ACPBackend.concernsNucleicMCP(
            .object(["toolName": .string("git.push")]), bridgedServerNames: bridged))
        // Exact equality on the server fields, so a near-miss name is not a match.
        #expect(!ACPBackend.concernsNucleicMCP(
            .object(["serverName": .string("github")]), bridgedServerNames: bridged))

        #expect(ACPBackend.concernsNucleicMCP(
            .object(["toolName": .string("git__push")]), bridgedServerNames: bridged))
        #expect(ACPBackend.concernsNucleicMCP(
            .object(["title": .string("mcp__git__push")]), bridgedServerNames: bridged))
        #expect(ACPBackend.concernsNucleicMCP(
            .object(["serverName": .string("git")]), bridgedServerNames: bridged))
    }

    @Test func resumeSpecsKeepTheirMCPLaunchConfiguration() throws {
        let launch = MCPLaunchSpec(bridged: [Self.bridgedServer("bridge")])
        let resume = ResumeSpec(
            sessionID: SessionID(rawValue: UUID().uuidString),
            backendSessionID: "backend-session",
            worktree: "/tmp/worktree",
            prompt: AgentInput(text: "continue"),
            mcp: launch)
        #expect(ACPBackend.runSpec(resuming: resume).mcp == launch)
        #expect(GrokBuildBackend.runSpec(resuming: resume).mcp == launch)
    }

    private static func authorization(in entry: JSONValue?) -> String? {
        entry?["headers"]?.arrayValue?.first(where: {
            $0["name"]?.stringValue == "Authorization"
        })?["value"]?.stringValue
    }

    private static func strings(in value: JSONValue?) -> [String] {
        value?.arrayValue?.compactMap(\.stringValue) ?? []
    }

    private static func environment(in entry: JSONValue?) -> [String: String] {
        Dictionary(uniqueKeysWithValues: entry?["env"]?.arrayValue?.compactMap { value in
            guard let name = value["name"]?.stringValue,
                let setting = value["value"]?.stringValue
            else { return nil }
            return (name, setting)
        } ?? [])
    }

    private static func bridgedServer(_ name: String) -> MCPBridgedServer {
        MCPBridgedServer(config: MCPServerConfig(
            id: "\(name)-id", name: name, source: .nucleic,
            transport: .http(url: URL(string: "https://example.com/\(name)")!, headers: [:])))
    }
}
