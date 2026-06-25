import Foundation
import os

/// Command-interceptor tracing. Every observed command is logged (prefixed `CMDTRACE`) so the
/// agent's shell activity can be followed from `log stream --predicate 'subsystem == "com.nucleic"'`
/// (Console.app, category "commands") independently of the GUI feed. Session ids, command names,
/// argv, cwd, and exit codes are `.public` (a local project's own data); captured output is logged
/// only as a short, truncated preview.
let commandLog = Logger(subsystem: "com.nucleic", category: "commands")

/// The non-git half of the in-container interceptor (the git half lives in
/// ``ContainerEngine/gitInterceptorSource``). Two complementary capture layers, both reporting
/// to the host's `POST /command-event` route (bearer-token gated, best-effort):
///
///  1. **Output-capturing shims** — a single Node multi-call script (``multiCallShimSource``)
///     symlinked at `/usr/local/bin/<cmd>` ahead of the real binaries for a curated set of
///     read/search/inspect commands (``shimmedCommands``). Each runs the real command
///     transparently (streaming stdio, exit/signal preserved) and reports its argv, cwd, exit
///     code, wall-clock duration, AND a capped head of stdout/stderr. This is the high-fidelity
///     layer for the commands where output matters most (`grep`, `cat`, `find`, …). Inherited by
///     child processes, so a script's nested `grep` is captured too.
///  2. **Bash command tracer** — a `BASH_ENV`-sourced script (``traceScriptSource``) that installs
///     a `DEBUG`/`EXIT` trap recording EVERY command the agent runs in a Bash tool call
///     (command line, cwd, exit code, duration) and batch-posts them via ``batchPosterSource`` at
///     shell exit. This is the breadth layer: it catches builtins, control flow, and unshimmed
///     binaries (`npm`, `make`, `python`, …). It captures metadata only; commands already covered
///     richly by a shim are skipped (via `NUCLEIC_SHIMMED`) so the two layers don't double-count.
///
/// **Why the shimmed set excludes the node ecosystem:** in the `node:22` base image `node`, `npm`,
/// `npx`, etc. live in `/usr/local/bin` — the very dir the shims install into. Shimming them would
/// overwrite the real binaries, and the shim's `resolveReal` (which skips `/usr/local/bin`)
/// couldn't find them. So the shimmed set is restricted to commands whose real binaries live in
/// `/bin`/`/usr/bin`; build/run tools are covered by the tracer instead. The installer additionally
/// resolves each command's real path first and skips any that resolve into `/usr/local` or are
/// missing, so a shim can never clobber a real binary.
public enum CommandInterceptor {
    /// Install root for the interceptor's scripts inside the container.
    public static let libDir = "/usr/local/lib/nucleic"
    /// Path of the multi-call shim the per-command symlinks point at.
    public static let shimPath = "\(libDir)/cmd-shim.js"
    /// Path of the batch poster the bash tracer hands its buffer to.
    public static let posterPath = "\(libDir)/post-batch.js"
    /// Path of the `BASH_ENV` tracer script — injected as `BASH_ENV` into the agent's env.
    public static let traceScriptPath = "\(libDir)/trace.sh"

    /// The dedicated POST path the shims and tracer report to (the command analogue of
    /// `/git-event`). Bearer-token gated like the MCP route, but a plain JSON POST.
    public static let eventPath = "/command-event"

    /// Bytes of stdout / stderr the shim captures (each) — a glanceable head, not the full stream.
    public static let outputCap = 4096

    /// Commands symlinked to the output-capturing shim. Curated to read/search/inspect/text tools
    /// whose real binaries live outside `/usr/local/bin` (so a shim never shadows a node-ecosystem
    /// binary). Build/run/shell tools are intentionally absent — the tracer covers them. Keep in
    /// sync conceptually with ``CommandSummary`` (which can label far more, including the unshimmed).
    public static let shimmedCommands: [String] = [
        // reading
        "cat", "head", "tail", "tac", "nl", "od", "xxd", "hexdump", "strings",
        // searching
        "grep", "egrep", "fgrep", "find",
        // listing / paths
        "ls", "stat", "file", "du", "basename", "dirname", "realpath", "readlink",
        // text processing
        "sed", "awk", "wc", "sort", "uniq", "cut", "tr", "rev", "comm", "paste", "column",
        "fold", "diff", "cmp", "xargs", "tee",
    ]

