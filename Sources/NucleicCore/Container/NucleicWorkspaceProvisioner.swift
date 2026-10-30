// Nucleic's product provisioning for Linux container workspaces (C1 D1,
// hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md §2.2, §5.4): everything the container engine used
// to read from the product directly. The engine (the SDK's `ContainerizationWorkspaceEngine` since the
// C1 W5 move, hydrangea/Sources/HydrangeaWorkspacesDarwin) takes these through
// `ContainerEngine.Configuration` and the SDK ports, and carries none of them.
//
// - `NucleicWorkspaceProvisioner`: the fresh-clone seed (git safe.directory, hydrashell policy, the
//   agent lockdown, the passwd entry, the git/gh interceptor shims, the command interceptor, the
//   Codex edit gate), its recipe stamp, and the on-demand cloudflared install.
// - `NucleicRegistryCredentials`: the private-registry credential precedence.
// - `NucleicExecConventions`: the session id and spawn-attempt key the backends put in a child's
//   env, turned into `WorkspaceExec.attribution` and `onPhaseReport` at the app's `SandboxEngine`
//   boundary.
// - Nucleic's guest contract, engine configuration (with its kernel-pull hints) and the deployed
//   vminit pin.
// - The app's readout names over the engine (C1 D2): `ContainerResourceSample` as an alias of the
//   SDK reading, and `ContainerKillDiagnosis`, the app's shape of the engine's exit diagnosis.
import Foundation
import HydrangeaCore
#if canImport(os)
import os
#endif
#if canImport(Containerization)
import HydrangeaWorkspacesDarwin
#endif

/// The container-health log the manager writes to (same subsystem and category), declared here
/// because this file also compiles on Linux, where ContainerManager+Product.swift does not.
private let provisionerLog = Logger(subsystem: "com.nucleic", category: "container.health")

/// Nucleic's provisioner: what a fresh (or stale) clone is seeded with, and the ready steps run on
/// every start.
public struct NucleicWorkspaceProvisioner: WorkspaceProvisioner {
    public init() {}

    /// The **seed-recipe version** the app currently installs into a fresh container. Bump this
    /// whenever the seed instrumentation changes in a way an already-cloned container must pick up: the
    /// `git`/`gh` interceptor shim sources (``gitInterceptorSource`` / ``ghInterceptorSource``) or the
    /// command interceptor (``CommandInterceptor/installScript()``). A relaunch then re-seeds reused
    /// clones so they get the new shims instead of keeping the old ones. (The image toolchain itself is
    /// versioned separately by the image tag — see `ProjectSandbox.defaultImage`.)
    ///
    /// `2` adds hydrashell's trusted policy file (docs/HYDRASHELL.md §4.3).
    /// `3` adds the Codex edit gate — its `PreToolUse` hook program plus the root-owned managed
    /// config that declares it (``CodexToolGate``, docs/LOCKING.md §4.6).
    /// `4` makes the `gh` shim ask the host before it publishes (``GitHubPublishGate``) — a reused
    /// clone keeping the old shim would keep posting to GitHub ungated, which is the whole point.
    /// `5` does the same for the `git` shim's `commit`/`push` (``GitPublishGate``); a reused clone
    /// keeping the old run-then-report shim would keep committing under the user's name unasked.
    /// `6` locks down agent containers (``CommandInterceptor/agentLockdownScript()``): a reused clone
    /// keeping its sudoers grant and real shells would keep both holes open.
    /// `7` adds the agent hook passthrough's relay and its managed hooks (``AgentHookPassthrough``)
    /// for Claude and Codex.
    public static let seedRecipe = 7

    /// The recipe *as recorded*, which is the version plus any seeded content that follows a live
    /// setting rather than the app build. Today that is the ``ContainerServiceSettings/legacyShell``
    /// rollback lever, which the hydrashell policy file carries: since the lever no longer travels as an
    /// (agent-writable) env var, flipping it has to invalidate a reused clone's seed so the next
    /// start rewrites the file. Without this, the emergency lever would only reach containers
    /// created after the flip.
    public static var seedRecipeStamp: String {
        "\(seedRecipe)" + (ContainerServiceSettings.legacyShell ? "+legacyShell" : "")
    }

    public func seed(for spec: ContainerSpec) -> WorkspaceSeed {
        WorkspaceSeed(recipe: Self.seedRecipeStamp, script: Self.seedScript(for: spec))
    }

