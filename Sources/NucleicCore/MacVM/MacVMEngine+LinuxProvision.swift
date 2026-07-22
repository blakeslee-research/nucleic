import Foundation
#if arch(arm64)
import Virtualization
#endif

#if arch(arm64)
/// A one-shot resume gate: whichever of the VZ stop delegate or the timeout fires first delivers its
/// value to the awaiting continuation exactly once; the loser is a no-op. Thread-safe (both fire from
/// arbitrary queues). Used to await a self-powering-off base-build boot without blocking a thread.
final class OnceResumer: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<Bool, Never>?
    private var pending: Bool?

    /// Attach the awaiting continuation. If a value already arrived, resume immediately.
    func attach(_ c: CheckedContinuation<Bool, Never>) {
        lock.lock()
        if let v = pending {
            lock.unlock()
            c.resume(returning: v)
        } else {
            cont = c
            lock.unlock()
        }
    }

    /// Deliver `value` once. Resumes an already-attached continuation, else latches for `attach`.
    func fire(_ value: Bool) {
        lock.lock()
        if pending != nil { lock.unlock(); return }
        pending = value
        let c = cont
        cont = nil
        lock.unlock()
        c?.resume(returning: value)
    }
}

extension MacVMEngine {
    // MARK: - Linux base build: the two in-guest boots

    /// **Phase 1** — boot the kernel + bootstrap initramfs with the empty root disk and the provisioning
    /// payload shared in over virtiofs, and wait for its `/init` to format the disk, unpack the rootfs,
    /// bake in the agent, and power off. Headless: no graphics/vsock/network — just block + virtiofs +
    /// console (the console log lands next to the bundle for diagnosis).
    func runLinuxBootstrapBoot(bundle: MacVMBundle, artifacts: LinuxArtifacts) async throws {
        let initramfs = try ensureBootstrapInitramfs()
        let payloadDir = try await stageProvisioningPayload(
            rootfsTarball: artifacts.rootfsTarball, kernel: artifacts.kernel)
        defer { try? FileManager.default.removeItem(at: payloadDir) }
        // The payload rides in as a raw tar on a second virtio-blk disk (not virtiofs): modern Ubuntu
        // arm64 kernels ship virtiofs as a module absent from the busybox initramfs, but virtio_blk is
        // built-in. `/init` finds the disk by its `ustar` magic and untars it.
        let payloadDisk = try makePayloadDiskImage(from: payloadDir)
        defer { try? FileManager.default.removeItem(at: payloadDisk) }

        let config = try makeLinuxPhaseConfig(
            kernel: bundle.kernelURL, initrd: initramfs, cmdline: "console=hvc0",
            rootDisk: bundle.diskImageURL, consoleLog: bundle.root.appendingPathComponent("bootstrap.log"),
            withNetwork: false, withVsock: false, payloadDisk: payloadDisk)

        try await bootAndAwaitPowerOff(
            config: config, label: "linux-bootstrap", timeout: 600,
            onTimeout: "the bootstrap boot didn't finish assembling the root filesystem in time")
    }

    /// **Phase 2** — boot the installed rootfs; its first-boot unit installs the desktop + toolchain. We
    /// wait for the agent (vsock), poll the `provisioned` flag it writes (streaming the guest's own
    /// progress line into the base progress), then power off cleanly to seal the base.
    func runLinuxProvisionBoot(bundle: MacVMBundle) async throws {
        let config = try makeLinuxPhaseConfig(
            kernel: bundle.kernelURL, initrd: bundle.initrdURL, cmdline: Self.defaultLinuxCommandLine,
            rootDisk: bundle.diskImageURL, consoleLog: bundle.root.appendingPathComponent("provision.log"),
            withNetwork: true, withVsock: true, payloadDisk: nil)

        let instance = MacVMInstance(configuration: config, label: "linux-provision")
        try await instance.start()
        defer { Task { await instance.stop() } }

        // Wait for the agent to answer (it starts at multi-user.target, well before apt finishes).
        try await awaitAgentReadyOnInstance(instance, timeout: 300)

        // Poll the readiness flag the provisioner writes when the desktop + toolchain are in.
        let deadline = Date().addingTimeInterval(3600)  // apt of a desktop can take a while
        while Date() < deadline {
            let flag = await runOnInstance(instance, "test -f /var/lib/nucleic/provisioned && echo READY")
            if flag.stdout.contains("READY") {
                await instance.stop()
                return
            }
            let step = await runOnInstance(instance, "cat /var/lib/nucleic/progress 2>/dev/null | tr -d '\\n'")
            let detail = step.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            baseProgress = MacVMBaseProgress(
                phase: .provisioning, fraction: nil,
                detail: detail.isEmpty ? "Installing the narOS desktop + toolchain" : detail)
            try? await Task.sleep(nanoseconds: 5_000_000_000)
        }
        throw MacVMError.provisionFailed(
            "Linux base provisioning didn't finish within the deadline (see provision.log in the bundle)")
    }