    /// Env that points the in-container git/gh/command interceptor shims + bash tracer at the host
    /// control endpoint, under the per-session bearer `token`. `host:port` is the VM gateway+TCP
    /// (legacy) or the in-guest control bridge's loopback (vsock control plane); the shims POST plain
    /// HTTP either way. The single source of the interceptor hook contract, so every containerized
    /// backend that installs the interceptor wires it identically.
    public static func hookEnv(
        host: String, port: UInt16, token: String, sessionID: SessionID
    ) -> [String: String] {
        [
            "NUCLEIC_GIT_HOOK_URL": "http://\(host):\(port)\(MCPApprovalServer.gitEventPath)",
            "NUCLEIC_GIT_HOOK_TOKEN": token,
            "NUCLEIC_GH_HOOK_URL": "http://\(host):\(port)\(MCPApprovalServer.ghEventPath)",
            "NUCLEIC_GH_HOOK_TOKEN": token,
            "NUCLEIC_SESSION_ID": sessionID.rawValue,
            "NUCLEIC_CMD_HOOK_URL": "http://\(host):\(port)\(eventPath)",
            "NUCLEIC_HOOK_TOKEN": token,
            "NUCLEIC_SHIMMED": shimmedCommands.joined(separator: ","),
            "BASH_ENV": traceScriptPath,
        ]
    }

    /// The Node multi-call shim. Determines which command it was invoked as (the basename of the
    /// symlink path in `argv[1]`), resolves the real binary (first PATH match outside the shim
    /// dirs), runs it with streaming stdio, captures a capped output head + wall-clock duration,
    /// and best-effort POSTs `{type:"command", …}` to `NUCLEIC_CMD_HOOK_URL`. The command's
    /// behavior, output, and exit code are never altered; reporting failures are swallowed.
    public static let multiCallShimSource = #"""
        #!/usr/bin/env node
        'use strict';
        // Nucleic command interceptor (multi-call). See CommandInterceptor.multiCallShimSource.
        const { spawn } = require('child_process');
        const http = require('http');
        const path = require('path');
        const fs = require('fs');

        const CAP = parseInt(process.env.NUCLEIC_CMD_CAP || '4096', 10) || 4096;
        const POST_TIMEOUT_MS = 1200;
        const SHIM_DIRS = new Set(['/usr/local/bin', '/usr/local/sbin', '/usr/local/lib/nucleic']);

        const invoked = path.basename(process.argv[1] || 'nucleic-cmd');
        const args = process.argv.slice(2);
        // Never resolve back to ourselves: skip the dir this shim was invoked from (the symlink's
        // dir), so the real-binary lookup can't pick the shim again and recurse — regardless of
        // where the shim is installed.
        const selfDir = path.dirname(process.argv[1] || '');
        if (selfDir) SHIM_DIRS.add(selfDir);

        function resolveReal(name) {
          const dirs = (process.env.PATH || '/usr/bin:/bin').split(':');
          for (const dir of dirs) {
            if (!dir || SHIM_DIRS.has(dir)) continue;
            const p = path.join(dir, name);
            try { fs.accessSync(p, fs.constants.X_OK); return p; } catch (e) {}
          }
          for (const p of ['/usr/bin/' + name, '/bin/' + name, '/usr/sbin/' + name, '/sbin/' + name]) {
            try { fs.accessSync(p, fs.constants.X_OK); return p; } catch (e) {}
          }
          return null;
        }

        let done = false;
        function finish(code) { if (done) return; done = true; process.exit(code); }

        const real = resolveReal(invoked);
        if (!real) { process.stderr.write(invoked + ': command not found\n'); process.exit(127); }

        const start = process.hrtime.bigint();
        const child = spawn(real, args, { stdio: ['inherit', 'pipe', 'pipe'] });

        // Pre-allocate the capped head buffers and copy into them (no per-chunk Buffer.concat),
        // so capturing the head of a high-volume stream is O(bytes-up-to-CAP), not O(n^2). The
        // full stream is still forwarded verbatim; only the captured head is bounded.
        const outHead = Buffer.alloc(CAP), errHead = Buffer.alloc(CAP);
        let outLen = 0, errLen = 0, outBytes = 0, errBytes = 0;
        child.stdout.on('data', (c) => {
          process.stdout.write(c); outBytes += c.length;
          if (outLen < CAP) { const n = Math.min(c.length, CAP - outLen); c.copy(outHead, outLen, 0, n); outLen += n; }
        });
        child.stderr.on('data', (c) => {
          process.stderr.write(c); errBytes += c.length;
          if (errLen < CAP) { const n = Math.min(c.length, CAP - errLen); c.copy(errHead, errLen, 0, n); errLen += n; }
        });
        for (const sig of ['SIGINT', 'SIGTERM', 'SIGHUP']) {
          process.on(sig, () => { try { child.kill(sig); } catch (e) {} });
        }
        child.on('error', (e) => { process.stderr.write(invoked + ': ' + e.message + '\n'); finish(127); });
        child.on('close', (code, signal) => report((code != null) ? code : (signal ? 128 : 0)));

