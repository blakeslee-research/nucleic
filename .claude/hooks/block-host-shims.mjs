#!/usr/bin/env node
'use strict';
// PreToolUse hook for mcp__nucleic__host_exec.
//
// git and gh are wrapped by Nucleic interceptor shims inside the container
// (/usr/local/bin/git, /usr/local/bin/gh). Those shims report activity back to
// the container engine and keep the shared-trunk version-control machinery
// consistent. Running git/gh on the macOS *host* via host_exec bypasses the
// shims entirely, so we deny it here and tell the agent to run the command in
// the container instead. host_exec stays available for genuinely host-only
// toolchains (Swift/Xcode, etc.).
//
// Detection is command-position aware: it only fires when a blocked program is
// the program being executed in a shell segment, not when "git"/"gh" merely
// appears as an argument (e.g. `grep git`, `--url git@github.com`).

const BLOCKED = ['git', 'gh'];

// Wrapper words that precede the real program in a segment and should be skipped.
const WRAPPERS = new Set([
  'sudo', 'env', 'command', 'nohup', 'time', 'exec', 'xargs',
  'then', 'do', 'else', 'builtin', 'stdbuf',
]);

let input = '';
process.stdin.setEncoding('utf8');
process.stdin.on('data', (d) => { input += d; });
process.stdin.on('end', () => {
  let command = '';
  try {
    const data = JSON.parse(input || '{}');
    command = (data.tool_input && data.tool_input.command) || '';
  } catch {
    // Unparseable input -> don't interfere.
  }

  const hit = findBlocked(command);
  if (hit) {
    process.stdout.write(JSON.stringify({
      hookSpecificOutput: {
        hookEventName: 'PreToolUse',
        permissionDecision: 'deny',
        permissionDecisionReason:
          `Do not run '${hit}' on the host via host_exec. '${hit}' is wrapped by a ` +
          `Nucleic interceptor shim inside the container (/usr/local/bin/${hit}); ` +
          `running it on the host bypasses the shim and the shared-trunk version ` +
          `control. Run '${hit} ...' directly in the container instead. host_exec is ` +
          `only for host-only toolchains such as Swift/Xcode.`,
      },
    }));
  }
  // Emit nothing when allowed: leaves host_exec's normal approval flow untouched.
  process.exit(0);
});

function findBlocked(command) {
  if (!command || typeof command !== 'string') return null;
  // Break the command into segments at shell separators; a blocked program can
  // only be invoked at the start of a segment.
  const segments = command.split(/\|\||&&|[;\n|&()`{}]/);
  for (const seg of segments) {
    const toks = seg.trim().split(/\s+/).filter(Boolean);
    let i = 0;
    // Skip leading env-assignments (VAR=val) and wrapper commands.
    while (i < toks.length) {
      if (/^[A-Za-z_][A-Za-z0-9_]*=/.test(toks[i])) { i++; continue; }
      if (WRAPPERS.has(toks[i])) { i++; continue; }
      break;
    }
    if (i >= toks.length) continue;
    let prog = toks[i];
    const slash = prog.lastIndexOf('/');
    if (slash >= 0) prog = prog.slice(slash + 1); // /usr/bin/git -> git
    if (BLOCKED.includes(prog)) return prog;
  }
  return null;
}
