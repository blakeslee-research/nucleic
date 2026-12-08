import Foundation
import Testing

@testable import NucleicCore
// The guest stdio adapters (`StreamWriter`/`StreamReader`) are module-internal to the SDK target the
// engine moved to (C1 W5 move).
@testable import HydrangeaWorkspacesDarwin

@Suite("Container sandbox", .isolatedContainerSettings)
struct ContainerSandboxTests {

    // MARK: - stdio adapter (no VM required)

    /// The containerization stdout/stderr sink must reassemble the guest's raw byte chunks into
    /// newline-delimited lines — byte-for-byte the same framing as the host `ChildProcess` stream —
    /// holding partial lines across chunk boundaries and draining the trailing partial on close.
    @Test func streamWriterFramesGuestOutputIntoLines() async throws {
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        let writer = StreamWriter(continuation)
        try writer.write(Data("hel".utf8))          // partial line
        try writer.write(Data("lo\nwor".utf8))       // completes one, starts another
        try writer.write(Data("ld\n".utf8))          // completes the second
        try writer.write(Data("tail-no-newline".utf8))  // trailing partial, no newline
        try writer.close()                            // drains the partial, finishes the stream

        var lines: [String] = []
        for try await line in stream { lines.append(String(decoding: line, as: UTF8.self)) }
        #expect(lines == ["hello", "world", "tail-no-newline"])
    }

    // MARK: - ContainerSpec control-socket relay plumbing (no VM required)

    // MARK: - stable naming

