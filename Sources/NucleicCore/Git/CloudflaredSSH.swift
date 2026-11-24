import Foundation
import HydrangeaCore
import HydrangeaRuntime

/// **SSH over cloudflared** (Project Settings ▸ Remotes) — reach a project's `origin` host through a
/// Cloudflare tunnel instead of over the open internet.
///
/// A device behind `cloudflared tunnel` has no routable address; the way in is
/// `cloudflared access ssh --hostname <host>`, which OpenSSH runs as a `ProxyCommand` and speaks the
/// tunnel over its stdio. That's a one-stanza ssh-config change, so the feature is exactly that: a
/// per-project flag (``ProjectSandbox/sshOverCloudflared``) that appends
///
/// ```
/// Host <origin host>
/// 	ProxyCommand /usr/local/bin/cloudflared access ssh --hostname %h
/// ```
///
/// to the sandbox's ssh config, plus a runtime install of the `cloudflared` binary the stanza names.
///
/// **Both ssh paths get it.** `SessionController` writes the stanza into two places in the session's
/// bind-mounted claude-home: the Managed Git `-F` config (`.nucleic-ssh-config`, which
/// `GIT_SSH_COMMAND` points git's ssh at — see ``GitHubCredentialProvisioner``) *and* the agent's own
/// `~/.ssh/config`, so a plain `ssh <host>` the agent or a build script runs tunnels too. The second
/// also covers Managed Git modes that never write a `-F` file (`.none`/`.token`), where git falls
/// back to stock ssh and therefore reads `~/.ssh/config`.
///
/// **Container only.** The Mac host is deliberately untouched: no cloudflared is installed there and
/// host-side git (autoship push, clone, PR) keeps its existing route.
///
/// **It follows the work across the mesh.** Whether `origin` is only reachable through a tunnel is a
/// fact about the user's infrastructure, not about the Mac the toggle was ticked on, so the
/// dispatching device is authoritative: it states its value on ``StartChatRequest/sshOverCloudflared``
/// and the accepting host adopts it onto its own copy of the project (`AppStore
/// .startChatAcknowledged`) *before* building the session, so a chat dispatched to a peer Mac or a
/// cloud runner gets the same stanza and the same install. A sender that says nothing — a peer that
/// predates the field, or a phone's `startChatDirect` — leaves the accepting host's own value alone.
/// A session that arrives by transfer/rebalance rather than dispatch keeps that host's value.
public enum CloudflaredSSH {
    /// Where the binary is installed in the container, and what the generated `ProxyCommand` names.
    /// `/usr/local/bin` leads the container PATH, so a bare `cloudflared` would also resolve — the
    /// stanza spells the absolute path anyway, since a `ProxyCommand` runs under `/bin/sh` with
    /// whatever PATH ssh inherited, not the agent's login PATH.
    public static let binaryPath = "/usr/local/bin/cloudflared"

    /// The cloudflared release installed on demand. Pinned rather than `latest/download` so a
    /// container's tunnel client doesn't silently change under a running project; bump deliberately.
    /// Cloudflare publishes no checksum file alongside these assets, so the download is verified by
    /// HTTPS to github.com only.
    public static let version = "2026.7.3"

    /// Markers bracketing the block this feature owns inside an ssh config file, so a rewrite
    /// replaces exactly its own lines and leaves anything else in the file alone.
    static let blockBegin = "# BEGIN nucleic cloudflared"
    static let blockEnd = "# END nucleic cloudflared"

    // MARK: - Origin → Host

    /// The ssh hostname a git remote URL connects to, or `nil` when the URL isn't ssh (https, a
    /// local path, `git://`) and so has no host to tunnel.
    ///
    /// Handles both spellings git accepts: `ssh://[user@]host[:port]/path` and the scp-style
    /// `[user@]host:path`. The result is the bare host — no user, no port — because that's what an
    /// ssh config `Host` pattern matches and what `%h` expands to.
    public static func sshHost(fromRemoteURL raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }

