import Foundation
import os
import HydrangeaCore

/// Same subsystem/category as the engine's own log, so a failed key install shows up in the one
/// `log stream --predicate 'subsystem == "com.nucleic" && category == "macvm"'` an operator watches.
/// (The engine's `macvmLog` is file-private to `MacVMEngine.swift`.)
private let macvmGitLog = Logger(subsystem: "com.nucleic", category: "macvm")

// Managed Git inside a guest VM.
//
// A container gets Nucleic's Managed Git key for free: its home is a host directory bind-mounted into
// the sandbox, so `GitHubCredentialProvisioner.provision` writes the key on the host and the container
// sees it at the same path. A guest VM has no such shared writable home — only the session's repo is
// shared in, and putting secrets *there* would drop them in the user's working tree. So the key has to
// be **shipped into** the guest over the exec channel, once per VM, before any git runs there.
//
// Without this a guest commit is signed by nothing and attributed to whatever identity the guest image
// happens to carry — which is a different failure from the host's (a guest has no ~/.ssh and no user
// gitconfig, so it can't reach for the *wrong* key), but it still isn't the Managed Git identity.
extension MacVMEngine {
    /// Directory inside the guest holding Managed Git's key material. Under `/tmp` deliberately: it is
    /// writable by the exec user on both a macOS and a Linux guest without sudo, and it does not
    /// survive the guest's next boot — so the key's lifetime is bounded by the VM's.
    static let guestGitHome = "/tmp/.nucleic-git"

    /// The env that pins this guest's `git` to Nucleic's Managed Git key, installing the key material
    /// into the guest the first time it's asked for. `[:]` when Managed Git is off (mode `.none`) or
    /// the install failed — in which case guest git behaves exactly as it did before, rather than
    /// half-configured with `user.signingkey` pointing at a file that isn't there.
    ///
    /// Called from the two exec paths that run a *user or agent* command (`run(…, tap: true)` and
    /// `exec`), never from the internal probes (`vm_stat`, cursor position, MDM). The key therefore
    /// lands in a guest only once Nucleic actually runs something in it — a VM booted purely for a
    /// screenshot never receives it.
    func gitCredentialEnv(name: String) async -> [String: String] {
        if let cached = gitCredentialEnvCache[name] { return cached }

        let config = GitHubCredentialConfig.current()
        guard config.isActive else {
            gitCredentialEnvCache[name] = [:]
            return [:]
        }

        // Stage the files on the host exactly as the container path would, but emit env that names the
        // *guest* paths — `provision` already separates those two directories for precisely this remap.
        let stage = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("nucleic-vmgit-\(UUID().uuidString)")
        try? SecretFile.createDirectory(at: URL(fileURLWithPath: stage, isDirectory: true))
        defer { try? FileManager.default.removeItem(atPath: stage) }

        let env = GitHubCredentialProvisioner.provision(
            config, hostHomeDir: stage, containerHomeDir: Self.guestGitHome)
        guard !env.isEmpty else {
            gitCredentialEnvCache[name] = [:]
            return [:]
        }

        guard await installGuestSecrets(name: name, from: stage) else {
            // Don't cache a failure: the next exec should try again rather than run unconfigured for
            // the rest of the VM's life because one install raced the guest's agent coming up.
            macvmGitLog.error(
                "managed git: could not install key material into \(name, privacy: .public)")
            return [:]
        }
        gitCredentialEnvCache[name] = env
        return env
    }

    /// Recreate the staged directory inside the guest, 0700 with 0600 files (0700 for the askpass
    /// helper, which has to execute). Returns whether the guest reported success.
    private func installGuestSecrets(name: String, from stage: String) async -> Bool {
        guard let script = Self.installScript(stagedAt: stage, guestDir: Self.guestGitHome) else {
            return false
        }
        // Runs through `execHandle` rather than `run`, which would recurse back into
        // `gitCredentialEnv`. No `tap`: the key text must not reach the background-output console.
        guard let handle = try? await execHandle(
            name: name, workdir: nil, env: [:], remoteBody: script)
        else { return false }
        return await handle.wait() == 0
    }

    /// Build the `/bin/sh` script that writes the staged tree into `guestDir`.
    ///
    /// Contents travel in quoted heredocs rather than base64: every file here is ASCII text (an OpenSSH
    /// private key, an ssh config, a one-line YAML, a shell script), and the decoders differ between the
    /// two guests we support — BSD `base64` on macOS wants `-D`, GNU coreutils wants `-d`. A quoted
    /// heredoc needs no decoder and no escaping of the contents at all.
    ///
    /// Returns nil if the staged tree can't be read, or if a file's contents would collide with the
    /// heredoc terminator (impossible for real key material, but a silent truncation is not the failure
    /// mode to pick if it ever happened).
    static func installScript(stagedAt stage: String, guestDir: String) -> String? {
        let fm = FileManager.default
        guard let walker = fm.enumerator(atPath: stage) else { return nil }

        // Derived per call, so the terminator can't be predicted or collided with across invocations.
        let eof = "NUCLEIC_GIT_EOF_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        var s = "set -e; rm -rf \(shQuote(guestDir)); mkdir -p \(shQuote(guestDir)); "
            + "chmod 700 \(shQuote(guestDir)); "

        for case let relative as String in walker {
            let hostPath = (stage as NSString).appendingPathComponent(relative)
            let guestPath = (guestDir as NSString).appendingPathComponent(relative)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: hostPath, isDirectory: &isDir) else { return nil }
            if isDir.boolValue {
                s += "mkdir -p \(shQuote(guestPath)); chmod 700 \(shQuote(guestPath)); "
                continue
            }
            guard let contents = try? String(contentsOfFile: hostPath, encoding: .utf8),
                  !contents.contains(eof)
            else { return nil }
            // Executable staged files are the askpass helper; everything else is a secret to read.
            let mode = fm.isExecutableFile(atPath: hostPath) ? "700" : "600"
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
