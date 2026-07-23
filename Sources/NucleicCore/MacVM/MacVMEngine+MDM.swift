import Foundation
import NucleicMDM

// Host-side orchestration for the Nucleic MDM plane (docs/MACOS_VM_MDM.md §4). These are the reusable
// building blocks the provisioning flow (Mode A) and the live-clone push path (Mode B) call. The MDM
// *protocol* server, CA, and artifact generation live in the `NucleicMDM` module; this file wires them
// to a running guest via the existing transports — `run(name:command:…)` (vsock exec) for in-guest
// shell, and the `MacVMSurfaceHost` for the one GUI approval click. Everything here is Darwin-only in
// effect (it drives `NucleicMDMServer`, which is `#if canImport(Network)`).
//
// NOT unit-testable without a live guest — the guest-side enroll, the UAMDM GUI approval, and the
// no-APNs drain are the P0 hardware spike (§8). The pieces they compose (CA, PKCS#12, the protocol
// server + queue) ARE covered by `NucleicMDMTests`.
extension MacVMEngine {
    /// Outcome of an enrollment or push attempt, with a captured log for the provisioning STATUS line
    /// and the settings panel.
    public struct MDMOutcome: Sendable {
        public var enrolled: Bool
        public var profilesInstalled: Int
        public var log: [String]
    }

    public enum MDMOrchestrationError: Error, CustomStringConvertible {
        case guestCommandFailed(String)
        case enrollmentNotApproved(String)
        case missingPolicyAssets([String])
        case drainTimedOut(pending: Int)
        public var description: String {
            switch self {
            case .guestCommandFailed(let s): return "MDM guest step failed: \(s)"
            case .enrollmentNotApproved(let s): return "MDM enrollment not approved: \(s)"
            case .missingPolicyAssets(let names):
                return "required MDM policy assets are missing: \(names.joined(separator: ", "))"
            case .drainTimedOut(let p): return "MDM command drain timed out with \(p) still queued"
            }
        }
    }

    /// Profiles that make the ordinary VM-agent path non-interactive. Keep this list small: these
    /// policies are installed into every golden base, unlike optional semantic-AX declarations.
    static let builtInMDMPolicyProfileNames = [
        "nucleic-vmagent-fda.mobileconfig",
        "nucleic-suppress-notifications.mobileconfig",
    ]

    /// Resolve the complete built-in policy set from a packaged app first, then the source tree for
    /// SwiftPM/development runs. A partial set is never accepted: silently omitting one policy would
    /// turn a deterministic build failure back into a GUI prompt later in provisioning.
    static func builtInMDMPolicyProfileURLs(
        bundleResourceURL: URL?, devRepoRoot: URL?
    ) -> [URL]? {
        let fm = FileManager.default
        let candidateDirectories = [
            bundleResourceURL?.appendingPathComponent("macvm", isDirectory: true),
            devRepoRoot?.appendingPathComponent("scripts/macos-notification-fix", isDirectory: true),
        ]
        for directory in candidateDirectories.compactMap({ $0 }) {
            let urls = builtInMDMPolicyProfileNames.map { directory.appendingPathComponent($0) }
            if urls.allSatisfy({ fm.isReadableFile(atPath: $0.path) }) { return urls }
        }
        return nil
    }

    /// Load the exact policy payloads to queue during Mode A enrollment.
    func resolveBuiltInMDMPolicyProfiles() throws -> [Data] {
        guard let urls = Self.builtInMDMPolicyProfileURLs(
            bundleResourceURL: Bundle.main.resourceURL,
            devRepoRoot: Self.devRepoRoot())
        else {
            throw MDMOrchestrationError.missingPolicyAssets(Self.builtInMDMPolicyProfileNames)
        }
        return try urls.map { try Data(contentsOf: $0) }
    }

    // MARK: - Mode A — enroll the base at build time

