import Foundation

/// Which guest operating system a VM boots. The VM service began macOS-only (`VZMac*` platform,
/// restore-image install, native AppKit agent) and now also boots **Linux** guests directly on the
/// Virtualization framework (`VZGenericPlatformConfiguration` + `VZLinuxBootLoader`, a downloaded
/// kernel + rootfs, and a small vsock agent). The two share the whole control plane (vsock exec,
/// host-side computer-use surface, NAT, clone-on-boot, idle/ceiling policy); only the platform +
/// bootloader + device set, the base acquisition/provisioning, and the exec shell fork on this kind.
///
/// NB: the surrounding types keep their `MacVM*` names for now to bound churn — a neutral `VMEngine`
/// rename is a deliberate follow-up. Treat these types as "the VM service," not "the macOS VM service."
public enum GuestOS: String, Sendable, Equatable, Codable {
    case macOS
    case linux
}

/// Request to bring up a **guest VM** (Apple's `Virtualization` framework) for a session, so
/// an agent can run Mac-only work — `xcodebuild`, `xcrun simctl`, `codesign`, simulator-driven
/// end-to-end tests — inside an isolated, per-session Mac instead of on the one shared host. The
/// macOS analogue of ``ContainerSpec``: `MacVMManager` owns its lifecycle and `MacVMEngine` clones
/// the golden base bundle, boots it, and `exec`s into it over SSH.
///
/// The guest is a **clone of a pre-provisioned golden base** (see `MacVMEngine+Base`): a real macOS
/// install seeded with the dev toolchain (Xcode, the iOS/other simulators, node/npm, python/pip),
/// an SSH-reachable `agent` account, and Nucleic's host public key. Everything expensive (the ~14 GB
/// restore-image install + the toolchain provisioning) happens once; each session gets a fast
/// copy-on-write clone of it, which is what lets several agents drive independent Macs at once.
public struct MacVMSpec: Sendable, Equatable {
    /// One shared host directory made visible inside the guest with virtiofs. Opted-in macOS shares
    /// are custom-tagged single-directory devices mounted directly at their original host path;
    /// auxiliary opt-outs retain Apple's `/Volumes/My Shared Files/<name>` automount. A share may
    /// instead name an explicit ``Mount/guestPath`` — a custom mountpoint decoupled from both.
    public struct Mount: Sendable, Equatable, Codable {
        /// Host directory to share (the session's repo / worktree).
        public let host: String
        /// Logical share name. Used as the automount leaf for opt-outs; direct mounts use the
        /// original host path. Must be a filesystem-safe single token.
        public let name: String
        public let readOnly: Bool
        /// Re-create the share's original host path inside the guest. Linux bind-mounts the
        /// multi-directory share's child there; macOS mounts a custom-tagged single-directory share
        /// there with `mount_virtiofs`. Default on; set false for auxiliary automounted shares.
        public let recreateHostPath: Bool
        /// An explicit **custom mountpoint** inside a macOS guest, overriding both the original host
        /// path and the `/Volumes/My Shared Files/<name>` automount. Setting it implies a direct
        /// (custom-tagged, single-directory) virtiofs device mounted exactly here.
        ///
        /// The reason this exists: Apple's automount root contains spaces, and every consumer of the
        /// path has to quote perfectly to survive them. The base-image build stages its provisioner,
        /// assets, and readback files in one share and then hands that path to dozens of shell steps
        /// (`$0`-derived lookups, log redirection, installer/plist tooling) — one lost quote there
        /// breaks a 30-minute build. Giving that share a space-free mountpoint removes the class of
        /// failure instead of re-auditing the quoting.
        public let guestPath: String?
        public init(
            host: String, name: String, readOnly: Bool, recreateHostPath: Bool = true,
            guestPath: String? = nil
        ) {
            self.host = host
            self.name = name
            self.readOnly = readOnly
            self.recreateHostPath = recreateHostPath
            self.guestPath = guestPath
        }
    }

