import Foundation
import VMAgentCore

extension ConnectionHandler {
    /// Handle a streaming **`exec`** request (docs/MACOS_VM_NATIVE_AGENT.md §4.4): spawn the command and
    /// pump its stdio over this connection as base64 NDJSON frames until it exits, forwarding any
    /// host→guest `stdin`/`signal`/`eof` frames to the child. Owns ``fd`` for the whole run; the caller
    /// closes the connection afterwards (exec connections are single-use).
    ///
    /// The command runs under **nash** (`/usr/local/bin/nash -lc`) when it's installed — the forced
    /// default shell, so its observation covers macOS-VM commands too (docs/NASH.md §7.5) — and falls
    /// back to the guest account's login **`/bin/zsh -c`** when nash is absent, when the kill switch
    /// `NUCLEIC_NASH_DISABLE=1` is set, or when the host asks for `shell:"zsh"` (the escape hatch for a
    /// zsh-ism nash can't parse). Either way the toolchain PATH is sourced — `/etc/zshenv` for zsh
    /// (all invocations), `/etc/profile.d` for nash's `-l` (provisioning mirrors the PATH into both) —
    /// so `xcodebuild`/`brew`/`node` resolve. The host has already composed any working directory + env
    /// exports into the script.
    ///
    /// All streaming/spawn/signal mechanics live in ``ExecSession`` (VMAgentCore) so the tests can
    /// drive a real session over a socketpair. The session spawns the shell as its own process-group
    /// leader and never lets surviving descendants hold the exit frame hostage — the two properties
    /// that keep `mac_vm_exec` from wedging (NASH.md §7.5).
    func runExec(requestLine: Data) {
        guard
            let parsed = try? JSONSerialization.jsonObject(with: requestLine),
            let request = parsed as? [String: Any]
        else {
            // Match ExecSession's malformed-request reply without spinning up a session.
            var line = Data(
                #"{"\#(AgentWire.Exec.tagKey)":"\#(AgentWire.Exec.spawnError)","\#(AgentWire.Exec.messageKey)":"exec request did not parse"}"#
                    .utf8)
            line.append(0x0A)
            _ = writeAll(line)
            return
        }
        // Hand over this connection's read buffer: any host→guest frames pipelined right after the
        // request line are in there, and the session keeps draining the same framing.
        ExecSession(fd: fd, buffered: lines).run(request: request)
    }
}
