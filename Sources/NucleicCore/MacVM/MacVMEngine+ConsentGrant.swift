import CoreGraphics
import Foundation
import os

#if canImport(Vision)
import Vision
#endif

private let consentLog = Logger(subsystem: "com.nucleic", category: "macvm.consent")

// MARK: - The network-volumes consent grant (the SIP-on `mac_vm_exec` hang fix)
//
// On a macOS guest the virtiofs workspace share counts as a **network volume**, so the first exec'd
// child that touches it raises a per-user `kTCCServiceSystemPolicyNetworkVolumes` consent prompt
// attributed to `NucleicVMAgent.app` (the responsible process behind every exec). Headless use never
// sees that dialog, so share-touching execs — including the boot-time host-path mount step — blocked
// until their timeout: the "mac_vm_exec never returns" hang.
//
// With SIP **off**, provisioning writes the grant row directly into the agent user's TCC.db
// (provision-macos-guest.sh Phase 7d). With SIP **on** — the supported macOS 27 base — no direct db
// write exists and PPPC requires the (not-yet-wired) MDM enrollment, so this pass drives the *real*
// consent UI instead, once, in the GOLDEN BASE, so every clone inherits the per-app grant:
//
//   1. boot the base with a throwaway virtiofs share attached (any network volume works — the grant
//      is per-app, not per-volume);
//   2. run a **bounded** agent-attributed share touch: granted ⇒ exits 0 fast (done, e.g. the
//      SIP-off row is present); ungranted ⇒ the child blocks and the prompt lands on the framebuffer;
//   3. find the alert's "Allow" button by running Vision text recognition on the host-side surface
//      capture (exact-match "Allow" — never the sibling "Don't Allow"), and click it with the
//      host-side virtual HID, which the guest sees as real hardware input (TCC accepts it — the same
//      surface drives Setup Assistant during the base build);
//   4. verify functionally: the bounded share touch must now return promptly.
//
// The pass gates the provisioning-recipe stamp: a base that provisioned but could not be granted is
// left recipe-stale so the next launch retries, and clones of it fail their (now bounded) host-path
// step with an error naming this consent rather than wedging.
extension MacVMEngine {
    /// Surface/VM label for the consent-grant maintenance boot (Control-panel visible).
    public static let baseConsentSurfaceName = "base-consent"
    /// The throwaway share's name; automounts under `/Volumes/My Shared Files` in the guest.
    static let consentShareName = "nucleic-consent"

    // MARK: - Pure helpers (unit-tested)

    /// Pick the consent alert's **Allow** button among recognized text lines. Exact trimmed match
    /// only — the alert's other button is "Don't Allow", which contains "Allow" as a substring and
    /// must never match. With several exact matches (never observed; belt-and-braces), prefer the
    /// lowest on screen — alert buttons sit at the dialog's bottom, below any body text.
    /// Boxes are Vision-normalized (0…1, **bottom-left** origin).
    static func allowButtonBox(in lines: [(text: String, box: CGRect)]) -> CGRect? {
        let exact = lines.filter {
            $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == "Allow"
        }
        return exact.min { $0.box.midY < $1.box.midY }?.box
    }

    /// Convert a Vision-normalized bounding box (bottom-left origin) to a click point in the
    /// surface's coordinate space (1920×1200, top-left origin — the same space `capture` and
    /// `.click` share, see ``MacVMSurfaceHost``).
    static func clickPoint(
        forNormalizedBox box: CGRect, width: Int = 1920, height: Int = 1200
    ) -> (x: Int, y: Int) {
        (
            x: Int((box.midX * CGFloat(width)).rounded()),
            y: Int(((1 - box.midY) * CGFloat(height)).rounded())
        )
    }