    /// Stable logical VM name for this session (e.g. `nucleic-mac-<sessionID.short>`). Doubles as
    /// the per-VM on-disk clone directory name and the network-lookup key.
    public let name: String
    /// Which guest OS this VM boots. Defaults to ``GuestOS/macOS`` so every existing call site keeps
    /// its behavior; a Linux session sets `.linux`, which selects the Linux platform/bootloader/device
    /// set, the Linux base bundle, and the `/bin/sh` exec shell.
    public let os: GuestOS
    /// Virtual CPU count for the guest. Clamped to the framework's allowed range at boot.
    public let cpus: Int
    /// Guest memory ceiling in GiB. Clamped to the framework's allowed range at boot.
    public let memoryGiB: Int
    /// Shared host directories surfaced to the guest over virtiofs (the repo/worktree).
    public let mounts: [Mount]
    /// Default working directory for `exec` inside the guest. For macOS this is the required,
    /// directly mounted original host path; Linux callers retain a resilient fallback. `nil` selects
    /// the agent account's home.
    public let workdir: String?
    /// Extra environment exported into every `exec`'d command inside the guest.
    public let env: [String: String]
    /// Stop the guest after this much inactivity (freeing its several GB of host RAM); the clone is
    /// kept on disk so the next turn reboots it without re-installing.
    public let idleTimeout: TimeInterval
    /// The in-guest account Nucleic SSHes in as — the provisioned, key-authorized `agent` user.
    public let sshUser: String
    /// When true this VM is booted **computer-use-capable**: created on the main queue with a
    /// host-side `VZVirtualMachineView` bound to it, so Nucleic captures its framebuffer and injects
    /// keyboard/mouse HID entirely host-side (no in-guest agent, no TCC, no SIP). Set from
    /// `SessionController.allowsMacVMComputer`. Exec-only VMs leave this false and boot headless on a
    /// background queue.
    public let computerUse: Bool

    public init(
        name: String,
        os: GuestOS = .macOS,
        cpus: Int = MacVMSettings.defaultVMCPUs,
        memoryGiB: Int = MacVMSettings.defaultVMMemoryGiB,
        mounts: [Mount] = [],
        workdir: String? = nil,
        env: [String: String] = [:],
        idleTimeout: TimeInterval = TimeInterval(MacVMSettings.defaultIdleTimeoutSeconds),
        sshUser: String = MacVMSettings.defaultSSHUser,
        computerUse: Bool = false
    ) {
        self.name = name
        self.os = os
        self.cpus = max(1, cpus)
        self.memoryGiB = max(1, memoryGiB)
        self.mounts = mounts
        self.workdir = workdir
        self.env = env
        self.idleTimeout = idleTimeout
        self.sshUser = sshUser
        self.computerUse = computerUse
    }

    /// A resilient shell `cd` prefix that tries candidates in order and never fails. The Linux VM
    /// uses this to retain its best-effort share-root fallback; it is also useful to generic callers.
    /// Returns an empty string when no usable candidates are supplied.
    public static func workdirPrefix(_ candidates: [String]) -> String {
        let usable = candidates.filter { !$0.isEmpty }
        guard !usable.isEmpty else { return "" }
        let cds = usable.map { "cd \(shellQuote($0)) 2>/dev/null" }
        return (cds + ["true"]).joined(separator: " || ") + "; "
    }

    /// The host directories a session VM shares, each at its own original path. Sharing the project
    /// root and worktree base rather than the worktree alone is what makes git work in the guest: a
    /// linked worktree's `.git` file points into `<root>/.git/worktrees/`. It matches what a per-session
    /// container mounts. A directory nested inside another share is dropped, because the outer share
    /// already shows it (and a nested mountpoint would be a non-empty directory the guest refuses to
    /// hide); the worktree gets a share of its own only when nothing covers it.
    public static func sessionShareDirectories(
        worktree: String, projectDirectories: [String]
    ) -> [String] {
        func normalized(_ path: String) -> String {
            path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        }
        func covers(_ outer: String, _ inner: String) -> Bool {
            inner == outer || inner.hasPrefix(outer == "/" ? "/" : outer + "/")
        }
        var candidates: [String] = []
        for path in (projectDirectories + [worktree]).map(normalized)
        where !path.isEmpty && !candidates.contains(path) {
            candidates.append(path)
        }
        return candidates.filter { path in
            !candidates.contains { $0 != path && covers($0, path) }
        }
    }

    /// One read-write mount per shared directory. The first keeps the historical `workspace` name;
    /// the rest are numbered, since the Linux guest's multi-directory share is keyed by name.
    public static func sessionMounts(_ directories: [String]) -> [Mount] {
        directories.enumerated().map { index, directory in
            Mount(
                host: directory, name: index == 0 ? "workspace" : "workspace-\(index)",
                readOnly: false)
        }
    }

    /// Where `path` sits under a Linux guest's share root (`<shareRoot>/<name>/<rest>`), for the
    /// best-effort fallback when the host-path bind mount is missing. `nil` when no mount covers it.
    public static func linuxSharePath(
        for path: String, mounts: [Mount], shareRoot: String
    ) -> String? {
        for mount in mounts {
            if path == mount.host { return "\(shareRoot)/\(mount.name)" }
            if path.hasPrefix(mount.host + "/") {
                return "\(shareRoot)/\(mount.name)" + path.dropFirst(mount.host.count)
            }
        }
        return nil
    }

