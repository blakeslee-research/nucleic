import Foundation
#if arch(arm64)
import Virtualization
#endif

/// **Toolchain + native-agent provisioning of the golden base, driven over SSH** — the second half of
/// the one-click "Build base image" flow (docs/MACOS_VM.md §4). After the install +
/// account provisioning (`MacVMEngine+Provision27.swift`) leaves a key-authorized `agent` account,
/// this pass boots the base once more, stages `scripts/provision-macos-guest.sh` (+ the host public
/// key + the native `NucleicVMAgent.app`) over a virtiofs share, and runs the provisioner
/// unattended: dev toolchain (Xcode CLT, Homebrew, node/python, the `/etc/zshenv` PATH), then — when
/// computer use is enabled — the agent app + LaunchAgent + its computer-use TCC grants.
///
/// The provisioner's TCC writes need **SIP disabled** in the guest (docs/MACOS_VM.md §12.5), which
/// can't be scripted over SSH; Phase 7 detects SIP and skips those grants gracefully when it's on.
/// So this pass always makes the base **exec-ready** and, when SIP is already off, **computer-use-
/// ready** too; otherwise it reports `computerUseReady == false` and the UI surfaces the one-time
/// Recovery step (`bootBaseInRecovery`), after which a second Build re-runs this pass and the grants
/// land.
extension MacVMEngine {
    /// What the provisioning pass achieved, folded into the base's `bundle.json`.
    struct ProvisionResult: Sendable {
        var provisioned: Bool        // the toolchain script ran to completion (exec-ready)
        var agentInstalled: Bool     // NucleicVMAgent.app + LaunchAgent present in the guest
        var sipDisabled: Bool        // SIP off (⇒ the AX agent's TCC grants could be written)
        var axAgentReady: Bool       // AX agent installed AND its TCC grants are in place
    }

    /// Parsed readback of the `CODE=… SIP=… APP=… LA=… TCC=…` line the guest bootstrap writes to the
    /// STATUS file on the shared directory after provisioning (docs/MACOS_VM.md §4.4).
    struct ProvisionStatusFlags: Sendable, Equatable {
        var exitCode: Int32 = -1
        var sipDisabled = false
        var agentApp = false
        var launchAgent = false
        var tccCount = 0
    }

    /// Parse the `CODE=0 SIP=1 APP=1 LA=1 TCC=3` readback line (order-independent, tolerant of noise).
    static func parseProvisionStatus(_ output: String) -> ProvisionStatusFlags {
        var flags = ProvisionStatusFlags()
        for token in output.split(whereSeparator: { $0 == " " || $0.isNewline }) {
            let parts = token.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let value = String(parts[1]).trimmingCharacters(in: .whitespaces)
            switch parts[0] {
            case "CODE": flags.exitCode = Int32(value) ?? -1
            case "SIP": flags.sipDisabled = (value == "1")
            case "APP": flags.agentApp = (value == "1")
            case "LA": flags.launchAgent = (value == "1")
            case "TCC": flags.tccCount = Int(value) ?? 0
            default: break
            }
        }
        return flags
    }

    // MARK: - Provisioning-asset resolution (bundled in the app; dev fallback to the source tree)

    /// The staged `scripts/provision-macos-guest.sh` — bundled into the app under `Resources/macvm/`
    /// (`scripts/package-app.sh`), or, for a dev/SwiftPM run, the copy in the source tree.
    func resolveProvisionScript() -> URL? {
        if let bundled = Bundle.main.resourceURL?
            .appendingPathComponent("macvm/provision-macos-guest.sh"),
            FileManager.default.fileExists(atPath: bundled.path)
        {
            return bundled
        }
        return Self.devRepoRoot()?.appendingPathComponent("scripts/provision-macos-guest.sh")
    }

    /// The signed `NucleicVMAgent.app` to bake in — bundled under `Resources/macvm/`, or, for a dev
    /// run, the `scripts/build-vm-agent.sh` output (built on demand if absent). `nil` when neither
    /// exists (computer use is then unavailable and the toolchain-only base is still exec-ready).
    func resolveVMAgentApp() -> URL? {
        if let bundled = Bundle.main.resourceURL?
            .appendingPathComponent("macvm/NucleicVMAgent.app"),
            FileManager.default.fileExists(atPath: bundled.path)
        {
            return bundled
        }
        guard let root = Self.devRepoRoot() else { return nil }
        let dist = root.appendingPathComponent("guest/NucleicVMAgent/dist/NucleicVMAgent.app")
        if FileManager.default.fileExists(atPath: dist.path) { return dist }
        // Dev convenience: build it once via the same script the packaging step uses.
        let build = Process()
        build.executableURL = URL(fileURLWithPath: "/bin/bash")
        build.arguments = [root.appendingPathComponent("scripts/build-vm-agent.sh").path]
        build.standardOutput = Pipe()
        build.standardError = Pipe()
        try? build.run()
        build.waitUntilExit()
        return FileManager.default.fileExists(atPath: dist.path) ? dist : nil
    }