    /// One-time per-container setup, run as root by the engine (`sh -c`). Marks the bind-mounted
    /// repos as a git "safe directory" (the agent runs as the host uid against root-owned mounts,
    /// which trips git's dubious-ownership guard), gives the agent's uid a passwd entry, and — for
    /// Nucleic Control containers — installs the `git`/`gh` interceptor shims and the command
    /// interceptor ahead of the real binaries on PATH. Best-effort.
    static func seedScript(for spec: ContainerSpec) -> String {
        var script = "git config --system --add safe.directory '*' 2>/dev/null || true"
        // hydrashell's trusted operator policy (docs/HYDRASHELL.md §4.3), written from the one place in the
        // container's life that runs as root. Unconditional: every image Nucleic starts may end up
        // running hydrashell (hydrangeaOS bakes it; older images get it seeded), and the file is inert where it
        // doesn't. hydrangeaOS also bakes a copy, so a container started outside this seed path is still
        // covered; this write refreshes it with the current lever state.
        script += "; " + CommandInterceptor.hydrashellPolicyInstallScript() + " || true"
        if spec.runAsUID != nil {
            // The agent lives in this container (it runs non-root here, unlike in the scratch
            // containers it creates): no sudo, no unobserved real shell (docs/CONTAINER_ISOLATION.md
            // §Agent privilege). The exec side drops its capabilities (`ContainerEngine.exec`).
            script += "; { " + CommandInterceptor.agentLockdownScript() + "; } || true"
        }
        if let uid = spec.runAsUID {
            // hydrangeaOS images bake the `agent` user (uid `ContainerSpec.hydrangeaosAgentUID` — the default
            // single-user-Mac host uid), so on the default path getent hits and nothing is
            // appended. A different host uid (second macOS user) or a legacy/custom image still
            // gets an entry, with hydrashell as the login shell where the image has it (HYDRASHELL.md §7.2)
            // and bash elsewhere.
            let gid = spec.runAsGID ?? 0
            script += "; getent passwd \(uid) >/dev/null 2>&1"
                + " || { s=/bin/bash; [ -x \(CommandInterceptor.hydrashellPath) ] && s=\(CommandInterceptor.hydrashellPath);"
                + " echo \"nucleic:x:\(uid):\(gid):Nucleic Agent:/tmp:$s\" >> /etc/passwd 2>/dev/null; } || true"
        }
        if spec.extensions[InstallGitInterceptor.self] {
            script += "; mkdir -p /usr/local/bin"
            script += installShimSnippet(gitInterceptorSource, at: "/usr/local/bin/git")
            script += installShimSnippet(ghInterceptorSource, at: "/usr/local/bin/gh")
            script += "; " + CommandInterceptor.installScript()
            // The Codex edit gate (docs/LOCKING.md §4.6): a root-owned managed config declaring a
            // `PreToolUse` hook, so EVERY codex in this box — the app-server backend, `codex exec`,
            // a nested `codex` the agent runs itself — acquires its file locks before an
            // `apply_patch` lands, the way Claude's tool bridge does. Installed alongside the
            // interceptor shims and scoped identically (Nucleic Control containers, which is
            // locking's scope), and root-owned for the same reason hydrashell's policy is: a gate the
            // gated party can rewrite is not a gate.
            script += "; " + CodexToolGate.installScript() + " || true"
            // The agent hook passthrough's relay and Claude's managed hooks for it. Installed
            // unconditionally and inert until a run's hook env names the relay's URL, so turning
            // the setting on or off never needs a reseed.
            script += "; " + AgentHookPassthrough.installScript() + " || true"
        }
        return script
    }

    /// A `&& …` shell fragment that decodes a base64'd shim source to `path` and makes it
    /// executable. Centralized so the `git` and `gh` shims install identically.
    private static func installShimSnippet(_ source: String, at path: String) -> String {
        let b64 = Data(source.utf8).base64EncodedString()
        return " && printf %s \(shellQuote(b64)) | base64 -d > \(path)"
            + " && chmod 0755 \(path)"
    }

    private static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The ready step that puts `cloudflared` in the container.
    static let cloudflaredStep = "cloudflared"

    /// Put `cloudflared` in the container for a project with "SSH over cloudflared" on, before the
    /// turn's first command runs — the ssh configs written into the session's home name it by
    /// absolute path, so it has to exist by the time git or the agent opens a connection.
    ///
    /// Runs on the start path (the manager's ready steps), rather than in the image or the
    /// fresh-clone seed: the shared control container is long-lived and its rootfs was cloned long
    /// before anyone ticked the checkbox, so a seed-time install would never reach it. The script is
    /// idempotent (it exits early when the binary is already there) and the manager memoizes the
    /// settled step per container, so the steady-state cost is nothing. Best-effort: a failed
    /// download is logged and the turn proceeds — ssh then fails with cloudflared's own "no such
    /// file" against the ProxyCommand, which is a far more legible failure than refusing to start
    /// the container. `spec` arrives under its physical name.
    public func onReady(_ spec: ContainerSpec, done: Set<String>, run: WorkspaceCapturingRun) async
        -> Set<String>
    {
        guard spec.extensions[InstallCloudflared.self], !done.contains(Self.cloudflaredStep) else {
            return []
        }
        let result = await run(
            ["sh", "-c", CloudflaredSSH.installScript()],
            [
                "PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
                "HOME": "/root",
            ],
            WorkspaceUser(uid: 0, gid: 0))
        guard let result, result.exitCode == 0 else {
            provisionerLog.error(
                "cloudflared install failed in \(spec.name, privacy: .public): \(result?.output ?? "container not running", privacy: .public)"
            )
            return []
        }
        return [Self.cloudflaredStep]
    }
}

extension NucleicWorkspaceProvisioner {
    // MARK: - In-guest interceptor shim sources

    /// Source of the `git` interceptor shim installed at `/usr/local/bin/git` (which precedes
    /// `/usr/bin` on the container's default PATH) in Nucleic Control containers. Two layers, in
    /// order — the same shape as ``ghInterceptorSource``:
    ///
    /// 1. **Gate (blocking).** For `commit` and `push` — ``GitPublishGate/gatedSubcommands``, the
    ///    two ops that put something under the user's name where colleagues read it — it asks the
    ///    host first, over `NUCLEIC_GIT_GATE_URL` (`POST /git-gate`), and does not spawn real git
    ///    until the answer comes back. Deny — or a timeout, transport error, or unreadable reply —
    ///    prints the reason and exits non-zero **without running git**: this layer fails closed. It
    ///    also resolves what the write would contain (the commit message from `-m`, a `-F` file, or
    ///    stdin; the staged-file stat; the outgoing commit list for a push) so the card shows the
    ///    user what they are approving. A message read from stdin is handed to real git explicitly,
    ///    since stdin is consumed to get it.
    /// 2. **Report (best-effort).** Then, exactly as before, it runs real git transparently (stdio
    ///    inherited, exit status preserved) and reports mutating ops to `NUCLEIC_GIT_HOOK_URL`
    ///    (`POST /git-event`) for the conflict coordinator and activity feed — never blocking.
    ///
    /// With no gate env set the shim behaves exactly as it did before the gate existed.
    /// Implemented in Node (always present in the image) so JSON encoding and the HTTP POST are
    /// robust.
    static let gitInterceptorSource = #"""
        #!/usr/bin/env node
        'use strict';
        // Nucleic git interceptor. See ContainerEngine.gitInterceptorSource.
        const { spawnSync } = require('child_process');
        const fs = require('fs');
        const http = require('http');