    /// POSIX single-quote a string for safe interpolation into a guest shell command. (A local copy of
    /// ``MacVMEngine/shQuote(_:)``, which lives in the Apple-silicon-only engine and so can't be called
    /// from the arch-neutral policy layer.)
    static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// A copy of this spec under a different VM `name` — mirrors ``ContainerSpec/renamed(_:)`` so the
    /// policy layer can run a VM under a distinct physical clone name while keeping a stable key.
    public func renamed(_ newName: String) -> MacVMSpec {
        MacVMSpec(
            name: newName, os: os, cpus: cpus, memoryGiB: memoryGiB, mounts: mounts, workdir: workdir,
            env: env, idleTimeout: idleTimeout, sshUser: sshUser, computerUse: computerUse)
    }
}

/// What a suspend-to-disk save was taken **from**, written beside the save file
/// (`MacVMBundle.savedStateManifestURL`) so the restore can rebuild the exact virtual hardware.
///
/// VZ restore is configuration-exact: a `VZVirtualMachineConfiguration` that differs at all from the
/// saved one fails with `VZErrorRestore` (code 12, "invalid argument"). The resuming caller's spec is
/// built fresh from the *current* Settings (CPUs, memory) and worktree, so a Settings change made
/// while a guest sat suspended turned every later resume into a cold boot. Restoring from the
/// recorded hardware keeps that state; new Settings take effect at the next cold boot, the same as
/// for a running guest.
///
/// The host OS and app build are recorded for diagnosis only. VZ can also refuse a save after a
/// host software update, and a Nucleic update can change the device set ``MacVMEngine`` builds;
/// neither is fixable here, but naming the change tells the user why the state was lost.
public struct MacVMSavedStateManifest: Codable, Sendable, Equatable {
    public var os: GuestOS
    public var cpus: Int
    public var memoryGiB: Int
    public var mounts: [MacVMSpec.Mount]
    public var hostOSVersion: String
    public var appBuild: String
    public var savedAt: Date

    public init(
        bootSpec: MacVMSpec, hostOSVersion: String = Self.currentHostOSVersion,
        appBuild: String = Self.currentAppBuild, savedAt: Date = Date()
    ) {
        self.os = bootSpec.os
        self.cpus = bootSpec.cpus
        self.memoryGiB = bootSpec.memoryGiB
        self.mounts = bootSpec.mounts
        self.hostOSVersion = hostOSVersion
        self.appBuild = appBuild
        self.savedAt = savedAt
    }

    /// e.g. "Version 27.0 (Build 26A428)" — carries the build, so a point update registers too.
    public static var currentHostOSVersion: String {
        ProcessInfo.processInfo.operatingSystemVersionString
    }

    public static var currentAppBuild: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    /// `spec` with its configuration-shaping fields (CPUs, memory, shares) replaced by the ones the
    /// state was saved under. Everything else (workdir, env, computer use) stays the caller's: those
    /// only shape exec and the surface, never the VZ configuration.
    public func restoring(_ spec: MacVMSpec) -> MacVMSpec {
        MacVMSpec(
            name: spec.name, os: os, cpus: cpus, memoryGiB: memoryGiB, mounts: mounts,
            workdir: spec.workdir, env: spec.env, idleTimeout: spec.idleTimeout,
            sshUser: spec.sshUser, computerUse: spec.computerUse)
    }

    /// The environment change most likely to explain a refused restore, or `nil` when the host and app
    /// are unchanged since the save. The host OS comes first: Apple documents host software updates as
    /// a cause of restore failure.
    public func likelyRestoreFailureCause(
        currentHostOSVersion: String = Self.currentHostOSVersion,
        currentAppBuild: String = Self.currentAppBuild
    ) -> String? {
        if hostOSVersion != currentHostOSVersion {
            return "the host's macOS changed since the suspend (\(hostOSVersion) → \(currentHostOSVersion))"
        }
        if appBuild != currentAppBuild {
            return "Nucleic was updated since the suspend (\(appBuild) → \(currentAppBuild)), which can change the VM's virtual hardware"
        }
        return nil
    }

    public static func load(from url: URL) -> MacVMSavedStateManifest? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Self.self, from: data)
    }

    public func write(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}

