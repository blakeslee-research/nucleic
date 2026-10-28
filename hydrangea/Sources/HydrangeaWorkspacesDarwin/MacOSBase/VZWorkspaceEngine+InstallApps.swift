#if os(macOS)
import Foundation
import HydrangeaWorkspaces
#if arch(arm64)
import Virtualization
#endif

/// **Copy user-provided `.app` bundles into a guest over vsock** — the runtime counterpart to baking
/// them into the base at build time (`scripts/provision-macos-guest.sh` §7½). Two entry points share
/// one streaming core:
///
///  * ``installApps(name:appPaths:)`` targets a RUNNING session clone (Settings → "Copy to running
///    VMs"), so a live VM gets the apps without a restart.
///  * ``installAppsIntoBase(appPaths:)`` briefly boots the **golden base** writable, copies the apps
///    into it, and powers it back off — so newly-added apps persist into every FUTURE clone WITHOUT the
///    ~30-minute reinstall+reprovision a full rebuild costs (Settings → "Add to base image").
///
/// The transfer itself is network-free: the host `tar`s the bundles and streams the archive straight
/// into a guest `tar -x` over the native agent's `exec` stdin (``MacVMExecChannel/writeStdinRaw``).
extension VZWorkspaceEngine {
    /// The `.app` bundle paths in `paths` that still exist on disk as directories (a moved/deleted
    /// bundle, or a non-`.app` path, is silently dropped) — the cheap pre-flight both entry points use.
    static func existingAppBundles(_ paths: [String]) -> [String] {
        let fm = FileManager.default
        return paths.filter { path in
            var isDir: ObjCBool = false
            return path.hasSuffix(".app")
                && fm.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        }
    }

    /// Concatenate `a` then `b`, dropping exact-string duplicates while preserving first-seen order.
    /// Used to union a live Settings selection (apps/packages) with the set carried forward from a base
    /// being replaced, so the settings order wins and a value present in both appears once.
    static func orderedUnion(_ a: [String], _ b: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for value in a + b where seen.insert(value).inserted { out.append(value) }
        return out
    }

    /// Keep the first path for each distinct `.app` **leaf name** (e.g. `Foo.app`), dropping later
    /// paths that would land on the same `/Applications/<leaf>`. Both the base staging (build time) and
    /// the streaming injector key the destination on the leaf, so two source paths sharing a leaf would
    /// otherwise collide; de-duping here keeps the first (Settings-order) one.
    static func dedupedByLeaf(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for path in paths where seen.insert(URL(fileURLWithPath: path).lastPathComponent).inserted {
            out.append(path)
        }
        return out
    }

    /// The file name a `.app` bundle is staged under in the provisioning share's `user-apps/` —
    /// `Xcode.app` → `Xcode.app.tar`. The provisioner keys on the `.app.tar` suffix and
    /// strips it back off to get the install name (`provision-macos-guest.sh` §7½).
    static func stagedArchiveName(forBundleAt source: URL) -> String {
        "\(source.lastPathComponent).tar"
    }