        if let scheme = s.range(of: "://") {
            guard s[s.startIndex..<scheme.lowerBound].lowercased() == "ssh" else { return nil }
            s = String(s[scheme.upperBound...])
            if let slash = s.firstIndex(of: "/") { s = String(s[s.startIndex..<slash]) }
        } else {
            // scp-style: the colon separates host from path, so a slash before it means this is a
            // plain filesystem path (`/srv/repo.git`, `../repo`), not a remote.
            guard let colon = s.firstIndex(of: ":") else { return nil }
            if let slash = s.firstIndex(of: "/"), slash < colon { return nil }
            s = String(s[s.startIndex..<colon])
        }
        if let at = s.lastIndex(of: "@") { s = String(s[s.index(after: at)...]) }
        if s.hasPrefix("[") {
            // Bracketed IPv6 literal (`ssh://[2001:db8::1]:22/repo`) — a `Host` pattern takes it
            // unbracketed.
            guard let close = s.firstIndex(of: "]"), close > s.index(after: s.startIndex) else {
                return nil
            }
            s = String(s[s.index(after: s.startIndex)..<close])
        } else if let colon = s.lastIndex(of: ":") {
            s = String(s[s.startIndex..<colon])
        }

        // Anything that would be word-split, glob-matched, or read as another directive by ssh's
        // config parser isn't a host we're willing to write into a config file.
        let unusable = CharacterSet(charactersIn: " \t\"'\\*?#")
        guard !s.isEmpty, s.rangeOfCharacter(from: unusable) == nil else { return nil }
        return s
    }

    // MARK: - Config

    /// The ssh config stanza routing `host` through the tunnel. `%h` is ssh's expansion of the host
    /// it's connecting to, so the stanza stays correct if the `Host` pattern ever matches an alias.
    public static func configStanza(host: String) -> String {
        "Host \(host)\n\tProxyCommand \(binaryPath) access ssh --hostname %h\n"
    }

    /// `stanza` wrapped in this feature's markers, for splicing into a shared config file.
    static func managedBlock(_ stanza: String) -> String {
        blockBegin + "\n" + (stanza.hasSuffix("\n") ? stanza : stanza + "\n") + blockEnd + "\n"
    }

    /// `text` with any previously written block removed — the inverse of ``managedBlock(_:)``, and
    /// what makes unticking the checkbox actually take the ProxyCommand back out.
    static func stripManagedBlock(from text: String) -> String {
        var out: [Substring] = []
        var inside = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix(blockBegin) { inside = true; continue }
            if inside {
                if line.hasPrefix(blockEnd) { inside = false }
                continue
            }
            out.append(line)
        }
        return out.joined(separator: "\n")
    }

    /// Write (or remove) the tunnel stanza in the agent's own `~/.ssh/config`, where `homeDir` is the
    /// session's bind-mounted claude-home on the *host* side. A `nil` stanza removes the block — and
    /// the file with it, once nothing but our block was in there.
    ///
    /// Everything outside the markers is preserved, and the file is written 0600 under a 0700 `.ssh`
    /// because OpenSSH refuses a group/world-writable config outright.
    ///
    /// The home is a directory the container can write, so `.ssh` and `.ssh/config` are whatever the
    /// container made them, and nothing here follows a link or opens a special file. Each name is
    /// looked at with `lstat` first: `.ssh` must be absent or a real directory and `config` absent
    /// or a regular file. A symbolic link or any other kind at either name is removed (the link
    /// itself, never its target; a directory at `config` with what is in it, as the scrub removes
    /// such entries), unread, and one line from a closed vocabulary is logged (no path, no
    /// content). The existing config is read with a no-follow, bounded read (a config larger than
    /// ``configReadLimit``, or one that cannot be read as a regular file, is left exactly as it is,
    /// and one line says so), and the result is written by a temporary file in the same directory
    /// renamed over the name (`SecretFile.write`, mode 0600), which replaces the directory entry
    /// and never follows a link. What remains is a swap within the few system calls between the
    /// `lstat` of a name and the operation on it; the caller re-checks the home directly before
    /// this call.
    public static func writeUserSSHConfig(
        stanza: String?, homeDir: String,
        log: any HydrangeaLogSink = NucleicLogSink.claudeAuth
    ) {
        let fm = FileManager.default
        let sshDir = (homeDir as NSString).appendingPathComponent(".ssh")
        let path = (sshDir as NSString).appendingPathComponent("config")

        // `.ssh`: absent or a real directory; anything else goes, unread.
        switch directoryKind(atPath: sshDir) {
        case .directory, .absent:
            break
        case .other:
            guard removeEntry(atPath: sshDir) else { return }
            log.notice("SSH config: removed a link or special entry at .ssh")
        }

        // `config`: absent or a regular file; anything else goes, unread.
        var existing = ""
        switch ClaudeSessionHomeScrub.entryKind(atPath: path) {
        case .absent:
            break
        case .symlink, .other:
            guard removeEntry(atPath: path) else { return }
            log.notice("SSH config: removed a link or special entry at .ssh/config")
        case .regularFile:
            guard let data = ClaudeSessionHomeScrub.readRegularFile(
                atPath: path, limit: configReadLimit)
            else {
                log.notice("SSH config: left unchanged (too large or not readable as a regular file)")
                return
            }
            existing = String(data: data, encoding: .utf8) ?? ""
        }
        if stanza == nil && existing.isEmpty { return }

        var text = stripManagedBlock(from: existing)
        if let stanza {
            if !text.isEmpty && !text.hasSuffix("\n") { text += "\n" }
            text += managedBlock(stanza)
        }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try? fm.removeItem(atPath: path)
            return
        }
        // `.ssh` is created without following anything (a non-recursive create fails on an
        // existing name), then looked at once more: only a real directory is written into.
        if directoryKind(atPath: sshDir) == .absent {
            try? fm.createDirectory(
                atPath: sshDir, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        }
        guard directoryKind(atPath: sshDir) == .directory else { return }
        _ = try? SecretFile.write(Data(text.utf8), to: URL(fileURLWithPath: path))
    }

    /// The largest `~/.ssh/config` ``writeUserSSHConfig(stanza:homeDir:log:)`` reads: an ssh config
    /// is a few kilobytes, and a larger one is left alone.
    static let configReadLimit = 1024 * 1024

    private enum DirectoryKind { case absent, directory, other }

    /// What is at `path`, without following a link at its last component: absent, a real
    /// directory, or anything else (a link, a regular file, a FIFO, a socket, a device).
    private static func directoryKind(atPath path: String) -> DirectoryKind {
        switch ClaudeSessionHomeScrub.entryKind(atPath: path) {
        case .absent: return .absent
        case .symlink, .regularFile: return .other
        case .other:
            // Not a link (`lstat`), so what `fileExists` reports is this entry's own kind.
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
                return .other
            }
            return isDirectory.boolValue ? .directory : .other
        }
    }

    /// Removes the directory entry at `path` itself (a link is unlinked, its target untouched).
    /// True when the name is gone afterwards.
    private static func removeEntry(atPath path: String) -> Bool {
        try? FileManager.default.removeItem(atPath: path)
        return ClaudeSessionHomeScrub.entryKind(atPath: path) == .absent
    }

    // MARK: - Install

    /// Idempotent root shell script that puts `cloudflared` at ``binaryPath`` inside a running
    /// container. Runs on the turn's container-start path (``ContainerManager/ensureRunning(_:)``)
    /// rather than in the image, so flipping the project checkbox works on the already-built shared
    /// control container without an image republish — and costs nothing for the projects that leave
    /// it off.
    ///
    /// Arch is resolved in-guest (`uname -m`) so one script serves both the arm64 Macs that are the
    /// common case and an amd64 guest. The download lands on a temp name and is renamed into place,
    /// so an interrupted fetch can never leave a truncated binary that `test -x` would then accept.
    public static func installScript() -> String {
        """
        set -e
        [ -x \(binaryPath) ] && exit 0
        case "$(uname -m)" in
          aarch64|arm64) arch=arm64 ;;
          x86_64|amd64) arch=amd64 ;;
          *) echo "cloudflared: unsupported architecture $(uname -m)" >&2; exit 1 ;;
        esac
        mkdir -p /usr/local/bin
        tmp=\(binaryPath).download.$$
        curl -fsSL --retry 3 --retry-delay 1 -o "$tmp" \
          "https://github.com/cloudflare/cloudflared/releases/download/\(version)/cloudflared-linux-$arch"
        chmod 0755 "$tmp"
        mv -f "$tmp" \(binaryPath)
        """
    }
}