/// Errors surfaced from the in-process macOS-VM engine.
public enum MacVMError: Error, Sendable, CustomStringConvertible {
    /// The Virtualization macOS-guest runtime isn't usable here (not Apple silicon, or — surfaced at
    /// VM start — no virtualization entitlement).
    case unavailable(String)
    /// An operation referenced a VM the engine isn't currently running.
    case notRunning(String)
    /// No golden base bundle exists and none could be produced (no restore image / no prebuilt path).
    case baseImageMissing(String)
    /// Installing macOS from the restore image failed. Carries the underlying message.
    case installFailed(String)
    /// Provisioning the golden base (dev toolchain, in-guest agent) failed.
    case provisionFailed(String)
    /// Cloning the base bundle for a per-session VM failed.
    case cloneFailed(String)
    /// The guest VM failed to create/start. Carries the underlying message.
    case startFailed(String)
    /// The in-guest vsock agent never became reachable within the boot deadline (the control plane is
    /// vsock-only now — there is no network fallback).
    case agentUnavailable(String)
    /// The configured maximum number of VMs is already running (host-resource / configured ceiling),
    /// so a new boot would exceed it. Carries the limit. Transient — retry once a VM frees up.
    case concurrencyLimit(Int)
    /// The golden base is exclusively in use (a build/provisioning pass or a Recovery session has it
    /// booted writable), so a new session clone can't be cut from it right now. Transient — retry.
    case baseBusy(String)
    /// Copying user-provided apps into a running guest's `/Applications` over vsock failed.
    case appInstallFailed(String)
    /// A Linux base build could not resolve its boot kernel / initrd / rootfs artifacts (bad URL,
    /// download failure, or a configured prebuilt bundle missing its files).
    case kernelMissing(String)

    public var description: String {
        switch self {
        // OS-neutral wording: these cases are shared by the macOS *and* Linux base builds (the type
        // is "the VM service"; see the note at the top of this file). The specific OS is already named
        // in the wrapped detail, so the prefixes must not hardcode "macOS".
        case let .unavailable(why): return "VM runtime unavailable: \(why)"
        case let .notRunning(name): return "VM \"\(name)\" isn't running."
        case let .baseImageMissing(why): return "No base image available: \(why)"
        case let .installFailed(msg): return "Failed to build the base VM: \(msg)"
        case let .provisionFailed(msg): return "Failed to provision the base VM: \(msg)"
        case let .cloneFailed(msg): return "Failed to clone the base VM: \(msg)"
        case let .startFailed(msg): return "Failed to start the VM: \(msg)"
        case let .agentUnavailable(msg): return "The guest agent never became reachable: \(msg)"
        case let .concurrencyLimit(n):
            return "The maximum number of VMs (\(n)) is already running. Stop one or wait for a "
                + "running VM to free up before starting another."
        case let .baseBusy(why): return "The base image is busy: \(why)"
        case let .appInstallFailed(msg): return "Failed to copy apps into the VM: \(msg)"
        case let .kernelMissing(why): return "No Linux boot artifacts available: \(why)"
        }
    }
}

/// A point-in-time reading for a running macOS guest, for the VM panel's resource monitor. Memory
/// is the configured ceiling and (best-effort) the guest's own reported free/used; CPU is a coarse
/// host-side estimate. Absent when the VM isn't running.
public struct MacVMResourceSample: Sendable, Equatable {
    public let cpuPercent: Double
    public let memoryUsedBytes: UInt64
    public let memoryTotalBytes: UInt64

    public init(cpuPercent: Double, memoryUsedBytes: UInt64, memoryTotalBytes: UInt64) {
        self.cpuPercent = min(100, max(0, cpuPercent))
        self.memoryUsedBytes = memoryUsedBytes
        self.memoryTotalBytes = memoryTotalBytes
    }

    public var memoryPercent: Double {
        memoryTotalBytes == 0 ? 0 : min(100, Double(memoryUsedBytes) / Double(memoryTotalBytes) * 100)
    }
}

/// The engine's two concurrent-guest ceilings and how full they are. It is the one place admission
/// is decided: ``MacVMEngine/ensureRunning(_:)`` admits a boot only when ``hasSlot(for:)`` holds,
/// and the host's mesh environment profile (HYDRANGEA_RUNNER §4.1) publishes ``freeSlots(for:)``.
///
/// - Every live or booting guest counts against ``totalLimit``
///   (``MacVMSettings/maxConcurrentTotalVMs``), which protects the host's memory.
/// - macOS guests also count against ``macOSLimit`` (``MacVMSettings/maxConcurrentVMs``), macOS's
///   own cap on simultaneous macOS guests. Linux guests never do.
///
/// Disk-suspended guests hold no slot and are not counted.
public struct MacVMAdmission: Sendable, Equatable {
    public let totalLimit: Int
    public let macOSLimit: Int
    /// Live or booting guests, by OS.
    public let occupied: [GuestOS: Int]
    /// Boots parked on the admission queue, by the OS each asked for.
    public let waiting: [GuestOS: Int]