        const REAL_GIT = process.env.NUCLEIC_REAL_GIT || '/usr/bin/git';
        const args = process.argv.slice(2);
        const MESSAGE_CAP = 8192;
        const CONTEXT_CAP = 4096;

        function firstSubcommand(a) {
          for (let i = 0; i < a.length; i++) {
            const t = a[i];
            if (t === '-C' || t === '-c') { i++; continue; }
            if (t.charAt(0) === '-') continue;
            return t;
          }
          return null;
        }
        const sub = firstSubcommand(args);

        // The directory git itself would act in, so the context we gather describes the repo the
        // write lands in rather than wherever the shim was invoked from.
        function repoDir() {
          for (let i = 0; i < args.length; i++) {
            if (args[i] === '-C' && i + 1 < args.length) return args[i + 1];
            if (args[i] === '-c') { i++; continue; }
          }
          return process.cwd();
        }

        function parseTarget(url) {
          if (!url) return null;
          try { return new URL(url); } catch (e) { return null; }
        }

        function clip(s, cap) {
          if (typeof s !== 'string') return '';
          return s.length > cap ? s.slice(0, cap) + '\n… (truncated)' : s;
        }

        // A short-option bundle (`-am`, `-F-`) rather than a long flag or an operand.
        function isShortBundle(a) {
          return a.length > 1 && a.charAt(0) === '-' && a.charAt(1) !== '-';
        }

        // Values of `long` (as `--flag value` or `--flag=value`) and of the value-taking short
        // option `short` — including inside a bundle, which is how agents actually write it:
        // `git commit -am "msg"` is `-a -m "msg"`, and `-mfix` carries its value attached.
        // Stops at `--`, past which everything is an operand.
        function flagValues(long, short) {
          const out = [];
          for (let i = 0; i < args.length; i++) {
            const a = args[i];
            if (a === '--') break;
            let matched = false;
            for (const n of long) {
              if (a === n) { if (i + 1 < args.length) out.push(args[i + 1]); matched = true; }
              else if (a.startsWith(n + '=')) { out.push(a.slice(n.length + 1)); matched = true; }
            }
            if (matched || !short || !isShortBundle(a)) continue;
            const at = a.indexOf(short, 1);
            if (at < 0) continue;
            const attached = a.slice(at + 1);
            if (attached.length) out.push(attached);
            else if (i + 1 < args.length) out.push(args[i + 1]);
          }
          return out;
        }

        // Whether `long` or the boolean short option `short` is set, bundles included (`-a` in `-am`).
        function hasFlag(long, short) {
          for (const a of args) {
            if (a === '--') break;
            for (const n of long) { if (a === n || a.startsWith(n + '=')) return true; }
            if (short && isShortBundle(a) && a.indexOf(short, 1) >= 0) return true;
          }
          return false;
        }

        // Run real git read-only to describe what is about to be written. Never through this shim
        // (REAL_GIT directly), so a context query can't recurse into the gate.
        function readGit(argv) {
          try {
            const r = spawnSync(REAL_GIT, ['-C', repoDir()].concat(argv), { encoding: 'utf8' });
            if (r.status !== 0) return null;
            const out = (r.stdout || '').trim();
            return out.length ? out : null;
          } catch (e) { return null; }
        }

        // The literal commit message this command would write. `stdinBuf` is non-null only when
        // the message came from stdin, which then has to be handed to real git explicitly (we
        // consumed it).
        function resolveCommit() {
          let stdinBuf = null;
          const parts = flagValues(['--message'], 'm');
          for (const path of flagValues(['--file'], 'F')) {
            if (!path) continue;
            if (path === '-') {
              if (stdinBuf === null) {
                try { stdinBuf = fs.readFileSync(0); } catch (e) { stdinBuf = Buffer.alloc(0); }
              }
              parts.push(stdinBuf.toString('utf8'));
            } else {
              try { parts.push(fs.readFileSync(path, 'utf8')); } catch (e) { /* git will complain */ }
            }
          }
          let message = parts.length ? parts.join('\n\n') : null;
          // `git commit --amend` with no new message reuses the old one — which is what would land
          // in history, so it is what the user must see.
          if (!message && hasFlag(['--amend'], null)) message = readGit(['log', '-1', '--pretty=%B']);
          // `-a`/`--all` also commits unstaged tracked edits, so the staged-only stat would
          // understate it.
          const stat = hasFlag(['--all'], 'a')
            ? readGit(['diff', '--stat', 'HEAD'])
            : readGit(['diff', '--cached', '--stat']);
          return {
            message: message === null ? null : clip(message, MESSAGE_CAP),
            context: stat === null ? null : clip(stat, CONTEXT_CAP),
            stdinBuf: stdinBuf,
          };
        }

        // The commits this push would send. `@{u}..HEAD` is the honest answer when the branch
        // tracks something; without an upstream we say so rather than quietly showing history the
        // remote may already have.
        function resolvePush() {
          let out = readGit(['log', '--oneline', '--no-decorate', '-50', '@{u}..HEAD']);
          if (out === null) {
            const recent = readGit(['log', '--oneline', '--no-decorate', '-10', 'HEAD']);
            out = recent === null ? null
              : 'No upstream to compare against — the branch tip, most recent first:\n' + recent;
          }
          return { message: null, context: out === null ? null : clip(out, CONTEXT_CAP), stdinBuf: null };
        }

