import Foundation
#if arch(arm64)
import Virtualization
#endif

/// macOS 27 **declarative first-boot provisioning** (docs/MACOS_VM.md §4.4): when host AND guest
/// are macOS 27+, `VZMacGuestProvisioningOptions` lets the very first boot after install create the
/// `agent` account, enable auto-login, and turn on Remote Login — unattended, no Setup Assistant.
/// `buildBaseImage` then pushes Nucleic's public key in over password-auth SSH and shuts the guest
/// down cleanly, producing an **exec-ready base with zero manual steps**. The toolchain +
/// computer-use provisioning (`scripts/provision-macos-guest.sh`) still runs afterwards, but now
/// over SSH instead of hands-on-the-VM-window.
///
/// The framework evaluates the options ONLY on the first boot after restore, so this runs exactly
/// once, between `VZMacOSInstaller` finishing and the base bundle being published. Failure here is
/// deliberately non-fatal: the freshly installed base is still published (a multi-GB install must
/// not be discarded), and the classic manual Setup-Assistant path remains available.
extension MacVMEngine {
    /// Where the generated agent-account password persists (0600, next to the host SSH key) when
    /// no `MacVMSettings.agentPassword` is configured — so an unattended build needs no config and
    /// later runs (and the operator) can still find the credential.
    var agentPasswordURL: URL { sshKeyURL.deletingLastPathComponent().appendingPathComponent("agent-password") }