    public init(
        totalLimit: Int, macOSLimit: Int, occupied: [GuestOS: Int], waiting: [GuestOS: Int] = [:]
    ) {
        self.totalLimit = totalLimit
        self.macOSLimit = macOSLimit
        self.occupied = occupied
        self.waiting = waiting
    }

    /// No VM service: both ceilings zero.
    public static let unavailable = MacVMAdmission(totalLimit: 0, macOSLimit: 0, occupied: [:])

    /// Every guest holding a slot, whatever its OS.
    public var occupiedTotal: Int { occupied.values.reduce(0, +) }

    /// How many more guests of `os` could boot right now: the room left under the total ceiling,
    /// and for macOS also under the macOS ceiling.
    public func freeSlots(for os: GuestOS) -> Int {
        let total = totalLimit - occupiedTotal
        switch os {
        case .linux: return max(total, 0)
        case .macOS: return max(min(total, macOSLimit - occupied[.macOS, default: 0]), 0)
        }
    }

    public func hasSlot(for os: GuestOS) -> Bool { freeSlots(for: os) > 0 }

    /// The ceiling a refused `os` boot hit, for the error that names it: the macOS one when that
    /// is what is full, otherwise the total.
    public func bindingLimit(for os: GuestOS) -> Int {
        if os == .macOS, occupied[.macOS, default: 0] >= macOSLimit { return macOSLimit }
        return totalLimit
    }

    /// Why a macOS boot has no slot, as a sentence for an error message: which ceiling is full.
    public var fullDescription: String {
        let macOS = occupied[.macOS, default: 0]
        if macOS >= macOSLimit {
            return "\(macOS) macOS VM\(macOS == 1 ? " is" : "s are") already running, and macOS "
                + "limits how many macOS guests run at once (\(macOSLimit))."
        }
        return "\(occupiedTotal) VM\(occupiedTotal == 1 ? " is" : "s are") already running, the "
            + "most allowed at once (\(totalLimit))."
    }

    /// Whether freeing a guest of `victim`'s OS would give a refused `os` boot its slot. A macOS
    /// boot blocked by the macOS ceiling needs a macOS guest gone, which frees a total slot too;
    /// any other refusal is the total ceiling, and any guest frees that.
    public func evicting(_ victim: GuestOS, frees os: GuestOS) -> Bool {
        if os == .macOS, occupied[.macOS, default: 0] >= macOSLimit { return victim == .macOS }
        return true
    }
}

/// Progress of the one-time base-image acquisition (restore-image download, macOS install, toolchain
/// provisioning), surfaced to the VM settings panel. `nil` once the golden base exists — the steady
/// state. Mirrors ``ContainerDownloadProgress`` in spirit but tracks the much longer install phases.
public struct MacVMBaseProgress: Sendable, Equatable {
    public enum Phase: String, Sendable, Equatable {
        case downloadingRestoreImage
        case installing
        /// macOS-27 declarative first boot: the guest account + auto-login + Remote Login are
        /// created unattended (`VZMacGuestProvisioningOptions`), then Nucleic's key is authorized.
        case firstBootSetup
        case provisioning
        /// Baking the native `NucleicVMAgent.app` (+ LaunchAgent + TCC grants) into the base.
        case installingAgent
        // ── The base-policy / finalize sub-stages (docs/MACOS_VM_POLICY_ALTERNATIVE.md). These split
        //    what used to be one opaque "Finalizing the base image" step into the specific things that
        //    actually happen, so the settings checklist shows real progress through the Lane B
        //    Recovery/TCC dance and the seal. macOS-only; the Linux build keeps using `finalizing`.
        /// Lane B step 1: boot to Recovery and `csrutil disable`.
        case disablingSIP
        /// Lane B step 2: write the agent's TCC grants into the system datastore (SIP off).
        case writingGrants
        /// Lane B step 3: boot to Recovery and `csrutil enable`.
        case reenablingSIP
        /// Lane B step 4: confirm the grants survived re-enabling SIP.
        case verifyingPolicy
        /// Lane A: enroll the local MDM and install its policy profiles.
        case applyingPolicy
        /// Boot the finished base and prove it mounts the workspace, runs hydrashell, and execs.
        case verifyingReadiness
        /// Power the guest off cleanly and stamp the recipe so the base can be cloned.
        case sealing
        /// Reading back readiness + shutting the guest down cleanly so the base can be cloned.
        /// Retained for the Linux build (and older callers); the macOS flow uses the sub-stages above.
        case finalizing
        case ready
    }
    public let phase: Phase
    /// 0…1 within the current phase when known (install/download report a fraction); `nil` for the
    /// indeterminate provisioning phase.
    public let fraction: Double?
    /// A live sub-step for the indeterminate provisioning phases — the tail of the guest's
    /// `provision.log` (e.g. "▸ [4/8] Installing Homebrew + dev tools …") so the (long, fraction-less)
    /// toolchain install shows real progress instead of a frozen spinner. `nil` when there's nothing
    /// finer to report.
    public let detail: String?