    /// The shared control container names must be distinct from each other and from any per-session
    /// container name — otherwise a per-session `teardown` (which derives a `nucleic-<short>` name)
    /// or the disk-GC reconcile could clobber the shared container out from under live sessions.
    @Test func sharedControlContainerNamesAreDistinct() {
        let s = ContainerManager.channelSuffix
        #expect(ContainerManager.sharedControlContainerName == "nucleic-control\(s)")
        #expect(ContainerManager.claudeControlContainerName == "nucleic-control-claude\(s)")
        #expect(ContainerManager.codexControlContainerName == "nucleic-control-codex\(s)")
        #expect(ContainerManager.xaiControlContainerName == "nucleic-control-xai\(s)")
        #expect(ContainerManager.opencodeControlContainerName == "nucleic-control-opencode\(s)")
        #expect(ContainerManager.openclawControlContainerName == "nucleic-control-openclaw\(s)")
        #expect(ContainerManager.hermesControlContainerName == "nucleic-control-hermes\(s)")
        #expect(ContainerManager.cursorControlContainerName == "nucleic-control-cursor\(s)")
        #expect(ContainerManager.googleControlContainerName == "nucleic-control-google\(s)")
        // Every shared name is distinct (a duplicate would let one family's sweep clobber another's).
        #expect(Set(ContainerManager.allSharedControlContainerNames).count
            == ContainerManager.allSharedControlContainerNames.count)
        #expect(ContainerManager.allSharedControlContainerNames ==
            ["nucleic-control\(s)", "nucleic-control-claude\(s)",
             "nucleic-control-codex\(s)", "nucleic-control-xai\(s)",
             "nucleic-control-opencode\(s)", "nucleic-control-openclaw\(s)",
             "nucleic-control-hermes\(s)", "nucleic-control-cursor\(s)",
             "nucleic-control-google\(s)"])

        // A per-session name never equals a shared name.
        let perSession = ContainerManager.containerName(
            for: SessionID(rawValue: "abcdef12-3456-7890-aaaa-bbbbbbbbbbbb"))
        #expect(!ContainerManager.allSharedControlContainerNames.contains(perSession))
    }

    /// Launch-time disk GC must reap only this channel's clones from the shared on-disk store, so
    /// `ownsContainer` claims names carrying this build's suffix and disowns every other channel's.
    @Test func ownsOnlyThisChannelsContainers() {
        // Names this build mints are always ours.
        #expect(ContainerManager.ownsContainer(named: ContainerManager.sharedControlContainerName))
        #expect(ContainerManager.ownsContainer(named: ContainerManager.claudeControlContainerName))
        #expect(ContainerManager.ownsContainer(named: ContainerManager.codexControlContainerName))
        #expect(ContainerManager.ownsContainer(named: ContainerManager.xaiControlContainerName))
        #expect(ContainerManager.ownsContainer(named: ContainerManager.containerName(
            for: SessionID(rawValue: "abcdef12-3456-7890-aaaa-bbbbbbbbbbbb"))))

        // A clone tagged for any *other* channel is never ours.
        let foreign = (["", "-local", "-canary", "-beta", "-rc"]).filter { $0 != ContainerManager.channelSuffix }
        for fs in foreign {
            #expect(!ContainerManager.ownsContainer(named: "nucleic-control\(fs)"))
            #expect(!ContainerManager.ownsContainer(named: "nucleic-abcdef12\(fs)"))
        }
    }

    // MARK: - randomized physical sandbox names

    /// Only the per-agent-family control containers get a randomized physical name; the primary
    /// shared container (the lone sandbox when splitting is off) does not.
    @Test func onlyPerFamilyControlNamesAreRandomized() {
        let r = ContainerManager.randomizedControlNames
        #expect(r.contains(ContainerManager.claudeControlContainerName))
        #expect(r.contains(ContainerManager.codexControlContainerName))
        #expect(r.contains(ContainerManager.xaiControlContainerName))
        #expect(r.contains(ContainerManager.opencodeControlContainerName))
        #expect(r.contains(ContainerManager.openclawControlContainerName))
        #expect(r.contains(ContainerManager.hermesControlContainerName))
        #expect(r.contains(ContainerManager.cursorControlContainerName))
        #expect(r.contains(ContainerManager.googleControlContainerName))
        #expect(!r.contains(ContainerManager.sharedControlContainerName))
        #expect(r.count == 8)
    }

    /// The physical name hides the agent family (so a glimpsed sibling can't be identified) and keeps
    /// the channel tag last (so the disk-GC's channel scoping still recognizes the clone).
    @Test func physicalControlNameHidesFamilyAndKeepsChannelLast() {
        let s = ContainerManager.channelSuffix
        let phys = ContainerManager.physicalControlName(word: "wombat")
        #expect(phys == "nucleic-control-wombat\(s)")
        // No family marker in the name — all split families share the `nucleic-control-…` shape.
        #expect(!phys.contains("codex") && !phys.contains("claude") && !phys.contains("xai"))
        #expect(phys.hasSuffix(s))
        #expect(ContainerManager.ownsContainer(named: phys))
        // Distinct from every logical family name (unguessable).
        #expect(phys != ContainerManager.codexControlContainerName)
    }

    // MARK: - memory management (balloon)

    /// The balloon target leaves headroom over the working set, never drops below the working set
    /// (inflating below resident memory would force guest reclaim/OOM), keeps a fixed whole-VM
    /// reserve on top so the guest kernel/vminitd aren't squeezed, respects the floor, and never
    /// exceeds the configured ceiling.
    @Test func balloonTargetStaysWithinBounds() {
        let gib: UInt64 = 1_073_741_824
        let p = MemoryManagementLevel.balanced.policy  // headroom 1.5, reserve 1 GiB, floor 1 GiB

        // Typical: used well below ceiling, and used × headroom dominates used + reserve →
        // target = used × headroom, above used, below ceiling.
        let t1 = p.target(workingSetBytes: 4 * gib, ceilingBytes: 64 * gib)
        #expect(t1 == UInt64(Double(4 * gib) * 1.5))
        #expect(t1 >= 4 * gib && t1 <= 64 * gib)

        // Tiny working set: the additive whole-VM reserve dominates the multiplier (and clears the
        // floor), so the target is used + reserve — never squeezed down toward the floor where the
        // guest's non-cgroup footprint (kernel, vminitd, virtio overhead) would be starved.
        let small: UInt64 = 100 * 1_048_576
        let t2 = p.target(workingSetBytes: small, ceilingBytes: 64 * gib)
        #expect(t2 == small + p.reserveBytes)
        #expect(t2 >= p.floorBytes && t2 > small)

        // Used near the ceiling → target clamps to the ceiling (can't exceed configured memory).
        let t3 = p.target(workingSetBytes: 60 * gib, ceilingBytes: 64 * gib)
        #expect(t3 == 64 * gib)
    }

    /// Reclaimable page cache is discounted before the target is computed. cgroup `memory.current`
    /// bills page cache to the container, and agents stream the host repo over virtiofs, so that
    /// cache grows to fill whatever is free. Counted as working set it pins the target at the
    /// ceiling — and the memory that then goes unreclaimed fills with yet more cache, so the stall
    /// sustains itself. Regression for a 32 GiB guest observed sitting at its ceiling with ~29 GiB
    /// of cold virtiofs cache and only ~2.8 GiB of real anonymous footprint.
    @Test func balloonTargetDiscountsReclaimableCache() {
        let gib: UInt64 = 1_073_741_824
        let p = MemoryManagementLevel.conservative.policy  // headroom 2.0, reserve 1.5 GiB
        let ceiling = 32 * gib

        // The observed pathology: 31.8 GiB charged to the cgroup, but 29 GiB of it is cold cache.
        let used: UInt64 = 31_800 * 1_048_576
        let coldCache = 29 * gib

        // Before: the raw usage figure clamps to the ceiling, so the balloon never inflates.
        #expect(p.target(workingSetBytes: used, ceilingBytes: ceiling) == ceiling)

        // After: the target tracks the ~2.8 GiB that is genuinely resident, freeing the rest. This
        // matches what the live guest actually did once its cache was dropped.
        let corrected = p.target(usageBytes: used, reclaimableBytes: coldCache, ceilingBytes: ceiling)
        #expect(corrected == p.workingSet(usageBytes: used, reclaimableBytes: coldCache) * 2)
        #expect(corrected < 7 * gib)
        #expect(corrected < ceiling)

        // Discounting must not push the guest below its own floor, even if it looks like pure cache.
        let allCache = p.target(usageBytes: coldCache, reclaimableBytes: coldCache, ceilingBytes: ceiling)
        #expect(allCache == p.floorBytes)

        // No cache to discount → identical to the plain working-set form (no behaviour change for
        // workloads that aren't cache-heavy).
        #expect(
            p.target(usageBytes: 4 * gib, reclaimableBytes: 0, ceilingBytes: ceiling)
                == p.target(workingSetBytes: 4 * gib, ceilingBytes: ceiling))
    }

    // MARK: - sandbox config persistence

    // MARK: - Nucleic Control sandbox defaulting

    private func controlProject(perSession: Bool = false, sandbox: ProjectSandbox? = nil) -> Project {
        Project(
            name: "ctl",
            rootPath: (ProjectCloner.controlBase as NSString).appendingPathComponent("repo"),
            defaultBranch: "main",
            sandbox: sandbox ?? (perSession ? ProjectSandbox(perSessionContainers: true) : nil))
    }

    @Test func controlProjectsAreSandboxedProjectWideByDefault() {
        // No stored sandbox → still effectively sandboxed (project-wide).
        let bare = controlProject()
        #expect(bare.effectiveSandbox?.enabled == true)
        #expect(bare.usesSharedControlContainer)

        // A stored-but-disabled sandbox is still forced on for a control project.
        let disabled = controlProject(sandbox: ProjectSandbox(enabled: false, idleTimeoutSeconds: 600))
        #expect(disabled.effectiveSandbox?.enabled == true)
        #expect(disabled.effectiveSandbox?.idleTimeoutSeconds == 600)  // other fields carry through

        // Opting into per-session containers keeps it sandboxed but off the shared container.
        let perSession = controlProject(perSession: true)
        #expect(perSession.effectiveSandbox?.enabled == true)
        #expect(!perSession.usesSharedControlContainer)
    }

    // MARK: - resource sample value type

    // MARK: - kill diagnosis value type

    // MARK: - host-aware control container memory

    // MARK: - container resource limits (CPUs / memory)

    // MARK: - git interceptor op classification

    /// The shim's whole value is the *order*: ask the host, then spawn git. A shim that ran the
    /// commit first and reported it afterwards — which is what this replaced — puts the user's name
    /// on history nobody approved, so the gate branch must sit ahead of every spawn of the user's
    /// command, and every uncertain path must refuse rather than fall through to git.
    @Test func gitInterceptorGatesCommitAndPushBeforeSpawningGit() throws {
        let source = NucleicWorkspaceProvisioner.gitInterceptorSource

        // The shim's coarse pre-filter is the host's gated set, spelled the same way — a subcommand
        // that drifts out of here is never asked about at all.
        let expected =
            GitPublishGate.gatedSubcommands.sorted().map { "'\($0)'" }.joined(separator: ",")
        #expect(source.contains("const GATED = new Set([\(expected)]);"))
        #expect(source.contains("if (!sub || !GATED.has(sub) || !gateToken || !gateTarget) {"))

        // Real git runs the user's command in exactly two places: the ungated fall-through (before
        // the gate is ever consulted) and the branch the host allowed. `readGit` gathers card
        // context through REAL_GIT directly and never runs what the agent typed.
        let allow = try #require(source.range(of: "decision.decision === 'allow'"))
        let ungated = try #require(source.range(of: "runAndReport(null)"))
        let gated = try #require(source.range(of: "runAndReport(resolved.stdinBuf)"))
        #expect(ungated.lowerBound < allow.lowerBound)
        #expect(gated.lowerBound > allow.lowerBound)
        // Definition + those two call sites, and nothing else.
        #expect(source.components(separatedBy: "runAndReport(").count - 1 == 3)

        // Everything else refuses without running git: a deny, a non-200, a lost or unparseable
        // reply, an unreachable host, and the long wait for a person expiring.
        #expect(source.contains("timeout: 900000"))
        for closed in [
            "blocked(decision.reason", "(HTTP ' + res.statusCode + ')", "reply was lost",
            "gate is unreachable", "gate timed out",
        ] {
            #expect(source.contains(closed), "the gate must fail closed on: \(closed)")
        }

        // A reused container clone must be re-seeded with this shim rather than keeping the old
        // report-only one, which would commit ungated forever.
        #expect(NucleicWorkspaceProvisioner.seedRecipe >= 5)
    }

    /// The git/gh interceptor env is always wired (the conflict/merge system depends on it), but the
    /// bash command tracer is opt-in: `BASH_ENV` (which activates the per-command DEBUG trap) and the
    /// command-hook vars appear only when `commandTracing` is on.
    @Test func hookEnvGatesCommandTracerButAlwaysWiresGitGh() {
        let id = SessionID(rawValue: "abcdef12-3456-7890-aaaa-bbbbbbbbbbbb")

        let off = CommandInterceptor.hookEnv(
            host: "10.0.0.1", port: 9099, token: "tok", sessionID: id, commandTracing: false)
        // git/gh + session are always present.
        #expect(off["NUCLEIC_GIT_HOOK_URL"]?.contains("10.0.0.1:9099") == true)
        #expect(off["NUCLEIC_GH_HOOK_URL"]?.contains("10.0.0.1:9099") == true)
        // …and so are the two gates, which the shims fall back to run-anyway behaviour without.
        #expect(off["NUCLEIC_GIT_GATE_URL"]?.hasSuffix(MCPApprovalServer.gitGatePath) == true)
        #expect(off["NUCLEIC_GH_GATE_URL"]?.hasSuffix(MCPApprovalServer.ghGatePath) == true)
        #expect(off["NUCLEIC_SESSION_ID"] == id.rawValue)
        #expect(off["NUCLEIC_SHELL_ENVIRONMENT_KIND"] == "agent")
        #expect(off["NUCLEIC_SHELL_ENVIRONMENT_ID"] == "agent")
        #expect(off["NUCLEIC_SHELL_ENVIRONMENT_LABEL"] == "Agent")
        // Command tracer is NOT activated — no BASH_ENV, no command hook. The shared hook token
        // stays: hydrashell's always-on shell observation (M2, `/shell-event`) authenticates with it.
        #expect(off["BASH_ENV"] == nil)
        #expect(off["NUCLEIC_CMD_HOOK_URL"] == nil)
        #expect(off["NUCLEIC_HOOK_TOKEN"] == "tok")

        let on = CommandInterceptor.hookEnv(
            host: "10.0.0.1", port: 9099, token: "tok", sessionID: id, commandTracing: true)
        #expect(on["NUCLEIC_GIT_HOOK_URL"]?.contains("10.0.0.1:9099") == true)  // still wired
        #expect(on["BASH_ENV"] == CommandInterceptor.traceScriptPath)  // tracer activated
        #expect(on["NUCLEIC_CMD_HOOK_URL"]?.contains(CommandInterceptor.eventPath) == true)
        #expect(on["NUCLEIC_HOOK_TOKEN"] == "tok")
    }

    /// hydrashell shell observation is always wired into the hook env (docs/HYDRASHELL.md §6.2). The
    /// `legacyShell` rollback lever is **not** here any more: it used to ride as
    /// `NUCLEIC_HYDRASHELL_DISABLE=1`, which put hydrashell's kill switch in the agent's own environment
    /// (§4.3). It now travels in the root-owned policy file the seed writes, so the hook env must
    /// stay clean of it whichever way the setting is thrown.
    @Test func hookEnvWiresShellObservationAndCarriesNoKillSwitch() {
        let id = SessionID(rawValue: "abcdef12-3456-7890-aaaa-bbbbbbbbbbbb")

        let env = CommandInterceptor.hookEnv(
            host: "10.0.0.1", port: 9099, token: "tok", sessionID: id, commandTracing: false)
        #expect(env["NUCLEIC_SHELL_HOOK_URL"]?.contains(MCPApprovalServer.shellEventPath) == true)
        #expect(env["NUCLEIC_SHELL_CAPTURE"] == "tap")
        #expect(env["NUCLEIC_HYDRASHELL_DISABLE"] == nil)  // lever off → hydrashell runs

        let scratch = CommandInterceptor.hookEnv(
            host: "10.0.0.1", port: 9099, token: "tok", sessionID: id,
            commandTracing: false, environment: .container(name: "scratch-build"))
        #expect(scratch["NUCLEIC_SHELL_ENVIRONMENT_KIND"] == "container")
        #expect(scratch["NUCLEIC_SHELL_ENVIRONMENT_ID"] == "container:scratch-build")
        #expect(scratch["NUCLEIC_SHELL_ENVIRONMENT_LABEL"] == "scratch-build")

        ContainerServiceSettings.defaults.set(true, forKey: ContainerServiceSettings.legacyShellKey)
        defer {
            ContainerServiceSettings.defaults.removeObject(
                forKey: ContainerServiceSettings.legacyShellKey)
        }
        let legacy = CommandInterceptor.hookEnv(
            host: "10.0.0.1", port: 9099, token: "tok", sessionID: id, commandTracing: false)
        // Even with the lever ON, the kill switch never enters the agent's environment — an agent
        // that can read it can set it, and setting it is the bypass §4.3 closed.
        #expect(legacy["NUCLEIC_HYDRASHELL_DISABLE"] == nil)
        // It rides in the trusted policy instead.
        #expect(CommandInterceptor.hydrashellPolicySource().contains("disable=1"))
    }

    /// hydrashell's trusted operator policy (docs/HYDRASHELL.md §4.3) — the channel that replaced the env
    /// levers. What matters is that the seed writes it as **root-owned and not group/other
    /// writable**, since that ownership is the entire reason hydrashell trusts a line in it, and that
    /// `require_observation` is on so a shell whose transport env was stripped still spools.
    @Test func hydrashellPolicyIsSeededRootOwnedAndRequiresObservation() {
        let observing = CommandInterceptor.hydrashellPolicySource(legacyShell: false)
        #expect(observing.contains("require_observation=1"))
        #expect(observing.contains("real_bash=\(CommandInterceptor.realBashPath)"))
        #expect(observing.contains("disable=0"))

        #expect(CommandInterceptor.hydrashellPolicySource(legacyShell: true).contains("disable=1"))

        let script = CommandInterceptor.hydrashellPolicyInstallScript(legacyShell: false)
        #expect(script.contains(CommandInterceptor.hydrashellPolicyPath))
        #expect(script.contains("chown 0:0 \(CommandInterceptor.hydrashellPolicyPath)"))
        #expect(script.contains("chmod 0644 \(CommandInterceptor.hydrashellPolicyPath)"))
        // The body travels base64-encoded, so no shell-quoting layer can mangle a policy line.
        #expect(script.contains("base64 -d"))
    }

    /// The agent container's lockdown (docs/CONTAINER_ISOLATION.md §Agent privilege): no sudoers
    /// grant, no preserved real shell beside hydrashell, and a spool the agent's uid can write — and a
    /// reused clone must re-seed to pick it up, or it keeps every hole the lockdown closes.
    @Test func agentLockdownRemovesSudoAndRealShells() {
        let script = CommandInterceptor.agentLockdownScript()
        #expect(script.contains("rm -f /etc/sudoers.d/hydrangeaos-agent"))
        #expect(CommandInterceptor.realShellPaths.contains(CommandInterceptor.realBashPath))
        #expect(CommandInterceptor.realShellPaths.contains("/usr/bin/dash.real"))
        for shell in CommandInterceptor.realShellPaths {
            #expect(script.contains(shell), "the lockdown must delete \(shell)")
        }
        #expect(script.contains("chmod 1777 /var/spool/nucleic-hydrashell"))
        #expect(script.contains("/var/spool/nucleic-hydrashell/journal"))
        #expect(NucleicWorkspaceProvisioner.seedRecipe >= 6)
    }

    /// Nucleic's own containerized exec argv (docs/HYDRASHELL.md §7.2): prefer hydrashell when the image has
    /// it, degrade to `/bin/sh` when it doesn't, and pass the command byte-for-byte as `$0`.
    /// Under the `legacyShell` lever the preference inverts to the preserved real bash.
    @Test func agentShellArgvPrefersHydrashellAndHonorsLegacyShell() {
        let argv = CommandInterceptor.agentShellArgv("echo 'it''s' \"quoted\"")
        #expect(argv.first == "/bin/sh")
        #expect(argv[2].contains(CommandInterceptor.hydrashellPath))
        #expect(argv.last == "echo 'it''s' \"quoted\"")  // rides as $0 — no quoting layer

        ContainerServiceSettings.defaults.set(true, forKey: ContainerServiceSettings.legacyShellKey)
        let legacy = CommandInterceptor.agentShellArgv("echo hi")
        #expect(legacy[2].contains(CommandInterceptor.realBashPath))
        #expect(!legacy[2].contains(CommandInterceptor.hydrashellPath))
        #expect(legacy.last == "echo hi")
    }

    /// The hydrangeaOS `agent` user's uid is a three-way lockstep: this constant (what host seeding
    /// assumes is baked), `hydrangea/os/images/agent/Dockerfile`'s `useradd --uid` (what IS baked — CI
    /// smoke asserts it), and the default single-user macOS uid SessionController passes as
    /// `runAsUID`. HYDRANGEAOS.md §6.1.
    @Test func hydrangeaosAgentUIDMatchesBakedImageUser() {
        #expect(ContainerSpec.hydrangeaosAgentUID == 501)
    }

    /// The hydrangeaOS version lockstep (HYDRANGEAOS.md §8): `hydrangea/os/VERSION` is the one version constant, and
    /// every in-tree pin must carry it — the sandbox default image tag (`Project.swift`), the
    /// runner Dockerfile's `HYDRANGEAOS_VERSION` base arg (N3; also asserted by runner-image.yml's CI
    /// preflight), and the Linux-VM rootfs image tag + reported OS version (N4). Catching a drifted
    /// pin here means it never leaves a local build.
    @Test func hydrangeaOSVersionLockstepAcrossPins() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // ContainerSandboxTests.swift
            .deletingLastPathComponent()  // NucleicCoreTests
            .deletingLastPathComponent()  // Tests
        let version = try String(
            contentsOf: repoRoot.appendingPathComponent("hydrangea/os/VERSION"), encoding: .utf8
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(!version.isEmpty)
        #expect(ProjectSandbox.defaultImage == "ghcr.io/blakeslee-research/hydrangeaos-agent:\(version)")
        let runnerDockerfile = try String(
            contentsOf: repoRoot.appendingPathComponent("containers/nucleic-runner/Dockerfile"),
            encoding: .utf8)
        #expect(runnerDockerfile.contains("ARG HYDRANGEAOS_VERSION=\(version)\n"))
        #expect(runnerDockerfile.contains("FROM ghcr.io/blakeslee-research/hydrangeaos-agent:${HYDRANGEAOS_VERSION}"))
        // N4/N5: the default Linux-VM rootfs pin (§7.4 — the desktop flavor is the default) and the
        // OS version the base reports. Both track hydrangea/os/VERSION.
        #expect(MacVMSettings.defaultLinuxRootfsImage == "ghcr.io/blakeslee-research/hydrangeaos-vm-desktop:\(version)")
        #expect(MacVMSettings.defaultLinuxOSVersion == version)
    }

    // MARK: - sandbox build-environment guidance

    /// With host-exec available the guidance must (a) draw the line where it actually falls now
    /// that the image bakes a Linux Swift toolchain — Apple SDKs (SwiftUI/AppKit/UIKit,
    /// `xcodebuild`), not Swift itself, are what the container lacks — and (b) route those builds
    /// to the `host_exec` tool. Get either half wrong and the agent either burns a host round-trip
    /// on a portable package or runs an AppKit build in the container and reads import errors.
    @Test func sandboxBuildGuidanceRoutesSwiftToHostWhenHostExecAllowed() {
        let text = SessionController.sandboxBuildGuidance(allowHostExec: true)
        #expect(text.contains("host_exec"))
        #expect(text.contains("Swift"))
        #expect(text.contains("swift build"))
        // The Apple-SDK boundary is the reason for the host round-trip, so it must be stated.
        #expect(text.contains("Apple SDK"))
        #expect(text.contains("xcodebuild"))
        // The in-container toolchain is advertised so work that can stay in the sandbox does.
        #expect(text.contains("Node/npm"))
        #expect(text.contains("make"))
        #expect(text.contains("swiftc"))
    }

    /// The agent process itself runs in the session container, so a build or test suite started
    /// there competes with it and can take the session down mid-task. When the agent can create its
    /// own containers the guidance must send that heavy work to a scratch one — and must not, in the
    /// same breath, invite builds to "stay in this container" (the pre-container wording) — while
    /// saying the worktree is mounted there, without which the agent won't believe a build is even
    /// possible in a scratch container.
    @Test func containerGuidanceRoutesHeavyProcessesOutOfTheSessionContainer() {
        let on = SessionController.sandboxBuildGuidance(
            allowHostExec: true, allowLinuxVMExec: true, allowAgentContainers: true)
        #expect(on.contains("HEAVY processes in a scratch container"))
        #expect(on.contains("never in this session container"))
        #expect(on.contains("SAME absolute path"))
        // The escalation ladder's lightest rung must name the scratch container, not this one.
        #expect(on.contains("a `linux_container` you create for ordinary build, test, and scripting"))
        #expect(!on.contains("stay in this container"))
        // Without the tool there is nowhere else to go, so the old in-container wording stands.
        let off = SessionController.sandboxBuildGuidance(
            allowHostExec: true, allowLinuxVMExec: true)
        #expect(off.contains("stay in this container"))
        #expect(!off.contains("HEAVY"))
    }

    // MARK: - nvrsion version-control guidance (NVRSION)

    /// An nvrsion chat edits a *shared, live-committed* trunk, so the guidance must correct the
    /// ordinary-git assumptions an agent would otherwise carry: edits are committed the instant they
    /// land (not "only in the working tree"), hand-run history-mutating git on the shared tree is off
    /// limits, and the only path to the real branch is the user-run promotion (named with the base).
    @Test func nvrsionGuidanceExplainsSharedLiveCommittedTrunk() {
        let text = SessionController.nvrsionVersionControlGuidance(
            base: "main", trunkBranch: "nucleic/trunk")
        #expect(text.contains("nvrsion"))
        #expect(text.contains("nucleic/trunk"))
        // The misconception this guidance exists to kill: that edits sit uncommitted in a worktree.
        #expect(text.contains("uncommitted changes in the working tree"))
        #expect(text.contains("already a commit"))
        // Don't hand-run history-mutating git on the shared tree; read-only git stays fine.
        #expect(text.contains("reset"))
        #expect(text.contains("git status"))
        // The real branch is reached only by the user's promotion, named with the actual base.
        #expect(text.contains("Integrate trunk → main"))
    }

    // MARK: - approval MCP URL host rewrite

    // MARK: - instances/ disk GC (no VM required)

    private func withTempStorageRoot(_ body: (ContainerEngine, URL) async throws -> Void) async rethrows {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-container-gc-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = ContainerEngine(storageRoot: root)
        try await body(engine, root.appendingPathComponent("instances", isDirectory: true))
    }

    private func ownedName(_ base: String) -> String { base + ContainerManager.channelSuffix }

    /// `remove(name:)` must delete the rootfs clone **and** its `.seed` sidecar together — leaving
    /// the sidecar behind is exactly the leak that accumulated stray files under `instances/`
    /// (nothing else ever revisits an orphaned `.seed`).
    @Test func removeDeletesCloneAndSeedSidecarTogether() async throws {
        try await withTempStorageRoot { engine, instancesDir in
            let name = ownedName("nucleic-abc123")
            try FileManager.default.createDirectory(at: instancesDir, withIntermediateDirectories: true)
            try Data().write(to: instancesDir.appendingPathComponent(name + ".ext4"))
            try Data("3".utf8).write(to: instancesDir.appendingPathComponent(name + ".seed"))

            let removed = await engine.remove(name: name)
            #expect(removed)
            let remaining = (try? FileManager.default.contentsOfDirectory(atPath: instancesDir.path)) ?? []
            #expect(remaining.isEmpty)
        }
    }

    /// A `.seed` file already orphaned on disk (no matching `.ext4` — e.g. left over from a run
    /// before clone+sidecar were removed together) must be swept by `reconcileDisk`, not left to
    /// accumulate forever.
    @Test func reconcileDiskSweepsOrphanedSeedSidecar() async throws {
        try await withTempStorageRoot { engine, instancesDir in
            let name = ownedName("nucleic-orphan1")
            try FileManager.default.createDirectory(at: instancesDir, withIntermediateDirectories: true)
            try Data("3".utf8).write(to: instancesDir.appendingPathComponent(name + ".seed"))

            await engine.reconcileDisk(keepNames: [])

            let remaining = (try? FileManager.default.contentsOfDirectory(atPath: instancesDir.path)) ?? []
            #expect(remaining.isEmpty)
        }
    }

    /// The periodic sweep can't name a live chat's scratch boxes from persisted state — after a
    /// relaunch the manager's name map is empty while the clones are still on disk — so it keeps
    /// them by prefix instead. A dead chat's boxes carry a different prefix and go.
    @Test func reconcileDiskKeepsScratchClonesByPrefix() async throws {
        try await withTempStorageRoot { engine, instancesDir in
            let liveSession = SessionID(rawValue: "abcdef12-3456-7890-aaaa-bbbbbbbbbbbb")
            let deadSession = SessionID(rawValue: "E621E1F8-C36C-495A-93FC-0C247A3E6E5F")
            let liveScratch = ownedName(
                ContainerManager.agentContainerPrefix(for: liveSession) + "build")
            let deadScratch = ownedName(
                ContainerManager.agentContainerPrefix(for: deadSession) + "build")
            try FileManager.default.createDirectory(
                at: instancesDir, withIntermediateDirectories: true)
            for name in [liveScratch, deadScratch] {
                try Data().write(to: instancesDir.appendingPathComponent(name + ".ext4"))
                try Data("3".utf8).write(to: instancesDir.appendingPathComponent(name + ".seed"))
            }

            // Neither box is in the keep-list by *name* — only the live chat's prefix is.
            await engine.reconcileDisk(
                keepNames: [],
                keepPrefixes: [ContainerManager.agentContainerPrefix(for: liveSession)])

            let remaining = Set(
                (try? FileManager.default.contentsOfDirectory(atPath: instancesDir.path)) ?? [])
            #expect(remaining == [liveScratch + ".ext4", liveScratch + ".seed"])
        }
    }

}