    /// The LaunchAgent plist that rides alongside the agent app (same directory as `resolveVMAgentApp`).
    func resolveVMAgentPlist(near app: URL) -> URL? {
        let plist = app.deletingLastPathComponent()
            .appendingPathComponent("xyz.blakeslee.nucleic.vmagent.plist")
        return FileManager.default.fileExists(atPath: plist.path) ? plist : nil
    }

    /// Locate the repo root from this source file (dev/SwiftPM runs only): ascend until
    /// `scripts/provision-macos-guest.sh` is found. `nil` from a shipped app (no source tree).
    static func devRepoRoot() -> URL? {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<6 {
            if FileManager.default.fileExists(
                atPath: dir.appendingPathComponent("scripts/provision-macos-guest.sh").path)
            {
                return dir
            }
            dir = dir.deletingLastPathComponent()
        }
        return nil
    }
}

#if arch(arm64)
extension MacVMEngine {
    /// Run the toolchain/agent provisioning pass on an installed, account-provisioned base and fold
    /// the result into its `bundle.json`. Best-effort on *content* — a SIP-on guest yields an
    /// exec-ready-but-not-computer-use base — and throws only when the guest was unreachable, leaving
    /// the published base intact for a retry (the reentrant "Build again" path).
    func provisionAndFinalize(bundle: MacVMBundle, base: MacVMBaseStatus) async throws {
        baseProgress = MacVMBaseProgress(phase: .provisioning, fraction: nil)
        do {
            // The optional in-guest AX agent is installed only when the user opted into it (the one
            // path that still needs SIP); default computer use is host-side and needs nothing here.
            let result = try await provisionBase(
                bundle: bundle, installAgent: MacVMSettings.axAgentEnabled)
            var status = base
            status.provisioned = result.provisioned
            status.agentInstalled = result.agentInstalled
            status.sipDisabled = result.sipDisabled
            status.axAgentReady = result.axAgentReady
            writeBaseStatus(bundle, status)
            baseProgress = MacVMBaseProgress(phase: .ready, fraction: 1)
        } catch {
            baseProgress = nil
            throw MacVMError.provisionFailed(String(describing: error))
        }
    }