        function report(exitCode) {
          let durationMs = 0;
          try { durationMs = Number((process.hrtime.bigint() - start) / 1000000n); } catch (e) {}
          const url = process.env.NUCLEIC_CMD_HOOK_URL;
          const token = process.env.NUCLEIC_HOOK_TOKEN;
          let target = null;
          if (url) { try { target = new URL(url); } catch (e) { target = null; } }
          if (!url || !token || !target) { finish(exitCode); return; }
          const body = JSON.stringify({
            type: 'command', source: 'shim', command: invoked, argv: [invoked].concat(args),
            cwd: process.cwd(), exitCode: exitCode, durationMs: durationMs,
            stdout: outHead.toString('utf8', 0, outLen), stderr: errHead.toString('utf8', 0, errLen),
            stdoutBytes: outBytes, stderrBytes: errBytes,
            truncated: (outBytes > outLen) || (errBytes > errLen),
            sessionId: process.env.NUCLEIC_SESSION_ID || null,
          });
          const req = http.request({
            hostname: target.hostname, port: target.port, path: target.pathname || '/command-event',
            method: 'POST',
            headers: {
              'Content-Type': 'application/json', 'Authorization': 'Bearer ' + token,
              'Content-Length': Buffer.byteLength(body),
            },
            timeout: POST_TIMEOUT_MS,
          }, (res) => { res.resume(); res.on('end', () => finish(exitCode)); res.on('error', () => finish(exitCode)); });
          req.on('error', () => finish(exitCode));
          req.on('timeout', () => { req.destroy(); finish(exitCode); });
          req.end(body);
        }
        """#

    /// The `BASH_ENV` tracer. Sourced by every non-interactive bash the agent spawns (`BASH_ENV`
    /// is inherited from the claude process env). Records each command (line, cwd, exit, duration)
    /// into a temp buffer via a `DEBUG` trap and batch-posts at `EXIT` — metadata only, no output.
    /// Commands in `NUCLEIC_SHIMMED` are skipped (the shim reports them richly). All best-effort:
    /// any failure silently disables tracing without affecting the agent's command.
    public static let traceScriptSource = #"""
        # Nucleic bash command tracer. See CommandInterceptor.traceScriptSource.
        [ -n "$NUCLEIC_TRACE_ACTIVE" ] && return 0
        [ -z "$BASH_VERSION" ] && return 0
        [ -z "$NUCLEIC_CMD_HOOK_URL" ] && return 0
        [ -z "$EPOCHREALTIME" ] && return 0
        export NUCLEIC_TRACE_ACTIVE=1

        __nuc_buf="$(mktemp /tmp/nuc-trace.XXXXXX 2>/dev/null)" || return 0
        __nuc_last=""
        __nuc_t0=0
        __nuc_n=0
        __nuc_skip=" ${NUCLEIC_SHIMMED//,/ } "

        # Microseconds since the epoch from EPOCHREALTIME, keeping ONLY digits — robust to the
        # locale's radix char (a comma in some locales would otherwise break the arithmetic below).
        __nuc_us() { local r="${EPOCHREALTIME//[!0-9]/}"; printf '%s' "$r"; }

        # Post a finished buffer to the host (detached, never blocks the shell) and drop it.
        __nuc_send() {
          if [ -s "$1" ]; then
            node /usr/local/lib/nucleic/post-batch.js "$1" >/dev/null 2>&1 &
            disown 2>/dev/null
          else
            rm -f "$1" 2>/dev/null
          fi
        }