    /// Recognize text lines in a JPEG framebuffer capture, each with its normalized bounding box.
    /// Runs detached — Vision's synchronous `perform` must not park the engine actor.
    nonisolated static func recognizeTextLines(inJPEG data: Data) async -> [(text: String, box: CGRect)] {
        #if canImport(Vision)
        let raw = await Task.detached(priority: .userInitiated) { () -> [(String, CGRect)] in
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            let handler = VNImageRequestHandler(data: data)
            guard (try? handler.perform([request])) != nil else { return [] }
            return (request.results ?? []).compactMap { observation in
                guard let top = observation.topCandidates(1).first else { return nil }
                return (top.string, observation.boundingBox)
            }
        }.value
        return raw.map { (text: $0.0, box: $0.1) }
        #else
        return []
        #endif
    }
}

#if arch(arm64)
extension MacVMEngine {
    /// Where the guest automounts the throwaway share (a virtiofs "network volume" to touch).
    static var consentShareGuestPath: String { guestSharePath(os: .macOS, name: consentShareName) }

    /// The recipe-5 → 6 **fast path**: grant the consent in an existing, otherwise-usable base
    /// without re-running the whole (hours-long) provisioning pass. Boots the base once, answers the
    /// prompt, powers off cleanly. Publishes itself in the Control panel while it runs; refuses at
    /// the concurrent-guest ceiling.
    func grantNetworkVolumesInBase(bundle: MacVMBundle) async throws {
        guard live.count < MacVMSettings.maxConcurrentVMs else {
            throw MacVMError.provisionFailed(
                "\(live.count) macOS VM\(live.count == 1 ? " is" : "s are") already running (the OS "
                    + "limits concurrent guests) — the base's permission pass will retry on a later "
                    + "launch.")
        }
        baseConsentGranting = true
        syncBackgroundActivity()
        defer {
            baseConsentGranting = false
            syncBackgroundActivity()
        }
        try await networkVolumesConsentPass(bundle: bundle)
    }