    /// Boot the (installed, account-provisioned) base and run the toolchain + agent provisioning over
    /// SSH. Throws only when the guest can't be reached (boot/DHCP/sshd failure); a provisioner that
    /// runs but can't complete every step (e.g. SIP on ⇒ no TCC grants) returns partial flags rather
    /// than throwing, so the base is still published exec-ready.
    func provisionBase(bundle: MacVMBundle, installAgent: Bool) async throws -> ProvisionResult {
        let user = MacVMSettings.sshUser
        let password = try resolveAgentPassword()
        let publicKey = try ensureSSHKey()
        guard let scriptURL = resolveProvisionScript() else {
            throw MacVMError.provisionFailed(
                "the bundled provision-macos-guest.sh could not be located")
        }

        // ── Stage everything the provisioner reads from one virtiofs-shared directory. The script's
        // "next to the script" discovery then resolves the pubkey (Phase 2) and the app (Phase 7d).
        let fm = FileManager.default
        let stageDir = fm.temporaryDirectory
            .appendingPathComponent("nucleic-provision-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stageDir) }

        try? fm.copyItem(
            at: scriptURL, to: stageDir.appendingPathComponent("provision-macos-guest.sh"))
        try (publicKey + "\n").write(
            to: stageDir.appendingPathComponent("id_ed25519.pub"), atomically: true, encoding: .utf8)

        var agentStaged = false
        if installAgent, let app = resolveVMAgentApp() {
            try? fm.copyItem(at: app, to: stageDir.appendingPathComponent("NucleicVMAgent.app"))
            if let plist = resolveVMAgentPlist(near: app) {
                try? fm.copyItem(
                    at: plist, to: stageDir.appendingPathComponent(plist.lastPathComponent))
            }
            agentStaged = fm.fileExists(
                atPath: stageDir.appendingPathComponent("NucleicVMAgent.app").path)
        }

        // ── Boot the base with the staging share mounted read-only, and wait for SSH.
        let mac = Self.randomMAC()
        let mount = MacVMSpec.Mount(host: stageDir.path, name: "nucleic-provision", readOnly: true)
        let config = try Self.makeConfiguration(
            bundle: bundle, cpus: MacVMSettings.vmCPUs, memoryGiB: MacVMSettings.vmMemoryGiB,
            mac: mac, mounts: [mount])
        let instance = MacVMInstance(configuration: config, label: "base-provision")
        try await instance.start()

        let ip: String
        do {
            ip = try await awaitGuestReady(mac: mac, user: user)
        } catch {
            await instance.stop()
            throw error
        }

        let share = "/Volumes/My Shared Files/nucleic-provision"
        let pq = Self.shQuote(password)

        // 1. Prime passwordless sudo so the multi-minute brew/toolchain install can't stall on a
        //    sudo-timestamp expiry (and the script's non-interactive `sudo` never needs a tty). Ensure
        //    /etc/sudoers actually includes sudoers.d first (guarded, idempotent) so the drop-in is
        //    honored, then write it.
        let primeInner =
            "grep -q 'includedir /private/etc/sudoers.d' /etc/sudoers || "
            + "printf '%s\\n' '@includedir /private/etc/sudoers.d' >> /etc/sudoers; "
            + "printf '%s\\n' '\(user) ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/nucleic-provision; "
            + "chmod 0440 /etc/sudoers.d/nucleic-provision"
        _ = await runKeySSH(
            ip: ip, user: user,
            command: "printf '%s\\n' \(pq) | sudo -S sh -c \(Self.shQuote(primeInner))")

        // 2. Run the provisioner unattended. Phase 7 skips the computer-use TCC writes when SIP is on.
        baseProgress = MacVMBaseProgress(
            phase: installAgent ? .installingAgent : .provisioning, fraction: nil)
        let runCmd =
            "NUCLEIC_AGENT_PW=\(pq) NUCLEIC_PROVISION_NO_SHUTDOWN=1 /bin/bash "
            + "\(Self.shQuote("\(share)/provision-macos-guest.sh")) "
            + "\(Self.shQuote("\(share)/id_ed25519.pub")) \(pq)"
        let (provCode, _) = await runKeySSH(ip: ip, user: user, command: runCmd)
        let provisioned = provCode == 0

        // 3. Read back the computer-use readiness the script could only partially guarantee.
        baseProgress = MacVMBaseProgress(phase: .finalizing, fraction: nil)
        let tccDB = "/Library/Application Support/com.apple.TCC/TCC.db"
        let tccQuery =
            "SELECT count(*) FROM access WHERE service IN "
            + "('kTCCServiceScreenCapture','kTCCServiceAccessibility','kTCCServicePostEvent') "
            + "AND auth_value=2;"
        let statusCmd =
            "SIP=$(csrutil status 2>/dev/null | grep -qi disabled && echo 1 || echo 0); "
            + "APP=$(test -d /Applications/NucleicVMAgent.app && echo 1 || echo 0); "
            + "LA=$(test -f /Library/LaunchAgents/xyz.blakeslee.nucleic.vmagent.plist && echo 1 || echo 0); "
            + "TCC=$(printf '%s\\n' \(pq) | sudo -S sqlite3 \(Self.shQuote(tccDB)) "
            + "\(Self.shQuote(tccQuery)) 2>/dev/null || echo 0); "
            + "echo \"SIP=$SIP APP=$APP LA=$LA TCC=$TCC\""
        let (_, statusOut) = await runKeySSH(ip: ip, user: user, command: statusCmd)
        let flags = Self.parseProvisionStatus(statusOut)

        // 4. Remove the passwordless-sudo drop-in (never ship it in the golden base) and power off
        //    cleanly. Both `sudo -S` calls pipe the password so they work whether or not the drop-in
        //    still applies — after the `rm`, the shutdown needs the password again.
        _ = await runKeySSH(
            ip: ip, user: user,
            command: "printf '%s\\n' \(pq) | sudo -S rm -f /etc/sudoers.d/nucleic-provision; "
                + "printf '%s\\n' \(pq) | sudo -S shutdown -h now")
        await instance.awaitStopped(timeout: 90)

        let agentInstalled = agentStaged && flags.agentApp && flags.launchAgent
        let axAgentReady = agentInstalled && flags.sipDisabled && flags.tccCount >= 3
        return ProvisionResult(
            provisioned: provisioned, agentInstalled: agentInstalled,
            sipDisabled: flags.sipDisabled, axAgentReady: axAgentReady)
    }

    /// Run one command in the guest over SSH with the host identity key (the account is already
    /// key-authorized here), returning its exit code + captured stdout. Async/`ChildProcess`-based so
    /// a multi-minute provisioner run never blocks the engine actor; both streams are drained so a
    /// chatty install can't deadlock on a full pipe. SSH's `ServerAliveInterval` tears down a hung
    /// guest on its own, so no separate timeout is needed on this one-time path.
    func runKeySSH(ip: String, user: String, command: String) async -> (code: Int32, output: String) {
        let args = Self.sshArgs(
            ip: ip, user: user, keyPath: sshKeyURL.path, remoteCommand: command)
        guard let handle = try? ChildProcess(spec: ProcessSpec(
            executable: "/usr/bin/ssh", args: args, cwd: NSTemporaryDirectory(), stdinMode: .closed))
        else { return (-1, "") }
        async let outLines = Self.drainLines(handle.stdoutLines)
        async let errLines = Self.drainLines(handle.stderrLines)  // drain to avoid a stalled pipe
        let output = await outLines
        _ = await errLines
        let code = await handle.wait()
        return (code, output)
    }

    /// Join a line stream into one string (capped so a runaway install log can't balloon memory).
    private static func drainLines(
        _ stream: AsyncThrowingStream<Data, Error>, cap: Int = 256 * 1024
    ) async -> String {
        var lines: [String] = []
        var bytes = 0
        do {
            for try await line in stream where bytes < cap {
                lines.append(String(decoding: line, as: UTF8.self))
                bytes += line.count + 1
            }
        } catch { /* stream ended on error — return what we have */ }
        return lines.joined(separator: "\n")
    }
}
#endif