        // Run real git, then report (best-effort) and exit with its status.
        function runAndReport(stdinBuf) {
          const options = stdinBuf === null
            ? { stdio: 'inherit' }
            : { stdio: ['pipe', 'inherit', 'inherit'], input: stdinBuf };
          const result = spawnSync(REAL_GIT, args, options);
          const code = (result.status != null) ? result.status : (result.error ? 127 : (result.signal ? 1 : 0));

          let done = false;
          function finish() { if (done) return; done = true; process.exit(code); }

          // Report only mutating / state-changing ops; reads are skipped to avoid spamming the
          // host. The host re-classifies the argv authoritatively.
          const REPORTABLE = new Set([
            'merge','commit','rebase','cherry-pick','revert','reset','push','pull','fetch','clone',
            'switch','checkout','branch','tag','stash','init','am','restore','mv','rm','apply','format-patch',
          ]);

          const token = process.env.NUCLEIC_GIT_HOOK_TOKEN;
          const target = parseTarget(process.env.NUCLEIC_GIT_HOOK_URL);
          if (!token || !target || !sub || !REPORTABLE.has(sub)) {
            finish();
            return;
          }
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

        // Refuse the command without running it. The message goes to stderr, which is where the
        // agent reads git's own failures.
        function blocked(reason) {
          process.stderr.write(reason.replace(/\s*$/, '') + '\n');
          process.exit(1);
        }

        // The subcommands that write something under the user's name (GitPublishGate.gatedSubcommands).
        // A coarse pre-filter only: the host allows a `--dry-run` silently.
        const GATED = new Set(['commit','push']);
        const gateToken = process.env.NUCLEIC_GIT_HOOK_TOKEN;
        const gateTarget = parseTarget(process.env.NUCLEIC_GIT_GATE_URL);

        if (!sub || !GATED.has(sub) || !gateToken || !gateTarget) {
          runAndReport(null);
        } else {
          const resolved = sub === 'commit' ? resolveCommit() : resolvePush();
          const payload = JSON.stringify({
            argv: args, cwd: process.cwd(),
            message: resolved.message, context: resolved.context,
            sessionId: process.env.NUCLEIC_SESSION_ID || null,
          });
          const req = http.request({
            hostname: gateTarget.hostname,
            port: gateTarget.port,
            path: gateTarget.pathname || '/git-gate',
            method: 'POST',
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer ' + gateToken,
              'Content-Length': Buffer.byteLength(payload),
            },
            // A person has to read the approval card; give them time. On expiry we deny.
            timeout: 900000,
          }, function (res) {
            let raw = '';
            res.setEncoding('utf8');
            res.on('data', function (chunk) { raw += chunk; });
            res.on('end', function () {
              let decision = null;
              try { decision = JSON.parse(raw); } catch (e) { decision = null; }
              if (res.statusCode === 200 && decision && decision.decision === 'allow') {
                runAndReport(resolved.stdinBuf);
              } else if (res.statusCode === 200 && decision && decision.decision === 'deny') {
                blocked(decision.reason || 'Blocked by Nucleic: the user did not approve this write.');
              } else {
                blocked(
                  'Blocked by Nucleic: the commit/push gate did not approve this command '
                  + '(HTTP ' + res.statusCode + '), so it was not run. Tell the user what you '
                  + 'wanted to commit or push instead of retrying.');
              }
            });
            res.on('error', function () {
              blocked('Blocked by Nucleic: the commit/push gate reply was lost, so the command was not run.');
            });
          });
          req.on('error', function () {
            blocked('Blocked by Nucleic: the commit/push gate is unreachable, so the command was not run.');
          });
          req.on('timeout', function () {
            req.destroy();
            blocked('Blocked by Nucleic: the commit/push gate timed out waiting for the user, so the command was not run.');
          });
          req.end(payload);
        }
        """#

    /// Source of the `gh` interceptor shim installed at `/usr/local/bin/gh` (ahead of `/usr/bin/gh`
    /// on PATH) in Nucleic Control containers. Two layers, in order:
    ///
    /// 1. **Gate (blocking).** For the nouns that can publish something other people read
    ///    (`pr`, `issue`, `release`, `gist`, `api` — ``GitHubPublishGate/gatedNouns``) it asks the
    ///    host first, over `NUCLEIC_GH_GATE_URL` (`POST /gh-gate`), and does not spawn real gh until
    ///    the answer comes back. The host classifies authoritatively and allows reads silently; a
    ///    real publish surfaces an approval card, so the reply can take as long as the user does.
    ///    Deny — or a timeout, transport error, or unreadable reply — prints the reason and exits
    ///    non-zero **without running gh**: this layer fails closed, because its whole job is to keep
    ///    a half-formed comment away from the user's colleagues. It also resolves the text that
    ///    would be published (`--body`, a `--body-file`, stdin) so the card can show it; a body read
    ///    from stdin is handed to real gh explicitly, since stdin is consumed to get it.
    /// 2. **Report (best-effort).** Then, exactly as before, it runs real gh transparently (stdio
    ///    inherited, exit status preserved) and reports the invocation to `NUCLEIC_GH_HOOK_URL`
    ///    (`POST /gh-event`) for the activity feed — never blocking or altering the call.
    ///
    /// With no gate env set the shim behaves exactly as it did before the gate existed. If real
    /// `gh` is missing it exits 127 rather than masking the failure with the shim's own 0.
    static let ghInterceptorSource = #"""
        #!/usr/bin/env node
        'use strict';
        // Nucleic gh interceptor. See ContainerEngine.ghInterceptorSource.
        const { spawnSync } = require('child_process');
        const fs = require('fs');
        const http = require('http');

        const REAL_GH = process.env.NUCLEIC_REAL_GH || '/usr/bin/gh';
        const args = process.argv.slice(2);
        const BODY_CAP = 8192;

        // The first non-flag token is gh's noun (`pr`, `issue`, …); gh has no value-taking global
        // flags before it. The host decides verb-level mutating-vs-read.
        function firstNoun(a) {
          for (let i = 0; i < a.length; i++) {
            if (a[i].charAt(0) === '-') continue;
            return a[i];
          }
          return null;
        }
        const noun = firstNoun(args);