    /// Enroll the running base guest in the local MDM and install `profiles`, then verify — the Mode A
    /// path invoked as a provisioning phase before the base is sealed (docs/MACOS_VM_MDM.md §4).
    ///
    /// Steps: stage the CA/profile/enroll-script into `shareDir` (the virtiofs provision share) →
    /// start the host MDM server (queue pre-loaded, so the device's post-`TokenUpdate` poll drains it
    /// with no APNs) → run `mdm-enroll.sh` in the guest (trust CA, pin `/etc/hosts`, open the profile)
    /// → drive the System Settings approval via `surface` → wait for the queue to drain → verify with
    /// `profiles`. `hostBindAddress` is the host's vmnet-facing address the guest reaches (the gateway).
    public func enrollBaseInMDM(
        name: String,
        shareDir: URL,
        hostBindAddress: String,
        profiles: [Data],
        surface: any MacVMSurfaceHost,
        controller: MDMServerController? = nil,
        approvalTimeout: TimeInterval = 120
    ) async throws -> MDMOutcome {
        var log: [String] = []
        let controller = try controller ?? MDMServerController.makeFresh()

        // Stage artifacts into the share and pre-queue the profiles.
        try controller.stageArtifacts(into: shareDir)
        await controller.queueInstallProfiles(profiles)
        log.append("staged MDM artifacts into \(shareDir.lastPathComponent); queued \(profiles.count) profile(s)")

        // Start the server on the vmnet-facing address (+ IP SAN so the cert also matches the raw IP).
        let server = controller.makeServer(log: { line in NSLog("[mdm] %@", line) })
        let ipSANs = hostBindAddress == "127.0.0.1" ? [] : [hostBindAddress]
        _ = try await server.start(host: hostBindAddress, ipSANs: ipSANs)
        defer { Task { await server.stop() } }
        log.append("MDM server listening on \(hostBindAddress):\(controller.config.port)")

        // Run the guest enroll step (root; trusts the CA, pins /etc/hosts, opens the profile). This
        // runs through the agent on a normally-booted guest, where the provision share is reachable at
        // its automount path (the base build's space-free `provisionMountPoint` is specific to the
        // HID-driven bootstrap and is unmounted before the base is sealed).
        let scriptGuestPath =
            Self.guestSharePath(os: .macOS, name: Self.provisionShareName)
            + "/\(MDMServerController.Artifact.enrollScript)"
        let enroll = try await run(
            name: name, command: "sudo /bin/bash \(Self.shQuote(scriptGuestPath))",
            workdir: nil)
        guard enroll.exitCode == 0, enroll.stdout.contains("MDM_ENROLL_STAGED") else {
            throw MDMOrchestrationError.guestCommandFailed(
                "mdm-enroll.sh exit \(enroll.exitCode): \(enroll.stderr.suffix(400))")
        }
        log.append("guest enroll staged (CA trusted, /etc/hosts pinned, profile opened)")

        // Drive the UAMDM approval through System Settings ▸ Device Management (spike §8.3).
        try await approveEnrollmentViaComputerUse(name: name, surface: surface)
        log.append("drove System Settings enrollment approval")

        // Wait for the device's post-TokenUpdate poll to drain the queue (no APNs).
        let drained = await waitForDrain(controller: controller, timeout: approvalTimeout)
        guard drained else {
            let pending = await controller.queue.pendingCount
            throw MDMOrchestrationError.drainTimedOut(pending: pending)
        }
        let installed = await controller.queue.acknowledgedCount
        log.append("drained \(installed) InstallProfile command(s)")

        // Verify enrollment + installed profiles from the guest's own view.
        let enrolled = await verifyEnrolled(name: name)
        log.append(enrolled ? "profiles status: User Approved" : "WARNING: enrollment not User-Approved")
        return MDMOutcome(enrolled: enrolled, profilesInstalled: installed, log: log)
    }

    // MARK: - Mode B — push to a live clone