    /// Boot `config` on a background queue and resume once the guest powers itself off (its `/init`
    /// calls `poweroff`). Force-stops and throws on the timeout. The VZ stop delegate and the timeout
    /// race to a one-shot resumer, so no cooperative thread is ever blocked on a semaphore.
    private func bootAndAwaitPowerOff(
        config: VZVirtualMachineConfiguration, label: String, timeout: TimeInterval, onTimeout: String
    ) async throws {
        let instance = MacVMInstance(configuration: config, label: label)
        let resumer = OnceResumer()
        // Register the stop hook BEFORE start so a fast poweroff can't be missed.
        instance.setOnStop { resumer.fire(true) }
        try await instance.start()

        let timeoutTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            resumer.fire(false)
        }
        let poweredOff = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            resumer.attach(c)
        }
        timeoutTask.cancel()
        if !poweredOff {
            await instance.stop()
            throw MacVMError.installFailed(onTimeout)
        }
    }

    // MARK: - Agent readiness / exec against an out-of-registry instance

    /// Wait until the agent on `instance` answers a vsock `ping` (used during the base build, where the
    /// instance isn't in the `live` registry).
    private func awaitAgentReadyOnInstance(_ instance: MacVMInstance, timeout: TimeInterval) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let box = try? await withAgentTimeout(seconds: 5, {
                try await instance.connectAgent(port: MacVMAgentWire.port)
            }) {
                let client = MacVMAgentClient(connection: box)
                if let pong = try? await client.request(op: "ping", timeout: 5),
                    pong["version"]?.intValue == MacVMAgentWire.version
                {
                    await client.close()
                    return
                }
                await client.close()
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        throw MacVMError.agentUnavailable("the Linux guest agent never answered within the boot deadline")
    }

    /// Run one command in `instance` over the vsock exec channel and collect its stdout + exit code.
    private func runOnInstance(_ instance: MacVMInstance, _ command: String) async -> (exitCode: Int32, stdout: String) {
        do {
            let channel = try await openExecChannel(
                instance: instance, label: "linux-provision", workdir: nil, env: [:], remoteBody: command)
            var out = ""
            do {
                for try await line in channel.stdoutLines { out += String(decoding: line, as: UTF8.self) + "\n" }
            } catch {}
            let code = await channel.wait()
            return (code, out)
        } catch {
            return (-1, "")
        }
    }

    // MARK: - Provisioning payload + bootstrap initramfs

    /// Stage the phase-1 provisioning payload into a temp directory (packed into the payload disk by
    /// ``makePayloadDiskImage``): the narOS-vm rootfs tarball, the vsock agent binary, the provisioning
    /// script + systemd units, and the **kernel modules** matching the external kernel (baked into the
    /// rootfs by the bootstrap — the minimal rootfs ships none, and modern kernels modularize vsock/gpu).
    func stageProvisioningPayload(rootfsTarball: URL, kernel: URL) async throws -> URL {
        let fm = FileManager.default
        let dir = storageRoot.appendingPathComponent("linux-prov-payload", isDirectory: true)
        try? fm.removeItem(at: dir)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        // Name the rootfs so /init picks the right decompressor.
        let rootfsName = rootfsTarball.pathExtension == "gz" ? "rootfs.tar.gz" : "rootfs.tar.xz"
        try fm.copyItem(at: rootfsTarball, to: dir.appendingPathComponent(rootfsName))

        try fm.copyItem(
            at: try await ensureLinuxAgentBinary(), to: dir.appendingPathComponent("nucleic-linux-agent"))
        try fm.copyItem(
            at: linuxAsset("guest/nucleic-linux-agent/systemd/nucleic-linux-agent.service"),
            to: dir.appendingPathComponent("nucleic-linux-agent.service"))
        try fm.copyItem(
            at: linuxAsset("guest/linux-base/provision/provision-linux-guest.sh"),
            to: dir.appendingPathComponent("provision-linux-guest.sh"))
        try fm.copyItem(
            at: linuxAsset("guest/linux-base/provision/nucleic-firstboot.service"),
            to: dir.appendingPathComponent("nucleic-firstboot.service"))
        try fm.copyItem(
            at: linuxAsset("guest/linux-base/provision/nucleic-modsetup.service"),
            to: dir.appendingPathComponent("nucleic-modsetup.service"))
        // The AT-SPI semantic agent (docs/LINUX_VM_SEMANTIC_AGENT.md Phase 1): a prebuilt Rust binary +
        // its systemd *user* unit. Optional — if the binary isn't built yet, the base still ships (the
        // host falls back to screenshot + pixel actions), so a missing artifact is a warning, not fatal.
        if let a11y = await ensureLinuxA11yAgentBinary() {
            try fm.copyItem(at: a11y, to: dir.appendingPathComponent("nucleic-a11y-agent"))
            try fm.copyItem(
                at: linuxAsset("guest/nucleic-a11y-agent/systemd/nucleic-a11y-agent.service"),
                to: dir.appendingPathComponent("nucleic-a11y-agent.service"))
            // Phase 2: the Mutter geometry helper (GNOME Shell extension) that gives the agent the
            // focused window's true global origin. Shipped alongside the a11y agent.
            try fm.copyItem(
                at: linuxAsset("guest/mutter-geometry-helper/metadata.json"),
                to: dir.appendingPathComponent("geometry-metadata.json"))
            try fm.copyItem(
                at: linuxAsset("guest/mutter-geometry-helper/extension.js"),
                to: dir.appendingPathComponent("geometry-extension.js"))
        }
        try stageKernelModules(into: dir, kernel: kernel)
        return dir
    }

    /// Fetch the `linux-modules{,-extra}-<ver>-generic` matching the external kernel (version pinned by
    /// the cloud image manifest) into `dir/modules.tar.gz` via `scripts/fetch-kernel-modules.sh`. The
    /// base boots an external kernel against a modules-less cloud rootfs; without these the in-guest
    /// agent can't bind AF_VSOCK (module) and the desktop has no virtio_gpu.
    private func stageKernelModules(into dir: URL, kernel: URL) throws {
        // The modules must match the EXTERNAL kernel (Ubuntu), NOT the narOS rootfs userland — so the
        // manifest is its own pinned URL (NAROS.md §7.4), decoupled from the rootfs source (which is now
        // a narOS OCI artifact, not the Ubuntu cloud tarball this used to derive the manifest from).
        let manifest = MacVMSettings.linuxModulesManifestURL
        let script = linuxAsset("scripts/fetch-kernel-modules.sh")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = [script.path, manifest, dir.path]
        // macOS has no system zstd (Debian debs are data.tar.zst); make Homebrew/CI zstd discoverable.
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
        proc.environment = env
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0,
            FileManager.default.fileExists(atPath: dir.appendingPathComponent("modules.tar.gz").path)
        else {
            throw MacVMError.provisionFailed(
                "could not fetch the kernel modules matching the external kernel "
                    + "(scripts/fetch-kernel-modules.sh exited \(proc.terminationStatus)). The base boots an "
                    + "external kernel against a modules-less cloud rootfs; without vsock/gpu modules the "
                    + "in-guest agent can't come up. Needs curl + a zstd decoder on PATH (brew install zstd).")
        }

        // The modules must be the ones for the kernel we actually boot. The script reads the live cloud-
        // image manifest while the kernel comes from the cache, so a respin upstream (7.0.0-27 → -28)
        // can hand back modules for a kernel we don't have — and then `/lib/modules/$(uname -r)` is
        // missing in the guest, `modprobe vmw_vsock_virtio_transport` fails, and the agent can never
        // bind AF_VSOCK. The artifact cache keeps them in step; this asserts it rather than trusting it,
        // because the failure it prevents surfaces 5+ minutes later as an opaque agent timeout.
        let modulesRelease = (try? String(
            contentsOf: dir.appendingPathComponent("kernel-release"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let modulesRelease, !modulesRelease.isEmpty,
            let kernelRelease = Self.kernelRelease(of: kernel), kernelRelease != modulesRelease
        {
            throw MacVMError.provisionFailed(
                "the downloaded kernel modules (\(modulesRelease)) don't match the kernel the base "
                    + "boots (\(kernelRelease)). Upstream respun the rolling cloud image; delete the "
                    + "Linux base image (which now also clears the artifact cache) and rebuild so both "
                    + "are fetched fresh.")
        }
    }

    /// Build (once, cached) the bootstrap initramfs via `scripts/build-linux-bootstrap.sh` — portable
    /// (busybox download + `ar`/`tar`/`gzip`/`python3`, all present on macOS). Returns its path.
    func ensureBootstrapInitramfs() throws -> URL {
        let fm = FileManager.default
        let out = linuxArtifactsDir.appendingPathComponent("nucleic-bootstrap.cpio.gz")
        if fm.fileExists(atPath: out.path) { return out }
        try fm.createDirectory(at: linuxArtifactsDir, withIntermediateDirectories: true)
        let script = linuxAsset("scripts/build-linux-bootstrap.sh")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = [script.path]
        var env = ProcessInfo.processInfo.environment
        env["OUT"] = out.path
        proc.environment = env
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0, fm.fileExists(atPath: out.path) else {
            throw MacVMError.installFailed(
                "could not build the Linux bootstrap initramfs (scripts/build-linux-bootstrap.sh exited \(proc.terminationStatus))")
        }
        return out
    }

    /// Resolve the prebuilt Linux **agent binary** (static-C control agent), fetching it if needed. The
    /// Mac host can't compile a Linux binary, so it's a CI-published artifact: prefer a locally
    /// built/bundled copy (dev / `LinuxAssets`), else the cached download, else pull it from its GHCR
    /// image (`MacVMSettings.linuxAgentImage`) and cache it — no manual `build.sh` step required. Throws
    /// a concise, self-contained error only when the download itself fails (offline / private package).
    func ensureLinuxAgentBinary() async throws -> URL {
        let fm = FileManager.default
        // 1. A locally built/bundled binary wins (a fresh dev build, or a shipped resource).
        let local = linuxAsset("guest/nucleic-linux-agent/build/nucleic-linux-agent")
        if fm.fileExists(atPath: local.path) { return local }
        // 2. Else the cached download — but only while it still matches the layer the tag resolves to.
        //    This image is published as `:latest`, so the *name* never changes when CI republishes it;
        //    pinning the digest is the only thing that makes a republish reach an existing install
        //    (MacVMEngine+LinuxArtifactCache).
        let cached = linuxArtifactsDir.appendingPathComponent("nucleic-linux-agent")
        do {
            let url = try await cachedOCIArtifact(
                ref: MacVMSettings.linuxAgentImage, cache: cached, label: "the narOS guest agent")
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url
        } catch {
            throw MacVMError.provisionFailed(
                "couldn't download the Linux guest agent from \(MacVMSettings.linuxAgentImage): "
                    + "\(error). Check your network connection and try again.")
        }
    }

    /// Resolve the prebuilt Linux **a11y (AT-SPI) agent binary** (Rust), fetching it if needed. Like
    /// ``ensureLinuxAgentBinary`` but **best-effort**: its absence is non-fatal (the base ships without
    /// semantic ax_* and the host falls back to pixels), so a missing local copy *and* a failed
    /// download both yield `nil` rather than throwing.
    func ensureLinuxA11yAgentBinary() async -> URL? {
        let fm = FileManager.default
        let local = linuxAsset("guest/nucleic-a11y-agent/build/nucleic-a11y-agent")
        if fm.fileExists(atPath: local.path) { return local }
        // Digest-pinned like the control-plane agent: `:latest` is republished in place, so a
        // name-keyed cache would freeze whatever build happened to land here first.
        let cached = linuxArtifactsDir.appendingPathComponent("nucleic-a11y-agent")
        guard let url = try? await cachedOCIArtifact(
            ref: MacVMSettings.linuxA11yAgentImage, cache: cached, label: "the narOS a11y agent")
        else {
            return nil  // best-effort: ship the base without the semantic agent
        }
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    /// Resolve a repo-relative Linux asset. Order: `NUCLEIC_LINUX_ASSETS` override, a bundled
    /// `LinuxAssets` resource dir, else the repo root inferred from this source file (dev / spike /
    /// tests). Returns the path even if absent so callers surface a precise "missing X" error.
    func linuxAsset(_ relativePath: String) -> URL {
        let fm = FileManager.default
        if let override = ProcessInfo.processInfo.environment["NUCLEIC_LINUX_ASSETS"] {
            let u = URL(fileURLWithPath: override).appendingPathComponent(relativePath)
            if fm.fileExists(atPath: u.path) { return u }
        }
        if let res = Bundle.main.resourceURL {
            let u = res.appendingPathComponent("LinuxAssets").appendingPathComponent(relativePath)
            if fm.fileExists(atPath: u.path) { return u }
        }
        // Dev fallback: …/Sources/NucleicCore/MacVM/<thisfile> → repo root is four levels up.
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return repoRoot.appendingPathComponent(relativePath)
    }

    // MARK: - Phase config builder

    /// Assemble a VZ config for one base-build boot: an external kernel + initrd, a writable root disk,
    /// a serial console → `consoleLog`, and (optionally) NAT networking, the vsock agent device, and a
    /// read-only **payload disk** (a raw tar the bootstrap untars). Deliberately minimal — no graphics/HID
    /// (the base build is headless).
    func makeLinuxPhaseConfig(
        kernel: URL, initrd: URL, cmdline: String, rootDisk: URL, consoleLog: URL,
        withNetwork: Bool, withVsock: Bool, payloadDisk: URL?
    ) throws -> VZVirtualMachineConfiguration {
        let config = VZVirtualMachineConfiguration()
        config.platform = VZGenericPlatformConfiguration()
        let bootLoader = VZLinuxBootLoader(kernelURL: kernel)
        bootLoader.initialRamdiskURL = initrd
        bootLoader.commandLine = cmdline
        config.bootLoader = bootLoader

        config.cpuCount = Self.clampCPU(MacVMSettings.defaultVMCPUs)
        config.memorySize = Self.clampMemory(UInt64(MacVMSettings.defaultVMMemoryGiB) * 1024 * 1024 * 1024)

        // Root disk first (→ /dev/vda), then the read-only payload tar (→ /dev/vdb) when provided. The
        // bootstrap `/init` doesn't rely on that ordering — it detects each by content — but keeping root
        // first matches the phase-2 boot (which attaches only the root disk).
        let rootAttachment = try VZDiskImageStorageDeviceAttachment(url: rootDisk, readOnly: false)
        var storage: [VZStorageDeviceConfiguration] = [VZVirtioBlockDeviceConfiguration(attachment: rootAttachment)]
        if let payloadDisk {
            let payloadAttachment = try VZDiskImageStorageDeviceAttachment(url: payloadDisk, readOnly: true)
            storage.append(VZVirtioBlockDeviceConfiguration(attachment: payloadAttachment))
        }
        config.storageDevices = storage

        if withNetwork {
            let net = VZVirtioNetworkDeviceConfiguration()
            net.macAddress = VZMACAddress.randomLocallyAdministered()
            net.attachment = VZNATNetworkDeviceAttachment()
            config.networkDevices = [net]
        }
        if withVsock {
            config.socketDevices = [VZVirtioSocketDeviceConfiguration()]
        }

        let console = VZVirtioConsoleDeviceSerialPortConfiguration()
        console.attachment = try VZFileSerialPortAttachment(url: consoleLog, append: false)
        config.serialPorts = [console]

        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        config.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]

        try config.validate()
        return config
    }

    /// Pack the staged provisioning payload directory into a single **ustar** tar written as a raw disk
    /// image (its bytes ARE the disk). The bootstrap attaches it read-only as a second virtio-blk device
    /// and untars it — no filesystem driver, so it needs only the built-in `virtio_blk`. ustar puts a
    /// `ustar` magic at byte 257 of the first header, which `/init` uses to tell the payload disk from
    /// the (empty) root disk regardless of enumeration order. tar pads to 512-multiple records, which
    /// satisfies VZ's disk-size requirement.
    func makePayloadDiskImage(from dir: URL) throws -> URL {
        let image = storageRoot.appendingPathComponent("linux-prov-payload.img")
        try? FileManager.default.removeItem(at: image)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        // `-C dir .` archives the payload files at the archive root (./rootfs.tar.xz, ./nucleic-…).
        proc.arguments = ["--format", "ustar", "-cf", image.path, "-C", dir.path, "."]
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0, FileManager.default.fileExists(atPath: image.path) else {
            throw MacVMError.installFailed("could not pack the Linux provisioning payload into a tar disk image")
        }
        return image
    }
}
#endif
