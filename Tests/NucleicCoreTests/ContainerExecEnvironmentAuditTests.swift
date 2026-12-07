import Foundation
import Testing

@testable import NucleicCore

/// Companion item E1, the audit of every place that executes something in a container with an
/// environment derived from a session's `ContainerSpec.env` other than the agent spawn itself. Such
/// a process runs as the agent's user, chosen by the agent (the monitor) or listed by `/proc` (the
/// probe), so it must never be handed a credential variable, whatever the login-proxied predicate
/// says.
///
/// What is pinned here without the container runtime:
///
/// - `NucleicCredentialPort.withoutCredentialVariables` removes exactly `credentialVariableNames`;
/// - the monitor's and the probe's environment builders (small pure functions) return no credential
///   variable for a spec that holds every one of them, and keep everything else;
/// - the set of source lines that read a spec's `env` and the set of files that call a container
///   exec, so a new reader or a new exec site fails this test until it is reviewed and listed here.
///
/// The audit, as of this change (file, function, the environment each passes):
///
/// | Site | Environment | Handling |
/// |---|---|---|
/// | `Runtime/NucleicPlatformTools.swift` `registerMonitor` → `spawnMonitorProcess` → `containerManager.exec` | the run's `ContainerSpec.env` | stripped by `monitorEnvironment(for:)` |
/// | `SessionController.swift` `probeContainerCommand` → `manager.exec` (MCP preflight) | the turn's `ContainerSpec.env` | stripped by `probeEnvironment(for:)` |
/// | `Runtime/NucleicPlatformTools.swift` `linux_container` tool `exec` (`manager.exec`, ~L2690) | only the control bridge's hook variables for the agent-created box (its own spec, not the session's) | none needed |
/// | `Runtime/NucleicWorkspaceExec.swift` `exec` (`manager.exec`, both arms) and `Container/ContainerManager+Product.swift` | the `WorkspaceExec.env` its caller built: the plugin's agent spawn (`cspec.env` merged by the Claude, Codex, Grok and ACP backends in `hydrangea/Plugins`) | the agent spawn itself: the credential variables there are the port's decided rule |
/// | `Container/Windows/WslcContainerEngine.swift` `performStart` (`container.create`) | `spec.env` as PID 1's environment | stripped by `withoutCredentialVariables` (E1-D16) |
/// | `MacVM/*` `exec` | a VM's own spec, never a session `ContainerSpec` | none needed |
///
/// Outside this target's reach, listed for the owner (no edit made): `hydrangea/Plugins/HydrangeaPluginKit/Backend/RunLeaseAgentHost.swift:45`
/// merges the credential environment into a leased run's spec (unused today: when used it is the
/// agent spawn); `hydrangea/Sources/HydrangeaWorkspaces/Lease/WorkspaceLeasePolicy.swift:137,239,251`
/// and `WorkspaceLeaseRunResolver.swift:83` copy `container.env` into a `WorkspaceSpec` at lease
/// time, which is container creation (the same persistence concern as Windows' create call), not an
/// exec. Every credential below is a sentinel built at run time and no assertion prints one.
@Suite("Container exec environments, the audit (E1)", .isolatedContainerSettings)
struct ContainerExecEnvironmentAuditTests {
    private static func sentinel(_ label: String) -> String { "SENT-\(label)-\(UUID().uuidString)" }

    /// The variables that must survive: structure, the control bridge, `GH_TOKEN` (until E3), paths.
    private static let kept: [String: String] = [
        "CLAUDE_CONFIG_DIR": "/sessions/s1/claude-home", "HOME": "/sessions/s1/claude-home",
        "PATH": "/usr/local/bin:/usr/bin:/bin", "NUCLEIC_CONTROL_HOST": "10.0.0.1",
        "NUCLEIC_CONTROL_PORT": "7000", "HYDRANGEAOS_BRIDGE": "1", "GH_TOKEN": "kept-until-e3",
        "CLAUDE_CODE_PLUGIN_SEED_DIR": "/host/plugins",
    ]

