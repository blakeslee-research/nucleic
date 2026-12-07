#if !os(Linux)
import Foundation
import Testing

@testable import NucleicCore
#if canImport(Containerization)
// The engine's nested types (`ContainerEngine.ControlPlaneProbe`, `.Configuration`) are declared in
// the SDK target it moved to (C1 W5 move), which a file must import to name them.
import HydrangeaWorkspacesDarwin
#endif

/// Pins every container (and VM) name the app produces, byte for byte, across the C1 seams (W4,
/// D1): the names now derive from `WorkspaceNaming.nucleic`, and the launch-time disk GC keeps only
/// names it recognizes, so a single changed byte would reap a user's existing sandboxes. The
/// expectations are the literal shapes the pre-seam statics produced, never re-derived from the
/// naming value under test. Also pins the other values the seams moved out of the engine and manager:
/// the seed recipe, the guest contract, the settings-to-policy mapping and the exec conventions.
@Suite("Container naming golden (C1 W4/D1)")
struct ContainerNamingGoldenTests {
    private static let channels = ["", "-local", "-canary", "-beta", "-rc"]
    private static let sessions = [
        SessionID(rawValue: "ABCDEF12-3456-7890-AAAA-BBBBBBBBBBBB"),
        SessionID(rawValue: "e621e1f8-c36c-495a-93fc-0c247a3e6e5f"),
        SessionID(rawValue: "0123abcd"),
    ]
    private static let backends: [BackendID] = [
        .claudeCode, .codex, .codexExec, .grok, .opencode, .openclaw, .hermes, .cursorAgent, .antigravity,
        .acp,
    ]