    public init(phase: Phase, fraction: Double? = nil, detail: String? = nil) {
        self.phase = phase
        self.fraction = fraction
        self.detail = detail
    }

    /// The macOS-worded label (default). Retained for the macOS base build and back-compat; the Linux
    /// build must use ``label(for:)`` so its checklist doesn't read "macOS".
    public var label: String { label(for: .macOS) }

    /// The phase's checklist label, phrased for the guest OS being built. The settings panel renders
    /// this for **both** the macOS and Linux base builds, so the Linux phrasings keep the Linux flow
    /// from mislabelling itself as macOS (`firstBootSetup`/`installingAgent` are macOS-only phases).
    public func label(for os: GuestOS) -> String {
        switch (phase, os) {
        case (.downloadingRestoreImage, .macOS): return "Downloading macOS restore image"
        case (.downloadingRestoreImage, .linux): return "Downloading the hydrangeaOS kernel + root filesystem"
        case (.installing, .macOS): return "Installing macOS into the base VM"
        case (.installing, .linux): return "Assembling the root filesystem"
        case (.firstBootSetup, _): return "Setting up the guest account (first boot, unattended)"
        case (.provisioning, .macOS): return "Installing the dev toolchain (Xcode, simulators, node, python)"
        case (.provisioning, .linux): return "Installing the hydrangeaOS desktop + toolchain"
        case (.installingAgent, _): return "Installing the in-guest agent + computer-use permissions"
        case (.disablingSIP, _): return "Preparing to grant base permissions (macOS Recovery)"
        case (.writingGrants, _): return "Granting base permissions (file, network, screen recording)"
        case (.reenablingSIP, _): return "Securing the base image (macOS Recovery)"
        case (.verifyingPolicy, _): return "Verifying the permission grants"
        case (.applyingPolicy, _): return "Enrolling MDM and installing policy profiles"
        case (.verifyingReadiness, _): return "Verifying the base boots, mounts, and builds"
        case (.sealing, _): return "Sealing the base image"
        case (.finalizing, _): return "Finalizing the base image"
        case (.ready, .macOS): return "Base macOS image ready"
        case (.ready, .linux): return "Base hydrangeaOS image ready"
        }
    }
}

/// Provisioning state of the golden base bundle, read from its `bundle.json`. Drives the VM settings
/// panel. Computer use runs **host-side** (the guest's virtual display + HID), so it needs no
/// provisioning at all — `computerUseReady` is just "installed". The optional in-guest **semantic AX
/// agent** (`axAgentReady`) is the one thing that still needs SIP (docs/MACOS_VM.md §12.5). Tolerant
/// of older bases missing the newer keys.
public struct MacVMBaseStatus: Sendable, Equatable {
    /// A clean macOS was installed into the bundle.
    public var installed: Bool
    /// The key-authorized `agent` account exists (macOS-27 declarative first boot, or the manual
    /// Setup-Assistant path). Nucleic can SSH in — the precondition for the toolchain/agent pass.
    public var accountProvisioned: Bool
    /// The dev toolchain provisioning ran to completion (Xcode CLT, Homebrew, node/python, the
    /// `/etc/zshenv` PATH) — the base is exec-ready.
    public var provisioned: Bool
    /// `NucleicVMAgent.app` + its LaunchAgent are installed in the guest (the optional AX add-on).
    public var agentInstalled: Bool
    /// SIP is disabled in the guest (required to write the AX agent's TCC grants).
    public var sipDisabled: Bool
    /// The AX agent is installed AND its TCC grants are in place — semantic `ax_*` control will work.
    public var axAgentReady: Bool
    /// The guest is enrolled in the local Nucleic MDM (User-Approved) — `profiles status -type
    /// enrollment` reported *User Approved* at base build (docs/MACOS_VM_MDM.md §4, Mode A).
    public var mdmEnrolled: Bool
    /// The MDM-delivered configuration profiles (FDA PPPC + notification suppression) are installed in
    /// the sealed base, so every clone inherits them with SIP on.
    public var profilesInstalled: Bool
    /// **Lane B** (docs/MACOS_VM_POLICY_ALTERNATIVE.md): the datastore policy grants were written into
    /// the system `TCC.db` under transient SIP-off and **verified present with SIP re-enabled** — the
    /// FDA / Network Volumes / Screen Recording / Accessibility / PostEvent rows a clone inherits with
    /// SIP on. This is the Lane B analogue of ``mdmEnrolled`` + ``profilesInstalled`` and is what the
    /// recipe gate requires for a datastore-lane base.
    public var policyGrantsVerified: Bool
    /// Installed guest OS version / build, for display + host-compatibility checks (a macOS version
    /// like `26.0`, or an Ubuntu release like `24.04`).
    public var osVersion: String?
    public var buildVersion: String?
    /// Which guest OS this base holds. Defaults to macOS so older `bundle.json` files (which predate
    /// the key) read back correctly.
    public var os: GuestOS