    /// The password for the declaratively-created guest account: the configured setting, else the
    /// previously generated one, else a fresh random one persisted for reuse.
    func resolveAgentPassword() throws -> String {
        if let configured = MacVMSettings.agentPassword { return configured }
        if let stored = try? String(contentsOf: agentPasswordURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !stored.isEmpty
        {
            return stored
        }
        let generated = Self.randomPassword()
        let fm = FileManager.default
        try fm.createDirectory(
            at: agentPasswordURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try generated.write(to: agentPasswordURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: agentPasswordURL.path)
        return generated
    }

    /// A 20-hex-char random password — comfortably past any password policy, shell-quote-safe.
    static func randomPassword() -> String {
        (0..<10).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    // MARK: - Password-auth SSH (askpass)

    /// The one moment Nucleic must SSH with a *password* (the key isn't authorized yet) is right
    /// after declarative provisioning. `ssh` refuses to read a password from stdin, so use the
    /// OpenSSH askpass hook: a throwaway 0700 script that prints the password, forced via
    /// `SSH_ASKPASS_REQUIRE=force` (honored since OpenSSH 8.4; macOS ships newer).
    static func askpassScript(password: String) -> String {
        "#!/bin/sh\nprintf '%s' \(shQuote(password))\n"
    }

    /// `ssh` argv for the password-auth path: like ``sshArgs(ip:user:keyPath:remoteCommand:)`` but
    /// WITHOUT BatchMode (which forbids password prompts) and pinned to password auth.
    static func passwordSSHArgs(ip: String, user: String, remoteCommand: String) -> [String] {
        [
            "-o", "PreferredAuthentications=password,keyboard-interactive",
            "-o", "NumberOfPasswordPrompts=1",
            "-o", "StrictHostKeyChecking=no",
            "-o", "UserKnownHostsFile=/dev/null",
            "-o", "LogLevel=ERROR",
            "-o", "ConnectTimeout=10",
            "\(user)@\(ip)",
            remoteCommand,
        ]
    }

    /// The in-guest command that authorizes Nucleic's public key for the (fresh) agent account —
    /// the same thing provisioning Phase 2 does by hand, minus the idempotence it doesn't need on
    /// a first boot.
    static func authorizeKeyCommand(publicKey: String) -> String {
        "mkdir -p ~/.ssh && chmod 700 ~/.ssh && printf '%s\\n' \(shQuote(publicKey))"
            + " >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
    }

    /// Run one password-auth SSH command against the guest; returns the exit code. Blocking-ish
    /// (`Process` + wait) but only used on the one-time base-build path.
    func runPasswordSSH(ip: String, user: String, password: String, command: String) throws -> Int32 {
        let fm = FileManager.default
        let askpass = fm.temporaryDirectory
            .appendingPathComponent("nucleic-askpass-\(UUID().uuidString).sh")
        try Self.askpassScript(password: password).write(to: askpass, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: askpass.path)
        defer { try? fm.removeItem(at: askpass) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = Self.passwordSSHArgs(ip: ip, user: user, remoteCommand: command)
        var env = ProcessInfo.processInfo.environment
        env["SSH_ASKPASS"] = askpass.path
        env["SSH_ASKPASS_REQUIRE"] = "force"
        env.removeValue(forKey: "SSH_AUTH_SOCK")  // never satisfy auth from the host's agent
        process.environment = env
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    #if arch(arm64)
    /// Boot the freshly installed macOS-27 guest once with declarative provisioning, wait for the
    /// account to exist (password SSH answers), authorize the host key, and shut down cleanly.
    /// Returns `true` on success; `false` (after force-stopping the boot) leaves the base for the
    /// manual path. Only called when `#available(macOS 27)` AND the installed guest is 27+.
    @available(macOS 27.0, *)
    func firstBootProvisionAccount(
        config: VZVirtualMachineConfiguration, mac: String
    ) async -> Bool {
        let username = MacVMSettings.sshUser
        guard let password = try? resolveAgentPassword(),
            let publicKey = try? ensureSSHKey()
        else { return false }
        baseProgress = MacVMBaseProgress(phase: .firstBootSetup, fraction: nil)

        let instance = MacVMInstance(configuration: config, label: "base-provision")
        do {
            try await instance.startWithProvisioning(
                fullName: "Nucleic Agent", username: username, password: password)
        } catch {
            return false
        }

        // First boot runs the provisioning protocol + login; give it a generous deadline before
        // each password-SSH probe (which itself has a 10 s connect timeout).
        let deadline = Date().addingTimeInterval(600)
        var ip: String?
        var reachable = false
        while Date() < deadline {
            if ip == nil { ip = Self.leaseIP(forMAC: mac) }
            if let ip, (try? runPasswordSSH(ip: ip, user: username, password: password, command: "true")) == 0 {
                reachable = true
                break
            }
            try? await Task.sleep(nanoseconds: 5_000_000_000)
        }
        guard reachable, let ip else {
            await instance.stop()
            return false
        }

        // Authorize the host key (the everyday key-auth exec path), then shut down cleanly so the
        // published base clones from a quiesced disk. The account Setup-style first accounts get is
        // an administrator, so `sudo -S` with the same password performs the shutdown.
        let authorized = (try? runPasswordSSH(
            ip: ip, user: username, password: password,
            command: Self.authorizeKeyCommand(publicKey: publicKey))) == 0
        _ = try? runPasswordSSH(
            ip: ip, user: username, password: password,
            command: "printf '%s\\n' \(Self.shQuote(password)) | sudo -S shutdown -h now")
        await instance.awaitStopped(timeout: 90)
        return authorized
    }
    #endif
}

#if arch(arm64)
extension MacVMInstance {
    /// Start the VM with macOS-27 declarative guest provisioning attached (account + auto-login +
    /// Remote Login, evaluated by the guest on its first boot after restore). Runs on the VM queue
    /// like every VZ call; validation failures (bad username/password per VZError 40001–40003)
    /// surface as thrown errors.
    @available(macOS 27.0, *)
    func startWithProvisioning(fullName: String, username: String, password: String) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                let provisioning = VZMacGuestProvisioningOptions()
                provisioning.fullName = fullName
                provisioning.username = username
                provisioning.password = password
                provisioning.logsInAutomatically = true
                provisioning.enablesRemoteLogin = true
                let options = VZMacOSVirtualMachineStartOptions()
                do {
                    // Swift imports the ObjC `setGuestProvisioningOptions:error:` as this throwing
                    // form; it validates (VZError 40001–40003 on bad name/username/password).
                    try options.setGuestProvisioning(provisioning)
                } catch {
                    cont.resume(throwing: error)
                    return
                }
                vm.start(options: options) { error in
                    if let error { cont.resume(throwing: error) } else { cont.resume() }
                }
            }
        }
    }

    /// Boot straight into **macOS recoveryOS** (`startUpFromMacOSRecovery`). Used by the Recovery
    /// helper so an operator can `csrutil disable` the base — the one computer-use step that can't be
    /// scripted over SSH (recoveryOS has no sshd). Runs on the VM queue like every VZ start.
    func startInRecovery() async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                let options = VZMacOSVirtualMachineStartOptions()
                options.startUpFromMacOSRecovery = true
                vm.start(options: options) { error in
                    if let error { cont.resume(throwing: error) } else { cont.resume() }
                }
            }
        }
    }

    /// Wait (bounded) for the guest to power itself off after an in-guest `shutdown -h`, then
    /// force-stop if it's still up — the base publish needs a quiesced disk either way.
    func awaitStopped(timeout: TimeInterval) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let stopped = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                queue.async { [self] in cont.resume(returning: vm.state == .stopped) }
            }
            if stopped { return }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        await stop()
    }
}
#endif