    /// Every name this build produces, against the literal shapes.
    @Test func thisBuildsNamesAreByteIdentical() {
        let s = ContainerManager.channelSuffix
        #expect(Self.channels.contains(s))
        #expect(ContainerManager.nonReleaseSuffixes == ["-local", "-canary", "-beta", "-rc"])
        #expect(WorkspaceNaming.nucleic.prefix == "nucleic")
        #expect(WorkspaceNaming.nucleic.channelSuffix == s)

        #expect(ContainerManager.containerName(for: Self.sessions[0]) == "nucleic-abcdef12" + s)
        #expect(ContainerManager.containerName(for: Self.sessions[1]) == "nucleic-e621e1f8" + s)
        #expect(ContainerManager.containerName(for: Self.sessions[2]) == "nucleic-0123abcd" + s)
        #expect(ContainerManager.agentContainerPrefix(for: Self.sessions[0]) == "nucleic-scr-abcdef12-")
        #expect(ContainerManager.agentContainerPrefix(for: Self.sessions[1]) == "nucleic-scr-e621e1f8-")
        #expect(ContainerManager.agentContainerNamePrefix == "nucleic-scr-")

        #expect(ContainerManager.sharedControlContainerName == "nucleic-control" + s)
        #expect(ContainerManager.claudeControlContainerName == "nucleic-control-claude" + s)
        #expect(ContainerManager.codexControlContainerName == "nucleic-control-codex" + s)
        #expect(ContainerManager.xaiControlContainerName == "nucleic-control-xai" + s)
        #expect(ContainerManager.opencodeControlContainerName == "nucleic-control-opencode" + s)
        #expect(ContainerManager.openclawControlContainerName == "nucleic-control-openclaw" + s)
        #expect(ContainerManager.hermesControlContainerName == "nucleic-control-hermes" + s)
        #expect(ContainerManager.cursorControlContainerName == "nucleic-control-cursor" + s)
        #expect(ContainerManager.googleControlContainerName == "nucleic-control-google" + s)
        #expect(ContainerManager.allSharedControlContainerNames == [
            "nucleic-control" + s, "nucleic-control-claude" + s, "nucleic-control-codex" + s,
            "nucleic-control-xai" + s, "nucleic-control-opencode" + s,
            "nucleic-control-openclaw" + s, "nucleic-control-hermes" + s,
            "nucleic-control-cursor" + s, "nucleic-control-google" + s,
        ])
        #expect(ContainerManager.randomizedControlNames == Set([
            "nucleic-control-claude" + s, "nucleic-control-codex" + s, "nucleic-control-xai" + s,
            "nucleic-control-opencode" + s, "nucleic-control-openclaw" + s,
            "nucleic-control-hermes" + s, "nucleic-control-cursor" + s, "nucleic-control-google" + s,
        ]))
        for word in ContainerManager.funWords {
            #expect(ContainerManager.physicalControlName(word: word) == "nucleic-control-\(word)\(s)")
        }

        let split: [BackendID: String] = [
            .claudeCode: "nucleic-control-claude", .codex: "nucleic-control-codex",
            .codexExec: "nucleic-control-codex", .grok: "nucleic-control-xai",
            .opencode: "nucleic-control-opencode", .openclaw: "nucleic-control-openclaw",
            .hermes: "nucleic-control-hermes", .cursorAgent: "nucleic-control-cursor",
            .antigravity: "nucleic-control-google",
            .acp: "nucleic-control",
        ]
        for backend in Self.backends {
            #expect(ContainerManager.sharedContainerName(for: backend, split: false) == "nucleic-control" + s)
            #expect(ContainerManager.sharedContainerName(for: backend, split: true) == split[backend]! + s)
        }

        let labels = [
            "nucleic-control" + s: "Shared", "nucleic-control-claude" + s: "Claude",
            "nucleic-control-codex" + s: "Codex", "nucleic-control-xai" + s: "Grok",
            "nucleic-control-opencode" + s: "OpenCode", "nucleic-control-openclaw" + s: "OpenClaw",
            "nucleic-control-hermes" + s: "Hermes", "nucleic-control-cursor" + s: "Cursor",
            "nucleic-control-google" + s: "Antigravity",
        ]
        for (name, label) in labels {
            #expect(ContainerManager.controlTypeLabel(forLogical: name) == label)
        }

        // VM names (MacVMManager's statics still read the channel suffix directly).
        let naming = WorkspaceNaming.nucleic
        #expect(naming.vm(for: Self.sessions[0], os: .macOS) == "nucleic-mac-abcdef12" + s)
        #expect(naming.vm(for: Self.sessions[0], os: .linux) == "nucleic-lin-abcdef12" + s)
        #if canImport(Virtualization)
        for session in Self.sessions {
            #expect(MacVMManager.vmName(for: session) == naming.vm(for: session, os: .macOS))
            #expect(MacVMManager.linuxVMName(for: session) == naming.vm(for: session, os: .linux))
        }
        #endif
    }

    /// The same shapes under every build channel, so a beta or release build's names are pinned
    /// from this one test build too.
    @Test func everyChannelsNamesAreByteIdentical() {
        for s in Self.channels {
            let naming = WorkspaceNaming(
                prefix: "nucleic", channelSuffix: s,
                nonReleaseSuffixes: ContainerManager.nonReleaseSuffixes)
            #expect(naming.sessionContainer(for: Self.sessions[0]) == "nucleic-abcdef12" + s)
            #expect(naming.scratchPrefix(for: Self.sessions[0]) == "nucleic-scr-abcdef12-")
            #expect(naming.sharedControl == "nucleic-control" + s)
            #expect(naming.sharedControl(family: .codex) == "nucleic-control-codex" + s)
            #expect(naming.physicalControl(word: "wombat") == "nucleic-control-wombat" + s)
            #expect(naming.vm(for: Self.sessions[1], os: .macOS) == "nucleic-mac-e621e1f8" + s)
            #expect(naming.vm(for: Self.sessions[1], os: .linux) == "nucleic-lin-e621e1f8" + s)
            // Disk-GC ownership: the old `ownsContainer` rule.
            #expect(naming.owns("nucleic-abcdef12" + s))
            for other in Self.channels where other != s {
                let foreign = "nucleic-abcdef12" + other
                let expected = s.isEmpty
                    ? !ContainerManager.nonReleaseSuffixes.contains(where: foreign.hasSuffix)
                    : foreign.hasSuffix(s)
                #expect(naming.owns(foreign) == expected)
            }
        }
        #expect(ContainerManager.ownsContainer(named: "nucleic-abcdef12" + ContainerManager.channelSuffix))
    }

    /// The seed recipe keeps its exact string across the move, so no existing clone is reseeded.
    @Test func seedRecipeIsPinned() async throws {
        let suite = "ContainerNamingGoldenTests.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        await ContainerServiceSettings.withDefaults(store) {
            #expect(NucleicWorkspaceProvisioner.seedRecipe == 7)
            #expect(NucleicWorkspaceProvisioner.seedRecipeStamp == "7")
            let spec = ContainerSpec(
                name: "nucleic-abcdef12", image: "img", mounts: [], workdir: "/w", env: [:],
                idleTimeout: 60, agentHomeStaging: "/s", agentHomeWritable: "/h",
                installGitInterceptor: true, runAsUID: 502, runAsGID: 20)
            let seed = NucleicWorkspaceProvisioner().seed(for: spec)
            #expect(seed.recipe == "7")
            #expect(seed.script.hasPrefix("git config --system --add safe.directory '*' 2>/dev/null || true; "))
            #expect(seed.script.contains(
                "echo \"nucleic:x:502:20:Nucleic Agent:/tmp:$s\" >> /etc/passwd 2>/dev/null; } || true"))
            #expect(seed.script.contains(" | base64 -d > /usr/local/bin/git && chmod 0755 /usr/local/bin/git"))
            #expect(seed.script.contains(" | base64 -d > /usr/local/bin/gh && chmod 0755 /usr/local/bin/gh"))
            store.set(true, forKey: ContainerServiceSettings.legacyShellKey)
            #expect(NucleicWorkspaceProvisioner.seedRecipeStamp == "7+legacyShell")
            #expect(NucleicWorkspaceProvisioner().seed(for: spec).recipe == "7+legacyShell")
        }
    }

    /// The guest ABI baked into published images.
    @Test func guestContractIsPinned() throws {
        let contract = WorkspaceGuestContract.nucleic
        let control = try #require(contract.control)
        #expect(control.guestPath == "/run/nucleic/control.sock")
        #expect(control.bridgePort == 9099)
        #expect(control.bridgeEnvPrefix.isEmpty)
        let proxy = try #require(contract.proxy)
        #expect(proxy.guestPath == "/run/nucleic/proxy.sock")
        #expect(proxy.bridgePort == 9098)
        #expect(proxy.bridgeEnvPrefix
            == "NUCLEIC_PROXY_BRIDGE_PORT=9098 NUCLEIC_PROXY_BRIDGE_SOCKET=/run/nucleic/proxy.sock ")
        #expect(contract.controlBridgeGuestPath == "/opt/nucleic/control-bridge.js")
        #expect(contract.vmAgentPort == 2035)
    }

    /// The settings the manager and engine used to read directly, as the policy they read now.
    @Test func settingsMapOntoThePolicy() async throws {
        let suite = "ContainerNamingGoldenTests.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        await ContainerServiceSettings.withDefaults(store) {
            var policy = ContainerServiceSettings.workspacePolicy()
            #expect(policy.resources.perExecMemoryCapBytes == nil)
            #expect(policy.lifecycle.defaultIdleTimeout == TimeInterval(ProjectSandbox.defaultIdleTimeoutSeconds))
            #expect(policy.memory == ContainerServiceSettings.workspaceMemoryReclaim(.conservative))
            #expect(policy.images.autoCheckUpdates)
            #expect(policy.gate.mode == .observe)
            store.set(3, forKey: ContainerServiceSettings.controlPerSessionMemoryGiBKey)
            store.set(false, forKey: ContainerServiceSettings.autoCheckImageUpdatesKey)
            store.set("aggressive", forKey: ContainerServiceSettings.memoryManagementKey)
            policy = ContainerServiceSettings.workspacePolicy()
            #expect(policy.resources.perExecMemoryCapBytes == 3 * 1024 * 1024 * 1024)
            #expect(!policy.images.autoCheckUpdates)
            #expect(policy.memory == ContainerServiceSettings.workspaceMemoryReclaim(.aggressive))
        }
        let gib: UInt64 = 1_073_741_824
        for level in MemoryManagementLevel.allCases {
            let balloon = level.policy
            let reclaim = ContainerServiceSettings.workspaceMemoryReclaim(level)
            #expect(reclaim.enabled == balloon.enabled)
            #expect(UInt64(reclaim.cadenceSeconds) == balloon.cadenceSeconds)
            #expect(reclaim.hysteresisBytes == balloon.hysteresisBytes)
            for used in (0...32).map({ UInt64($0) * gib / 2 }) {
                for cache in [UInt64(0), gib, 4 * gib] {
                    #expect(
                        reclaim.target(usageBytes: used, reclaimableBytes: cache, ceilingBytes: 8 * gib)
                            == balloon.target(usageBytes: used, reclaimableBytes: cache, ceilingBytes: 8 * gib))
                }
            }
        }
    }

    /// The env conventions the engine used to sniff become typed exec fields at the app boundary.
    @Test func execConventionsBecomeTypedFields() {
        let exec = NucleicExecConventions.workspaceExec(
            workdir: "/w",
            env: ["NUCLEIC_SESSION_ID": "S1", ContainerSpawnPhaseHooks.environmentKey: "A1", "K": "v"],
            argv: ["claude"], uid: 501, gid: nil, memoryLimitBytes: 7)
        #expect(exec.env == ["NUCLEIC_SESSION_ID": "S1", "K": "v"])
        #expect(exec.attribution == WorkspaceExecAttribution(
            sessionID: SessionID(rawValue: "S1"), spawnAttemptID: "A1"))
        #expect(exec.user == WorkspaceUser(uid: 501, gid: 0))
        #expect(exec.memoryLimitBytes == 7)
        #expect(exec.onPhaseReport != nil)

        let maintenance = NucleicExecConventions.workspaceExec(
            workdir: "/", env: ["NUCLEIC_SESSION_ID": ""], argv: ["true"], uid: nil, gid: nil,
            memoryLimitBytes: nil)
        #expect(maintenance.attribution == nil)
        #expect(maintenance.user == nil)
        #expect(maintenance.onPhaseReport == nil)

        #expect(ContainerSpawnPhaseHooks.spawnPhase(for: .reserving) == .reserving)
        #expect(ContainerSpawnPhaseHooks.spawnPhase(for: .dialing) == .dialing)
        #expect(ContainerSpawnPhaseHooks.spawnPhase(for: .starting) == .starting)
        #expect(ContainerSpawnPhaseHooks.spawnPhase(for: .started) == nil)
    }

    #if canImport(Containerization)
    /// The engine configuration reproduces the pins and strings the engine used to hold.
    @Test func engineConfigurationIsPinned() {
        let root = URL(fileURLWithPath: "/tmp/containers-golden", isDirectory: true)
        let configuration = ContainerEngine.Configuration.nucleic(storageRoot: root)
        #expect(configuration.artifacts.defaultImage == ProjectSandbox.defaultImage)
        #expect(configuration.artifacts.kernel == ProjectSandbox.kernelImage)
        #expect(configuration.artifacts.initfs == "ghcr.io/blakeslee-research/vminit:0.34.0-nucleic5")
        #expect(configuration.artifacts.storageRoot == root)
        #expect(configuration.naming == .nucleic)
        #expect(configuration.guestContract == .nucleic)
        #expect(configuration.activityReason == "Nucleic sandbox container running")
        #expect(configuration.probeHostName == "nucleic")
        #expect(ContainerEngine(storageRoot: root).localStorageRoot == root)
    }

    /// D2: the kernel-pull failure messages are host-supplied now, and Nucleic's are the bytes the
    /// engine used to hold.
    @Test func kernelPullHintsArePinned() {
        let root = URL(fileURLWithPath: "/tmp/containers-golden", isDirectory: true)
        let hints = ContainerEngine.Configuration.nucleic(storageRoot: root).kernelPullHints
        let ref = "ghcr.io/blakeslee-research/nucleic-kernel:6.18.15-186"
        #expect(hints.credentialRejected(ref)
            == "could not authenticate to \(ref) for the sandbox kernel — check the token's "
                + "`read:packages` scope, or set NUCLEIC_KERNEL_PATH to a local kernel.")
        #expect(hints.privateWithoutCredential(ref)
            == "the sandbox kernel package \(ref) appears private and no GitHub token is "
                + "configured. Make the package public, add a token (Settings → Git access, "
                + "`read:packages`), or set NUCLEIC_KERNEL_PATH to a local kernel.")
    }
    #endif

    /// D2: the legacy spec builder every app builder calls maps today's four fields onto the
    /// reshaped spec (relayed sockets, extensions) and derives the role from Nucleic's naming, for
    /// each of the three name shapes; the role survives the manager's physical rename.
    @Test func legacySpecBuilderDerivesRoleAndRelays() {
        func legacy(
            _ name: String, control: String? = nil, proxy: String? = nil, git: Bool = false,
            cloudflared: Bool = false
        ) -> ContainerSpec {
            ContainerSpec(
                name: name, image: "img", mounts: [], workdir: "/w", env: [:], idleTimeout: 60,
                agentHomeStaging: "/s", agentHomeWritable: "/h", installGitInterceptor: git,
                installCloudflared: cloudflared, controlSocketHostPath: control,
                proxySocketHostPath: proxy)
        }
        let s = ContainerManager.channelSuffix
        #expect(legacy("nucleic-abcdef12" + s).role == .sessionContainer)
        for name in ContainerManager.allSharedControlContainerNames {
            #expect(legacy(name).role == .controlContainer)
        }
        #expect(legacy("nucleic-scr-abcdef12-build" + s).role == .scratchContainer)

        let wired = legacy(
            ContainerManager.codexControlContainerName, control: "/tmp/c.sock", proxy: "/tmp/p.sock",
            git: true, cloudflared: true)
        #expect(wired.relayedSockets == [
            ContainerSpec.RelayedSocket(name: "control", hostPath: "/tmp/c.sock"),
            ContainerSpec.RelayedSocket(name: "proxy", hostPath: "/tmp/p.sock"),
        ])
        #expect(wired.controlSocketHostPath == "/tmp/c.sock")
        #expect(wired.proxySocketHostPath == "/tmp/p.sock")
        #expect(wired.installGitInterceptor && wired.installCloudflared)
        #expect(wired.extensions[InstallGitInterceptor.self] && wired.extensions[InstallCloudflared.self])
        let physical = wired.renamed(ContainerManager.physicalControlName(word: "wobble"))
        #expect(physical.role == .controlContainer)
        #expect(physical.relayedSockets == wired.relayedSockets && physical.extensions == wired.extensions)

        let bare = legacy("nucleic-abcdef12" + s)
        #expect(bare.relayedSockets.isEmpty && bare.extensions.isEmpty)
        #expect(bare.controlSocketHostPath == nil && bare.proxySocketHostPath == nil)
        #expect(!bare.installGitInterceptor && !bare.installCloudflared)
        // A builder naming none of the legacy fields resolves to the SDK initializer, whose role
        // defaults to a session container whatever the name.
        let sdk = ContainerSpec(
            name: ContainerManager.sharedControlContainerName, image: "img", mounts: [], workdir: "/w",
            env: [:], idleTimeout: 60, agentHomeStaging: "/s", agentHomeWritable: "/h")
        #expect(sdk.role == .sessionContainer)
    }

    /// W5: an app `SandboxEngine` driven through the SDK protocol (the wslc engine, test fakes) gets
    /// back exactly the env conventions it read before.
    @Test func adaptedEnginesSeeTheEnvConventionsBack() {
        let env = ["NUCLEIC_SESSION_ID": "S1", ContainerSpawnPhaseHooks.environmentKey: "A1", "K": "v"]
        let exec = NucleicExecConventions.workspaceExec(
            workdir: "/w", env: env, argv: ["claude"], uid: 501, gid: 20, memoryLimitBytes: nil)
        let back = NucleicExecConventions.sandboxArguments(for: exec)
        #expect(back.env == env && back.uid == 501 && back.gid == 20)

        let maintenance = NucleicExecConventions.sandboxArguments(
            for: NucleicExecConventions.workspaceExec(
                workdir: "/", env: ["K": "v"], argv: ["true"], uid: nil, gid: nil,
                memoryLimitBytes: nil))
        #expect(maintenance.env == ["K": "v"] && maintenance.uid == nil && maintenance.gid == nil)
    }
}
#endif