    /// The **provisioning-recipe version** this base was last provisioned under
    /// (``MacVMEngine/provisioningRecipe(for:)``) — a monotonic integer the app bumps whenever the
    /// bundled provisioning assets (the provision script, the in-guest agent, default packages) change
    /// in a way that requires re-provisioning an already-built base. Persisted so a later app launch
    /// can tell a base built under an older recipe apart from a current one and force a re-provision
    /// (the VM analogue of bumping the container image tag). `nil` on a base built before recipe
    /// tracking existed — grandfathered to the current recipe on first launch, never reprovisioned for
    /// the mere absence of the key.
    public var provisioningRecipe: Int?

    /// Absolute host paths of the user "Included apps" (`.app` bundles) that were staged into THIS
    /// base's `/Applications`. Recorded so that when a from-scratch rebuild **replaces** this base
    /// (`buildBaseImage` reinstalls macOS into a new bundle), the apps the user had installed here are
    /// carried forward into the new base automatically — even ones since dropped from the live
    /// "Included apps" list (e.g. a source bundle moved so ``MacVMSettings/bundledAppPaths`` filtered it
    /// out). Empty on a base built before this tracking existed. Best-effort at re-install time: a
    /// carried path whose source no longer exists on the host is simply skipped.
    public var installedAppPaths: [String]
    /// Ids of the "Common packages" (``MacVMPackage``) installed into THIS base, recorded for the same
    /// carry-forward-on-rebuild reason as ``installedAppPaths``.
    public var installedPackageIDs: [String]
    /// Why the most recent provisioning pass on this base failed (the thrown error plus the host build
    /// log's path), cleared when the next pass starts. Persisted rather than held by the settings tab
    /// that started the build: that tab's state dies when the view is rebuilt, and a launch-time
    /// re-provision has no UI caller at all — both left the panel saying only "rebuild".
    public var lastProvisionFailure: String?

    /// Computer use (screenshot + click/type/scroll) works host-side on ANY installed base — no
    /// provisioning, no SIP. So "computer-use-ready" is simply "installed".
    public var computerUseReady: Bool { installed }

    public init(
        installed: Bool = false, accountProvisioned: Bool = false, provisioned: Bool = false,
        agentInstalled: Bool = false, sipDisabled: Bool = false, axAgentReady: Bool = false,
        osVersion: String? = nil, buildVersion: String? = nil, os: GuestOS = .macOS,
        provisioningRecipe: Int? = nil, installedAppPaths: [String] = [],
        installedPackageIDs: [String] = [], mdmEnrolled: Bool = false,
        profilesInstalled: Bool = false, policyGrantsVerified: Bool = false,
        lastProvisionFailure: String? = nil
    ) {
        self.installed = installed
        self.accountProvisioned = accountProvisioned
        self.provisioned = provisioned
        self.agentInstalled = agentInstalled
        self.sipDisabled = sipDisabled
        self.axAgentReady = axAgentReady
        self.osVersion = osVersion
        self.buildVersion = buildVersion
        self.os = os
        self.provisioningRecipe = provisioningRecipe
        self.installedAppPaths = installedAppPaths
        self.installedPackageIDs = installedPackageIDs
        self.mdmEnrolled = mdmEnrolled
        self.profilesInstalled = profilesInstalled
        self.policyGrantsVerified = policyGrantsVerified
        self.lastProvisionFailure = lastProvisionFailure
    }

