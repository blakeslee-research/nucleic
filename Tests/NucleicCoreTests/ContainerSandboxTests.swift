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

    @Test func execProcessSpecDropsToNonRootUserWhenRequested() {
        let runtime = ContainerRuntime(executable: "container")
        // With a uid:gid, a `--user` flag is inserted right after --workdir (before env/name/argv),
        // so the agent (claude) runs as the host user rather than container root.
        let spec = runtime.execProcessSpec(
            name: "nucleic-abc12345", workdir: "/wt", env: ["HOME": "/wt/.claude"],
            argv: ["claude", "-p"], uid: 501, gid: 20)
        #expect(spec.args == [
            "exec", "--interactive", "--workdir", "/wt",
            "--user", "501:20",
            "--env", "HOME=/wt/.claude",
            "nucleic-abc12345", "claude", "-p",
        ])

        // uid alone (no gid) omits the group.
        let noGid = runtime.execProcessSpec(
            name: "n", workdir: "/wt", env: [:], argv: ["x"], uid: 501)
        #expect(noGid.args.contains("--user"))
        #expect(noGid.args.contains("501"))

        // No uid → no --user (root, the default).
        let root = runtime.execProcessSpec(name: "n", workdir: "/wt", env: [:], argv: ["x"])
        #expect(!root.args.contains("--user"))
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

    // MARK: - image-list parsing (stale-image prune)

    @Test func parseSandboxImageReferencesHandlesCombinedAndSplitColumns() {
        let runtime = ContainerRuntime()

        // Combined `name:tag` reference column — only nucleic-sandbox entries are picked.
        let combined = """
            NAME                   TAG    SIZE
            nucleic-sandbox:v2     v2     1.2GB
            nucleic-sandbox:v3     v3     1.3GB
            node:22-bookworm-slim  -      300MB
            """
        #expect(Set(runtime.parseSandboxImageReferences(combined))
            == ["nucleic-sandbox:v2", "nucleic-sandbox:v3"])

        // Split `NAME TAG` columns — reconstructed into `name:tag`, header row ignored.
        let split = """
            NAME             TAG
            nucleic-sandbox  v2
            nucleic-sandbox  v3
            ubuntu           latest
            """
        #expect(Set(runtime.parseSandboxImageReferences(split))
            == ["nucleic-sandbox:v2", "nucleic-sandbox:v3"])
    }

    @Test func pruneTargetsOnlySupersededSandboxImages() {
        let runtime = ContainerRuntime()
        // Whatever the current default tag is, it must never be in the to-prune set; older
        // versions must be.
        let current = ProjectSandbox.defaultImage  // e.g. "nucleic-sandbox:v3"
        let output = """
            NAME                 TAG
            nucleic-sandbox:v2   v2
            \(current)           x
            other-image:latest   latest
            """
        let refs = Set(runtime.parseSandboxImageReferences(output))
        let toPrune = refs.filter { $0 != current }
        #expect(toPrune == ["nucleic-sandbox:v2"])
        #expect(refs.contains(current))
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

    /// The shared primary control container's name must never be mistaken for a per-session
    /// container — otherwise the orphan-reconcile parser would reap it, or a per-session
    /// `teardown` (which computes a `nucleic-<short>` name) would remove it out from under
    /// other live control sessions.
    @Test func sharedControlContainerNameIsReconcileSafe() {
        let runtime = ContainerRuntime()
        #expect(ContainerManager.sharedControlContainerName == "nucleic-control")
        #expect(!ContainerRuntime.isContainerName(ContainerManager.sharedControlContainerName))
        let output = """
            ID    IMAGE             STATE     NAME
            abc   nucleic-sandbox   running   nucleic-control
            def   nucleic-sandbox   running   nucleic-abc12345
            """
        #expect(Set(runtime.parseContainerNames(output)) == ["nucleic-abc12345"])
    }

    /// The split-out Codex control container must be just as reconcile-safe as the Claude one:
    /// distinct, never parsed as a per-session container, and in the lifecycle sweep set.
    @Test func codexControlContainerNameIsReconcileSafe() {
        #expect(ContainerManager.codexControlContainerName == "nucleic-control-codex")
        #expect(ContainerManager.codexControlContainerName != ContainerManager.sharedControlContainerName)
        #expect(!ContainerRuntime.isContainerName(ContainerManager.codexControlContainerName))
        #expect(ContainerManager.allSharedControlContainerNames ==
            ["nucleic-control", "nucleic-control-codex"])
    }

    /// With splitting off, every backend shares `nucleic-control`; with it on, only the GPT/Codex
    /// family moves to `nucleic-control-codex` while Claude stays on `nucleic-control`.
    @Test func sharedContainerNameSplitsCodexFromClaude() {
        // Splitting off → one shared container regardless of backend.
        for backend in [BackendID.claudeCode, .codex, .codexExec] {
            #expect(ContainerManager.sharedContainerName(for: backend, split: false) == "nucleic-control")
        }
        // Splitting on → Codex family diverges; Claude stays put.
        #expect(ContainerManager.sharedContainerName(for: .claudeCode, split: true) == "nucleic-control")
        #expect(ContainerManager.sharedContainerName(for: .codex, split: true) == "nucleic-control-codex")
        #expect(ContainerManager.sharedContainerName(for: .codexExec, split: true) == "nucleic-control-codex")
    }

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

    @Test func nonControlProjectsKeepExplicitSandboxOptIn() {
        let plain = Project(name: "p", rootPath: "/repos/plain", defaultBranch: "main")
        #expect(plain.effectiveSandbox == nil)
        #expect(!plain.usesSharedControlContainer)

        let opted = Project(
            name: "p", rootPath: "/repos/plain", defaultBranch: "main",
            sandbox: ProjectSandbox(enabled: true))
        #expect(opted.effectiveSandbox?.enabled == true)
        // A non-control project's sandbox is per-session, never the shared control container.
        #expect(!opted.usesSharedControlContainer)
    }

    @Test func perSessionContainersRoundTripsAndLegacyDefaultsFalse() {
        let sandbox = ProjectSandbox(enabled: true, perSessionContainers: true)
        let data = try! JSONEncoder().encode(sandbox)
        #expect(try! JSONDecoder().decode(ProjectSandbox.self, from: data).perSessionContainers == true)

        // Rows persisted before the field decode with the default (false), not a dropped blob.
        let legacy = Data(#"{"enabled":true,"idleTimeoutSeconds":900,"allowHostExec":false}"#.utf8)
        let decoded = try! JSONDecoder().decode(ProjectSandbox.self, from: legacy)
        #expect(decoded.enabled == true)
        #expect(decoded.perSessionContainers == false)
    }

    // MARK: - resource monitor (CPU / RAM sampling)

    @Test func parseResourceSampleComputesCPUDeltaAndMemory() throws {
        // CPU window: total 100→300 (Δ200), idle 80→230 (Δ150) → busy Δ50 → 25%.
        // Mem: 8 GiB total, 2 GiB available → 6 GiB used (kB → bytes).
        let output = """
            CPU1 100 80
            CPU2 300 230
            MEM 8388608 2097152
            """
        let s = try #require(ContainerRuntime.parseResourceSample(output))
        #expect(abs(s.cpuPercent - 25) < 0.0001)
        #expect(s.memoryTotalBytes == 8 * 1024 * 1024 * 1024)
        #expect(s.memoryUsedBytes == 6 * 1024 * 1024 * 1024)
        #expect(abs(s.memoryPercent - 75) < 0.0001)
    }

    @Test func parseResourceSampleHandlesIdleAndDegenerateInput() {
        // Fully idle window (all the elapsed ticks were idle) → 0% CPU, not a divide-by-zero.
        let idle = ContainerRuntime.parseResourceSample("CPU1 100 100\nCPU2 200 200\nMEM 1000 400")
        #expect(idle?.cpuPercent == 0)
        // No elapsed ticks at all (counters unchanged) → 0%, still a valid sample.
        let flat = ContainerRuntime.parseResourceSample("CPU1 500 100\nCPU2 500 100\nMEM 1000 250")
        #expect(flat?.cpuPercent == 0)
        #expect(abs((flat?.memoryPercent ?? 0) - 75) < 0.0001)
        // Missing the MEM line (or any required field) → nil, so the monitor hides.
        #expect(ContainerRuntime.parseResourceSample("CPU1 100 80\nCPU2 300 230") == nil)
        #expect(ContainerRuntime.parseResourceSample("garbage") == nil)
        // Zero MemTotal can't be a denominator → nil rather than NaN.
        #expect(ContainerRuntime.parseResourceSample("CPU1 1 0\nCPU2 2 0\nMEM 0 0") == nil)
    }

    @Test func resourceSampleClampsCPUAndPercent() {
        // The initializer clamps CPU into 0…100 and memoryPercent never exceeds 100.
        let over = ContainerResourceSample(
            cpuPercent: 250, memoryUsedBytes: 9_000_000_000, memoryTotalBytes: 8_000_000_000)
        #expect(over.cpuPercent == 100)
        #expect(over.memoryPercent == 100)
        let under = ContainerResourceSample(cpuPercent: -5, memoryUsedBytes: 0, memoryTotalBytes: 0)
        #expect(under.cpuPercent == 0)
        #expect(under.memoryPercent == 0)  // zero total → 0, not a crash
    }

    // MARK: - kill post-mortem parsing

    @Test func parseKillProbeReadsOOMCounterAndMemory() {
        // "OOM 3" + 8 GiB total / 2 GiB available → 6 GiB used. Reaching the parser means the exec
        // succeeded, so the container is recorded as running.
        let d = ContainerRuntime.parseKillProbe("OOM 3\nMEM 8388608 2097152")
        #expect(d.containerRunning)
        #expect(d.oomKills == 3)
        #expect(d.sample?.memoryUsedBytes == 6 * 1024 * 1024 * 1024)
        #expect(d.sample?.memoryTotalBytes == 8 * 1024 * 1024 * 1024)
    }

    @Test func parseKillProbeWithoutOOMCounterLeavesItUnknown() {
        // cgroup v1 / counter absent → oomKills nil (unknown), but memory still parses.
        let d = ContainerRuntime.parseKillProbe("MEM 8388608 2097152")
        #expect(d.containerRunning)
        #expect(d.oomKills == nil)
        #expect(d.sample != nil)
    }

    @Test func parseKillProbeWithoutMeminfoYieldsNilSample() {
        // Counter present but no MEM line → still "running", oomKills set, sample nil.
        let d = ContainerRuntime.parseKillProbe("OOM 0")
        #expect(d.containerRunning)
        #expect(d.oomKills == 0)
        #expect(d.sample == nil)
    }

    // MARK: - host-aware control container memory

    @Test func recommendedControlMemoryEqualsTotalSystemRAM() {
        func gib(_ n: UInt64) -> UInt64 { n * 1_073_741_824 }
        // The default is the host's full physical RAM — `--memory` is a ceiling the VM grows into,
        // not a reservation, so a high cap just stops the in-VM OOM-killer firing prematurely.
        #expect(ContainerServiceSettings.recommendedControlContainerMemoryGiB(physicalBytes: gib(8)) == 8)
        #expect(ContainerServiceSettings.recommendedControlContainerMemoryGiB(physicalBytes: gib(16)) == 16)
        #expect(ContainerServiceSettings.recommendedControlContainerMemoryGiB(physicalBytes: gib(36)) == 36)
        #expect(ContainerServiceSettings.recommendedControlContainerMemoryGiB(physicalBytes: gib(64)) == 64)
        #expect(ContainerServiceSettings.recommendedControlContainerMemoryGiB(physicalBytes: gib(128)) == 128)
        // A bogus 0 reading falls back to the documented 8 GiB rather than emitting `--memory 0g`.
        #expect(ContainerServiceSettings.recommendedControlContainerMemoryGiB(physicalBytes: 0) == 8)
    }

    // MARK: - container resource limits (CPUs / memory)

    @Test func containerResourceDefaultsAndSpecClamping() {
        // Two pools: the shared control container is more generous than a per-session one.
        #expect(ContainerServiceSettings.defaultContainerCPUs == 4)
        #expect(ContainerServiceSettings.defaultContainerMemoryGiB == 4)
        #expect(ContainerServiceSettings.defaultControlContainerCPUs == 8)
        #expect(ContainerServiceSettings.defaultControlContainerMemoryGiB == 8)

        // ContainerSpec floors cpus/memory at 1 so a bad/zero setting can't produce an invalid
        // `--cpus 0` / `--memory 0g`.
        let clamped = ContainerSpec(
            name: "n", image: "i", mounts: [], workdir: "/w", env: [:], idleTimeout: 1,
            claudeHomeStaging: "/s", claudeHomeWritable: "/cw", cpus: 0, memoryGiB: -3)
        #expect(clamped.cpus == 1)
        #expect(clamped.memoryGiB == 1)

        let configured = ContainerSpec(
            name: "n", image: "i", mounts: [], workdir: "/w", env: [:], idleTimeout: 1,
            claudeHomeStaging: "/s", claudeHomeWritable: "/cw", cpus: 8, memoryGiB: 16)
        #expect(configured.cpus == 8)
        #expect(configured.memoryGiB == 16)

        // Spec defaults track the app-wide defaults.
        let defaulted = ContainerSpec(
            name: "n", image: "i", mounts: [], workdir: "/w", env: [:], idleTimeout: 1,
            claudeHomeStaging: "/s", claudeHomeWritable: "/cw")
        #expect(defaulted.cpus == ContainerServiceSettings.defaultContainerCPUs)
        #expect(defaulted.memoryGiB == ContainerServiceSettings.defaultContainerMemoryGiB)
        // runAsUID/runAsGID default to nil (root) and round-trip when set.
        #expect(defaulted.runAsUID == nil)
        #expect(defaulted.runAsGID == nil)
        let nonRoot = ContainerSpec(
            name: "n", image: "i", mounts: [], workdir: "/w", env: [:], idleTimeout: 1,
            claudeHomeStaging: "/s", claudeHomeWritable: "/cw", runAsUID: 501, runAsGID: 20)
        #expect(nonRoot.runAsUID == 501)
        #expect(nonRoot.runAsGID == 20)
    }

    // MARK: - git interceptor op classification

    @Test func gitInterceptorClassifiesOpsWithCertainty() {
        // A merge is recognized as such — the canonical "detect merges with certainty" case.
        let merge = GitCommandSummary.classify(argv: ["merge", "--no-ff", "feature/x"])
        #expect(merge?.isMerge == true)
        #expect(merge?.isMutating == true)
        #expect(merge?.label == "Merge feature/x")

        // Global options before the subcommand are skipped (commit is mutating, not a merge).
        let commit = GitCommandSummary.classify(argv: ["-C", "/repo", "commit", "-m", "msg"])
        #expect(commit?.isMerge == false)
        #expect(commit?.isMutating == true)

        // Read-only ops are recognized but flagged non-mutating, so consumers can ignore them.
        #expect(GitCommandSummary.classify(argv: ["status"])?.isMutating == false)
        #expect(GitCommandSummary.classify(argv: ["log", "--oneline"])?.isMutating == false)

        // Not a git subcommand we model → nil.
        #expect(GitCommandSummary.classify(argv: ["frobnicate"]) == nil)
    }

    // MARK: - sandbox build-environment guidance

    /// With host-exec available the guidance must (a) state the container lacks the Swift/Xcode
    /// toolchain and (b) route Swift/macOS builds to the `host_exec` tool — otherwise an agent
    /// runs `swift build` in the container and only learns "command not found".
    @Test func sandboxBuildGuidanceRoutesSwiftToHostWhenHostExecAllowed() {
        let text = SessionController.sandboxBuildGuidance(allowHostExec: true)
        #expect(text.contains("host_exec"))
        #expect(text.contains("Swift"))
        #expect(text.contains("swift build"))
        // The in-container toolchain is advertised so non-Swift work stays in the sandbox.
        #expect(text.contains("Node/npm"))
        #expect(text.contains("make"))
    }

    /// Without host-exec there is no way to reach the host toolchain, so the guidance must say
    /// Swift/macOS targets can't be built here rather than point at a tool that isn't exposed.
    @Test func sandboxBuildGuidanceSaysSwiftUnavailableWithoutHostExec() {
        let text = SessionController.sandboxBuildGuidance(allowHostExec: false)
        #expect(!text.contains("host_exec"))
        #expect(text.contains("cannot be built"))
        #expect(text.contains("Node/npm"))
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