    /// Boot the base with a throwaway share, answer the network-volumes consent, verify, power off.
    /// Callers own the busy flags/progress publishing. Throws with an actionable message when the
    /// consent could not be granted (the base disk is unchanged on the failure path).
    func networkVolumesConsentPass(bundle: MacVMBundle) async throws {
        guard let surface = surfaceHost else {
            throw MacVMError.provisionFailed(
                "the network-volumes consent pass needs the app's display surface (not available in "
                    + "this headless context)")
        }
        // Publish the pass in the Control panel (and clear it on every exit path) — both the
        // standalone fast path and the tail of a full provisioning pass route through here.
        baseMaintenance = MacVMMaintenanceInfo(
            name: Self.baseConsentSurfaceName, os: .macOS,
            activity: "Granting VM file access…", booting: true)
        defer { baseMaintenance = nil }
        let fm = FileManager.default
        let shareDir = fm.temporaryDirectory
            .appendingPathComponent("nucleic-consent-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: shareDir, withIntermediateDirectories: true)
        try Data("nucleic network-volumes consent probe\n".utf8)
            .write(to: shareDir.appendingPathComponent("probe"))
        defer { try? fm.removeItem(at: shareDir) }

        // recreateHostPath false: automount is fine — the touch targets the automount path, and this
        // boot must not depend on the host-path machinery it exists to unwedge.
        let mount = MacVMSpec.Mount(
            host: shareDir.path, name: Self.consentShareName, readOnly: true,
            recreateHostPath: false)
        let config = try Self.makeConfiguration(
            bundle: bundle, cpus: MacVMSettings.vmCPUs, memoryGiB: MacVMSettings.vmMemoryGiB,
            mac: Self.randomMAC(), mounts: [mount])
        let instance = MacVMInstance(configuration: config, label: Self.baseConsentSurfaceName)
        do {
            try await instance.start()
        } catch {
            throw MacVMError.provisionFailed(
                "could not boot the base for its permission pass: \(error)")
        }
        await surface.attach(
            name: Self.baseConsentSurfaceName,
            virtualMachine: UncheckedSendableBox(value: instance.vm as AnyObject))
        do {
            try await awaitAgentReady(onInstance: instance)
            baseMaintenance = MacVMMaintenanceInfo(
                name: Self.baseConsentSurfaceName, os: .macOS,
                activity: "Granting VM file access…", booting: false)
            guard try await approveNetworkVolumesConsent(instance: instance, surface: surface) else {
                throw MacVMError.provisionFailed(
                    "could not answer the guest's network-volume consent automatically (the alert's "
                        + "\"Allow\" button was never found or the grant didn't take). Open the VM "
                        + "monitor for \"\(Self.baseConsentSurfaceName)\" on the next attempt and "
                        + "click Allow once, or disable SIP in the base so provisioning can write "
                        + "the grant directly.")
            }
            consentLog.info("network-volumes consent granted in the base")
            await surface.detach(name: Self.baseConsentSurfaceName)
            await shutdownBaseGuest(instance)  // clean power-off so the disk quiesces before cloning
        } catch {
            await surface.detach(name: Self.baseConsentSurfaceName)
            await instance.stop()
            throw error
        }
    }

    /// Probe → trigger → click → verify. Returns whether a bounded share touch succeeds by the end.
    private func approveNetworkVolumesConsent(
        instance: MacVMInstance, surface: any MacVMSurfaceHost
    ) async throws -> Bool {
        // One bounded share touch is both probe and trigger: granted ⇒ exits 0 fast (nothing to do —
        // e.g. the SIP-off db row is already present); ungranted ⇒ the child blocks on the consent
        // prompt, which is now on the framebuffer for the click loop below.
        if try await shareTouchGranted(instance: instance) { return true }
        for _ in 0..<6 {
            guard let jpeg = await surface.capture(name: Self.baseConsentSurfaceName) else {
                try await Task.sleep(nanoseconds: 1_000_000_000)
                continue
            }
            let lines = await Self.recognizeTextLines(inJPEG: jpeg)
            if let box = Self.allowButtonBox(in: lines) {
                let point = Self.clickPoint(forNormalizedBox: box)
                consentLog.info(
                    "clicking consent Allow at (\(point.x, privacy: .public), \(point.y, privacy: .public))")
                await surface.send(
                    name: Self.baseConsentSurfaceName,
                    .click(x: point.x, y: point.y, button: .left, count: 1))
                try await Task.sleep(nanoseconds: 1_200_000_000)
                if try await shareTouchGranted(instance: instance) { return true }
            } else {
                // No Allow on screen yet — the dialog may still be animating in (or the trigger's
                // child hasn't reached the share). Give it a beat and re-capture.
                try await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
        return try await shareTouchGranted(instance: instance)
    }

    /// Bounded, agent-attributed share touch. Exit 0 + marker ⇒ the grant is effective; the timeout
    /// sentinel ⇒ the consent prompt is (still) blocking the child. Attribution matters: the touch
    /// must run through the agent's exec surface so the prompt (and the grant) belong to
    /// `xyz.blakeslee.nucleic.vmagent` — the responsible process for every future `mac_vm_exec`.
    private func shareTouchGranted(instance: MacVMInstance) async throws -> Bool {
        let body =
            "/bin/ls \(Self.shQuote(Self.consentShareGuestPath)) >/dev/null 2>&1 && echo GRANTED"
        let channel = try await openExecChannel(
            instance: instance, label: Self.baseConsentSurfaceName, workdir: nil, env: [:],
            remoteBody: body)
        async let out = Self.drainLines(channel.stdoutLines)
        async let err = Self.drainLines(channel.stderrLines)
        let outcome = await Self.awaitExit(channel, timeoutNanos: 10 * 1_000_000_000)
        let stdout = await out
        _ = await err
        guard case .exited(let code) = outcome else { return false }
        return code == 0 && stdout.contains("GRANTED")
    }
}
#endif