    /// Parse from a decoded `bundle.json` dictionary, defaulting any keys an older base predates.
    public init(json: [String: Any]) {
        self.init(
            installed: json["installed"] as? Bool ?? false,
            accountProvisioned: json["accountProvisioned"] as? Bool ?? false,
            provisioned: json["provisioned"] as? Bool ?? false,
            agentInstalled: json["agentInstalled"] as? Bool ?? false,
            sipDisabled: json["sipDisabled"] as? Bool ?? false,
            // Accept the legacy `computerUseReady` key (its old meaning was the agent path).
            axAgentReady: (json["axAgentReady"] as? Bool) ?? (json["computerUseReady"] as? Bool) ?? false,
            osVersion: json["osVersion"] as? String,
            buildVersion: json["buildVersion"] as? String,
            os: (json["os"] as? String).flatMap(GuestOS.init(rawValue:)) ?? .macOS,
            provisioningRecipe: json["provisioningRecipe"] as? Int,
            installedAppPaths: json["installedAppPaths"] as? [String] ?? [],
            installedPackageIDs: json["installedPackageIDs"] as? [String] ?? [],
            mdmEnrolled: json["mdmEnrolled"] as? Bool ?? false,
            profilesInstalled: json["profilesInstalled"] as? Bool ?? false,
            policyGrantsVerified: json["policyGrantsVerified"] as? Bool ?? false,
            lastProvisionFailure: json["lastProvisionFailure"] as? String)
    }

    /// Serialize back to the `bundle.json` dictionary shape (JSON-safe values only).
    public var dictionary: [String: Any] {
        var d: [String: Any] = [
            "installed": installed, "accountProvisioned": accountProvisioned,
            "provisioned": provisioned, "agentInstalled": agentInstalled,
            "sipDisabled": sipDisabled, "axAgentReady": axAgentReady,
            "os": os.rawValue,
        ]
        if let osVersion { d["osVersion"] = osVersion }
        if let buildVersion { d["buildVersion"] = buildVersion }
        if let provisioningRecipe { d["provisioningRecipe"] = provisioningRecipe }
        if !installedAppPaths.isEmpty { d["installedAppPaths"] = installedAppPaths }
        if !installedPackageIDs.isEmpty { d["installedPackageIDs"] = installedPackageIDs }
        if mdmEnrolled { d["mdmEnrolled"] = mdmEnrolled }
        if profilesInstalled { d["profilesInstalled"] = profilesInstalled }
        if policyGrantsVerified { d["policyGrantsVerified"] = policyGrantsVerified }
        if let lastProvisionFailure { d["lastProvisionFailure"] = lastProvisionFailure }
        return d
    }

    /// A one-line human summary for the settings panel.
    public var summary: String {
        if !installed {
            return os == .linux ? "No Linux base image built yet." : "No base image built yet."
        }
        if os == .linux {
            // Linux computer-use + exec are host-side + vsock — no account/SIP/AX concepts apply.
            return provisioned
                ? "Ready — Linux desktop + builds + computer use."
                : "Installed — provisioning the Linux desktop + toolchain is incomplete."
        }
        if !accountProvisioned { return "Installed — account setup incomplete." }
        if axAgentReady { return "Ready — builds + computer use + semantic AX." }
        if provisioned { return "Ready — builds + computer use." }
        return "Installed — computer use ready; toolchain provisioning incomplete."
    }
}

// MARK: - The SDK's VM spec (C1 D4)

extension GuestOS {
    /// The SDK's guest OS for this one (the raw values are equal; D6 makes `GuestOS` a typealias).
    public init(_ guestOS: WorkspaceGuestOS) {
        switch guestOS {
        case .macOS: self = .macOS
        case .linux: self = .linux
        }
    }

    /// This guest OS as the SDK's value.
    public var workspaceGuestOS: WorkspaceGuestOS {
        switch self {
        case .macOS: return .macOS
        case .linux: return .linux
        }
    }
}

extension MacVMSpec {
    /// The engine's spec for an SDK `VMSpec` (C1 D4), macOS and Linux guests alike: field for field,
    /// with `guestUser` as the exec account and a display as a computer-use boot. Three fields have
    /// no engine counterpart yet and are not carried: `diskGiB` (a clone is the base's size), the
    /// display's pixel size (the engine boots one fixed display) and `baseImage` (the engine clones
    /// its provisioner's default base, so the conformance refuses any other variant before this).
    public init(_ spec: VMSpec) {
        self.init(
            name: spec.name,
            os: GuestOS(spec.guestOS),
            cpus: spec.cpus,
            memoryGiB: spec.memoryGiB,
            mounts: spec.mounts.map {
                Mount(
                    host: $0.host, name: $0.name, readOnly: $0.readOnly,
                    recreateHostPath: $0.recreateHostPath, guestPath: $0.guestPath)
            },
            workdir: spec.workdir,
            env: spec.env,
            idleTimeout: spec.idleTimeout,
            sshUser: spec.guestUser,
            computerUse: spec.wantsDisplay)
    }
}