        function parseTarget(url) {
          if (!url) return null;
          try { return new URL(url); } catch (e) { return null; }
        }

        // Values of the given flags, handling both `--flag value` and `--flag=value`.
        function flagValues(names) {
          const out = [];
          for (let i = 0; i < args.length; i++) {
            const a = args[i];
            for (const n of names) {
              if (a === n) { if (i + 1 < args.length) out.push(args[i + 1]); }
              else if (a.startsWith(n + '=')) { out.push(a.slice(n.length + 1)); }
            }
          }
          return out;
        }

        function clip(s) {
          if (typeof s !== 'string') return '';
          return s.length > BODY_CAP ? s.slice(0, BODY_CAP) + '\n… (truncated)' : s;
        }

        // The text this command would publish, so the approval card shows what would actually
        // appear on GitHub rather than a file name. `stdinBuf` is non-null only when a body came
        // from stdin, which then has to be handed to real gh explicitly (we consumed it).
        function resolveBodies() {
          const bodies = [];
          let stdinBuf = null;
          const inline = flagValues(['--body', '-b', '--notes', '--title', '-t']);
          for (const v of inline) { if (v) bodies.push(clip(v)); }
          // `-F` is `--body-file` everywhere except `gh api`, where it means `--field`.
          const fileFlags = noun === 'api' ? ['--body-file', '--input'] : ['--body-file', '-F', '--notes-file'];
          for (const path of flagValues(fileFlags)) {
            if (!path) continue;
            if (path === '-') {
              if (stdinBuf === null) {
                try { stdinBuf = fs.readFileSync(0); } catch (e) { stdinBuf = Buffer.alloc(0); }
              }
              bodies.push(clip(stdinBuf.toString('utf8')));
            } else {
              try { bodies.push(clip(fs.readFileSync(path, 'utf8'))); } catch (e) { /* gh will complain */ }
            }
          }
          // `gh api -f body=…` / `--raw-field body=…` — the raw-HTTP way to post a comment.
          for (const field of flagValues(['-f', '--field', '--raw-field'])) {
            const eq = field ? field.indexOf('=') : -1;
            if (eq > 0 && ['body', 'title'].indexOf(field.slice(0, eq)) >= 0) {
              bodies.push(clip(field.slice(eq + 1)));
            }
          }
          return { bodies: bodies, stdinBuf: stdinBuf };
        }

