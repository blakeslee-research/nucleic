import Foundation

/// Errors surfaced from the `container` CLI wrapper.
public enum ContainerError: Error, Sendable, CustomStringConvertible {
    /// The `container` tool isn't installed / not on PATH.
    case notInstalled
    /// A `container` subcommand exited non-zero. Carries the joined stderr tail.
    case commandFailed(command: String, status: Int32, stderr: String)
    /// Couldn't determine the host gateway address from inside the container.
    case gatewayUnavailable

    public var description: String {
        switch self {
        case .notInstalled:
            return "Apple's `container` tool isn't installed or isn't on PATH. "
                + "Install it from https://github.com/apple/container and run `container system start`."
        case let .commandFailed(command, status, stderr):
            return "`container \(command)` failed (status \(status)): \(stderr)"
        case .gatewayUnavailable:
            return "Couldn't determine the host gateway address from inside the container."
        }
    }
}

/// A point-in-time CPU/memory reading for a running container, for the Control panel's resource
/// monitor. CPU is the container's aggregate utilization across its cores (0…100); memory is the
/// in-VM `/proc/meminfo` view — `total` is the `--memory` ceiling the OOM-killer enforces, so
/// `used / total` is exactly "how close to the status-137 OOM kill." Sampled best-effort via a
/// single `container exec`; absent when the container isn't running.
public struct ContainerResourceSample: Sendable, Equatable {
    /// Aggregate CPU utilization over the sample window, clamped to 0…100.
    public let cpuPercent: Double
    /// Resident memory in use inside the container (`MemTotal − MemAvailable`), bytes.
    public let memoryUsedBytes: UInt64
    /// Total memory visible inside the container (≈ the `--memory` limit), bytes.
    public let memoryTotalBytes: UInt64

    public init(cpuPercent: Double, memoryUsedBytes: UInt64, memoryTotalBytes: UInt64) {
        self.cpuPercent = min(100, max(0, cpuPercent))
        self.memoryUsedBytes = memoryUsedBytes
        self.memoryTotalBytes = memoryTotalBytes
    }

    /// Memory utilization 0…100. Zero when the total is unknown (avoids a divide-by-zero).
    public var memoryPercent: Double {
        memoryTotalBytes == 0 ? 0 : min(100, Double(memoryUsedBytes) / Double(memoryTotalBytes) * 100)
    }
}

/// Post-mortem of an abnormal (137 / SIGKILL) agent exit, gathered by probing the container the
/// instant it happens. Distinguishes the three things that all surface as "status 137" but want
/// opposite responses: the whole container went down (→ every session in it dies at once, not an
/// OOM), a genuine kernel OOM kill (the persistent `oom_kill` counter proves it even after memory
/// reads low again), or a SIGKILL while the container is healthy and memory is low (something else
/// killed the process — not memory).
public struct ContainerKillDiagnosis: Sendable, Equatable {
    /// False when the probe couldn't reach the container — it was stopped, restarted, or crashed.
    public let containerRunning: Bool
    /// cgroup v2 `memory.events` `oom_kill` counter (cumulative over the container's life). `> 0`
    /// is hard proof the kernel OOM-killed something here. `nil` when the counter is unreadable
    /// (cgroup v1, or the container is gone).
    public let oomKills: Int?
    /// Memory (and a zeroed CPU) at probe time, if the container answered. Memory can read low even
    /// for a real OOM, because the kill already freed it — hence `oomKills` is the OOM authority.
    public let sample: ContainerResourceSample?

    public init(containerRunning: Bool, oomKills: Int?, sample: ContainerResourceSample?) {
        self.containerRunning = containerRunning
        self.oomKills = oomKills
        self.sample = sample
    }
}