    /// A spec whose env holds every credential variable (each a distinct sentinel) and `kept`.
    private static func spec() -> (spec: ContainerSpec, values: [String]) {
        var env = kept
        var values: [String] = []
        for name in NucleicCredentialPort.credentialVariableNames {
            let value = sentinel(name)
            env[name] = value
            values.append(value)
        }
        let spec = ContainerSpec(
            name: "audit", image: "image", mounts: [], workdir: "/w", env: env,
            idleTimeout: 60, agentHomeStaging: "/staging", agentHomeWritable: "/writable")
        return (spec, values)
    }

    // MARK: The strip

    @Test("withoutCredentialVariables removes exactly credentialVariableNames and nothing else")
    func theStripRemovesExactlyTheSet() {
        let (spec, _) = Self.spec()

        let stripped = NucleicCredentialPort.withoutCredentialVariables(spec.env)

        #expect(stripped == Self.kept)
        #expect(
            Set(spec.env.keys).subtracting(stripped.keys) == NucleicCredentialPort.credentialVariableNames)
        #expect(NucleicCredentialPort.withoutCredentialVariables([:]).isEmpty)
    }

    @Test("credentialVariableNames holds the Claude subscription variables the port stages, and every forwarded ambient key")
    func theSetCoversTheSubscriptionVariables() {
        #expect(NucleicCredentialPort.claudeSubscriptionVariableNames
            .isSubset(of: NucleicCredentialPort.credentialVariableNames))
        #expect(Set(NucleicCredentialPort.forwardedAmbientKeys)
            .isSubset(of: NucleicCredentialPort.credentialVariableNames))
    }

    // MARK: The two builders

    @Test("The monitor's environment holds no credential variable for a spec that holds every one, keeps the rest, and is empty for a host run")
    func theMonitorEnvironmentIsStripped() {
        let (spec, values) = Self.spec()

        let env = NucleicPlatformTools.monitorEnvironment(for: spec)

        for name in NucleicCredentialPort.credentialVariableNames { #expect(env[name] == nil, "\(name)") }
        let leaks = env.values.contains { values.contains($0) }
        #expect(!leaks)
        #expect(env == Self.kept)
        #expect(NucleicPlatformTools.monitorEnvironment(for: nil).isEmpty)
    }

    @Test("The MCP probe's environment holds no credential variable for a spec that holds every one, and keeps the rest")
    func theProbeEnvironmentIsStripped() {
        let (spec, values) = Self.spec()

        let env = SessionController.probeEnvironment(for: spec)

        for name in NucleicCredentialPort.credentialVariableNames { #expect(env[name] == nil, "\(name)") }
        let leaks = env.values.contains { values.contains($0) }
        #expect(!leaks)
        #expect(env == Self.kept)
    }

    /// The text of the function whose declaration starts with `signature`, up to the next line that
    /// closes a member (a `}` indented four spaces), from the source file `relative`.
    private static func functionBody(_ signature: String, in relative: String) throws -> String {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { root.deleteLastPathComponent() }
        let text = try String(
            contentsOf: root.appendingPathComponent("Sources/NucleicCore/\(relative)"),
            encoding: .utf8)
        let start = try #require(text.range(of: signature), "missing: \(signature)")
        let rest = text[start.lowerBound...]
        let end = rest.range(of: "\n    }\n")?.upperBound ?? rest.endIndex
        return String(rest[..<end])
    }

    @Test("The builders strip for every state of the lever and the predicate, and their bodies read no setting: the strip is the only thing between the spec and the exec")
    func theBuildersDoNotDependOnTheSettings() throws {
        let defaults = ContainerServiceSettings.defaults
        let (spec, _) = Self.spec()
        for key in [
            ContainerServiceSettings.claudeTokenProxyEnabledKey,
            ContainerServiceSettings.claudeTokenProxyPathPolicyKey,
        ] {
            let states: [Any] = [true, false, "observe", "enforce"]
            for state in states {
                defaults.set(state, forKey: key)
                #expect(NucleicPlatformTools.monitorEnvironment(for: spec) == Self.kept)
                #expect(SessionController.probeEnvironment(for: spec) == Self.kept)
            }
            defaults.removeObject(forKey: key)
        }
        // And the code itself: each body calls the strip and consults no setting. A builder that
        // began to branch on the lever or the predicate would fail here, whatever the cases above
        // happened to set.
        let monitor = try Self.functionBody(
            "static func monitorEnvironment(", in: "Runtime/NucleicPlatformTools.swift")
        let probe = try Self.functionBody(
            "static func probeEnvironment(", in: "SessionController.swift")
        for body in [monitor, probe] {
            #expect(body.contains("withoutCredentialVariables("))
            #expect(!body.contains("ContainerServiceSettings"))
            #expect(!body.contains("claudeContainerLoginProxied"))
            #expect(!body.contains("UserDefaults"))
        }
    }

    // MARK: The source audit

    /// The Swift sources of `NucleicCore`, as (path relative to it, non-comment lines).
    private static func sources() throws -> [(path: String, lines: [String])] {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { root.deleteLastPathComponent() }
        let base = root.appendingPathComponent("Sources/NucleicCore", isDirectory: true)
        let enumerator = try #require(
            FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil))
        var result: [(String, [String])] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            let lines = text.components(separatedBy: "\n").filter {
                !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//")
            }
            result.append((String(url.path.dropFirst(base.path.count + 1)), lines))
        }
        return result
    }

    private static func counts(
        matching pattern: String, in sources: [(path: String, lines: [String])]
    ) throws -> [String: Int] {
        let expression = try NSRegularExpression(pattern: pattern)
        var result: [String: Int] = [:]
        for source in sources {
            let hits = source.lines.filter {
                expression.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil
            }.count
            if hits > 0 { result[source.path] = hits }
        }
        return result
    }

    @Test("Every source line that reads a session container spec's env is listed: a new reader fails here until it is reviewed")
    func theReadersOfASpecsEnvAreTheListedOnes() throws {
        let readers = try Self.counts(
            matching: #"\b(spec|container|cspec|containerSpec)\??\.env\b"#, in: try Self.sources())

        #expect(readers == [
            // `prepareBody` reads two named keys (`CLAUDE_CONFIG_DIR`, `ANTHROPIC_API_KEY`); it passes nothing on.
            "Claude/ClaudeCredentialBroker.swift": 2,
            // `probeEnvironment(for:)`: stripped.
            "SessionController.swift": 1,
            // `monitorEnvironment(for:)`: stripped.
            "Runtime/NucleicPlatformTools.swift": 1,
            // `performStart`: the create call's env, stripped by `withoutCredentialVariables`.
            "Container/Windows/WslcContainerEngine.swift": 1,
        ])
    }

    /// Every call of a member named `exec`, whatever the receiver is called (`manager.exec(`,
    /// `manager?.exec(`, `self.exec(`, `result().exec(`, a call that starts a continuation line of
    /// a chain), keyed by the file and the enclosing function. An enum case written `.exec(` after a
    /// space, `=`, `(` or a comma is not a call and is not matched.
    private static func execCallSites(
        in sources: [(path: String, lines: [String])]
    ) throws -> [String: Int] {
        let receiver = try NSRegularExpression(pattern: #"[A-Za-z0-9_\)\]\?!]\.exec\("#)
        let continuation = try NSRegularExpression(pattern: #"^\s*\.exec\("#)
        let function = try NSRegularExpression(pattern: #"\bfunc\s+([A-Za-z0-9_]+)"#)
        var result: [String: Int] = [:]
        for source in sources {
            var current = "(outside a function)"
            var previous = ""
            for line in source.lines {
                let range = NSRange(line.startIndex..., in: line)
                if let match = function.firstMatch(in: line, range: range),
                   let name = Range(match.range(at: 1), in: line)
                {
                    current = String(line[name])
                }
                var isCall = receiver.firstMatch(in: line, range: range) != nil
                if !isCall, continuation.firstMatch(in: line, range: range) != nil,
                   let last = previous.trimmingCharacters(in: .whitespaces).last,
                   last.isLetter || last.isNumber || "_)]?!".contains(last)
                {
                    isCall = true
                }
                if isCall { result["\(source.path)::\(current)", default: 0] += 1 }
                if !line.trimmingCharacters(in: .whitespaces).isEmpty { previous = line }
            }
        }
        return result
    }

    @Test("Every call of a member `exec` under Sources/NucleicCore, whatever the receiver is called, is a listed site (file and function): a new exec site fails here until it is reviewed")
    func theExecSitesAreTheListedOnes() throws {
        let sites = try Self.execCallSites(in: try Self.sources())

        #expect(sites == [
            // The MCP probe: stripped by `probeEnvironment(for:)`.
            "SessionController.swift::probeContainerCommand": 1,
            // The monitor: stripped by `monitorEnvironment(for:)`.
            "Runtime/NucleicPlatformTools.swift::spawnMonitorProcess": 1,
            // The `linux_container` tool: the agent-created box's own env, not a session's spec.
            "Runtime/NucleicPlatformTools.swift::handleLinuxContainerCall": 1,
            // The agent spawn's route (the plugin built the env), its two arms and the provider.
            "Runtime/NucleicWorkspaceExec.swift::run": 1,
            "Runtime/NucleicWorkspaceExec.swift::exec": 2,
            // The engine boundary under that route.
            "Container/ContainerManager+Product.swift::exec": 1,
            // A VM, never a session container spec.
            "MacVM/MacVMManager.swift::exec": 2,
            "MacVM/MacVMWorkspaceExecProvider.swift::exec": 1,
            // The Antigravity login box (no session's spec): agy's sign-in, sign-out and quota read,
            // with an env built from `agentEnvironment` (HOME, PATH, DISPLAY, BROWSER) and never a
            // credential variable; and the callback relay's bridge, with PATH alone.
            "Antigravity/AntigravityLogin.swift::runInContainer": 1,
            "Antigravity/AntigravityLogin.swift::pump": 1,
        ])
    }

    @Test("The exec-site pattern matches calls on any receiver, with optional chaining and on a continuation line, and not an enum case")
    func theExecSitePatternMatchesWhateverTheReceiver() throws {
        let fixture: [(path: String, lines: [String])] = [
            ("A.swift", [
                "func one() async throws {",
                "    let a = try await anything.exec(name, exec)",
                "    let b = try await maybe?.exec(name, exec)",
                "    let c = try await makeManager().exec(name, exec)",
                "    let d = try await lease",
                "        .exec(name, exec)",
                "}",
                "func two() {",
                "    kind = .exec(argv: [])",
                "    case .exec(let argv, _): break",
                "    row(",
                "        .exec(argv: [])",
                "    )",
                "}",
            ]),
        ]

        let sites = try Self.execCallSites(in: fixture)

        #expect(sites == ["A.swift::one": 4])
    }

    @Test("The monitor and the probe hand their exec the stripped environment, not the spec's own")
    func theExecCallsPassTheStrippedEnvironment() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { root.deleteLastPathComponent() }
        func text(_ relative: String) throws -> String {
            try String(
                contentsOf: root.appendingPathComponent("Sources/NucleicCore/\(relative)"),
                encoding: .utf8)
        }
        let controller = try text("SessionController.swift")
        #expect(controller.contains("env: Self.probeEnvironment(for: container),"))
        #expect(!controller.contains("env: container.env"))
        let tools = try text("Runtime/NucleicPlatformTools.swift")
        #expect(tools.contains("env: Self.monitorEnvironment(for: run.container),"))
        #expect(!tools.contains("env: run.container?.env"))
    }
}