    /// Push (install) `profiles` to a *running* session clone without rebuilding the base
    /// (docs/MACOS_VM_MDM.md §4, Mode B). The clone is already enrolled (it inherited the base's
    /// identity), so this re-pins `/etc/hosts` to the current gateway, starts the server with the
    /// commands queued, nudges `mdmclient` to check in over the exec channel, and waits for the drain.
    public func pushProfilesToClone(
        name: String,
        profiles: [Data],
        controller: MDMServerController,
        hostBindAddress: String,
        timeout: TimeInterval = 90
    ) async throws -> MDMOutcome {
        var log: [String] = []
        await controller.queue.enqueue(profiles.map { MDMCommand.installProfile($0) })

        let server = controller.makeServer(log: { line in NSLog("[mdm] %@", line) })
        let ipSANs = hostBindAddress == "127.0.0.1" ? [] : [hostBindAddress]
        _ = try await server.start(host: hostBindAddress, ipSANs: ipSANs)
        defer { Task { await server.stop() } }

        // Re-pin the server DNS name to the current gateway (the clone's vmnet subnet may differ).
        let pin = """
            GW=$(route -n get default 2>/dev/null | awk '/gateway:/{print $2}'); \
            sudo sed -i '' "/[[:space:]]\(controller.config.serverDNSName)$/d" /etc/hosts 2>/dev/null; \
            printf '%s %s\\n' "$GW" "\(controller.config.serverDNSName)" | sudo tee -a /etc/hosts >/dev/null
            """
        _ = try await run(name: name, command: pin, workdir: nil)
        log.append("re-pinned \(controller.config.serverDNSName) to the clone's gateway")

        // Nudge mdmclient to check in (the APNs replacement).
        let nudge = await nudgeMDMCheckIn(name: name)
        log.append("mdmclient nudge: \(nudge)")

        let drained = await waitForDrain(controller: controller, timeout: timeout)
        guard drained else {
            throw MDMOrchestrationError.drainTimedOut(pending: await controller.queue.pendingCount)
        }
        let installed = await controller.queue.acknowledgedCount
        log.append("drained \(installed) InstallProfile command(s)")
        return MDMOutcome(enrolled: true, profilesInstalled: installed, log: log)
    }

    // MARK: - Guest-side helpers

    /// Nudge `mdmclient` to poll for commands. There is no single documented trigger, so try a small
    /// candidate list and report which (if any) returned cleanly — the §8.2 spike narrows this to the
    /// one stable trigger on macOS 27.
    func nudgeMDMCheckIn(name: String) async -> String {
        let candidates = [
            // Documented-ish: renew the enrollment (forces a check-in on modern macOS).
            "sudo profiles renew -type enrollment",
            // Kick the daemon so it reconnects and polls.
            "sudo launchctl kickstart -k system/com.apple.mdmclient.daemon",
        ]
        for cmd in candidates {
            if let result = try? await run(name: name, command: cmd, workdir: nil),
               result.exitCode == 0
            {
                return "ok via `\(cmd)`"
            }
        }
        return "no candidate trigger succeeded (spike §8.2)"
    }

    /// Whether the guest reports User-Approved MDM enrollment.
    func verifyEnrolled(name: String) async -> Bool {
        guard let result = try? await run(
            name: name, command: "profiles status -type enrollment", workdir: nil)
        else { return false }
        let text = (result.stdout + result.stderr).lowercased()
        return text.contains("user approved") || text.contains("mdm enrollment: yes")
    }

    /// Poll the queue until it drains or the deadline passes.
    private func waitForDrain(controller: MDMServerController, timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await controller.queue.isDrained { return true }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return await controller.queue.isDrained
    }

    /// Drive System Settings ▸ General ▸ Device Management to Install the pending profile and confirm
    /// (UAMDM). This is deliberately minimal + version-sensitive — the exact click/keyboard sequence on
    /// macOS 27 is the §8.3 hardware spike. Uses the same synthesized-HID surface the provisioning
    /// bootstrap already uses to launch Terminal.
    private func approveEnrollmentViaComputerUse(
        name: String, surface: any MacVMSurfaceHost
    ) async throws {
        // Open the Profiles/Device Management pane directly, then let the operator-recorded sequence
        // (filled in during the spike) click Install ▸ enter the admin password ▸ confirm.
        _ = try? await run(
            name: name,
            command: "open 'x-apple.systempreferences:com.apple.preferences.configurationprofiles'",
            workdir: nil)
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        // Placeholder approval sequence — REPLACE with the spike-verified coordinates/keys (§8.3).
        // The pending profile appears in the pane; double-clicking it opens the Install sheet.
        await surface.send(name: name, .key(chord: "return"))
    }
}