/// Thin async wrapper over Apple's `container` CLI. Stateless except for a cached
/// gateway-IP lookup per container name. Each method shells out via `ProcessHost`
/// (so executable resolution and stdio handling match the rest of the app) and
/// surfaces failures as `ContainerError`. Lifecycle orchestration (idle timers,
/// per-session bookkeeping) lives one layer up in `ContainerManager`.
public actor ContainerRuntime {
    /// The `container` executable name (resolved via PATH) or an absolute path.
    private let executable: String
    private let processHost: ProcessHost
    /// Cached host-gateway IP per running container (the container's view of the Mac).
    private var gatewayCache: [String: String] = [:]

    public init(executable: String = "container", processHost: ProcessHost = ProcessHost()) {
        self.executable = executable
        self.processHost = processHost
    }

    // MARK: - Preflight

    /// True if the `container` tool can be invoked at all.
    public func isAvailable() async -> Bool {
        do {
            _ = try await run(["--version"])
            return true
        } catch {
            return false
        }
    }

    /// Ensure the container subsystem is up. Idempotent; safe to call before every run.
    public func ensureSystemStarted() async throws {
        guard await isAvailable() else { throw ContainerError.notInstalled }
        // `system start` is a no-op if already running; tolerate a non-zero exit so we
        // don't wedge on "already started" diagnostics from some builds.
        _ = try? await run(["system", "start"])
    }

    // MARK: - Images

    /// True if an image with this reference already exists locally.
    public func imageExists(_ reference: String) async -> Bool {
        do {
            _ = try await run(["image", "inspect", reference])
            return true
        } catch {
            return false
        }
    }

    /// Build the bundled default sandbox image (`ProjectSandbox.defaultImage`) from an
    /// embedded Dockerfile. No-op if it already exists.
    public func ensureDefaultImage() async throws {
        let reference = ProjectSandbox.defaultImage
        if await imageExists(reference) { return }
        let context = try writeDefaultBuildContext()
        defer { try? FileManager.default.removeItem(at: context) }
        _ = try await run(["build", "--tag", reference, context.path])
    }

    /// Default image: a Node base with git, the GitHub CLI (`gh`), a basic build toolchain, and
    /// the Claude Code CLI preinstalled. The Swift toolchain is deliberately absent — Swift
    /// builds/runs happen on the host (via host-exec), not in the sandbox — but agents still need
    /// the common cross-language build tools (`make`/`gcc`/`g++` from build-essential,
    /// `python3`/`pip`, plus the base image's `node`/`npm`) to build and test most repos
    /// in-container. `gh` is installed from GitHub's official apt repository so the agent can open
    /// PRs and call the GitHub API in-sandbox (authenticated via the injected `GITHUB_TOKEN`).
    private func writeDefaultBuildContext() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-sandbox-build-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Each `\`-terminated line is a Swift line-continuation: the newline is elided, so the
        // whole `apt-get` block compiles to a single shell line (one Docker `RUN`).
        let dockerfile = """
            FROM node:22-bookworm-slim
            RUN apt-get update \
                && apt-get install -y --no-install-recommends \
                    git ca-certificates curl iproute2 \
                    build-essential make pkg-config \
                    python3 python3-pip python3-venv \
                && mkdir -p -m 755 /etc/apt/keyrings \
                && curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
                    -o /etc/apt/keyrings/githubcli-archive-keyring.gpg \
                && chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg \
                && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
                    > /etc/apt/sources.list.d/github-cli.list \
                && apt-get update \
                && apt-get install -y --no-install-recommends gh \
                && rm -rf /var/lib/apt/lists/*
            RUN npm install -g @anthropic-ai/claude-code
            WORKDIR /workspace
            """
        try dockerfile.write(
            to: dir.appendingPathComponent("Dockerfile"), atomically: true, encoding: .utf8)
        return dir
    }

    /// Delete a local image by reference. Best-effort; returns `true` if it's gone afterward
    /// (including when it never existed). Used to force a rebuild (Settings → Control →
    /// "Force re-creation") and to prune superseded image versions on launch.
    @discardableResult
    public func removeImage(_ reference: String) async -> Bool {
        // Tolerate either spelling of the delete verb across `container` versions.
        _ = try? await run(["image", "delete", reference])
        if await imageExists(reference) { _ = try? await run(["image", "rm", reference]) }
        return await !imageExists(reference)
    }

    /// Remove the bundled default image so the next session rebuilds it from the current
    /// Dockerfile. Best-effort.
    public func removeDefaultImage() async {
        _ = await removeImage(ProjectSandbox.defaultImage)
    }

    /// Remove any `nucleic-sandbox:*` images other than the current `ProjectSandbox.defaultImage`
    /// — the superseded versions left behind when the bundled image tag is bumped (e.g. `v2` after
    /// an update to `v3`). Best-effort; called from launch-time reconcile so a relaunch leaves only
    /// the current image on disk. Never touches the current tag or non-Nucleic images.
    public func pruneObsoleteDefaultImages() async {
        let current = ProjectSandbox.defaultImage
        for reference in await listSandboxImages() where reference != current {
            _ = await removeImage(reference)
        }
    }

    /// `nucleic-sandbox:<tag>` references known to the runtime. Best-effort; empty on error so
    /// reconcile never throws.
    public func listSandboxImages() async -> [String] {
        guard let out = try? await run(["image", "list"]) else { return [] }
        return parseSandboxImageReferences(out.stdout)
    }

    // MARK: - Lifecycle

    /// Ensure the named container is running. Strategy avoids parsing `inspect` output:
    /// 1. `exec … true` succeeds → already running.
    /// 2. else `start` succeeds → existed but stopped.
    /// 3. else `run -d …` to create it fresh, then seed the writable claude-home.
    public func ensureRunning(_ spec: ContainerSpec) async throws {
        try await ensureSystemStarted()
        if spec.image == ProjectSandbox.defaultImage {
            try await ensureDefaultImage()
        }

        if (try? await run(["exec", spec.name, "true"])) != nil { return }
        if (try? await run(["start", spec.name])) != nil { return }

        var args = ["run", "--detach", "--name", spec.name]
        args += ["--cpus", String(spec.cpus), "--memory", "\(spec.memoryGiB)g"]
        for mount in spec.mounts { args += mountArgs(mount) }
        args += [spec.image, "sleep", "infinity"]
        _ = try await run(args)
        try await seedClaudeHome(spec)
    }

    /// One-time per-container setup. Marks the bind-mounted repo(s) as a git "safe directory" —
    /// the container runs as root (uid 0) while the host files are owned by the user, which
    /// otherwise trips git's dubious-ownership guard and breaks every `git` call — and, for a
    /// Nucleic Control container, installs the `git` and `gh` interceptor shims ahead of the real
    /// binaries on PATH. (The writable claude-home is now seeded host-side, so no in-container
    /// copy.) Best-effort.
    private func seedClaudeHome(_ spec: ContainerSpec) async throws {
        // Use `--system` (/etc/gitconfig) rather than `--global` (~/.gitconfig): it is read
        // regardless of `$HOME`, so the dubious-ownership guard stays disabled even if an agent
        // overrides HOME, and it's seeded once for the long-lived shared control container.
        var script = "git config --system --add safe.directory '*' 2>/dev/null || true"
        // When the agent runs non-root, give its uid a passwd entry so tools that resolve the
        // current user (`getpwuid`, `whoami`, some node/npm paths) don't fail on an unknown uid.
        // HOME is set explicitly per-exec, so the entry's home (`/tmp`, always writable) is only a
        // fallback. Best-effort and idempotent. The admin exec itself stays root.
        if let uid = spec.runAsUID {
            let gid = spec.runAsGID ?? 0
            script += "; getent passwd \(uid) >/dev/null 2>&1"
                + " || echo 'nucleic:x:\(uid):\(gid):Nucleic Agent:/tmp:/bin/bash' >> /etc/passwd 2>/dev/null || true"
        }
        if spec.installGitInterceptor {
            // Nucleic Control containers get both interceptor shims at `/usr/local/bin` (which
            // precedes `/usr/bin` on PATH): `git` (merge/commit detection) and `gh` (PR/release/API
            // actions). base64-pipe each multi-line Node source in so it needs no shell escaping.
            script += "; mkdir -p /usr/local/bin"
            script += installShimSnippet(Self.gitInterceptorSource, at: "/usr/local/bin/git")
            script += installShimSnippet(Self.ghInterceptorSource, at: "/usr/local/bin/gh")
            // The non-git half: the output-capturing command shims + the bash command tracer
            // (CommandInterceptor) — the same Control-only gate as the git/gh shims.
            script += "; " + CommandInterceptor.installScript()
        }
        _ = try? await run(["exec", spec.name, "sh", "-c", script])
    }

    /// A `&& …` shell fragment that decodes a base64'd shim source to `path` and makes it
    /// executable. Centralized so the `git` and `gh` shims install identically.
    private func installShimSnippet(_ source: String, at path: String) -> String {
        let b64 = Data(source.utf8).base64EncodedString()
        return " && printf %s \(shellQuote(b64)) | base64 -d > \(path)"
            + " && chmod 0755 \(path)"
    }

    /// Source of the `git` interceptor shim installed at `/usr/local/bin/git` (which precedes
    /// `/usr/bin` on the container's default PATH) in Nucleic Control containers. It runs the
    /// real git transparently (stdio inherited, exit status preserved), then — for mutating
    /// ops — reports the invocation to the Nucleic host via the per-session callback URL/token
    /// injected into the exec env (`NUCLEIC_GIT_HOOK_URL`, `NUCLEIC_GIT_HOOK_TOKEN`,
    /// `NUCLEIC_SESSION_ID`). Implemented in Node (always present in the image) so JSON
    /// encoding and the HTTP POST are robust; reporting is strictly best-effort.
    nonisolated static let gitInterceptorSource = #"""
        #!/usr/bin/env node
        'use strict';
        // Nucleic git interceptor. See ContainerRuntime.gitInterceptorSource.
        const { spawnSync } = require('child_process');
        const http = require('http');

        const REAL_GIT = process.env.NUCLEIC_REAL_GIT || '/usr/bin/git';
        const args = process.argv.slice(2);

        const result = spawnSync(REAL_GIT, args, { stdio: 'inherit' });
        const code = (result.status != null) ? result.status : (result.signal ? 1 : 0);

        let done = false;
        function finish() { if (done) return; done = true; process.exit(code); }

        function firstSubcommand(a) {
          for (let i = 0; i < a.length; i++) {
            const t = a[i];
            if (t === '-C' || t === '-c') { i++; continue; }
            if (t.charAt(0) === '-') continue;
            return t;
          }
          return null;
        }

        // Report only mutating / state-changing ops; reads are skipped to avoid spamming the
        // host. The host re-classifies the argv authoritatively.
        const REPORTABLE = new Set([
          'merge','commit','rebase','cherry-pick','revert','reset','push','pull','fetch','clone',
          'switch','checkout','branch','tag','stash','init','am','restore','mv','rm','apply','format-patch',
        ]);

        const url = process.env.NUCLEIC_GIT_HOOK_URL;
        const token = process.env.NUCLEIC_GIT_HOOK_TOKEN;
        const sub = firstSubcommand(args);
        let target = null;
        if (url) { try { target = new URL(url); } catch (e) { target = null; } }

        if (!token || !target || !sub || !REPORTABLE.has(sub)) {
          finish();
        } else {
          const body = JSON.stringify({
            argv: args, cwd: process.cwd(), exitCode: code,
            subcommand: sub, sessionId: process.env.NUCLEIC_SESSION_ID || null,
          });
          const req = http.request({
            hostname: target.hostname,
            port: target.port,
            path: target.pathname || '/git-event',
            method: 'POST',
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer ' + token,
              'Content-Length': Buffer.byteLength(body),
            },
            timeout: 1500,
          }, function (res) { res.resume(); res.on('end', finish); res.on('error', finish); });
          req.on('error', finish);
          req.on('timeout', function () { req.destroy(); finish(); });
          req.end(body);
        }
        """#

    /// Source of the `gh` interceptor shim installed at `/usr/local/bin/gh` (ahead of `/usr/bin/gh`
    /// on PATH) in Nucleic Control containers. The structural twin of `gitInterceptorSource`: it
    /// runs real `gh` transparently (stdio inherited, exit status preserved), then — for the
    /// agentic-action nouns (`pr`, `issue`, `release`, `repo`, `api`, …) — reports the invocation to
    /// the host via the per-session callback (`NUCLEIC_GH_HOOK_URL`, `NUCLEIC_GH_HOOK_TOKEN`,
    /// `NUCLEIC_SESSION_ID`). The host re-classifies argv authoritatively (`GhCommandSummary`),
    /// dropping reads; reporting is strictly best-effort and never blocks or alters the gh call.
    /// If real `gh` is missing it exits 127 rather than masking the failure with the shim's own 0.
    nonisolated static let ghInterceptorSource = #"""
        #!/usr/bin/env node
        'use strict';
        // Nucleic gh interceptor. See ContainerRuntime.ghInterceptorSource.
        const { spawnSync } = require('child_process');
        const http = require('http');

        const REAL_GH = process.env.NUCLEIC_REAL_GH || '/usr/bin/gh';
        const args = process.argv.slice(2);

        const result = spawnSync(REAL_GH, args, { stdio: 'inherit' });
        // A spawn error (e.g. real gh absent) must not be reported as success.
        const code = (result.status != null) ? result.status : (result.error ? 127 : (result.signal ? 1 : 0));

        let done = false;
        function finish() { if (done) return; done = true; process.exit(code); }

        // The first non-flag token is gh's noun (`pr`, `issue`, …); gh has no value-taking global
        // flags before it. The host decides verb-level mutating-vs-read.
        function firstNoun(a) {
          for (let i = 0; i < a.length; i++) {
            if (a[i].charAt(0) === '-') continue;
            return a[i];
          }
          return null;
        }

        // Report only the nouns that can carry an agentic action; the host (GhCommandSummary)
        // drops the read verbs (list/view/status) within them.
        const REPORTABLE = new Set([
          'pr','issue','release','repo','gist','workflow','run','secret','variable','label',
          'cache','ssh-key','gpg-key','api',
        ]);

        const url = process.env.NUCLEIC_GH_HOOK_URL;
        const token = process.env.NUCLEIC_GH_HOOK_TOKEN;
        const noun = firstNoun(args);
        let target = null;
        if (url) { try { target = new URL(url); } catch (e) { target = null; } }

        if (!token || !target || !noun || !REPORTABLE.has(noun)) {
          finish();
        } else {
          const body = JSON.stringify({
            argv: args, cwd: process.cwd(), exitCode: code,
            subcommand: noun, sessionId: process.env.NUCLEIC_SESSION_ID || null,
          });
          const req = http.request({
            hostname: target.hostname,
            port: target.port,
            path: target.pathname || '/gh-event',
            method: 'POST',
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer ' + token,
              'Content-Length': Buffer.byteLength(body),
            },
            timeout: 1500,
          }, function (res) { res.resume(); res.on('end', finish); res.on('error', finish); });
          req.on('error', finish);
          req.on('timeout', function () { req.destroy(); finish(); });
          req.end(body);
        }
        """#


    /// Build the `ProcessSpec` that runs `argv` inside the container via `container exec`.
    /// The caller launches it through its own `ProcessHost` so stdin/stdout streaming
    /// (NDJSON) behaves exactly as a host spawn.
    public nonisolated func execProcessSpec(
        name: String, workdir: String, env: [String: String], argv: [String],
        uid: Int? = nil, gid: Int? = nil
    ) -> ProcessSpec {
        var args = ["exec", "--interactive", "--workdir", workdir]
        // Drop the agent to a non-root user (the host uid:gid) when requested, so it owns the bind
        // mounts but can't modify the root-owned instrumentation. Only this exec — the one that
        // runs `claude` — is gated; the admin execs that install the shims stay root.
        if let uid {
            args += ["--user", gid.map { "\(uid):\($0)" } ?? "\(uid)"]
        }
        for key in env.keys.sorted() {
            args += ["--env", "\(key)=\(env[key]!)"]
        }
        args.append(name)
        args += argv
        // cwd here is the *host* working dir for the `container` client itself; the
        // container's cwd is controlled by --workdir. Use the host's temp dir, always valid.
        return ProcessSpec(
            executable: executable,
            args: args,
            cwd: NSTemporaryDirectory(),
            env: [:],
            stdinMode: .pipe)
    }

    /// The container's view of the host (the default-route gateway, e.g. 192.168.64.1),
    /// discovered by reading the routing table inside the container. Cached per name.
    public func hostGateway(name: String) async throws -> String {
        if let cached = gatewayCache[name] { return cached }
        let out = try await run(
            ["exec", name, "sh", "-c", "ip route | awk '/default/ {print $3; exit}'"])
        let ip = out.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ip.isEmpty else { throw ContainerError.gatewayUnavailable }
        gatewayCache[name] = ip
        return ip
    }

    public func stop(name: String) async {
        gatewayCache[name] = nil
        _ = try? await run(["stop", name])
    }

    /// Stop then start the container in place — a fresh VM boot that reclaims the memory Apple's
    /// `container` doesn't relinquish to the host while running, *without* deleting it. Far lighter
    /// than `remove` + recreate: the image, bind mounts, and the per-container instrumentation (the
    /// git/gh/command shims under `/usr/local/bin`) all live in the container's own filesystem and
    /// survive a stop/start, so nothing needs re-seeding. The gateway IP can change across the
    /// reboot, so its cache is dropped. Best-effort.
    public func restart(name: String) async {
        gatewayCache[name] = nil
        _ = try? await run(["stop", name])
        _ = try? await run(["start", name])
    }

    /// Stop and delete the container. Returns `true` if it's gone afterward (including the
    /// case where it never existed), `false` if it stubbornly remains — so callers can warn
    /// the user instead of silently leaking a container.
    @discardableResult
    public func remove(name: String) async -> Bool {
        gatewayCache[name] = nil
        _ = try? await run(["stop", name])
        _ = try? await run(["delete", name])
        return await !containerExists(name)
    }

    /// True if a container with this name exists (running or stopped).
    public func containerExists(_ name: String) async -> Bool {
        (try? await run(["inspect", name])) != nil
    }

    /// True if the named container is currently running — `exec … true` only succeeds on a
    /// running container (the same probe `ensureRunning` leads with). Best-effort.
    public func isRunning(_ name: String) async -> Bool {
        (try? await run(["exec", name, "true"])) != nil
    }

    /// All container names known to the runtime (running or stopped). Best-effort; an
    /// empty list on error so reconcile never throws.
    public func list() async -> [String] {
        guard let out = try? await run(["list", "--all"]) else { return [] }
        return parseContainerNames(out.stdout)
    }

    // MARK: - Resource usage

    /// Sample the container's live CPU and memory usage for the Control panel's resource monitor.
    /// One `container exec` reads `/proc/stat` twice around a short sleep (so CPU is a real delta,
    /// not a since-boot average) and `/proc/meminfo` once. Best-effort: returns `nil` if the
    /// container isn't running or the read/parse fails, so the monitor simply hides rather than
    /// throwing into the snapshot.
    public func sampleResourceUsage(name: String) async -> ContainerResourceSample? {
        guard let out = try? await run(["exec", name, "sh", "-c", Self.resourceProbeScript]) else {
            return nil
        }
        return Self.parseResourceSample(out.stdout)
    }

    /// The in-container probe: two `/proc/stat` snapshots around a 200 ms sleep plus one
    /// `/proc/meminfo` read, each reduced to a single line by `awk` (always present in the image).
    /// `total` sums every numeric column of the aggregate `cpu` line; `idle` is idle + iowait.
    nonisolated static let resourceProbeScript = """
        awk '/^cpu /{idle=$5+$6;t=0;for(i=2;i<=NF;i++)t+=$i;print "CPU1",t,idle}' /proc/stat
        sleep 0.2
        awk '/^cpu /{idle=$5+$6;t=0;for(i=2;i<=NF;i++)t+=$i;print "CPU2",t,idle}' /proc/stat
        awk '/^MemTotal:/{mt=$2}/^MemAvailable:/{ma=$2}END{print "MEM",mt,ma}' /proc/meminfo
        """

    /// Parse the `resourceProbeScript` output into a sample. CPU% is the busy fraction over the
    /// sample window — `(busy₂ − busy₁) / (total₂ − total₁)` where `busy = total − idle` — already
    /// normalized across all cores by the aggregate `cpu` line. Memory comes from `/proc/meminfo`
    /// (kB → bytes); `used = MemTotal − MemAvailable`. Returns `nil` if any required field is
    /// missing or the CPU window had no elapsed ticks.
    nonisolated static func parseResourceSample(_ output: String) -> ContainerResourceSample? {
        var cpu1: (total: Double, idle: Double)?
        var cpu2: (total: Double, idle: Double)?
        var memTotalKB: Double?
        var memAvailableKB: Double?
        for line in output.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let f = line.split(separator: " ")
            guard f.count == 3 else { continue }
            let a = Double(String(f[1])) ?? 0
            let b = Double(String(f[2])) ?? 0
            switch f[0] {
            case "CPU1": cpu1 = (a, b)
            case "CPU2": cpu2 = (a, b)
            case "MEM": memTotalKB = a; memAvailableKB = b
            default: break
            }
        }
        guard let c1 = cpu1, let c2 = cpu2, let totalKB = memTotalKB, let availKB = memAvailableKB,
            totalKB > 0
        else { return nil }

        let totalDelta = c2.total - c1.total
        let idleDelta = c2.idle - c1.idle
        // No elapsed ticks (sleep rounded to zero, or counters reset) → report 0 rather than NaN.
        let cpuPercent = totalDelta > 0 ? max(0, (totalDelta - idleDelta) / totalDelta * 100) : 0
        let usedKB = max(0, totalKB - availKB)
        return ContainerResourceSample(
            cpuPercent: cpuPercent,
            memoryUsedBytes: UInt64(usedKB * 1024),
            memoryTotalBytes: UInt64(totalKB * 1024))
    }

    /// Post-mortem probe run the moment an agent exits 137/SIGKILL, to tell apart the causes that
    /// all look like "status 137". One `container exec` reads the cgroup v2 `oom_kill` counter and
    /// `/proc/meminfo`. If the exec itself fails the container is no longer running — that *is* the
    /// finding (it was stopped/restarted/crashed, taking every session with it), so we return a
    /// `containerRunning: false` diagnosis rather than throwing.
    public func diagnoseKill(name: String) async -> ContainerKillDiagnosis {
        guard let out = try? await run(["exec", name, "sh", "-c", Self.killProbeScript]) else {
            return ContainerKillDiagnosis(containerRunning: false, oomKills: nil, sample: nil)
        }
        return Self.parseKillProbe(out.stdout)
    }

    /// The post-mortem probe. `memory.events`' `oom_kill` line is the persistent, authoritative
    /// count of kernel OOM kills in this cgroup — it survives the kill, so it's true even after the
    /// freed memory makes `/proc/meminfo` read low again. The `|| true` keeps the script exit 0 on
    /// a cgroup-v1 host where `memory.events` is absent (then `oomKills` is simply unknown).
    nonisolated static let killProbeScript = """
        awk '/^oom_kill /{print "OOM",$2}' /sys/fs/cgroup/memory.events 2>/dev/null || true
        awk '/^MemTotal:/{mt=$2}/^MemAvailable:/{ma=$2}END{print "MEM",mt,ma}' /proc/meminfo
        """

    /// Parse `killProbeScript` output. Reaching here means the exec succeeded, so the container is
    /// running; `oomKills` is set only if the counter line was present. Memory is folded into a
    /// `ContainerResourceSample` (CPU zeroed — irrelevant to a post-mortem).
    nonisolated static func parseKillProbe(_ output: String) -> ContainerKillDiagnosis {
        var oomKills: Int?
        var totalKB: Double?
        var availKB: Double?
        for line in output.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let f = line.split(separator: " ")
            guard f.count >= 2 else { continue }
            switch f[0] {
            case "OOM": oomKills = Int(String(f[1]))
            case "MEM" where f.count >= 3:
                totalKB = Double(String(f[1]))
                availKB = Double(String(f[2]))
            default: break
            }
        }
        var sample: ContainerResourceSample?
        if let total = totalKB, let avail = availKB, total > 0 {
            sample = ContainerResourceSample(
                cpuPercent: 0,
                memoryUsedBytes: UInt64(max(0, total - avail) * 1024),
                memoryTotalBytes: UInt64(total * 1024))
        }
        return ContainerKillDiagnosis(containerRunning: true, oomKills: oomKills, sample: sample)
    }

    // MARK: - Helpers

    /// `--volume host:container[:ro]`. Centralized so the exact mount syntax is one edit
    /// away and unit-testable.
    nonisolated func mountArgs(_ mount: ContainerSpec.Mount) -> [String] {
        let suffix = mount.readOnly ? ":ro" : ""
        return ["--volume", "\(mount.host):\(mount.container)\(suffix)"]
    }

    /// Pull our container names out of `container list --all` tabular output. Defensive
    /// against column ordering (scans every token) but strict about shape — only
    /// `nucleic-<8 hex>` (the session-short naming) so the `nucleic-sandbox` *image* tag in
    /// the IMAGE column is never mistaken for a container.
    nonisolated func parseContainerNames(_ output: String) -> [String] {
        var names: Set<String> = []
        for line in output.split(separator: "\n") {
            for token in line.split(whereSeparator: { $0 == " " || $0 == "\t" }) {
                if Self.isContainerName(String(token)) { names.insert(String(token)) }
            }
        }
        return Array(names)
    }

    /// Pull `nucleic-sandbox:<tag>` references out of `container image list` output. Defensive
    /// about the column layout: handles both a combined `nucleic-sandbox:v3` reference token and a
    /// split `NAME TAG` layout (a bare `nucleic-sandbox` followed by its tag) by reconstructing
    /// `name:tag`. Only ever yields `nucleic-sandbox:*`, so a misparse can't target another image.
    nonisolated func parseSandboxImageReferences(_ output: String) -> [String] {
        let name = "nucleic-sandbox"
        var refs: Set<String> = []
        for line in output.split(separator: "\n") {
            let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            for (i, token) in tokens.enumerated() {
                if token.hasPrefix(name + ":") {
                    refs.insert(token)
                } else if token == name, i + 1 < tokens.count {
                    let tag = tokens[i + 1]
                    // Guard against a header row ("NAME TAG …") producing `nucleic-sandbox:TAG`.
                    if tag.lowercased() != "tag" { refs.insert("\(name):\(tag)") }
                }
            }
        }
        return Array(refs)
    }

    /// True for a `nucleic-<8 lowercase-hex>` container name.
    nonisolated static func isContainerName(_ token: String) -> Bool {
        let prefix = "nucleic-"
        guard token.hasPrefix(prefix) else { return false }
        let suffix = token.dropFirst(prefix.count)
        return suffix.count == 8 && suffix.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    private func shellQuote(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private struct CommandResult { let status: Int32; let stdout: String; let stderr: String }

    /// Run a `container` subcommand to completion, capturing stdout/stderr. Throws
    /// `ContainerError` on spawn failure or non-zero exit.
    @discardableResult
    private func run(_ args: [String]) async throws -> CommandResult {
        let spec = ProcessSpec(
            executable: executable, args: args, cwd: NSTemporaryDirectory(),
            env: [:], stdinMode: .closed)
        let handle: any ProcessHandle
        do {
            handle = try await processHost.launch(spec)
        } catch {
            throw ContainerError.notInstalled
        }
        async let outData = collect(handle.stdoutLines)
        async let errData = collect(handle.stderrLines)
        let status = await handle.wait()
        let stdout = await outData
        let stderr = await errData
        guard status == 0 else {
            throw ContainerError.commandFailed(
                command: args.joined(separator: " "), status: status, stderr: stderr)
        }
        return CommandResult(status: status, stdout: stdout, stderr: stderr)
    }

    private func collect(_ stream: AsyncThrowingStream<Data, Error>) async -> String {
        var lines: [String] = []
        do {
            for try await line in stream { lines.append(String(decoding: line, as: UTF8.self)) }
        } catch {
            // Partial output is fine for our diagnostics.
        }
        return lines.joined(separator: "\n")
    }
}
