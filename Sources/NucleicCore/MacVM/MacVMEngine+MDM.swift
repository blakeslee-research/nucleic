import CoreGraphics
import Foundation
import NucleicMDM
import Security

/// Guest execution target for MDM orchestration. Base-maintenance VMs are intentionally absent from
/// the ordinary `live` registry, so Mode A must be able to address their instance directly.
private enum MDMGuestTarget: Sendable {
    case registered(name: String)
    #if arch(arm64)
    case instance(MacVMInstance, name: String)
    #endif

    var name: String {
        switch self {
        case .registered(let name): return name
        #if arch(arm64)
        case .instance(_, let name): return name
        #endif
        }
    }
}

// Host-side orchestration for the Nucleic MDM plane (docs/MACOS_VM_MDM.md §4). These are the reusable
// building blocks the provisioning flow (Mode A) and the live-clone push path (Mode B) call. The MDM
// *protocol* server, CA, and artifact generation live in the `NucleicMDM` module; this file wires them
// to a running guest via the existing vsock exec transport (registered clone or direct maintenance
// instance), and the `MacVMSurfaceHost` for GUI approval. Everything here is Darwin-only in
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

    enum BaseMDMPolicyAction: Equatable {
        case enroll
        case update
        case orphanedEnrollment
    }

    /// Decide without mutating host state. In particular, an enrolled guest with no persisted identity
    /// must be rejected before `loadOrCreateMDMController` could write an unrelated replacement CA.
    static func baseMDMPolicyAction(
        guestEnrolled: Bool, persistedStateExists: Bool
    ) -> BaseMDMPolicyAction {
        if guestEnrolled { return persistedStateExists ? .update : .orphanedEnrollment }
        return .enroll
    }

    /// Which SecurityAgent password sheet the flow is answering. The two appear at different points
    /// and must each be answered exactly once — the enroll flow raises two prompts, not one, so a
    /// single "credentials already submitted" latch would leave the second unanswered.
    enum AuthKind: Equatable, Sendable {
        /// `security add-trusted-cert` modifying System certificate trust settings (docs §8.0). Raised
        /// first, before any profile is queued, with an "Update Settings" submit button.
        case certificateTrust
        /// Installing the enrollment profile itself ("… is trying to modify your system settings").
        case profileInstall
    }

    /// The only UI states Mode A is allowed to act on. Every actionable case carries a bounding box
    /// produced from the current framebuffer; `unknown` means no input may be sent.
    enum UAMDMApprovalAction: Equatable {
        case openEnrollmentProfile(CGRect)
        case install(CGRect)
        case authenticate(kind: AuthKind, passwordLabel: CGRect, submit: CGRect)
        case installed
        case unknown
    }

    /// Classify OCR lines from System Settings / SecurityAgent. Still deliberately strict about *when*
    /// a password may be typed — a recognized intent phrase, a `Password` label, and a submit control
    /// must all be present in the same capture — but no longer keyed on the account short name: the
    /// live macOS 27 sheets show the account's *full* name ("Nucleic Agent"), so matching the short
    /// name (`agent`) was both unnecessary and fragile (finding 5). The at-most-once-per-kind guard in
    /// the caller, plus the required Password+submit pairing here, remain the safety boundary against
    /// typing into an unrelated sheet. English-only recognition is a known limitation; another locale
    /// safely yields `unknown` rather than speculative input.
    static func uamdmApprovalAction(
        in lines: [(text: String, box: CGRect)]
    ) -> UAMDMApprovalAction {
        let normalized = lines.map {
            (text: $0.text.trimmingCharacters(in: .whitespacesAndNewlines), box: $0.box)
        }
        func exact(_ text: String) -> [CGRect] {
            normalized.filter { $0.text == text }.map(\.box)
        }
        // Context phrases are matched against ALL lines joined in reading order, NOT line by line:
        // Vision emits one observation per *rendered* line, so a sheet's sentence wraps across several
        // ("System Certificate Trust" / "Settings.") and a per-line substring test misses it — which
        // is exactly why every frame of the first surface run classified `unknown` while the trust
        // sheet sat on screen unanswered. `exact` stays per-line, since it locates click targets.
        let joined = normalized.map(\.text).joined(separator: " ")
        func contains(_ fragment: String) -> Bool {
            joined.localizedCaseInsensitiveContains(fragment)
        }
        func lowest(_ boxes: [CGRect]) -> CGRect? {
            boxes.min { $0.midY < $1.midY }
        }

        if contains("Nucleic MDM Enrollment"),
           !exact("Installed").isEmpty || contains("This profile is installed")
        {
            return .installed
        }

        // Certificate-trust SecurityAgent sheet (from `security add-trusted-cert`). Checked before the
        // install sheet because it appears first and carries its own submit label. "Certificate Trust"
        // stays intact on one OCR line even when the full sentence wraps.
        let trustContext = contains("Certificate Trust") || contains("System Certificate")
        if trustContext, contains("password"),
           let password = lowest(exact("Password")),
           let submit = lowest(exact("Update Settings") + exact("Update"))
        {
            return .authenticate(kind: .certificateTrust, passwordLabel: password, submit: submit)
        }

        // Profile-install SecurityAgent sheet. The exact intent wording is not yet observed on macOS
        // 27 (the flow has never reached it), so accept the known phrasings — "… modify your system
        // settings" and the profile-specific "… install a new configuration profile" — with the
        // Password label + submit pairing (below) as the real safety gate. `.profileInstall` is only
        // reachable after `.certificateTrust`, and the caller answers each kind once.
        let installAuthContext = contains("Enter your password")
            && (contains("modify your system settings")
                || contains("configuration profile")
                || contains("install a new"))
        if installAuthContext,
           let password = lowest(exact("Password")),
           let submit = lowest(
            exact("Modify Settings") + exact("Install") + exact("OK") + exact("Update Settings"))
        {
            return .authenticate(kind: .profileInstall, passwordLabel: password, submit: submit)
        }

        let enrollmentContext = contains("Nucleic MDM Enrollment")
            || contains("Nucleic Device Management")
            || (contains("Device Management") && contains("Nucleic"))
        if enrollmentContext,
           let install = lowest(exact("Install") + exact("Install…") + exact("Install..."))
        {
            return .install(install)
        }
        if let profile = lowest(exact("Nucleic MDM Enrollment")) {
            return .openEnrollmentProfile(profile)
        }
        return .unknown
    }

    public enum MDMOrchestrationError: Error, CustomStringConvertible {
        case guestCommandFailed(String)
        case enrollmentNotApproved(String)
        case missingPolicyAssets([String])
        case invalidPolicyProfile(String)
        case orphanedEnrollment(String)
        case policyCommandsFailed([String: String])
        case profilesMissing([String])
        case drainTimedOut(pending: Int)
        public var description: String {
            switch self {
            case .guestCommandFailed(let s): return "MDM guest step failed: \(s)"
            case .enrollmentNotApproved(let s): return "MDM enrollment not approved: \(s)"
            case .missingPolicyAssets(let names):
                return "required MDM policy assets are missing: \(names.joined(separator: ", "))"
            case .invalidPolicyProfile(let detail):
                return "invalid MDM policy profile: \(detail)"
            case .orphanedEnrollment(let detail):
                return "the guest MDM enrollment has no matching host identity: \(detail)"
            case .policyCommandsFailed(let statuses):
                let summary = statuses.keys.sorted().map { "\($0)=\(statuses[$0]!)" }
                    .joined(separator: ", ")
                return "MDM policy commands did not all acknowledge: \(summary)"
            case .profilesMissing(let identifiers):
                return "MDM reported success but required profiles are missing: "
                    + identifiers.joined(separator: ", ")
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

    /// Extract the top-level identifiers that must appear in the guest's configuration inventory.
    /// Payload UUIDs and nested payload identifiers are intentionally not accepted as substitutes.
    static func configurationProfileIdentifiers(in profiles: [Data]) throws -> [String] {
        try profiles.enumerated().map { index, data in
            let dictionary: [String: Any]
            do { dictionary = try MDMPlist.parse(data) }
            catch {
                throw MDMOrchestrationError.invalidPolicyProfile(
                    "profile \(index + 1) is not a property-list dictionary: \(error)")
            }
            guard dictionary["PayloadType"] as? String == "Configuration",
                  let identifier = dictionary["PayloadIdentifier"] as? String,
                  !identifier.isEmpty
            else {
                throw MDMOrchestrationError.invalidPolicyProfile(
                    "profile \(index + 1) has no top-level Configuration PayloadIdentifier")
            }
            return identifier
        }
    }

    /// Rewrite PPPC entries to the designated requirement of the exact agent bundle this build will
    /// install. Release agents retain their stable Developer ID chain; ad-hoc development agents get
    /// their actual requirement instead of silently receiving a profile for an unrelated Team ID.
    static func policyProfiles(
        _ profiles: [Data], agentCodeRequirement: String
    ) throws -> [Data] {
        var replacements = 0
        let rewritten = try profiles.map { data -> Data in
            var root = try MDMPlist.parse(data)
            guard var content = root["PayloadContent"] as? [[String: Any]] else { return data }
            var changed = false
            for payloadIndex in content.indices {
                guard content[payloadIndex]["PayloadType"] as? String
                        == "com.apple.TCC.configuration-profile-policy",
                      var services = content[payloadIndex]["Services"] as? [String: Any]
                else { continue }
                for service in ["SystemPolicyAllFiles", "SystemPolicyNetworkVolumes"] {
                    guard var entries = services[service] as? [[String: Any]] else { continue }
                    for entryIndex in entries.indices
                    where entries[entryIndex]["Identifier"] as? String
                        == "xyz.blakeslee.nucleic.vmagent"
                    {
                        entries[entryIndex]["CodeRequirement"] = agentCodeRequirement
                        replacements += 1
                        changed = true
                    }
                    services[service] = entries
                }
                content[payloadIndex]["Services"] = services
            }
            guard changed else { return data }
            root["PayloadContent"] = content
            return try PropertyListSerialization.data(
                fromPropertyList: root, format: .xml, options: 0)
        }
        guard replacements == 2 else {
            throw MDMOrchestrationError.invalidPolicyProfile(
                "expected exactly two VM-agent PPPC entries, rewrote \(replacements)")
        }
        return rewritten
    }

    /// Read the same designated requirement TCC evaluates, directly from the staged code object.
    /// Using Security.framework avoids spawning and scraping `codesign`, which can be unavailable to
    /// the packaged app even though its own nested agent has a valid signature.
    static func designatedRequirement(forAgentAt app: URL) -> String? {
        let flags = SecCSFlags(rawValue: 0)
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, flags, &staticCode) == errSecSuccess,
              let staticCode
        else { return nil }

        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(staticCode, flags, &requirement) == errSecSuccess,
              let requirement
        else { return nil }

        var text: CFString?
        guard SecRequirementCopyString(requirement, flags, &text) == errSecSuccess,
              let text
        else { return nil }
        let value = text as String
        return value.isEmpty ? nil : value
    }

    /// Load the exact policy payloads to queue during Mode A enrollment, bound to the actual agent.
    func resolveBuiltInMDMPolicyProfiles() throws -> [Data] {
        guard let urls = Self.builtInMDMPolicyProfileURLs(
            bundleResourceURL: Bundle.main.resourceURL,
            devRepoRoot: Self.devRepoRoot())
        else {
            throw MDMOrchestrationError.missingPolicyAssets(Self.builtInMDMPolicyProfileNames)
        }
        guard let agent = resolveVMAgentApp(),
              let requirement = Self.designatedRequirement(forAgentAt: agent),
              !requirement.isEmpty
        else {
            throw MDMOrchestrationError.invalidPolicyProfile(
                "could not derive the staged VM agent's designated code requirement")
        }
        return try Self.policyProfiles(
            urls.map { try Data(contentsOf: $0) }, agentCodeRequirement: requirement)
    }

    /// Load the identity already associated with this base, or create it exactly once. A corrupt or
    /// unsupported state file is fatal: replacing it would orphan the enrollment baked into the VM.
    func loadOrCreateMDMController(for bundle: MacVMBundle) throws -> MDMServerController {
        if FileManager.default.fileExists(atPath: bundle.mdmStateURL.path) {
            return try MDMServerController.loadPersistedState(from: bundle.mdmStateURL)
        }
        let controller = try MDMServerController.makeFresh()
        try controller.writePersistedState(to: bundle.mdmStateURL)
        return controller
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
        bundle: MacVMBundle,
        shareDir: URL,
        hostBindAddress: String,
        profiles: [Data],
        surface: any MacVMSurfaceHost,
        controller: MDMServerController? = nil,
        approvalTimeout: TimeInterval = 300
    ) async throws -> MDMOutcome {
        try await enrollBaseInMDM(
            target: .registered(name: name), bundle: bundle, shareDir: shareDir,
            hostBindAddress: hostBindAddress, profiles: profiles, surface: surface,
            controller: controller, approvalTimeout: approvalTimeout)
    }

    #if arch(arm64)
    /// Mode A entry point for the base-maintenance VM, which is not present in the session registry.
    func enrollBaseInMDM(
        instance: MacVMInstance,
        name: String,
        bundle: MacVMBundle,
        shareDir: URL,
        hostBindAddress: String,
        profiles: [Data],
        surface: any MacVMSurfaceHost,
        controller: MDMServerController? = nil,
        approvalTimeout: TimeInterval = 300
    ) async throws -> MDMOutcome {
        try await enrollBaseInMDM(
            target: .instance(instance, name: name), bundle: bundle, shareDir: shareDir,
            hostBindAddress: hostBindAddress, profiles: profiles, surface: surface,
            controller: controller, approvalTimeout: approvalTimeout)
    }
    #endif

    #if arch(arm64)
    /// Install or update the base policy without ever enrolling twice. Guest enrollment status is the
    /// source of truth; persisted host state is mandatory before updating an existing enrollment.
    func applyBaseMDMPolicies(
        instance: MacVMInstance,
        name: String,
        bundle: MacVMBundle,
        shareDir: URL,
        hostBindAddress: String? = nil,
        profiles: [Data],
        surface: any MacVMSurfaceHost,
        approvalTimeout: TimeInterval = 300
    ) async throws -> MDMOutcome {
        let target = MDMGuestTarget.instance(instance, name: name)
        let bindAddress: String
        if let hostBindAddress {
            bindAddress = hostBindAddress
        } else {
            bindAddress = try await discoverMDMHostBindAddress(target: target)
        }
        let stateExists = FileManager.default.fileExists(atPath: bundle.mdmStateURL.path)
        let enrolled = await verifyEnrolled(target: target)
        switch Self.baseMDMPolicyAction(
            guestEnrolled: enrolled, persistedStateExists: stateExists)
        {
        case .orphanedEnrollment:
            throw MDMOrchestrationError.orphanedEnrollment(
                "the guest reports User Approved, but \(bundle.mdmStateURL.path) is absent; "
                    + "refusing to replace its CA or attempt a second enrollment")
        case .update:
            let controller = try loadOrCreateMDMController(for: bundle)
            return try await pushProfiles(
                target: target, profiles: profiles, controller: controller,
                hostBindAddress: bindAddress, timeout: approvalTimeout, baseBundle: bundle)
        case .enroll:
            let controller = try loadOrCreateMDMController(for: bundle)
            return try await enrollBaseInMDM(
                target: target, bundle: bundle, shareDir: shareDir,
                hostBindAddress: bindAddress, profiles: profiles, surface: surface,
                controller: controller, approvalTimeout: approvalTimeout)
        }
    }
    #endif

    private func enrollBaseInMDM(
        target: MDMGuestTarget,
        bundle: MacVMBundle,
        shareDir: URL,
        hostBindAddress: String,
        profiles: [Data],
        surface: any MacVMSurfaceHost,
        controller: MDMServerController?,
        approvalTimeout: TimeInterval
    ) async throws -> MDMOutcome {
        var log: [String] = []
        let controller = try controller ?? loadOrCreateMDMController(for: bundle)
        // One evidence directory for the whole attempt. Every step note below is mirrored into its
        // transcript alongside the server's protocol lines, so a failure can be read as one ordered
        // story instead of correlating an error string against the unified log by hand.
        let recorder = MDMDiagnosticsRecorder(bundle: bundle, label: "enroll")
        func step(_ line: String) {
            log.append(line)
            recorder?.note(line)
        }

        // Stage artifacts into the share and pre-queue the profiles.
        try controller.stageArtifacts(into: shareDir)
        let commandUUIDs = await controller.queueInstallProfiles(profiles)
        step("staged MDM artifacts into \(shareDir.lastPathComponent); queued \(profiles.count) profile(s)")

        // Start the server on the vmnet-facing address (+ IP SAN so the cert also matches the raw IP).
        let server = controller.makeServer(log: recorder?.protocolLogSink ?? Self.mdmUnifiedLogSink)
        let ipSANs = hostBindAddress == "127.0.0.1" ? [] : [hostBindAddress]
        _ = try await server.start(host: hostBindAddress, ipSANs: ipSANs)
        defer { Task { await server.stop() } }
        step("MDM server listening on \(hostBindAddress):\(controller.config.port)")

        // Run the guest enroll step (root; trusts the CA, pins /etc/hosts, opens the profile). This
        // runs through the agent on a normally-booted guest, where the provision share is reachable at
        // its automount path. Mode A addresses the maintenance instance directly because base VMs
        // deliberately never enter the ordinary session registry.
        let scriptGuestPath =
            Self.guestSharePath(os: .macOS, name: Self.provisionShareName)
            + "/\(MDMServerController.Artifact.enrollScript)"
        // Run the enroll script as the console (agent) user, NOT under `sudo bash`: `open` must
        // register the profile for the console user's System Settings, and its privileged steps
        // self-elevate via passwordless sudo (see MDMServerController.enrollScript).
        let enroll = try await runMDMGuest(
            target, command: "/bin/bash \(Self.shQuote(scriptGuestPath))")
        // The enroll script narrates its progress (gateway discovery, hosts pin, CA trust) on stdout,
        // so a failure message built from stderr alone discards the half that says how far it got —
        // and the "exit 0 but no marker" case discards all of it.
        recorder?.note(
            "mdm-enroll.sh exit \(enroll.exitCode)\n"
                + Self.indentedGuestOutput(stdout: enroll.stdout, stderr: enroll.stderr))
        guard enroll.exitCode == 0, enroll.stdout.contains("MDM_ENROLL_STAGED") else {
            throw MDMOrchestrationError.guestCommandFailed(
                "mdm-enroll.sh exit \(enroll.exitCode) (marker "
                    + "\(enroll.stdout.contains("MDM_ENROLL_STAGED") ? "present" : "absent")): "
                    + Self.boundedGuestOutput(stdout: enroll.stdout, stderr: enroll.stderr))
        }
        step("guest enroll staged (CA trusted, /etc/hosts pinned, profile opened)")

        // Drive the UAMDM approval through System Settings ▸ Device Management (spike §8.3).
        try await approveEnrollmentViaComputerUse(
            target: target, bundle: bundle, surface: surface, recorder: recorder,
            approvalTimeout: approvalTimeout)
        step("drove System Settings enrollment approval")

        // The enroll script backgrounded the CA-trust + open so the surface could answer the trust
        // prompt; its sentinel (host-visible on the same share) records whether add-trusted-cert
        // actually succeeded. Best-effort diagnostics only — the authoritative gate is verify below.
        if let sentinel = try? String(
            contentsOf: shareDir.appendingPathComponent(
                MDMServerController.Artifact.enrollDoneSentinel), encoding: .utf8)
        {
            step("enroll trust sentinel: \(sentinel.trimmingCharacters(in: .whitespacesAndNewlines))")
        } else {
            recorder?.note(
                "enroll trust sentinel not present yet — add-trusted-cert may still be blocked on its "
                    + "prompt, or the detached block did not complete")
        }

        // Wait for the device's post-TokenUpdate poll to drain the queue (no APNs).
        let drained = await waitForDrain(controller: controller, timeout: approvalTimeout)
        guard drained else {
            let pending = await controller.queue.pendingCount
            recorder?.note("drain timed out with \(pending) command(s) still queued")
            throw MDMOrchestrationError.drainTimedOut(pending: pending)
        }
        let installed = try await acknowledgedProfileCount(
            commandUUIDs: commandUUIDs, controller: controller)
        step("acknowledged \(installed) InstallProfile command(s)")

        // Verify enrollment + exact installed profile identifiers from the guest's own view.
        let enrolled = await verifyEnrolled(target: target)
        guard enrolled else {
            throw MDMOrchestrationError.enrollmentNotApproved(
                "`profiles status -type enrollment` did not report User Approved")
        }
        step("profiles status: User Approved")
        let requiredIdentifiers = try Self.configurationProfileIdentifiers(in: profiles)
        let missingIdentifiers = try await missingInstalledProfileIdentifiers(
            target: target, requiredIdentifiers: requiredIdentifiers)
        guard missingIdentifiers.isEmpty else {
            throw MDMOrchestrationError.profilesMissing(missingIdentifiers)
        }
        step("verified installed profiles: \(requiredIdentifiers.joined(separator: ", "))")
        // Persist identifiers only after both MDM acknowledgements and the guest inventory agree.
        try controller.withProfileIdentifiers(requiredIdentifiers)
            .writePersistedState(to: bundle.mdmStateURL)
        return MDMOutcome(enrolled: true, profilesInstalled: installed, log: log)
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
        try await pushProfiles(
            target: .registered(name: name), profiles: profiles, controller: controller,
            hostBindAddress: hostBindAddress, timeout: timeout, baseBundle: nil)
    }

    private func pushProfiles(
        target: MDMGuestTarget,
        profiles: [Data],
        controller: MDMServerController,
        hostBindAddress: String,
        timeout: TimeInterval,
        baseBundle: MacVMBundle?
    ) async throws -> MDMOutcome {
        var log: [String] = []
        // A base-policy update records evidence beside the base like enrollment does; a Mode B push to
        // a live clone has no base bundle to write into, so it keeps the unified-log-only sink.
        let recorder = baseBundle.flatMap { MDMDiagnosticsRecorder(bundle: $0, label: "push") }
        func step(_ line: String) {
            log.append(line)
            recorder?.note(line)
        }
        let commandUUIDs = await controller.queueInstallProfiles(profiles)

        let server = controller.makeServer(log: recorder?.protocolLogSink ?? Self.mdmUnifiedLogSink)
        let ipSANs = hostBindAddress == "127.0.0.1" ? [] : [hostBindAddress]
        _ = try await server.start(host: hostBindAddress, ipSANs: ipSANs)
        defer { Task { await server.stop() } }

        // Re-pin the stable server name to this boot's gateway before nudging mdmclient.
        let pin = """
            GW=$(route -n get default 2>/dev/null | awk '/gateway:/{print $2}'); \
            sudo sed -i '' "/[[:space:]]\(controller.config.serverDNSName)$/d" /etc/hosts 2>/dev/null; \
            printf '%s %s\\n' "$GW" "\(controller.config.serverDNSName)" | sudo tee -a /etc/hosts >/dev/null
            """
        let pinResult = try await runMDMGuest(target, command: pin)
        guard pinResult.exitCode == 0 else {
            throw MDMOrchestrationError.guestCommandFailed(
                "could not re-pin the MDM server: \(pinResult.stderr.suffix(400))")
        }
        step("re-pinned \(controller.config.serverDNSName) to the guest gateway")

        let nudge = await nudgeMDMCheckIn(target: target)
        guard nudge.hasPrefix("ok via") else {
            throw MDMOrchestrationError.guestCommandFailed(nudge)
        }
        step("mdmclient nudge: \(nudge)")

        let drained = await waitForDrain(controller: controller, timeout: timeout)
        guard drained else {
            throw MDMOrchestrationError.drainTimedOut(pending: await controller.queue.pendingCount)
        }
        let installed = try await acknowledgedProfileCount(
            commandUUIDs: commandUUIDs, controller: controller)
        step("acknowledged \(installed) InstallProfile command(s)")

        let requiredIdentifiers = try Self.configurationProfileIdentifiers(in: profiles)
        let missingIdentifiers = try await missingInstalledProfileIdentifiers(
            target: target, requiredIdentifiers: requiredIdentifiers)
        guard missingIdentifiers.isEmpty else {
            throw MDMOrchestrationError.profilesMissing(missingIdentifiers)
        }
        step("verified installed profiles: \(requiredIdentifiers.joined(separator: ", "))")
        if let baseBundle {
            try controller.withProfileIdentifiers(requiredIdentifiers)
                .writePersistedState(to: baseBundle.mdmStateURL)
        }
        return MDMOutcome(enrolled: true, profilesInstalled: installed, log: log)
    }

    // MARK: - Diagnostic formatting

    /// The fallback protocol sink for a push with no base bundle to record into: unified log only.
    static let mdmUnifiedLogSink: @Sendable (String) -> Void = { line in NSLog("[mdm] %@", line) }

    /// Both guest streams, labelled and bounded, for a surfaced error message. A guest step that
    /// narrates on stdout and fails on stderr needs both halves to be diagnosable.
    static func boundedGuestOutput(
        stdout: String, stderr: String, limit: Int = 600
    ) -> String {
        var parts: [String] = []
        let out = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let err = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        if !out.isEmpty { parts.append("stdout: \(out.suffix(limit))") }
        if !err.isEmpty { parts.append("stderr: \(err.suffix(limit))") }
        return parts.isEmpty ? "no output" : parts.joined(separator: "; ")
    }

    /// The same two streams, unbounded and indented, for the transcript.
    static func indentedGuestOutput(stdout: String, stderr: String) -> String {
        func block(_ label: String, _ text: String) -> String? {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let body = trimmed.split(separator: "\n", omittingEmptySubsequences: false)
                .map { "    " + $0 }.joined(separator: "\n")
            return "  \(label):\n\(body)"
        }
        let blocks = [block("stdout", stdout), block("stderr", stderr)].compactMap { $0 }
        return blocks.isEmpty ? "  (no output)" : blocks.joined(separator: "\n")
    }

    // MARK: - Guest-side helpers

    /// Accept exactly one ordinary IPv4 address reported as the guest's default gateway. The MDM
    /// listener must bind the host-side NAT address the guest can reach; accepting shell fragments,
    /// loopback, an unspecified address, or multicast here would make the enrollment path either
    /// unreachable or unsafe to interpolate into diagnostics and policy state.
    static func validatedMDMGateway(_ output: String) -> String? {
        let candidate = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty,
              candidate.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
        else { return nil }
        let components = candidate.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count == 4 else { return nil }
        var octets: [Int] = []
        for component in components {
            guard !component.isEmpty, component.allSatisfy(\.isNumber),
                  let octet = Int(component), (0...255).contains(octet)
            else { return nil }
            octets.append(octet)
        }
        guard octets[0] != 0, octets[0] != 127, octets[0] < 224,
              octets != [255, 255, 255, 255]
        else { return nil }
        return octets.map(String.init).joined(separator: ".")
    }

    /// Ask the running guest which NAT gateway it actually received instead of assuming bridge100's
    /// usual 192.168.64.1. Virtualization.framework may select a different private subnet when the
    /// default one conflicts, and the HTTPS listener has to bind that exact host-facing address.
    private func discoverMDMHostBindAddress(target: MDMGuestTarget) async throws -> String {
        let result = try await runMDMGuest(
            target,
            command: "/sbin/route -n get default 2>/dev/null "
                + "| /usr/bin/awk '/gateway:/{print $2; exit}'")
        guard result.exitCode == 0,
              let address = Self.validatedMDMGateway(result.stdout)
        else {
            let detail = (result.stdout + result.stderr).trimmingCharacters(
                in: .whitespacesAndNewlines)
            throw MDMOrchestrationError.guestCommandFailed(
                "could not discover a usable IPv4 NAT gateway"
                    + (detail.isEmpty ? "" : ": \(detail.prefix(400))"))
        }
        return address
    }

    /// Nudge `mdmclient` to poll for commands. There is no single documented trigger, so try a small
    /// candidate list and report which (if any) returned cleanly — the §8.2 spike narrows this to the
    /// one stable trigger on macOS 27.
    func nudgeMDMCheckIn(name: String) async -> String {
        await nudgeMDMCheckIn(target: .registered(name: name))
    }

    private func nudgeMDMCheckIn(target: MDMGuestTarget) async -> String {
        let candidates = [
            // Documented-ish: renew the enrollment (forces a check-in on modern macOS).
            "sudo profiles renew -type enrollment",
            // Kick the daemon so it reconnects and polls.
            "sudo launchctl kickstart -k system/com.apple.mdmclient.daemon",
        ]
        for cmd in candidates {
            if let result = try? await runMDMGuest(target, command: cmd), result.exitCode == 0 {
                return "ok via `\(cmd)`"
            }
        }
        return "no candidate mdmclient trigger succeeded (spike §8.2)"
    }

    /// Return required top-level profile identifiers absent from the guest's machine-level profile
    /// inventory. The XML form is requested so matching stable identifiers is locale-independent.
    private func missingInstalledProfileIdentifiers(
        target: MDMGuestTarget, requiredIdentifiers: [String]
    ) async throws -> [String] {
        let result = try await runMDMGuest(
            target, command: "sudo profiles show -type configuration -output stdout-xml")
        guard result.exitCode == 0 else {
            throw MDMOrchestrationError.guestCommandFailed(
                "profiles inventory exit \(result.exitCode): \(result.stderr.suffix(400))")
        }
        let inventory = result.stdout + result.stderr
        return requiredIdentifiers.filter { !inventory.contains($0) }
    }

    /// Whether a registered session guest reports User-Approved MDM enrollment.
    func verifyEnrolled(name: String) async -> Bool {
        await verifyEnrolled(target: .registered(name: name))
    }

    private func verifyEnrolled(target: MDMGuestTarget) async -> Bool {
        guard let result = try? await runMDMGuest(
            target, command: "profiles status -type enrollment")
        else { return false }
        let text = (result.stdout + result.stderr).lowercased()
        return text.contains("user approved") || text.contains("mdm enrollment: yes")
    }

    /// Execute one bounded housekeeping command through either the ordinary registry path or the
    /// direct base-maintenance instance. Direct execution reuses the same vsock/nash transport.
    private func runMDMGuest(
        _ target: MDMGuestTarget, command: String
    ) async throws -> (exitCode: Int32, stdout: String, stderr: String) {
        switch target {
        case .registered(let name):
            return try await run(
                name: name, command: command, workdir: nil,
                timeoutNanos: 60 * 1_000_000_000)
        #if arch(arm64)
        case .instance(let instance, let name):
            let channel = try await openExecChannel(
                instance: instance, label: name, workdir: nil, env: [:], remoteBody: command)
            async let stdout = Self.drainLines(channel.stdoutLines)
            async let stderr = Self.drainLines(channel.stderrLines)
            let outcome = await Self.awaitExit(channel, timeoutNanos: 60 * 1_000_000_000)
            let output = await stdout
            let errors = await stderr
            return Self.finalize(
                outcome, stdout: output, stderr: errors,
                timeoutNanos: 60 * 1_000_000_000)
        #endif
        }
    }

    /// Require every command in this exact enqueue batch to finish as `Acknowledged`. A queue can be
    /// drained after an `Error`, so drain alone is not a policy-installation success signal.
    private func acknowledgedProfileCount(
        commandUUIDs: [String], controller: MDMServerController
    ) async throws -> Int {
        let completed = await controller.queue.completionStatuses(for: commandUUIDs)
        let statuses = Dictionary(uniqueKeysWithValues: commandUUIDs.map { uuid in
            (uuid, completed[uuid] ?? "Missing")
        })
        guard statuses.values.allSatisfy({ $0 == "Acknowledged" }) else {
            throw MDMOrchestrationError.policyCommandsFailed(statuses)
        }
        return statuses.count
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

    /// System Settings pane identifiers that reach Device Management, newest first. macOS 27 renamed
    /// the pane; the pre-Ventura `com.apple.preferences.configurationprofiles` id no longer navigates
    /// there (finding 2). The approval loop cycles these when nothing actionable is on screen and
    /// records which one surfaced the profile, so §8.3 can be closed with a fact instead of a guess.
    static let deviceManagementPaneCandidates = [
        "x-apple.systempreferences:com.apple.Profiles-Settings.extension",
        "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension",
        "x-apple.systempreferences:com.apple.preferences.configurationprofiles",
    ]

    /// Drive the SecurityAgent + System Settings ▸ Device Management approval with a bounded OCR state
    /// machine. It never sends a generic Return and never types the password unless a recognized
    /// SecurityAgent sheet, a Password label, and a submit control are all visible in the same capture.
    ///
    /// Two SecurityAgent password sheets appear in sequence — the certificate-trust sheet raised by
    /// the (now backgrounded) `security add-trusted-cert`, then the profile-install sheet — so answers
    /// are tracked per ``AuthKind``. Each is answered at most ``maxAuthAttemptsPerKind`` times and only
    /// re-answered once the *same* sheet has persisted past ``reAuthDelaySeconds`` (a correct answer
    /// dismisses the sheet within a second, so a persisting sheet means the last attempt failed — a
    /// dropped first keystroke, say). A `cmd+a` precedes the password so a re-type replaces rather than
    /// appends. The loop is time-bounded rather than iteration-bounded, because the trust step's own
    /// latency plus a cold System Settings launch can exceed the old ~20 s iteration budget (finding
    /// 3). It cycles ``deviceManagementPaneCandidates`` only when nothing actionable is on screen; a
    /// SecurityAgent modal always stays on top, so opening a pane behind it never dismisses a prompt.
    static let maxAuthAttemptsPerKind = 3
    static let reAuthDelaySeconds: TimeInterval = 6
    private func approveEnrollmentViaComputerUse(
        target: MDMGuestTarget, bundle: MacVMBundle, surface: any MacVMSurfaceHost,
        recorder: MDMDiagnosticsRecorder?, approvalTimeout: TimeInterval
    ) async throws {
        let password = try resolveAgentPassword()
        let deadline = Date().addingTimeInterval(approvalTimeout)

        var lastJPEG: Data?
        var lastLines: [(text: String, box: CGRect)] = []
        var actedFingerprints = Set<String>()
        var authAttempts: [AuthKind: Int] = [:]
        var lastAuthAt: [AuthKind: Date] = [:]
        var paneIndex = 0
        var nextPaneOpen = Date()  // surface the pane on the first idle capture

        while Date() < deadline {
            guard let jpeg = await surface.capture(name: target.name) else {
                // A capture the surface can't produce at all is itself evidence — distinct from one
                // that renders but recognizes nothing — so it gets a frame rather than a silent skip.
                recorder?.recordFrame(jpeg: nil, lines: [], state: "no-capture", acted: false)
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                continue
            }
            lastJPEG = jpeg
            let lines = await Self.recognizeTextLines(inJPEG: jpeg)
            lastLines = lines
            let fingerprint = lines.map(\.text).sorted().joined(separator: "|")
            let action = Self.uamdmApprovalAction(in: lines)
            var acted = false
            switch action {
            case .openEnrollmentProfile(let box):
                if actedFingerprints.insert("open:" + fingerprint).inserted {
                    acted = true
                    let point = Self.clickPoint(forNormalizedBox: box)
                    await surface.send(
                        name: target.name,
                        .click(x: point.x, y: point.y, button: .left, count: 2))
                }
            case .install(let box):
                if actedFingerprints.insert("install:" + fingerprint).inserted {
                    acted = true
                    let point = Self.clickPoint(forNormalizedBox: box)
                    await surface.send(
                        name: target.name,
                        .click(x: point.x, y: point.y, button: .left, count: 1))
                }
            case .authenticate(let kind, let passwordLabel, let submit):
                // Answer this sheet if we have not exhausted our attempts for its kind AND we did not
                // just try (a correct answer dismisses the sheet fast, so a still-present sheet means
                // the last attempt failed — only then is a re-type warranted).
                let attempts = authAttempts[kind, default: 0]
                let sinceLast = lastAuthAt[kind].map { Date().timeIntervalSince($0) }
                    ?? .greatestFiniteMagnitude
                if attempts < Self.maxAuthAttemptsPerKind, sinceLast >= Self.reAuthDelaySeconds {
                    acted = true
                    authAttempts[kind] = attempts + 1
                    lastAuthAt[kind] = Date()
                    // Click the CENTER of the "Password" box. On the macOS 27 SecurityAgent sheet
                    // "Password" is the placeholder *inside* the field, so its box center lands in the
                    // field; the old `maxX + 0.18` offset (which assumed a label to the left of the
                    // field) clicked past the right edge of the dialog and the password went nowhere.
                    let field = Self.clickPoint(forNormalizedBox: passwordLabel)
                    await surface.send(
                        name: target.name,
                        .click(x: field.x, y: field.y, button: .left, count: 1))
                    // Let focus settle before typing: the first synthesized keystroke after a focus
                    // change is intermittently dropped, so cmd+a (harmless if the field is empty) goes
                    // first and absorbs any drop before the password itself.
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    await surface.send(name: target.name, .key(chord: "cmd+a"))
                    await surface.send(name: target.name, .text(password))
                    let button = Self.clickPoint(forNormalizedBox: submit)
                    await surface.send(
                        name: target.name,
                        .click(x: button.x, y: button.y, button: .left, count: 1))
                }
            case .installed:
                recorder?.recordFrame(
                    jpeg: jpeg, lines: lines.map(\.text), state: "installed", acted: false)
                return
            case .unknown:
                if await verifyEnrolled(target: target) {
                    recorder?.recordFrame(
                        jpeg: jpeg, lines: lines.map(\.text), state: "enrolled-while-unknown",
                        acted: false)
                    return
                }
                // Nothing to act on: (re)surface the Device Management pane so the queued profile
                // becomes visible, cycling candidate ids on a cadence.
                if Date() >= nextPaneOpen {
                    let pane = Self.deviceManagementPaneCandidates[
                        paneIndex % Self.deviceManagementPaneCandidates.count]
                    _ = try? await runMDMGuest(target, command: "open \(Self.shQuote(pane))")
                    recorder?.note("opened Device Management pane candidate: \(pane)")
                    paneIndex += 1
                    nextPaneOpen = Date().addingTimeInterval(20)
                }
            }
            // Recorded AFTER the action so the frame's `acted` flag reflects what this screen caused;
            // the password itself is never written — only the classified state and recognized text.
            recorder?.recordFrame(
                jpeg: jpeg, lines: lines.map(\.text), state: Self.stateLabel(action), acted: acted)
            try? await Task.sleep(nanoseconds: 1_250_000_000)
        }

        // Distinguish "the framebuffer never rendered" from "the screen rendered and we didn't know
        // it": they have opposite fixes, and until now both surfaced as the same sentence.
        let blind = recorder?.onlyBlankFrames(atLeast: 4) ?? false
        let reason = blind
            ? "every approval capture recognized no text — the guest framebuffer appears blank to the "
                + "host surface rather than showing an unrecognized screen"
            : "expected Device Management approval state was not reached "
                + "(sheets answered: \(authAttempts.isEmpty ? "none" : authAttempts.sorted { $0.key.hashValue < $1.key.hashValue }.map { "\(Self.authLabel($0.key))×\($0.value)" }.joined(separator: ", ")))"
        let diagnostic = await recordMDMApprovalDiagnostic(
            bundle: bundle, target: target, jpeg: lastJPEG, lines: lastLines,
            reason: reason, recorder: recorder)
        throw MDMOrchestrationError.enrollmentNotApproved(
            reason
                + (diagnostic.map { "; diagnostic: \($0.deletingLastPathComponent().path)" }
                    ?? "; diagnostic capture also failed"))
    }

    /// Short, stable label for one classified approval screen — the transcript's state column.
    static func stateLabel(_ action: UAMDMApprovalAction) -> String {
        switch action {
        case .openEnrollmentProfile: return "open-enrollment-profile"
        case .install: return "install"
        case .authenticate(let kind, _, _): return "authenticate-\(authLabel(kind))"
        case .installed: return "installed"
        case .unknown: return "unknown"
        }
    }

    /// Stable slug for an ``AuthKind`` — used in state labels and the failure summary.
    static func authLabel(_ kind: AuthKind) -> String {
        switch kind {
        case .certificateTrust: return "trust"
        case .profileInstall: return "install"
        }
    }

    private struct MDMApprovalDiagnostic: Codable {
        var capturedAt: String
        var reason: String
        var recognizedText: [String]
        var frontmostUI: String
        var tccAttribution: String
        var screenshotFile: String?
    }

    /// Preserve enough evidence to diagnose a changed/foreign modal without recording credentials.
    /// The guest queries use non-interactive command-line tools; failures are themselves recorded.
    private func recordMDMApprovalDiagnostic(
        bundle: MacVMBundle, target: MDMGuestTarget, jpeg: Data?,
        lines: [(text: String, box: CGRect)], reason: String,
        recorder: MDMDiagnosticsRecorder?
    ) async -> URL? {
        let fm = FileManager.default
        // Co-locate with this attempt's transcript and frames when we have one, so a failure is one
        // directory to read rather than a JSON here and a transcript there.
        let directory = recorder?.directory ?? bundle.mdmDiagnosticsURL
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            let screenshotURL = directory.appendingPathComponent("approval-final.jpg")
            if let jpeg {
                try jpeg.write(to: screenshotURL, options: .atomic)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: screenshotURL.path)
            }
            let frontmost = (try? await runMDMGuest(
                target, command: "/usr/bin/lsappinfo front"))
            let tcc = (try? await runMDMGuest(
                target,
                command: "sudo /usr/bin/log show --last 2m --style compact --predicate "
                    + Self.shQuote("subsystem == \"com.apple.TCC\"")))
            let record = MDMApprovalDiagnostic(
                capturedAt: ISO8601DateFormatter().string(from: Date()), reason: reason,
                recognizedText: lines.map(\.text),
                frontmostUI: frontmost.map { $0.stdout + $0.stderr } ?? "unavailable",
                tccAttribution: tcc.map { String(($0.stdout + $0.stderr).suffix(16_000)) }
                    ?? "unavailable",
                screenshotFile: jpeg == nil ? nil : screenshotURL.lastPathComponent)
            recorder?.note("approval failed: \(reason)")
            let metadataURL = directory.appendingPathComponent("approval.json")
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(record).write(to: metadataURL, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: metadataURL.path)
            return metadataURL
        } catch {
            return nil
        }
    }
}