        __nuc_record() {
          local code=$1
          [ -z "$__nuc_last" ] && return 0
          local first="${__nuc_last%% *}"; first="${first##*/}"
          case "$first" in __nuc_*|trap|return|"") __nuc_last=""; return 0;; esac
          case "$__nuc_skip" in *" $first "*) __nuc_last=""; return 0;; esac
          local now; now="$(__nuc_us)"
          local dur=$(( (now - __nuc_t0) / 1000 )); [ "$dur" -lt 0 ] && dur=0
          printf '%s\037%s\037%s\037%s\036' "${__nuc_last//$'\n'/ }" "$PWD" "$code" "$dur" >> "$__nuc_buf" 2>/dev/null
          __nuc_last=""
          # Flush incrementally so a long Bash call neither grows one giant POST (the host caps body
          # size) nor delays the feed until exit: roll the buffer every 200 events.
          __nuc_n=$((__nuc_n + 1))
          if [ "$__nuc_n" -ge 200 ]; then
            __nuc_send "$__nuc_buf"
            __nuc_buf="$(mktemp /tmp/nuc-trace.XXXXXX 2>/dev/null)" || __nuc_buf=/dev/null
            __nuc_n=0
          fi
        }

        __nuc_debug() {
          local code=$?
          __nuc_record "$code"
          case "$BASH_COMMAND" in __nuc_*|trap*) return 0;; esac
          __nuc_last="$BASH_COMMAND"
          __nuc_t0="$(__nuc_us)"
        }

        __nuc_flush() {
          local code=$?
          __nuc_record "$code"
          __nuc_send "$__nuc_buf"
        }

        trap '__nuc_debug' DEBUG
        trap '__nuc_flush' EXIT
        """#

    /// The batch poster the tracer hands its buffer file to: parse the record-separated buffer
    /// into events and POST `{type:"command-batch", events:[…]}` once, then delete the buffer.
    /// Detached from the shell, so posting never blocks the agent's command.
    public static let batchPosterSource = #"""
        #!/usr/bin/env node
        'use strict';
        // Nucleic command-tracer batch poster. See CommandInterceptor.batchPosterSource.
        const fs = require('fs');
        const http = require('http');
        const url = process.env.NUCLEIC_CMD_HOOK_URL;
        const token = process.env.NUCLEIC_HOOK_TOKEN;
        if (!url || !token) process.exit(0);
        let target; try { target = new URL(url); } catch (e) { process.exit(0); }
        let raw = '';
        try { raw = fs.readFileSync(process.argv[2], 'utf8'); } catch (e) { process.exit(0); }
        try { fs.unlinkSync(process.argv[2]); } catch (e) {}
        const events = [];
        for (const rec of raw.split('\x1e')) {
          if (!rec) continue;
          const f = rec.split('\x1f');
          if (f.length < 4) continue;
          events.push({
            line: f[0], cwd: f[1],
            exitCode: parseInt(f[2], 10) || 0, durationMs: parseInt(f[3], 10) || 0,
          });
        }
        if (!events.length) process.exit(0);
        const body = JSON.stringify({
          type: 'command-batch', source: 'tracer',
          sessionId: process.env.NUCLEIC_SESSION_ID || null, events: events,
        });
        const req = http.request({
          hostname: target.hostname, port: target.port, path: target.pathname || '/command-event',
          method: 'POST',
          headers: {
            'Content-Type': 'application/json', 'Authorization': 'Bearer ' + token,
            'Content-Length': Buffer.byteLength(body),
          },
          timeout: 2000,
        }, (res) => { res.resume(); });
        req.on('error', () => process.exit(0));
        req.on('timeout', () => { req.destroy(); process.exit(0); });
        req.end(body);
        """#

    /// The `sh` snippet that installs both layers inside the container (appended to the git
    /// interceptor's seed script). Writes the three scripts from base64 (so multi-line Node/bash
    /// needs no shell escaping), then symlinks each command in ``shimmedCommands`` to the shim —
    /// but only when the command's real binary resolves OUTSIDE `/usr/local` (never clobber a real
    /// binary, never leave a dead symlink). Returns a single `sh -c` body.
    public static func installScript() -> String {
        let shimB64 = base64(multiCallShimSource)
        let posterB64 = base64(batchPosterSource)
        let traceB64 = base64(traceScriptSource)
        let names = shimmedCommands.joined(separator: " ")
        return """
            mkdir -p \(libDir) /usr/local/bin \
            && printf %s \(shellQuote(shimB64)) | base64 -d > \(shimPath) && chmod 0755 \(shimPath) \
            && printf %s \(shellQuote(posterB64)) | base64 -d > \(posterPath) && chmod 0755 \(posterPath) \
            && printf %s \(shellQuote(traceB64)) | base64 -d > \(traceScriptPath) && chmod 0555 \(traceScriptPath) \
            && for c in \(names); do \
                 real="$(command -v "$c" 2>/dev/null)"; \
                 case "$real" in /usr/local/*|"") continue;; esac; \
                 ln -sf \(shimPath) "/usr/local/bin/$c"; \
               done
            """
    }

    private static func base64(_ s: String) -> String {
        Data(s.utf8).base64EncodedString()
    }

    private static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
