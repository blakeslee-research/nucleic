import Foundation
import os
#if arch(arm64)
import Virtualization
#endif

/// Diagnostics for the host-driven base-image provisioning pass.
private let provisionLog = Logger(subsystem: "com.nucleic", category: "macvm.provision")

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
        // The user apps / common packages actually staged into the base this pass (settings ∪ any
        // carried forward from a base being replaced) — recorded into `bundle.json` so a later rebuild
        // carries them forward in turn. Default empty for the early boot-failure return.
        var installedAppPaths: [String] = []
        var installedPackageIDs: [String] = []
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

    /// The universal `nash` binary to bake into the guest (docs/NASH.md §7.5) — bundled under
    /// `Resources/macvm/` (`scripts/package-app.sh`, which now *fails* rather than shipping without
    /// it), or, for a dev run, the `scripts/build-nash-macos.sh` output.
    ///
    /// `nil` is a **fatal** condition for a base build, not a degradation: nash is the only shell
    /// the guest exec surface runs (§7.5 — locked), so a base without it has a dead exec surface and
    /// `provisionBase` refuses to provision one (the provisioner's Phase 5⅓ aborts in-guest for the
    /// same reason). The superseded "no binary, no swap" posture silently produced zsh guests.
    /// Unlike the VM agent there is deliberately no build-on-demand fallback: a silent multi-minute
    /// cargo build inside provisioning (on hosts that mostly have no Rust toolchain) is worse than
    /// failing fast with a message that names the fix.
    func resolveNashBinary() -> URL? {
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("macvm/nash"),
            FileManager.default.isExecutableFile(atPath: bundled.path)
        {
            return bundled
        }
        guard let root = Self.devRepoRoot() else { return nil }
        let dist = root.appendingPathComponent("shell/dist/macos/nash")
        return FileManager.default.isExecutableFile(atPath: dist.path) ? dist : nil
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
    /// Run the account + toolchain + agent provisioning pass on a freshly installed (or already
    /// account-provisioned) base and fold the result into its `bundle.json`. Best-effort on *content*
    /// — a SIP-on guest yields an exec-ready-but-not-AX base — and throws only when the guest never
    /// became drivable, leaving the published base intact for a retry (the reentrant "Build again").
    ///
    /// `declarativeFirstBoot` (macOS 27 fresh install) makes this the first boot after restore, so it
    /// carries `VZMacGuestProvisioningOptions` to create the `agent` account + auto-login.
    ///
    /// `carryAppPaths` / `carryPackageIDs` are the user apps / packages recorded on the base being
    /// (re)provisioned — the same base on a reentrant re-provision, or the *old* base a from-scratch
    /// rebuild is replacing. They're unioned with the current Settings selections when staging so apps
    /// the user had installed here survive a rebuild that replaces the base (docs/MACOS_VM.md §9.1).
    func provisionAndFinalize(
        bundle: MacVMBundle, base: MacVMBaseStatus, declarativeFirstBoot: Bool,
        carryAppPaths: [String] = [], carryPackageIDs: [String] = []
    ) async throws {
        baseProgress = MacVMBaseProgress(
            phase: declarativeFirstBoot ? .firstBootSetup : .provisioning, fraction: nil)
        let result: ProvisionResult
        do {
            // The native agent is the sole host↔guest control channel now, so it is ALWAYS installed
            // (exec + computer-use ride it). Its AX *TCC grants* remain SIP-gated and are the only part
            // `MacVMSettings.axAgentEnabled` affects downstream (see `axAgentReady`).
            result = try await provisionBase(
                bundle: bundle, installAgent: true, declarativeFirstBoot: declarativeFirstBoot,
                carryAppPaths: carryAppPaths, carryPackageIDs: carryPackageIDs)
        } catch {
            baseProgress = nil
            throw MacVMError.provisionFailed(String(describing: error))
        }
        var status = base
        // Reaching a shell + running the bootstrap means the account exists and auto-login works.
        status.accountProvisioned = status.accountProvisioned || declarativeFirstBoot
        status.provisioned = result.provisioned
        status.agentInstalled = result.agentInstalled
        status.sipDisabled = result.sipDisabled
        status.axAgentReady = result.axAgentReady
        // Record what was actually staged (Settings ∪ carried-forward), so the NEXT rebuild that
        // replaces this base can carry these apps/packages forward in turn. Written even for a failed
        // pass — the settings panel shows the partial flags rather than pretending nothing ran.
        status.installedAppPaths = result.installedAppPaths
        status.installedPackageIDs = result.installedPackageIDs
        writeBaseStatus(bundle, status)
        guard result.agentInstalled else {
            baseProgress = nil
            throw MacVMError.provisionFailed(
                "the pass finished without installing the in-guest agent"
                    + (result.provisioned ? "" : " (the provision script exited nonzero)")
                    + " — clones of this base would be unreachable. Check the build monitor / "
                    + "provision log and run Settings ▸ Virtual Machines ▸ Build base image again.")
        }
        // Answer the guest's one-time network-volumes consent before the base is declared done: with
        // SIP on, the in-script db pre-grant can't run, so this boots the freshly provisioned base
        // once more and clicks Allow via the surface (MacVMEngine+ConsentGrant). Without the grant
        // every clone's first share touch — including the boot-time host-path mount — blocks on an
        // invisible dialog, the "mac_vm_exec never returns" hang.
        baseProgress = MacVMBaseProgress(phase: .finalizing, fraction: nil)
        do {
            try await networkVolumesConsentPass(bundle: bundle)
        } catch {
            baseProgress = nil
            throw MacVMError.provisionFailed(
                "the base provisioned, but its network-volume file-access consent could not be "
                    + "granted: \(error) The recipe stamp was withheld so the next launch retries "
                    + "just this permission pass.")
        }
        // Stamp the recipe ONLY now — agent landed AND the consent granted. The agent is the sole
        // host↔guest control plane and the consent is what keeps clones' share access from wedging;
        // stamping without either once left bases "up to date" yet broken (agentless clones pinned
        // at "Booting…"; granted-less clones hanging on their first repo touch). A withheld stamp
        // keeps the base detectably stale so the next launch retries the missing piece.
        status.provisioningRecipe = Self.macOSProvisioningRecipe
        writeBaseStatus(bundle, status)
        baseProgress = MacVMBaseProgress(phase: .ready, fraction: 1)
    }

    /// Provision the base **entirely host-side + VirtioFS, no network** (docs/MACOS_VM.md §4.4):
    ///   1. stage the provisioner, the signed agent app, the account password, and a host-composed
    ///      bootstrap into ONE read-write virtiofs share;
    ///   2. boot the base (declaratively creating the account on a fresh macOS-27 install) with a
    ///      host-side `VZVirtualMachineView` surface bound;
    ///   3. drive the surface's synthesized keyboard to open Terminal and launch the staged bootstrap
    ///      — which primes sudo, runs `provision-macos-guest.sh` (dev toolchain + the native agent +,
    ///      when SIP is off, its TCC grants), writes a `STATUS` readback to the share, and powers off;
    ///   4. poll the share for `STATUS` (which also proves the desktop came up), then await shutdown.
    ///
    /// Throws only when the guest never became drivable (no `STATUS` before the deadline); a run that
    /// completes with partial results (SIP on ⇒ no TCC grants) returns partial flags, so the base is
    /// still published exec-ready.
    func provisionBase(
        bundle: MacVMBundle, installAgent: Bool, declarativeFirstBoot: Bool,
        carryAppPaths: [String] = [], carryPackageIDs: [String] = []
    ) async throws -> ProvisionResult {
        let user = MacVMSettings.sshUser
        let password = try resolveAgentPassword()
        guard let scriptURL = resolveProvisionScript() else {
            throw MacVMError.provisionFailed(
                "the bundled provision-macos-guest.sh could not be located")
        }
        guard let surface = surfaceHost else {
            throw MacVMError.provisionFailed(
                "base provisioning drives the guest through the host-side display surface, which "
                    + "isn't available in this context (headless/spike). Build the base from the app.")
        }

        // ── 1. Stage everything into one READ-WRITE virtiofs share (the guest writes STATUS back).
        let fm = FileManager.default
        let stageDir = fm.temporaryDirectory
            .appendingPathComponent("nucleic-provision-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stageDir) }
        // Surface the provisioning base as a system-managed VM in the Control panel's Virtual Machines
        // section (mirrors the app/package-injection boots), so the running base is visible while it's
        // being built — with a live activity note that tracks the provisioning phase. Cleared on every
        // exit path. The row is otherwise absent for a base build, which reads as "nothing is happening"
        // when a long provisioning pass (or a wedged one) is actually in flight.
        defer { baseMaintenance = nil }

        try? fm.copyItem(
            at: scriptURL, to: stageDir.appendingPathComponent("provision-macos-guest.sh"))
        try password.write(
            to: stageDir.appendingPathComponent("password"), atomically: true, encoding: .utf8)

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

        // Stage nash next to the provisioner (docs/NASH.md §7.5): Phase 5⅓ installs the `nash`
        // found beside itself to /usr/local/bin — the ONLY shell the in-guest agent runs commands
        // under (no zsh fallback on the exec surface). A base without nash has a dead exec surface,
        // so fail the build up front (Phase 5⅓ also hard-fails in-guest) rather than provisioning
        // a guest that can't run anything.
        guard let nash = resolveNashBinary() else {
            throw MacVMError.provisionFailed(
                "no darwin nash binary is available to stage — nash is the required agent shell in "
                    + "every virtualized environment (docs/NASH.md §7.5). Build it with "
                    + "scripts/build-nash-macos.sh (staged from shell/dist/macos/nash) or use a "
                    + "packaged app that embeds it at Resources/macvm/nash.")
        }
        try? fm.copyItem(at: nash, to: stageDir.appendingPathComponent("nash"))

        // Stage any user-picked `.app` bundles (Settings → "Included apps") into a `user-apps/`
        // subdir of the share; the provisioner copies each into the guest's `/Applications`. Best
        // effort per bundle — a copy that fails (bad/huge bundle) just doesn't make it into the base.
        //
        // The set is the current Settings selection UNIONED with `carryAppPaths` — the apps recorded on
        // the base being replaced/reprovisioned — so an app the user had installed here but has since
        // dropped from the "Included apps" list survives a rebuild (docs/MACOS_VM.md §9.1). Filtered to
        // bundles that still exist on the host (`existingAppBundles`); a vanished source is dropped, and
        // deduped by leaf name so a carried path and a settings path for the same app don't double-stage.
        let userApps = Self.dedupedByLeaf(
            Self.existingAppBundles(Self.orderedUnion(MacVMSettings.bundledAppPaths, carryAppPaths)))
        if !userApps.isEmpty {
            let userAppsDir = stageDir.appendingPathComponent("user-apps", isDirectory: true)
            try? fm.createDirectory(at: userAppsDir, withIntermediateDirectories: true)
            for path in userApps {
                let src = URL(fileURLWithPath: path)
                try? fm.copyItem(
                    at: src, to: userAppsDir.appendingPathComponent(src.lastPathComponent))
            }
        }

        // Stage the guest-side installer for any operator-selected "Common packages" (Settings) as
        // `install-packages.sh`; the provisioner runs it near the end and each package fetches +
        // installs itself in the guest (e.g. the latest Chrome, over the guest's NAT network). Nothing
        // selected → no file, and the provisioner skips the phase. Like the apps above, the id set is
        // the Settings selection unioned with `carryPackageIDs` carried from the base being replaced, so
        // a package installed here survives a rebuild even if since deselected. `installShell` filters
        // the union to installable catalog ids.
        let installablePkgIDs = Set(MacVMPackage.catalog.filter { $0.isInstallable }.map { $0.id })
        // The installable subset we're staging — recorded into `bundle.json` for carry-forward.
        let stagedPackageIDs = Self.orderedUnion(MacVMSettings.selectedPackageIDs, carryPackageIDs)
            .filter { installablePkgIDs.contains($0) }
        if let pkgShell = MacVMPackage.installShell(forIDs: stagedPackageIDs) {
            try? pkgShell.write(
                to: stageDir.appendingPathComponent("install-packages.sh"),
                atomically: true, encoding: .utf8)
        }

        // ── 2. Boot with the RW share attached, on a dedicated background queue (never main). The
        //       provisioning surface binds its `VZVirtualMachineView` on the main thread, but the VM
        //       itself runs off-main like every other VM.
        let mac = Self.randomMAC()
        // The staged directory is attached TWICE, because the build needs two different things from it:
        //
        //  • an ENTRY point reachable cold. This share MUST opt out of host-path recreation
        //    (`recreateHostPath: false`) so it retains Apple's automount at
        //    `/Volumes/My Shared Files/nucleic-provision`. Unlike a session repo — which the in-guest
        //    agent mounts at its original host path with `mount_virtiofs` once it's ready — this base
        //    build is driven entirely by HID *before any agent exists* and before sudo is passwordless,
        //    so nothing in the guest can run `mount_virtiofs` yet. Automount is the only way the staged
        //    bootstrap becomes reachable at the fixed guest path the HID launch types. (Leaving this a
        //    default direct mount is what silently broke provisioning when the mounting system moved
        //    repo shares off `/Volumes/My Shared Files`.)
        //  • a WORKING path without spaces. `/Volumes/My Shared Files/…` has to be quoted correctly by
        //    every one of the provisioner's shell steps, and by the tools they invoke; one lost quote
        //    fails a 30-minute build. So the same directory also gets a custom-tagged single-directory
        //    device, which the bootstrap mounts at `provisionMountPoint` the moment it has passwordless
        //    sudo — then runs the provisioner from THERE, so `$0`-derived lookups, the log redirection,
        //    and the STATUS readback are all space-free. The bootstrap falls back to the automount if
        //    that mount doesn't take, so this is an improvement, never a new dependency.
        let entryMount = MacVMSpec.Mount(
            host: stageDir.path, name: Self.provisionShareName, readOnly: false,
            recreateHostPath: false)
        let workMount = MacVMSpec.Mount(
            host: stageDir.path, name: Self.provisionShareName, readOnly: false,
            recreateHostPath: false, guestPath: Self.provisionMountPoint)
        // `workMount` last: its virtiofs tag is derived from its index in this array.
        let mounts = [entryMount, workMount]
        var mountTag: String? = Self.macOSShareTag(index: mounts.count - 1)
        let config: VZVirtualMachineConfiguration
        do {
            config = try Self.makeConfiguration(
                bundle: bundle, cpus: MacVMSettings.vmCPUs, memoryGiB: MacVMSettings.vmMemoryGiB,
                mac: mac, mounts: mounts)
        } catch {
            // Sharing one host directory over two devices is the only novel thing here; if a future
            // OS rejects it, provision from the automount alone rather than failing the build.
            provisionLog.error(
                "custom provisioning mountpoint unavailable, using the automount: \(error, privacy: .public)")
            mountTag = nil
            config = try Self.makeConfiguration(
                bundle: bundle, cpus: MacVMSettings.vmCPUs, memoryGiB: MacVMSettings.vmMemoryGiB,
                mac: mac, mounts: [entryMount])
        }

        // Composed last: the bootstrap has to know whether the custom mountpoint is actually attached.
        let bootstrapURL = stageDir.appendingPathComponent(Self.bootstrapScriptName)
        try Self.provisionBootstrapScript(user: user, mountTag: mountTag).write(
            to: bootstrapURL, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bootstrapURL.path)

        let instance = MacVMInstance(
            configuration: config, label: Self.baseProvisionSurfaceName)
        baseMaintenance = MacVMMaintenanceInfo(
            name: Self.baseProvisionSurfaceName, os: .macOS,
            activity: "Provisioning…", booting: true)
        do {
            if declarativeFirstBoot, #available(macOS 27.0, *) {
                try await instance.startWithProvisioning(
                    fullName: "Nucleic Agent", username: user, password: password)
            } else {
                try await instance.start()
            }
        } catch {
            return ProvisionResult(
                provisioned: false, agentInstalled: false, sipDisabled: false, axAgentReady: false)
        }

        let surfaceName = Self.baseProvisionSurfaceName
        await surface.attach(
            name: surfaceName,
            virtualMachine: UncheckedSendableBox(value: instance.vm as AnyObject))
        // If the operator opted to watch this build, bring the monitor up now that the view is bound.
        if baseObserverRequested { await surface.setObserverVisible(name: surfaceName, visible: true) }

        // ── 3–4. Drive HID → launch the bootstrap → poll STATUS on the share.
        let activePhase: MacVMBaseProgress.Phase =
            declarativeFirstBoot ? .firstBootSetup : .installingAgent
        baseProgress = MacVMBaseProgress(phase: activePhase, fraction: nil)
        let statusURL = stageDir.appendingPathComponent("STATUS")
        let startedURL = stageDir.appendingPathComponent("STARTED")
        let logURL = stageDir.appendingPathComponent("provision.log")
        let cltPromptURL = stageDir.appendingPathComponent("CLT_PROMPT")
        let flags = await driveHIDBootstrap(
            surface: surface, name: surfaceName, phase: activePhase,
            startedURL: startedURL, statusURL: statusURL, logURL: logURL, cltPromptURL: cltPromptURL)

        baseProgress = MacVMBaseProgress(phase: .finalizing, fraction: nil)
        await surface.detach(name: surfaceName)
        await instance.awaitStopped(timeout: 120)  // the bootstrap powers off when done

        guard let flags else {
            throw MacVMError.agentUnavailable(
                "the base never reached a usable desktop during provisioning (no STATUS readback)")
        }
        let provisioned = flags.exitCode == 0
        let agentInstalled = agentStaged && flags.agentApp && flags.launchAgent
        let axAgentReady = agentInstalled && flags.sipDisabled && flags.tccCount >= 3
        return ProvisionResult(
            provisioned: provisioned, agentInstalled: agentInstalled,
            sipDisabled: flags.sipDisabled, axAgentReady: axAgentReady,
            installedAppPaths: userApps, installedPackageIDs: stagedPackageIDs)
    }

    /// The staged bootstrap's filename on the share.
    static let bootstrapScriptName = "nucleic-bootstrap.sh"

    /// The provisioning share's logical name. Apple's automount surfaces it at
    /// `/Volumes/My Shared Files/nucleic-provision` — the one guest path reachable before anything
    /// in the guest can run, so it's what the HID launch types.
    static let provisionShareName = "nucleic-provision"

    /// The **custom mountpoint** the bootstrap re-mounts that same share at, and runs the whole
    /// provisioner from. Deliberately space-free: the automount root's spaces have to survive every
    /// shell step and every tool the provisioner shells out to, and a single dropped quote costs a
    /// half-hour build. Under `/Volumes` to stay idiomatic for a mountpoint (and adjacent to the
    /// automount it shadows); the empty directory left behind after the unmount is harmless in the
    /// sealed base.
    static let provisionMountPoint = "/Volumes/nucleic-provision"

    /// Surface (and VM) name for the base-build provisioning VM — the key the diagnostic monitor and
    /// the HID bootstrap both address.
    public static let baseProvisionSurfaceName = "base-provision"

    /// Show or hide the diagnostic monitor window for the in-flight base build. Remembers the request
    /// so it's (re)applied when the provisioning surface next attaches; a no-op when no build is live.
    public func setBaseProvisionObserver(visible: Bool) async {
        baseObserverRequested = visible
        await surfaceHost?.setObserverVisible(name: Self.baseProvisionSurfaceName, visible: visible)
    }

    /// Drive the host-side surface to launch the staged bootstrap, then poll the share for its
    /// `STATUS` readback. Re-attempts the launch (open Spotlight → Terminal → run) until a `STARTED`
    /// sentinel proves the bootstrap is running (so we stop typing into a live install), then just
    /// waits for `STATUS`. Returns `nil` if neither appears before the deadline.
    ///
    /// Each poll it republishes ``baseProgress``: once `STARTED` appears, its `detail` carries the tail
    /// of the guest's `provision.log`, so the long, fraction-less toolchain install shows the step it's
    /// actually on instead of a frozen spinner (no sub-step before then). The Control panel's "Base
    /// image" row, by contrast, holds a single steady "Provisioning…" for the whole build.
    private func driveHIDBootstrap(
        surface: any MacVMSurfaceHost, name: String, phase: MacVMBaseProgress.Phase,
        startedURL: URL, statusURL: URL, logURL: URL, cltPromptURL: URL
    ) async -> ProvisionStatusFlags? {
        let fm = FileManager.default
        let deadline = Date().addingTimeInterval(1800)  // ≤30 min: first login + toolchain install
        var running = false
        var nextLaunch = Date()
        while Date() < deadline {
            if let text = try? String(contentsOf: statusURL, encoding: .utf8), text.contains("CODE=") {
                return Self.parseProvisionStatus(text)
            }
            if !running, fm.fileExists(atPath: startedURL.path) {
                running = true  // the bootstrap is executing — stop typing, just wait for STATUS
            }
            if !running, Date() >= nextLaunch {
                // Input is delivered straight to the guest's virtual keyboard (background; no focus
                // stealing), so we can just type whenever we retry the launch.
                await Self.typeBootstrapLaunch(surface: surface, name: name)
                nextLaunch = Date().addingTimeInterval(40)  // retry login-timing until STARTED appears
            }
            // On betas the CLT aren't in the SU catalog, so the provisioner falls back to the
            // `xcode-select --install` on-demand DIALOG and drops this sentinel. Confirm it via HID —
            // Return activates the default "Install" (and any follow-on "Agree"). The guest removes the
            // sentinel once the tools are present, so we stop. (A stray Return into Terminal is a
            // harmless newline.)
            if fm.fileExists(atPath: cltPromptURL.path) {
                await surface.send(name: name, .key(chord: "return"))
            }
            let detail = running
                ? (Self.lastProvisionLogLine(at: logURL) ?? "Running the provisioner in the guest…")
                : nil
            baseProgress = MacVMBaseProgress(phase: phase, fraction: nil, detail: detail)
            // The Control panel's "Base image" row shows one steady status for the whole build; it's
            // no longer "booting" once the bootstrap has signalled STARTED.
            baseMaintenance = MacVMMaintenanceInfo(
                name: name, os: .macOS, activity: "Provisioning…", booting: !running)
            try? await Task.sleep(nanoseconds: 3_000_000_000)
        }
        return nil
    }

    /// The last non-empty line of the guest's `provision.log`, trimmed and length-bounded — the live
    /// step to surface as base-build progress while the (indeterminate) toolchain install runs. `nil`
    /// when the log isn't readable yet.
    static func lastProvisionLogLine(at url: URL) -> String? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        guard let line = text.split(whereSeparator: \.isNewline)
            .last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
        else { return nil }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.count > 140 ? String(trimmed.prefix(140)) + "…" : trimmed
    }

    /// Synthesize the keystrokes that open Terminal via Spotlight and run the staged bootstrap. Timed
    /// generously — this is a one-time base build, not a latency-sensitive path.
    private static func typeBootstrapLaunch(surface: any MacVMSurfaceHost, name: String) async {
        func pause(_ seconds: Double) async {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
        // Dismiss anything focus-stealing, open Spotlight, search + launch Terminal.
        await surface.send(name: name, .key(chord: "esc"))
        await pause(0.5)
        await surface.send(name: name, .key(chord: "cmd+space"))
        await pause(1.0)
        await surface.send(name: name, .text("Terminal"))
        await pause(1.0)
        await surface.send(name: name, .key(chord: "return"))
        await pause(3.0)  // Terminal cold-launch
        // Terminal has just taken keyboard focus, and the FIRST synthesized keystroke after a focus
        // change is intermittently dropped by the guest — which turns "/bin/bash …" into "bin/bash …"
        // ("command not found", re-typed every retry until a keystroke finally lands). Guard the leading
        // slash two ways: (1) a throwaway warm-up keystroke absorbs a dropped first key before the real
        // command, and (2) the command itself leads with a space, so if a key is still dropped it costs
        // that harmless space rather than the slash (bash ignores leading whitespace before a command).
        await surface.send(name: name, .text(" "))
        await pause(0.5)
        // Run the staged bootstrap from the automount — the only share path that exists this early.
        // (The bootstrap itself then moves to the space-free `provisionMountPoint`.)
        let entry = guestSharePath(os: .macOS, name: provisionShareName)
        let command = " /bin/bash '\(entry)/\(bootstrapScriptName)'"
        await surface.send(name: name, .text(command))
        await surface.send(name: name, .key(chord: "return"))
    }

    /// The host-composed bootstrap the guest runs (via HID) — network-free: it primes passwordless
    /// sudo, runs the provisioner, writes a `CODE=… SIP=… APP=… LA=… TCC=…` readback to `STATUS` on
    /// the share, leaves the sudo drop-in installed for agent turns, and powers off. Reads the account
    /// password from the staged `password` file (no password typing). The `STARTED` sentinel tells the
    /// host to stop re-typing.
    ///
    /// It enters through Apple's automount (the only share path reachable cold) and, as soon as it has
    /// passwordless sudo, re-mounts the SAME share at ``provisionMountPoint`` from `mountTag`'s device
    /// and does everything else from there — a path with no spaces to quote. `mountTag` is `nil` when
    /// that device isn't attached, which keeps the whole run on the automount path.
    static func provisionBootstrapScript(
        user: String, mountTag: String?, mountPoint: String = provisionMountPoint
    ) -> String {
        let entry = guestSharePath(os: .macOS, name: provisionShareName)
        // Best effort, and verified before it's adopted: an unmountable device, or one that somehow
        // isn't this share, leaves SHARE on the automount and the build proceeds exactly as before.
        let remount = mountTag.map { tag in
            """

            # Everything below runs from a SPACE-FREE mountpoint. The provisioner hands its own path to
            # dozens of shell steps (`$0`-derived asset lookups, log redirection, installer/plist
            # tooling); on `/Volumes/My Shared Files/…` each one is a quoting bug waiting to happen.
            # Same share, same files — just a mountpoint that can't be word-split. Best effort: if the
            # mount doesn't take we stay on the automount path.
            if sudo /bin/mkdir -p '\(mountPoint)' \\
              && sudo /sbin/mount_virtiofs '\(tag)' '\(mountPoint)' \\
              && [ -f '\(mountPoint)/provision-macos-guest.sh' ]; then
              SHARE='\(mountPoint)'
            fi
            """
        } ?? ""
        // Leave the sealed base clean: the readback is already written and synced, so drop the
        // ephemeral mount and its now-empty directory before powering off.
        let unmount = mountTag == nil
            ? ""
            : "sudo /sbin/umount '\(mountPoint)' 2>/dev/null || true\n"
                + "sudo /bin/rmdir '\(mountPoint)' 2>/dev/null || true"
        let plist = "/Library/LaunchAgents/xyz.blakeslee.nucleic.vmagent.plist"
        let tccDB = "/Library/Application Support/com.apple.TCC/TCC.db"
        let tccQuery =
            "SELECT count(*) FROM access WHERE service IN "
            + "('kTCCServiceScreenCapture','kTCCServiceAccessibility','kTCCServicePostEvent') "
            + "AND auth_value=2;"
        return """
        #!/bin/bash
        # The HID-typed launch can only reach Apple's automount, so that's where we enter.
        SHARE="\(entry)"
        touch "$SHARE/STARTED" 2>/dev/null || true
        PW="$(cat "$SHARE/password")"
        # Install durable passwordless sudo for the agent account. Provisioning and later agent turns
        # are both non-interactive, so neither can satisfy a password prompt.
        printf '%s\\n' "$PW" | sudo -S sh -c 'grep -q "includedir /private/etc/sudoers.d" /etc/sudoers || printf "%s\\n" "@includedir /private/etc/sudoers.d" >> /etc/sudoers; printf "%s\\n" "\(user) ALL=(ALL) NOPASSWD: ALL" > /etc/sudoers.d/nucleic-agent; chmod 0440 /etc/sudoers.d/nucleic-agent' 2>/dev/null
        \(remount)
        NUCLEIC_AGENT_PW="$PW" NUCLEIC_PROVISION_NO_SHUTDOWN=1 NUCLEIC_PROVISION_SHARE="$SHARE" /bin/bash "$SHARE/provision-macos-guest.sh" "" "$PW" > "$SHARE/provision.log" 2>&1
        CODE=$?
        SIP=$(csrutil status 2>/dev/null | grep -qi disabled && echo 1 || echo 0)
        APP=$(test -d /Applications/NucleicVMAgent.app && echo 1 || echo 0)
        LA=$(test -f "\(plist)" && echo 1 || echo 0)
        TCC=$(sudo sqlite3 "\(tccDB)" "\(tccQuery)" 2>/dev/null || echo 0)
        printf 'CODE=%s SIP=%s APP=%s LA=%s TCC=%s\\n' "$CODE" "$SIP" "$APP" "$LA" "$TCC" > "$SHARE/STATUS"
        sync
        \(unmount)
        sudo shutdown -h now
        """
    }
}
#endif