        // Run real gh, then report (best-effort) and exit with its status.
        function runAndReport(stdinBuf) {
          const options = stdinBuf === null
            ? { stdio: 'inherit' }
            : { stdio: ['pipe', 'inherit', 'inherit'], input: stdinBuf };
          const result = spawnSync(REAL_GH, args, options);
          // A spawn error (e.g. real gh absent) must not be reported as success.
          const code = (result.status != null) ? result.status : (result.error ? 127 : (result.signal ? 1 : 0));

          let done = false;
          function finish() { if (done) return; done = true; process.exit(code); }

          // Report only the nouns that can carry an agentic action; the host (GhCommandSummary)
          // drops the read verbs (list/view/status) within them.
          const REPORTABLE = new Set([
            'pr','issue','release','repo','gist','workflow','run','secret','variable','label',
            'cache','ssh-key','gpg-key','api',
          ]);

          const token = process.env.NUCLEIC_GH_HOOK_TOKEN;
          const target = parseTarget(process.env.NUCLEIC_GH_HOOK_URL);
          if (!token || !target || !noun || !REPORTABLE.has(noun)) {
            finish();
            return;
          }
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

        // Refuse the command without running it. The message goes to stderr, which is where the
        // agent reads gh's own failures.
        function blocked(reason) {
          process.stderr.write(reason.replace(/\s*$/, '') + '\n');
          process.exit(1);
        }

        // Nouns that can put something on GitHub other people read (GitHubPublishGate.gatedNouns).
        // A coarse pre-filter only: the host allows `gh pr view` and friends silently.
        const GATED = new Set(['pr','issue','release','gist','api']);
        const gateToken = process.env.NUCLEIC_GH_HOOK_TOKEN;
        const gateTarget = parseTarget(process.env.NUCLEIC_GH_GATE_URL);

        if (!noun || !GATED.has(noun) || !gateToken || !gateTarget) {
          runAndReport(null);
        } else {
          const resolved = resolveBodies();
          const payload = JSON.stringify({
            argv: args, cwd: process.cwd(), bodies: resolved.bodies,
            sessionId: process.env.NUCLEIC_SESSION_ID || null,
          });
          const req = http.request({
            hostname: gateTarget.hostname,
            port: gateTarget.port,
            path: gateTarget.pathname || '/gh-gate',
            method: 'POST',
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer ' + gateToken,
              'Content-Length': Buffer.byteLength(payload),
            },
            // A person has to read the approval card; give them time. On expiry we deny.
            timeout: 900000,
          }, function (res) {
            let raw = '';
            res.setEncoding('utf8');
            res.on('data', function (chunk) { raw += chunk; });
            res.on('end', function () {
              let decision = null;
              try { decision = JSON.parse(raw); } catch (e) { decision = null; }
              if (res.statusCode === 200 && decision && decision.decision === 'allow') {
                runAndReport(resolved.stdinBuf);
              } else if (res.statusCode === 200 && decision && decision.decision === 'deny') {
                blocked(decision.reason || 'Blocked by Nucleic: the user did not approve this publish.');
              } else {
                blocked(
                  'Blocked by Nucleic: the GitHub publish gate did not approve this command '
                  + '(HTTP ' + res.statusCode + '), so it was not run. Tell the user what you '
                  + 'wanted to post instead of retrying.');
              }
            });
            res.on('error', function () {
              blocked('Blocked by Nucleic: the GitHub publish gate reply was lost, so the command was not run.');
            });
          });
          req.on('error', function () {
            blocked('Blocked by Nucleic: the GitHub publish gate is unreachable, so the command was not run.');
          });
          req.on('timeout', function () {
            req.destroy();
            blocked('Blocked by Nucleic: the GitHub publish gate timed out waiting for the user, so the command was not run.');
          });
          req.end(payload);
        }
        """#
}

extension WorkspaceGuestContract {
    /// Nucleic's guest ABI, byte for byte what its published images bake in: the control socket at
    /// `/run/nucleic/control.sock` bridged to loopback 9099, the optional token-proxy socket at
    /// `/run/nucleic/proxy.sock` bridged to 9098 (announced to the bridge through
    /// `NUCLEIC_PROXY_BRIDGE_*`), the bridge program at `/opt/nucleic/control-bridge.js`, and the VM
    /// guest agent on vsock 2035 (`MacVMAgentClient.port`).
    ///
    /// The only source of those bytes since D5 retired `ContainerSpec`'s four guest-path statics; the
    /// two sockets are also named below for readers that need one of them (bridge URLs, the wslc
    /// forwarder).
    public static let nucleic = WorkspaceGuestContract(
        relayedSockets: [nucleicControl, nucleicProxy],
        controlBridgeGuestPath: "/opt/nucleic/control-bridge.js",
        vmAgentPort: 2035)

    /// Nucleic's control socket: `/run/nucleic/control.sock`, bridged to loopback 9099. The port
    /// must match the default in `containers/nucleic-sandbox/control-bridge.js`; the agent's MCP
    /// client and the git/gh/command interceptor shims target `http://127.0.0.1:9099` (loopback
    /// inside the VM netns, invisible to the host).
    public static let nucleicControl = RelayedSocket(
        name: controlSocketName, guestPath: "/run/nucleic/control.sock", bridgePort: 9099)

    /// Nucleic's token-proxy socket: `/run/nucleic/proxy.sock`, bridged to loopback 9098 (distinct
    /// from the control port), announced to the bridge through `NUCLEIC_PROXY_BRIDGE_*`. The port
    /// must match the `NUCLEIC_PROXY_BRIDGE_PORT` default in `control-bridge.js`;
    /// `ANTHROPIC_BASE_URL` points `claude` at `http://127.0.0.1:9098`.
    public static let nucleicProxy = RelayedSocket(
        name: proxySocketName, guestPath: "/run/nucleic/proxy.sock", bridgePort: 9098,
        bridgeEnv: [
            "NUCLEIC_PROXY_BRIDGE_PORT": "9098",
            "NUCLEIC_PROXY_BRIDGE_SOCKET": "/run/nucleic/proxy.sock",
        ])
}

/// The app's exec conventions, mapped onto `WorkspaceExec` where they meet the engine (the app's
/// `SandboxEngine.exec` signature). Backends put the session id in every session exec's env (the
/// hook env), and the Claude backend adds a spawn-attempt key for its phase watchdog; both become
/// typed fields here, so the engine never sniffs an env var.
enum NucleicExecConventions {
    /// The env key a session exec carries its session id under.
    static let sessionIDKey = "NUCLEIC_SESSION_ID"

    /// The `WorkspaceExec` for an app-shaped exec. The spawn-attempt key is stripped from the child
    /// env (it never reaches the guest) and becomes the phase observer; the session id becomes the
    /// attribution that binds the exec to its kernel-gate subject. A maintenance exec carries no
    /// session id and so stays unbound. A nil `uid` and `gid` leave the engine's default user (root).
    static func workspaceExec(
        workdir: String, env: [String: String], argv: [String], uid: Int?, gid: Int?,
        memoryLimitBytes: UInt64?
    ) -> WorkspaceExec {
        var childEnv = env
        let spawnAttemptID = childEnv.removeValue(forKey: ContainerSpawnPhaseHooks.environmentKey)
        let attribution = childEnv[sessionIDKey].flatMap { sid in
            sid.isEmpty
                ? nil
                : WorkspaceExecAttribution(
                    sessionID: SessionID(rawValue: sid), spawnAttemptID: spawnAttemptID)
        }
        let user = (uid == nil && gid == nil) ? nil : WorkspaceUser(uid: uid ?? 0, gid: gid ?? 0)
        return WorkspaceExec(
            argv: argv, env: childEnv, workdir: workdir, user: user,
            memoryLimitBytes: memoryLimitBytes, stdin: .pipe, attribution: attribution,
            onPhaseReport: ContainerSpawnPhaseHooks.shared.phaseObserver(attemptID: spawnAttemptID))
    }

    /// The inverse of ``workspaceExec(workdir:env:argv:uid:gid:memoryLimitBytes:)``, for an app
    /// `SandboxEngine` the manager drives through an adapter: the env the engine reads (the
    /// spawn-attempt key put back beside the session id) and the uid/gid (`nil` both when the exec
    /// names no user).
    static func sandboxArguments(for exec: WorkspaceExec)
        -> (env: [String: String], uid: Int?, gid: Int?)
    {
        var env = exec.env
        if let spawnAttemptID = exec.attribution?.spawnAttemptID {
            env[ContainerSpawnPhaseHooks.environmentKey] = spawnAttemptID
        }
        return (env, exec.user?.uid, exec.user?.gid)
    }
}

#if canImport(Containerization)
/// The private-registry credential precedence (C1 plan §2.2). Credentials are scoped to the
/// **registry that hosts the sandbox image** (the host of `ProjectSandbox.defaultImage`) — so
/// they're never attached to a *different* registry such as `docker.io`, which pulls public bases
/// anonymously and rejects unrelated credentials (401). This lets the `nucleic-sandbox` package stay
/// private without breaking public base-image pulls.
///
/// Token precedence (for that host): the `NUCLEIC_REGISTRY_TOKEN` env, else — when the private
/// host is `ghcr.io` — the app's GitHub token (`GitHubCredentialStore`, needs `read:packages`).
/// Username: `NUCLEIC_REGISTRY_USER` env, else the configured `registryUsername`, else the
/// reference's owner segment (GHCR ignores the username when the token is valid).
struct NucleicRegistryCredentials: WorkspaceRegistryCredentials {
    func credential(for reference: String) -> WorkspaceRegistryCredential? {
        let env = ProcessInfo.processInfo.environment
        let segments = reference.split(separator: "/").map(String.init)
        let host = segments.first ?? ""

        // Only authenticate against the registry our private sandbox image lives on.
        let privateHost = ProjectSandbox.defaultImage.split(separator: "/").first.map(String.init) ?? "ghcr.io"
        guard host == privateHost else { return nil }

        let token: String?
        if let t = env["NUCLEIC_REGISTRY_TOKEN"], !t.isEmpty {
            token = t
        } else if privateHost == "ghcr.io", let t = GitHubCredentialStore.loadToken(), !t.isEmpty {
            token = t
        } else {
            token = nil
        }
        guard let token else { return nil }

        let owner = segments.count >= 2 ? segments[1] : nil
        let username = env["NUCLEIC_REGISTRY_USER"].flatMap { $0.isEmpty ? nil : $0 }
            ?? ContainerServiceSettings.registryUsername
            ?? owner
            ?? "x-access-token"
        return WorkspaceRegistryCredential(username: username, token: token)
    }
}

extension ContainerEngine.Configuration {
    /// Nucleic's engine configuration over `storageRoot` (`locations.containers`). Every value equals
    /// what the engine read directly before D1: the pins (`ProjectSandbox.defaultImage`,
    /// `ProjectSandbox.kernelImage`, ``ContainerEngine/vminitReference``), the `NUCLEIC_KERNEL_PATH`
    /// and `NUCLEIC_KERNEL_NO_REUSE` developer overrides, the registry credentials, the kernel
    /// artifact's credential precedence (``NucleicArtifactCredentials``, before the W5 move inside the
    /// engine's artifact fetch) and the App Nap reason; and, from `host` (C1 D5), the channel-scoped
    /// naming, the guest ABI, the seed, the
    /// settings-backed policy (read live) and the shared gate coordinator.
    public static func nucleic(
        storageRoot: URL, host: NucleicWorkspaceHost = NucleicWorkspaceHost()
    ) -> ContainerEngine.Configuration {
        let env = ProcessInfo.processInfo.environment
        return ContainerEngine.Configuration(
            artifacts: WorkspaceArtifacts(
                defaultImage: ProjectSandbox.defaultImage, kernel: ProjectSandbox.kernelImage,
                initfs: ContainerEngine.vminitReference, storageRoot: storageRoot,
                // Not read by the container engine; the VM engine's own root (`Nucleic/macvms`).
                vmStorageRoot: storageRoot.deletingLastPathComponent()
                    .appendingPathComponent("macvms", isDirectory: true),
                kernelOverride: env["NUCLEIC_KERNEL_PATH"].flatMap {
                    $0.isEmpty ? nil : URL(fileURLWithPath: $0)
                },
                reuseLocalKernel: env["NUCLEIC_KERNEL_NO_REUSE"] == nil),
            naming: host.naming, guestContract: host.guestContract,
            provisioner: host.nucleicProvisioner,
            registryCredentials: NucleicRegistryCredentials(),
            artifactCredentials: NucleicArtifactCredentials(),
            policy: host.policyProvider,
            gate: host.execGate,
            activityReason: "Nucleic sandbox container running",
            probeHostName: "nucleic",
            kernelPullHints: .nucleic,
            log: .nucleicContainerHealth)
    }
}

extension ContainerEngine.KernelPullHints {
    /// Nucleic's kernel-pull failure messages, byte for byte what the engine said before D2: the
    /// token lives under Settings → Git access, and `NUCLEIC_KERNEL_PATH` points at a local kernel.
    public static let nucleic = ContainerEngine.KernelPullHints(
        credentialRejected: { reference in
            "could not authenticate to \(reference) for the sandbox kernel — check the token's "
                + "`read:packages` scope, or set NUCLEIC_KERNEL_PATH to a local kernel."
        },
        privateWithoutCredential: { reference in
            "the sandbox kernel package \(reference) appears private and no GitHub token is "
                + "configured. Make the package public, add a token (Settings → Git access, "
                + "`read:packages`), or set NUCLEIC_KERNEL_PATH to a local kernel."
        })
}

/// The app's name for the engine's CPU/memory reading (C1 D2: one type, so the engine's readout
/// overloads collapsed). Linux and Windows alias the same SDK type in LinuxSupport.swift.
public typealias ContainerResourceSample = WorkspaceUsageSample

/// Post-mortem of an abnormal (137 / SIGKILL) agent exit, gathered by probing the container the
/// instant it happens, in the app's shape (the engine reports `WorkspaceExitDiagnosis`; this keeps
/// the app's field names and its full-reading `sample`). Distinguishes the three things that all
/// surface as "status 137" but want opposite responses: the whole container went down (→ every
/// session in it dies at once, not an OOM), a genuine kernel OOM kill (the persistent `oom_kill`
/// counter proves it even after memory reads low again), or a SIGKILL while the container is healthy
/// and memory is low (something else killed the process — not memory).
public struct ContainerKillDiagnosis: Sendable, Equatable {
    /// False when the engine no longer tracks the container — the app's own runtime stopped,
    /// restarted, or removed it (idle stop, recovery restart, teardown). Deliberate lifecycle, not
    /// a VM crash: a crashed VM stays registered (see ``probeUnanswered``).
    public let containerRunning: Bool
    /// True when the container is still registered but its status probe got no answer even after a
    /// retry — the VM itself crashed (e.g. a guest kernel panic) or is too wedged to respond.
    /// Distinguished from ``containerRunning`` `== false` so a transient probe failure is never
    /// misreported as "the app stopped the container" (or vice versa).
    public let probeUnanswered: Bool
    /// cgroup `oom_kill` counter (cumulative over the container's life). `> 0` is hard proof the
    /// kernel OOM-killed something here. `nil` when the counter is unavailable.
    public let oomKills: Int?
    /// Memory (and a zeroed CPU) at probe time, if the container answered. Memory can read low even
    /// for a real OOM, because the kill already freed it — hence `oomKills` is the OOM authority.
    public let sample: ContainerResourceSample?

    public init(
        containerRunning: Bool, probeUnanswered: Bool = false, oomKills: Int?,
        sample: ContainerResourceSample?
    ) {
        self.containerRunning = containerRunning
        self.probeUnanswered = probeUnanswered
        self.oomKills = oomKills
        self.sample = sample
    }
}

extension ContainerEngine {
    /// The app's engine: Nucleic's configuration over `storageRoot`, defaulting to
    /// `Application Support/Nucleic/containers`.
    public init(storageRoot: URL? = nil) {
        self.init(configuration: .nucleic(storageRoot: storageRoot ?? Self.defaultStorageRoot()))
    }

    private static func defaultStorageRoot() -> URL {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true))
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("Nucleic/containers", isDirectory: true)
    }

    /// The vminitd initial-filesystem OCI image — the guest init (PID 1, gRPC over vsock). Pulled
    /// at runtime and materialized to an ext4, rather than bundled or cross-compiled.
    ///
    /// This is Nucleic's **custom** build (not Apple's stock `ghcr.io/apple/containerization/vminit`),
    /// because we carry guest-side patches in `hydrangea/third_party/containerization/vminitd` — see
    /// `hydrangea/third_party/containerization/PATCHES.md`. It is built locally with `make vminit-image` (root
    /// Makefile) FROM the vendored source, so the guest vminitd and the host `Containerization`
    /// framework compile from the same pinned commit and speak the same vsock protocol. (Built locally
    /// rather than in CI because the host framework needs the macOS 26+ Virtualization SDK that
    /// GitHub-hosted runners lack.)
    ///
    /// This is the **currently-deployed** tag, handed to the engine as `WorkspaceArtifacts.initfs`.
    /// The workflow for a new guest patch: bump the Makefile's `NUCLEIC_VMINIT_REF` (the *next* tag to
    /// build), `make vminit-image` + `make vminit-image-push`, validate it in a real container, THEN
    /// bump this to match — so `NUCLEIC_VMINIT_REF` may be one revision ahead of this while a new
    /// image is being validated.
    ///
    /// `-nucleic4` = everything in `-nucleic3` (guest patches #1–#10, #12) plus patch #14 — the
    /// non-blocking, non-spinning guest I/O plane: `IOPair` gains real backpressure (non-blocking
    /// write fd + pending backlog + EPOLLOUT flush), `OSFile.splice` returns instead of busy-spinning
    /// when the destination is full, and `VsockProxy` non-blocks both connection fds before
    /// registration. Together these stop one slow peer from freezing the shared ProcessSupervisor
    /// poller thread — the root cause of the "control plane accepts but never answers / every
    /// session stalls at once" wedge. Deployed ahead of full runtime validation by explicit
    /// decision — if a container misbehaves on it, revert this constant to `…-nucleic3`;
    /// the reference-keyed initfs cache re-pulls on next launch either way.
    /// (`0.34.0` = the upstream vminit version this replaces; `-nucleicN` = our guest-patch revision.)
    ///
    /// `-nucleic5` (2026-07-29, PATCHES.md #15–#17): the fix for the wedge `-nucleic4`'s
    /// backpressure patch left reachable — the shared-offset splice conflation that spun the
    /// poller thread into the persistent "accepts connections but never answers" dead control
    /// plane (4 of the 5 stalls in the 36h before this deploy carried that exact probe verdict) —
    /// plus loss-free stdio teardown (no more truncated final output lines), epoll registration
    /// generations (recycled-fd stale events), and the TerminalIO shared-fd collision fix.
    public static let vminitReference = "ghcr.io/blakeslee-research/vminit:0.34.0-nucleic5"
}

/// The Apple-containerization engine IS the macOS `SandboxEngine` (docs/WINDOWS_PORT.md §3.1).
/// Every requirement but `exec` is an existing engine method with its signature lifted verbatim
/// into the protocol; `exec` is the app's env-convention form, mapped onto the engine's
/// `WorkspaceExec` form here so the engine itself never reads an env convention (C1 D1).
extension ContainerEngine: SandboxEngine {
    /// Run `argv` inside the named container as a fresh `exec` (the app's form). The session id and
    /// spawn-attempt key in `env` become the exec's attribution and phase observer
    /// (``NucleicExecConventions``); the rest is passed through unchanged.
    public func exec(
        name: String, workdir: String, env: [String: String], argv: [String],
        uid: Int? = nil, gid: Int? = nil, memoryLimitBytes: UInt64? = nil
    ) async throws -> any ProcessHandle {
        try await exec(
            name,
            NucleicExecConventions.workspaceExec(
                workdir: workdir, env: env, argv: argv, uid: uid, gid: gid,
                memoryLimitBytes: memoryLimitBytes))
    }

    /// The engine's kill post-mortem in the app's shape (its memory sample with a zeroed CPU
    /// reading, as the engine has always reported it).
    public func diagnoseKill(name: String) async -> ContainerKillDiagnosis {
        let diagnosis: WorkspaceExitDiagnosis = await diagnoseKill(name: name)
        return ContainerKillDiagnosis(
            containerRunning: diagnosis.running, probeUnanswered: diagnosis.probeUnanswered,
            oomKills: diagnosis.oomKills,
            sample: diagnosis.sample.map {
                ContainerResourceSample(
                    cpuPercent: 0, memoryUsedBytes: $0.memoryUsedBytes,
                    memoryTotalBytes: $0.memoryTotalBytes)
            })
    }
}
#endif