    /// **`tar` the `.app` bundle at `source` into `<directory>/<Name>.app.tar`** — how every bundle is
    /// handed to the base provisioner.
    ///
    /// The share is virtiofs, and a bundle copied out of it **file by file** does not survive: a
    /// symlink's own metadata can only be read by opening the *link* (`copyfile(3)` with
    /// `COPYFILE_NOFOLLOW`), a virtiofs vnode can't be opened that way, and the kernel answers `ELOOP`
    /// — *"Too many levels of symbolic links"*. `ditto` fails outright; `cp -Rp` fails on every one of
    /// Xcode's 11160 symlinks; `tar` reading the share warns once per symlink, exits 0 anyway, and
    /// lands a **bit-damaged** Xcode whose `xcodebuild` is SIGKILLed by the kernel's code-signing check
    /// (and which Finder calls *"damaged and can't be opened"*).
    ///
    /// Archiving here inverts the problem. Every per-file read happens on the host's APFS, where
    /// symlinks, xattrs and Xcode's ~32000 hardlinks are all faithful; the guest then makes ONE
    /// sequential read of ONE file off the share and re-creates the tree locally on APFS. Same disk
    /// cost as the tree copy this replaces, and the whole ELOOP class is gone.
    ///
    /// Throws ``MacVMError/provisionFailed(_:)`` when `tar` can't be started or exits nonzero; a
    /// partial archive is removed rather than left to be staged as if it were whole.
    @discardableResult
    static func stageAppArchive(at source: URL, into directory: URL) throws -> URL {
        let destination = directory.appendingPathComponent(stagedArchiveName(forBundleAt: source))
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        // `-C <parent> <leaf>` roots the archive at the bundle itself, so the guest unpacks it straight
        // into /Applications with no path surgery. Uncompressed: the share is local disk, and gzipping
        // several GB of Xcode would cost minutes of CPU to save nothing that matters here.
        tar.arguments = [
            "-c", "-f", destination.path,
            "-C", source.deletingLastPathComponent().path, source.lastPathComponent,
        ]
        tar.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        tar.standardError = errors
        do {
            try tar.run()
        } catch {
            throw MacVMError.provisionFailed(
                "could not archive \(source.lastPathComponent) for the provisioning share: \(error)")
        }
        // Read stderr to EOF BEFORE waiting: a bundle that warns thousands of times would otherwise
        // fill the pipe and park `tar` forever.
        let stderrData = errors.fileHandleForReading.readDataToEndOfFile()
        tar.waitUntilExit()
        guard tar.terminationStatus == 0 else {
            try? FileManager.default.removeItem(at: destination)
            let detail = String(decoding: stderrData.suffix(2000), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw MacVMError.provisionFailed(
                "tar exited \(tar.terminationStatus) archiving \(source.lastPathComponent)"
                    + (detail.isEmpty ? "" : ": \(detail)"))
        }
        return destination
    }

    /// The bundle name of the full Xcode baked into every base. Only the released `Xcode.app` is used;
    /// any other `Xcode*.app` (e.g. a leftover `Xcode-beta.app`) is never staged or selected.
    static let xcodeBundleName = "Xcode.app"

    /// Where the host's full Xcode lives.
    static let hostXcodePath = "/Applications/\(xcodeBundleName)"

    /// The host's full Xcode — the one baked into every base — or nil when it isn't installed.
    ///
    /// It counts only if it carries an `xcodebuild`, which the Command Line Tools do **not** ship at
    /// all. That binary is the whole point: it's the only supported installer for the Metal toolchain
    /// (`xcodebuild -downloadComponent metalToolchain`), and the Metal compiler only resolves through
    /// `xcrun` when a full Xcode is the selected developer dir — so a CLT-only guest can neither install
    /// nor use `metal`.
    static func hostXcode(
        at path: String = hostXcodePath,
        exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> String? {
        exists("\(path)/Contents/Developer/usr/bin/xcodebuild") ? path : nil
    }

    /// Whether `path` names an `Xcode*.app` bundle of any flavor (`Xcode.app`, `Xcode-beta.app`, …).
    static func isAnyXcodeBundle(_ path: String) -> Bool {
        let leaf = URL(fileURLWithPath: path).lastPathComponent
        return leaf.hasPrefix("Xcode") && leaf.hasSuffix(".app")
    }

    /// Append the host's full Xcode to the `.app` bundles being baked into the base, so every session
    /// clone is born able to compile Metal (see ``hostXcode(at:exists:)`` and the provisioner's
    /// Phase 7⅞). No host Xcode ⇒ unchanged, and an operator who already staged an `Xcode.app` of
    /// their own wins — we never stage a second Xcode alongside theirs.
    static func addingHostXcode(_ staged: [String], hostXcode: String?) -> [String] {
        guard let hostXcode else { return staged }
        let alreadyStaged = staged.contains {
            URL(fileURLWithPath: $0).lastPathComponent == xcodeBundleName
        }
        return alreadyStaged ? staged : staged + [hostXcode]
    }

    /// Fold app host paths just injected into `bundle` at runtime (``installAppsIntoBase``) into its
    /// recorded ``MacVMBaseStatus/installedAppPaths``, so a later from-scratch rebuild that replaces
    /// this base carries them forward. Union preserves the existing order; new paths append.
    func recordBaseInstalledApps(_ bundle: MacVMBundle, appPaths: [String]) {
        guard !appPaths.isEmpty else { return }
        var status = readBaseStatus(bundle)
        status.installedAppPaths = Self.orderedUnion(status.installedAppPaths, appPaths)
        writeBaseStatus(bundle, status)
    }

    /// The package-injection twin of ``recordBaseInstalledApps(_:appPaths:)`` — folds package ids just
    /// installed into `bundle` (``installPackagesIntoBase``) into ``MacVMBaseStatus/installedPackageIDs``.
    func recordBaseInstalledPackages(_ bundle: MacVMBundle, packageIDs: [String]) {
        guard !packageIDs.isEmpty else { return }
        var status = readBaseStatus(bundle)
        status.installedPackageIDs = Self.orderedUnion(status.installedPackageIDs, packageIDs)
        writeBaseStatus(bundle, status)
    }

    /// Copy each `.app` in `appPaths` into the named **running** guest's `/Applications`, replacing any
    /// existing copy and stripping quarantine. Returns the bundle names that landed. Throws
    /// ``MacVMError/notRunning(_:)`` if the VM isn't live, or ``MacVMError/appInstallFailed(_:)`` on a
    /// transfer failure. An empty/all-invalid set is a no-op returning `[]`.
    @discardableResult
    public func installApps(name: String, appPaths: [String]) async throws -> [String] {
        #if arch(arm64)
        guard let instance = live[name]?.instance else { throw MacVMError.notRunning(name) }
        return try await installApps(label: name, appPaths: appPaths) { body, stdin, timeout in
            let channel = try await self.openExecChannel(
                instance: instance, label: name, workdir: nil, env: [:], remoteBody: body)
            return await Self.pumpStdinAndDrain(channel, stdin: stdin, timeout: timeout)
        }
        #else
        throw MacVMError.unavailable(Self.unsupportedReason ?? "requires Apple silicon")
        #endif
    }

    /// Copy the given `.app` bundles into the **golden base image** without a full rebuild: boot the
    /// base writable + headless (its baked-in agent auto-logs-in and listens on vsock), stream the apps
    /// into `/Applications`, then shut it down cleanly so the quiesced disk can be cloned again. New
    /// session VMs cut from the base afterward include the apps. Returns the bundle names that landed.
    ///
    /// Refuses (``MacVMError/baseBusy(_:)``) while the base is otherwise in use (a build, a Recovery
    /// session, or a concurrent app injection), throws ``MacVMError/baseImageMissing(_:)`` when no base
    /// is built, and ``MacVMError/appInstallFailed(_:)`` if the base can't be booted/reached (e.g. the
    /// OS's concurrent-guest ceiling is already reached by running sessions).
    @discardableResult
    public func installAppsIntoBase(appPaths: [String]) async throws -> [String] {
        #if arch(arm64)
        guard !baseIsBusy else {
            throw MacVMError.baseBusy(
                baseBuilding
                    ? "a base image build is in progress"
                    : "the base is already installing apps")
        }
        let base = try await ensureBaseBundle()  // throws .baseImageMissing when none exists
        guard readBaseStatus(base).accountProvisioned else {
            throw MacVMError.appInstallFailed(
                "the base image isn't provisioned yet (it has no in-guest agent to reach). Build the "
                    + "base image first, then add apps to it.")
        }
        let apps = Self.existingAppBundles(appPaths)
        guard !apps.isEmpty else { return [] }

        // The OS caps concurrent macOS guests, and the total ceiling caps every guest; a base boot is
        // one more macOS guest. Surface a friendly message instead of an opaque VZ start failure when
        // sessions already fill either ceiling.
        guard admission().hasSlot(for: .macOS) else {
            throw MacVMError.appInstallFailed(
                admission().fullDescription
                    + " Stop one, or add the apps to the running VMs instead.")
        }

        baseAppInstalling = true
        baseWorkCancelled = false  // a new, deliberate pass — re-enable bundle writes
        // Hold the anti-nap assertion for the boot (the base VM never enters `live`, which is what the
        // assertion otherwise keys off) so a backgrounded app isn't App-Napped mid-injection.
        syncBackgroundActivity()
        // Publish the base as a running, system-managed VM so the Control panel's Virtual Machines
        // section shows it (with a live activity note) alongside the per-session guests while apps
        // install — the user's indication that the base is booted and working.
        // The pass runs over the engine's `VMBaseMaintenance` surface (C1 M2); the maintenance boot
        // itself sets neither `baseAppInstalling` nor the App Nap assertion, so both stay here.
        await setMaintenanceActivity(VMMaintenanceActivity(
            name: "base-app-install", guestOS: .macOS, activity: "Starting…", booting: true))
        defer {
            baseAppInstalling = false
            baseMaintenance = nil  // `setMaintenanceActivity(nil)`, which a defer cannot await
            syncBackgroundActivity()
        }

        let handle: VMMaintenanceHandle
        do {
            handle = try await bootMaintenance(VMMaintenanceBoot(
                bundle: base.root, guestOS: .macOS, cpus: configuration.settings.hardware.cpus,
                memoryGiB: configuration.settings.hardware.memoryGiB, label: "base-app-install"))
        } catch {
            throw MacVMError.appInstallFailed("could not boot the base image: \(error)")
        }
        do {
            try await awaitMaintenanceReady(handle, timeout: 300)
            await setMaintenanceActivity(VMMaintenanceActivity(
                name: "base-app-install", guestOS: .macOS, activity: "Installing apps…",
                booting: false))
            // Bound the vsock copy so a wedged guest can't hang the whole operation — and leave the
            // base VM booted — forever. The copy's own stdin pump is already capped at 30 min; this
            // outer deadline also covers the wait for the guest's `exit` frame, so a guest that stops
            // responding after the pump surfaces as a clean, recoverable failure (→ force power-off
            // below) instead of an indefinite stall.
            let installed: [String]
            do {
                installed = try await withAgentTimeout(seconds: 2000) { [apps] in
                    try await self.installApps(label: "base", appPaths: apps) {
                        body, stdin, timeout in
                        try await self.runMaintenance(
                            handle, command: body, workdir: nil, env: [:], stdin: stdin,
                            stdinTimeout: timeout)
                    }
                }
            } catch is MacVMAgentError {  // only the timeout injects this; installApps throws MacVMError
                throw MacVMError.appInstallFailed(
                    "the base image stopped responding while copying apps (timed out). It has been "
                        + "powered off — try again.")
            }
            await shutdownMaintenance(handle)  // clean power-off so the disk quiesces before re-cloning
            // Remember these apps live in the base now, so a later rebuild that replaces it carries
            // them forward even if they're no longer in the "Included apps" list.
            recordBaseInstalledApps(base, appPaths: apps)
            return installed
        } catch {
            await stopMaintenance(handle)  // force power-off on any failure; the base disk is unchanged on error
            throw error
        }
        #else
        throw MacVMError.unavailable(Self.unsupportedReason ?? "requires Apple silicon")
        #endif
    }

    #if arch(arm64)
    /// Runs a guest command with host data streamed into its stdin: an exec channel on a live clone,
    /// or ``VMBaseMaintenance/runMaintenance(_:command:workdir:env:stdin:stdinTimeout:)`` on the base.
    typealias StreamingRun = @Sendable (
        _ remoteBody: String, _ stdin: @escaping @Sendable () -> Data, _ stdinTimeout: TimeInterval
    ) async throws -> (exitCode: Int32, stdout: String, stderr: String, stdinDelivered: Bool)

    /// Shared streaming core: `tar` the bundles on the host and pipe the archive into a guest `tar -x`
    /// over `exec` stdin through `run`. `label` names the target only for error text.
    private func installApps(
        label: String, appPaths: [String], run: StreamingRun
    ) async throws -> [String] {
        // Keep existing `.app` directories, de-duplicated by destination leaf name (last path wins).
        var sourceByLeaf: [String: URL] = [:]
        var order: [String] = []
        for path in Self.existingAppBundles(appPaths) {
            let url = URL(fileURLWithPath: path)
            let leaf = url.lastPathComponent
            if sourceByLeaf[leaf] == nil { order.append(leaf) }
            sourceByLeaf[leaf] = url
        }
        guard !order.isEmpty else { return [] }

        // Host side: `tar -c -z` the bundles to stdout, each rooted at the archive top via a per-app
        // `-C <parent> <leaf>` (bsdtar applies `-C` positionally to the file that follows).
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        var args = ["-c", "-z", "-f", "-"]
        for leaf in order {
            let src = sourceByLeaf[leaf]!
            args.append(contentsOf: ["-C", src.deletingLastPathComponent().path, leaf])
        }
        tar.arguments = args
        let tarOut = Pipe()
        tar.standardOutput = tarOut
        tar.standardError = Pipe()
        do {
            try tar.run()
        } catch {
            throw MacVMError.appInstallFailed("could not read the app bundles on the host: \(error)")
        }

        // Guest side: drop any existing copy, unpack the streamed archive into /Applications preserving
        // permissions, then strip quarantine. The agent account is an admin and /Applications is
        // admin-writable, so no sudo (there's no tty/password on a live guest) is needed.
        let quotedNames = order.map(Self.shQuote).joined(separator: " ")
        let remoteBody = """
        set -e
        DEST=/Applications
        for n in \(quotedNames); do /bin/rm -rf "$DEST/$n"; done
        /usr/bin/tar -x -z -p -f - -C "$DEST"
        for n in \(quotedNames); do /usr/bin/xattr -dr com.apple.quarantine "$DEST/$n" 2>/dev/null || true; done
        """

        // The host archive is read chunk by chunk (empty data once `tar` closes its stdout); the
        // stdin pump is capped at 30 min even for a very large bundle set.
        let reader = tarOut.fileHandleForReading
        let result: (exitCode: Int32, stdout: String, stderr: String, stdinDelivered: Bool)
        do {
            result = try await run(remoteBody, { reader.availableData }, 1800)
        } catch {
            tar.terminate()
            throw MacVMError.appInstallFailed("\(error)")
        }
        tar.waitUntilExit()

        guard result.stdinDelivered, result.exitCode == 0, tar.terminationStatus == 0 else {
            let detail = result.stderr.isEmpty ? "guest exit \(result.exitCode)" : result.stderr
            throw MacVMError.appInstallFailed("into \"\(label)\": \(detail)")
        }
        return order
    }

    /// Pump `stdin` into `channel`'s standard input until it returns empty data, then drain both
    /// output streams and wait for the exit frame. Shared by the live-clone app copy and the engine's
    /// ``VMBaseMaintenance`` streaming exec.
    ///
    /// The pump runs on a detached task: `writeStdinRaw` blocks on guest backpressure (a slow unpack),
    /// which would otherwise park the actor. Natural end-to-end flow control — a full pipe stalls the
    /// host producer too — so no unbounded buffering. `stdinDelivered` is `false` when a write failed
    /// or `timeout` passed.
    static func pumpStdinAndDrain(
        _ channel: MacVMExecChannel, stdin: @escaping @Sendable () -> Data, timeout: TimeInterval
    ) async -> (exitCode: Int32, stdout: String, stderr: String, stdinDelivered: Bool) {
        let streamTask = Task.detached(priority: .utility) { () -> Bool in
            // ALWAYS signal stdin EOF, even on an early exit (deadline/backpressure/torn channel).
            // Without it the guest `tar -x` blocks forever waiting for more input, so the guest shell
            // never exits and never emits its `exit` frame — which would hang `wait()`/the stdout
            // drain below (and leave the base VM booted) indefinitely. A truncated archive instead
            // fails `tar` cleanly, surfacing as a nonzero exit rather than a permanent stall.
            defer { channel.closeStdin() }
            let deadline = Date().addingTimeInterval(timeout)
            while true {
                let chunk = stdin()
                if chunk.isEmpty { break }  // the producer closed its output — input complete
                if !channel.writeStdinRaw(chunk, deadline: deadline) { return false }
            }
            return true
        }

        // Drain both guest streams concurrently so the exit frame is processed and stderr is captured.
        async let stderrText = drainLines(channel.stderrLines)
        let stdoutText = await drainLines(channel.stdoutLines)
        let streamed = await streamTask.value
        let code = await channel.wait()
        return (code, stdoutText, await stderrText, streamed)
    }

    /// Wait (bounded) until the agent in `instance` answers a vsock `ping` — the instance-based twin of
    /// ``awaitAgentReady(name:)`` for a VM booted outside the `live` registry (the base injection).
    /// Shared by the app and common-package base injectors (`VZWorkspaceEngine+InstallPackages.swift`).
    ///
    /// `label` names the pass that is waiting. The failure is `agentUnavailable`, not
    /// `appInstallFailed`: every caller but the app injector is doing something else entirely, and an
    /// MDM pass reporting "the base image's in-guest agent never answered" as an *app install* failure
    /// sent the last investigation looking in the wrong file. The overwhelmingly common cause is that
    /// the guest did not auto-login — the agent's LaunchAgent is `LimitLoadToSessionType: Aqua`, so it
    /// does not exist at the login window — and the message now says so.
    func awaitAgentReady(
        onInstance instance: MacVMInstance, label: String = "base",
        timeout: TimeInterval = 300
    ) async throws {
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
        throw MacVMError.agentUnavailable(
            "the in-guest agent never answered a vsock ping during \"\(label)\" within "
                + "\(Int(timeout))s. The agent runs as an Aqua LaunchAgent, so the usual cause is a "
                + "guest that did not auto-login into the agent account.")
    }

    /// Cleanly power the injection guest off (so the base disk quiesces before it's cloned again):
    /// ask the guest to `shutdown -h` via the agent account's password, then wait for it to stop,
    /// force-stopping only if it overruns. Best effort — a torn disk is the thing we're avoiding.
    /// Shared by the app and common-package base injectors (`VZWorkspaceEngine+InstallPackages.swift`).
    ///
    /// This is the last shutdown before the base is cloned, so it also **quits Terminal and clears its
    /// saved window state** first. The base is built by HID-driving Terminal (`typeBootstrapLaunch`),
    /// and macOS's window restoration otherwise saves that Terminal window into the sealed image and
    /// reopens it on every clone boot — cluttering the desktop we screenshot. Killing Terminal (no
    /// AppleEvents/TCC needed) and removing its `savedState`, with restoration pinned off, seals a
    /// clean desktop. Runs as the agent user over vsock, so it never touches this exec's own process.
    func shutdownBaseGuest(_ instance: MacVMInstance) async {
        if let password = try? resolveAgentPassword() {
            let cleanup =
                "/usr/bin/defaults write com.apple.Terminal NSQuitAlwaysKeepsWindows -bool false 2>/dev/null || true; "
                + "/usr/bin/defaults write com.apple.loginwindow TALLogoutSavesState -bool false 2>/dev/null || true; "
                + "/usr/bin/killall Terminal 2>/dev/null || true; /bin/sleep 1; "
                + "/bin/rm -rf \"$HOME/Library/Saved Application State/com.apple.Terminal.savedState\" 2>/dev/null || true; "
                + "/bin/rm -rf \"$HOME/.zsh_sessions\" \"$HOME/.zsh_history\" \"$HOME/.bash_history\" 2>/dev/null || true; "
            let body = cleanup
                + "printf '%s\\n' \(Self.shQuote(password)) | /usr/bin/sudo -S -k /sbin/shutdown -h now"
            // Fire-and-forget: the connection dies as the guest powers down, so don't await an exit.
            if let channel = try? await openExecChannel(
                instance: instance, label: "base", workdir: nil, env: [:], remoteBody: body)
            {
                channel.closeStdin()
            }
        }
        await instance.awaitStopped(timeout: 120)
    }

    /// Drain an exec line stream into one newline-joined string, capped so a runaway guest can't
    /// balloon host memory (our command emits little, but the cap keeps it honest).
    static func drainLines(_ stream: AsyncThrowingStream<Data, Error>, cap: Int = 64 * 1024) async
        -> String
    {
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
    #endif
}
#endif
