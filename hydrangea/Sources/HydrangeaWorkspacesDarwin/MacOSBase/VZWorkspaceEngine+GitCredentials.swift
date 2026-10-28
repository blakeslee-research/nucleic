#if os(macOS)
import Foundation
import HydrangeaWorkspaces
import os

// Managed Git inside a guest VM.
//
// A container gets the host's Managed Git key for free: its home is a host directory bind-mounted into
// the sandbox, so the host writes the key there and the container sees it at the same path. A guest VM
// has no such shared writable home — only the session's repo is shared in, and putting secrets *there*
// would drop them in the user's working tree. So the key has to be **shipped into** the guest over the
// exec channel, once per VM, before any git runs there. What to ship is the host's: the base-image
// host port's ``MacOSBaseImageHostPort/gitCredentials()`` stages it and hands back the files and the
// environment that names their guest paths.
//
// Without this a guest commit is signed by nothing and attributed to whatever identity the guest image
// happens to carry — which is a different failure from the host's (a guest has no ~/.ssh and no user
// gitconfig, so it can't reach for the *wrong* key), but it still isn't the Managed Git identity.
extension VZWorkspaceEngine {
    /// The env that pins this guest's `git` to the host's Managed Git key, installing the key material
    /// into the guest the first time it's asked for. `[:]` when the host has no Managed Git (its port
    /// answers `nil`) or the install failed — in which case guest git behaves exactly as it did before,
    /// rather than half-configured with `user.signingkey` pointing at a file that isn't there.
    ///
    /// Called from the two exec paths that run a *user or agent* command (`run(…, tap: true)` and
    /// `exec`), never from the internal probes (`vm_stat`, cursor position, MDM). The key therefore
    /// lands in a guest only once the host actually runs something in it — a VM booted purely for a
    /// screenshot never receives it.
    func gitCredentialEnv(name: String) async -> [String: String] {
        if let cached = gitCredentialEnvCache[name] { return cached }

        guard let credentials = await baseImageHost.gitCredentials(),
              !credentials.environment.isEmpty
        else {
            gitCredentialEnvCache[name] = [:]
            return [:]
        }

        guard await installGuestSecrets(name: name, credentials: credentials) else {
            // Don't cache a failure: the next exec should try again rather than run unconfigured for
            // the rest of the VM's life because one install raced the guest's agent coming up.
            // The engine's own log, so a failed key install shows up in the one `log stream` an
            // operator watches.
            macvmLog.error(
                "managed git: could not install key material into \(name, privacy: .public)")
            return [:]
        }
        gitCredentialEnvCache[name] = credentials.environment
        return credentials.environment
    }

    /// Recreate the staged files inside the guest, 0700 with 0600 files (0700 for the askpass
    /// helper, which has to execute). Returns whether the guest reported success.
    private func installGuestSecrets(
        name: String, credentials: WorkspaceGitCredentials
    ) async -> Bool {
        guard let script = Self.installScript(
            for: credentials, guest: configuration.guestBranding)
        else { return false }
        // Runs through `execHandle` rather than `run`, which would recurse back into
        // `gitCredentialEnv`. No `tap`: the key text must not reach the background-output console.
        guard let handle = try? await execHandle(
            name: name, workdir: nil, env: [:], remoteBody: script)
        else { return false }
        return await handle.wait() == 0
    }

    /// Build the `/bin/sh` script that writes `credentials`' files into its guest directory, creating
    /// each subdirectory (0700) before the first file inside it.
    ///
    /// Contents travel in quoted heredocs rather than base64: every file here is ASCII text (an OpenSSH
    /// private key, an ssh config, a one-line YAML, a shell script), and the decoders differ between the
    /// two guests we support — BSD `base64` on macOS wants `-D`, GNU coreutils wants `-d`. A quoted
    /// heredoc needs no decoder and no escaping of the contents at all.
    ///
    /// Returns nil if a file isn't UTF-8 text, or if its contents would collide with the heredoc
    /// terminator (impossible for real key material, but a silent truncation is not the failure mode
    /// to pick if it ever happened). `guest` names the terminator's marker.
    static func installScript(
        for credentials: WorkspaceGitCredentials, guest: VMGuestBranding
    ) -> String? {
        let guestDir = credentials.guestDirectory
        // Derived per call, so the terminator can't be predicted or collided with across invocations.
        let eof = guest.marker("GIT_EOF_")
            + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        var s = "set -e; rm -rf \(shQuote(guestDir)); mkdir -p \(shQuote(guestDir)); "
            + "chmod 700 \(shQuote(guestDir)); "

        var created: Set<String> = []
        for file in credentials.files {
            // Every ancestor directory of the file, outermost first, that isn't made yet.
            var ancestors: [String] = []
            var parent = (file.relativePath as NSString).deletingLastPathComponent
            while !parent.isEmpty, parent != "/", !created.contains(parent) {
                ancestors.insert(parent, at: 0)
                parent = (parent as NSString).deletingLastPathComponent
            }
            for directory in ancestors {
                let guestPath = (guestDir as NSString).appendingPathComponent(directory)
                s += "mkdir -p \(shQuote(guestPath)); chmod 700 \(shQuote(guestPath)); "
                created.insert(directory)
            }
            let guestPath = (guestDir as NSString).appendingPathComponent(file.relativePath)
            guard let contents = String(data: file.contents, encoding: .utf8),
                  !contents.contains(eof)
            else { return nil }
            // Executable staged files are the askpass helper; everything else is a secret to read.
            let mode = String(file.mode, radix: 8)
            // `>` then `chmod`: the file is created inside a 0700 directory, so it is never readable by
            // another user even in the window before the mode is tightened.
            s += "cat > \(shQuote(guestPath)) <<'\(eof)'\n"
            s += contents.hasSuffix("\n") ? contents : contents + "\n"
            s += "\(eof)\n"
            s += "chmod \(mode) \(shQuote(guestPath)); "
        }
        return s
    }
}
#endif
