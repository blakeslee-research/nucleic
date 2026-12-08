import CoreGraphics
import CoreText
import Foundation
import ImageIO
import HydrangeaProtocol
import Testing
import UniformTypeIdentifiers

@testable import NucleicCore
// The VM engine and its base pipeline (the D4+M3 move): their internal helpers under test.
@testable import HydrangeaWorkspacesDarwin

/// Unit coverage for the pure/logic surface of the macOS-VM subsystem (docs/MACOS_VM.md). The VZ
/// runtime itself (install / boot / SSH) needs Apple silicon + a provisioned base and is exercised by
/// `macvm-spike`, not here — these tests pin the naming, MAC/lease parsing, SSH command assembly,
/// spec clamping, and settings that must stay correct without a VM.
@Suite struct MacVMTests {

    // MARK: - Naming

    // MARK: - Failed suspend-to-disk restore (the guest cold-boots; state is GONE)

    /// Restore is configuration-exact, and the resuming caller builds its spec from the *current*
    /// Settings. The manifest's hardware must win, or a CPU/memory change made while the guest sat
    /// suspended refuses the restore (VZErrorRestore, code 12) and cold-boots it.
    @Test func savedStateManifestRestoresTheSavedHardwareNotCurrentSettings() throws {
        let share = MacVMSpec.Mount(host: "/Users/me/repo", name: "workspace", readOnly: false)
        let suspended = MacVMSpec(
            name: "nucleic-mac-abc", cpus: 4, memoryGiB: 8, mounts: [share], workdir: "/Users/me/repo")
        let manifest = MacVMSavedStateManifest(
            bootSpec: suspended, hostOSVersion: "Version 27.0 (Build 26A428)", appBuild: "1.0 (100)")

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SavedState-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try manifest.write(to: url)
        let loaded = try #require(MacVMSavedStateManifest.load(from: url))
        #expect(loaded.cpus == 4 && loaded.memoryGiB == 8 && loaded.mounts == [share])

        let resuming = MacVMSpec(
            name: "nucleic-mac-abc", cpus: 6, memoryGiB: 16, mounts: [], workdir: "/Users/me/repo",
            env: ["K": "V"], computerUse: true)
        let restored = loaded.restoring(resuming)
        #expect(restored.cpus == 4)
        #expect(restored.memoryGiB == 8)
        #expect(restored.mounts == [share])
        // Non-hardware fields are the caller's.
        #expect(restored.env == ["K": "V"])
        #expect(restored.computerUse)
    }

    // MARK: - VM lifecycle tool (mac_vm_control / linux_vm_control) reply framing

    @Test func staleStopEventCannotMatchReplacementInstance() {
        let old = UUID()
        let replacement = UUID()
        #expect(MacVMEngine.stopEventBelongsToCurrentInstance(
            currentID: old, eventID: old))
        #expect(!MacVMEngine.stopEventBelongsToCurrentInstance(
            currentID: replacement, eventID: old))
        #expect(!MacVMEngine.stopEventBelongsToCurrentInstance(
            currentID: nil, eventID: old))
    }

    // MARK: - MAC normalization + lease parsing

    // MARK: - SSH command assembly

    @Test func remoteScriptExportsEnvThenCdsThenRunsBody() {
        let script = MacVMEngine.remoteScript(
            workdir: "/Volumes/My Shared Files/workspace",
            env: ["FOO": "bar", "BAZ": "x'y"],  // sorted by key: BAZ before FOO
            body: "xcodebuild test")
        #expect(script.contains("export BAZ='x'\\''y';"))  // single quotes escaped
        #expect(script.contains("export FOO='bar';"))
        // Env exports precede the cd, which precedes the body.
        let bazIdx = script.range(of: "export BAZ=")!.lowerBound
        let cdIdx = script.range(of: "cd '/Volumes/My Shared Files/workspace' || exit 1;")!.lowerBound
        #expect(bazIdx < cdIdx)
        #expect(script.hasSuffix("xcodebuild test"))
    }

    // MARK: - Host-path re-creation

    @Test func hostPathScriptMacMountsOriginalPathDirectly() {
        let script = MacVMEngine.hostPathRecreationScript(
            os: .macOS,
            mounts: [MacVMSpec.Mount(host: "/Users/me/proj", name: "workspace", readOnly: false)])
        let s = try! #require(script)
        // A restored VM may already have the mount; the setup is idempotent.
        #expect(s.contains("/sbin/mount | /usr/bin/grep -Fq ' on /Users/me/proj ('"))
        // Migrate only the exact symlink produced by the old automount implementation.
        #expect(s.contains("$(/usr/bin/readlink '/Users/me/proj')"))
        #expect(s.contains("= '/Volumes/My Shared Files/workspace'"))
        #expect(s.contains("sudo /bin/rm '/Users/me/proj'"))
        #expect(s.contains("refusing to replace unrelated symlink"))
        #expect(s.contains("refusing to hide existing path"))
        // The custom single-directory device is attached at the real original path.
        #expect(s.contains("sudo /bin/mkdir -p '/Users/me/proj'"))
        #expect(s.contains(
            "sudo /sbin/mount_virtiofs 'nucleic-mount-0' '/Users/me/proj'"))
        #expect(!s.contains("ln -sfn"))
    }

    // MARK: - Session VM shares

    @Test func sessionSharesCollapseAWorktreeBaseInsideTheProjectRoot() {
        // Nucleic Control's layout: worktrees live under `<root>/.nucleic/worktrees`.
        let shares = MacVMSpec.sessionShareDirectories(
            worktree: "/Users/me/proj/.nucleic/worktrees/wt-1",
            projectDirectories: ["/Users/me/proj", "/Users/me/proj/.nucleic/worktrees"])
        #expect(shares == ["/Users/me/proj"])
    }

    // MARK: - vsock exec framing (the SSH exec path was retired for the in-guest agent)

    // MARK: - Spec

    // MARK: - Restore image versioning

    // MARK: - Capability

    // MARK: - Base progress labels

    @Test func baseBundleKeepsMDMCredentialsHostSideBesideMetadata() {
        let bundle = MacVMBundle(root: URL(fileURLWithPath: "/tmp/example.bundle"))
        #expect(bundle.mdmStateURL.lastPathComponent == "mdm-state.json")
        // Compare paths, not URLs: `deletingLastPathComponent()` returns a directory URL (trailing
        // slash) while `root` here does not, and URL equality is literal about that distinction.
        #expect(bundle.mdmStateURL.deletingLastPathComponent().path == bundle.root.path)
        #expect(bundle.mdmStateURL != bundle.metadataURL)
        // Diagnostics live OUTSIDE the bundle, keyed by its name. Inside it, they were destroyed by
        // the next clean rebuild or "Delete & reinstall" — so the evidence for a failed enrollment was
        // routinely deleted by the first step taken to investigate it.
        #expect(bundle.mdmDiagnosticsURL.path == "/tmp/Diagnostics/example.bundle/MDM")
        #expect(
            bundle.provisioningDiagnosticsURL.path == "/tmp/Diagnostics/example.bundle/Provisioning")
        #expect(!bundle.mdmDiagnosticsURL.path.hasPrefix(bundle.root.path + "/"))
    }

    // MARK: - Base status (bundle.json ⇄ MacVMBaseStatus, provisioning readback)

    /// A bundle is handed to the base provisioner as ONE archive, because the provisioning share is
    /// virtiofs and a per-file copy out of it cannot preserve a bundle: a symlink's own metadata is
    /// only readable by opening the *link*, which a virtiofs vnode refuses with `ELOOP`. `ditto` fails
    /// outright, `cp -Rp` fails on all 11160 of Xcode's symlinks, and `tar` reading the share warns
    /// once per symlink, exits 0 anyway, and lands an Xcode whose `xcodebuild` is SIGKILLed by the
    /// kernel's code-signing check. Archiving host-side keeps every per-file read on APFS.
    @Test func stageAppArchiveWritesOneTarThatPreservesTheBundle() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(
            "nucleic-stage-archive-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("Probe.app/Contents/MacOS", isDirectory: true)
        let share = root.appendingPathComponent("user-apps", isDirectory: true)
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        try fm.createDirectory(at: share, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let binary = source.appendingPathComponent("Probe")
        try "#!/bin/sh\nexit 0\n".write(to: binary, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        // The link that ELOOPs when it lives on the share — the whole reason this path exists.
        try fm.createSymbolicLink(
            at: source.appendingPathComponent("alias"), withDestinationURL: binary)

        let bundle = root.appendingPathComponent("Probe.app")
        #expect(MacVMEngine.stagedArchiveName(forBundleAt: bundle) == "Probe.app.tar")
        let archive = try MacVMEngine.stageAppArchive(at: bundle, into: share)
        #expect(archive.lastPathComponent == "Probe.app.tar")
        #expect(((try? fm.attributesOfItem(atPath: archive.path))?[.size] as? UInt64 ?? 0) > 0)

        // Unpack it the way the provisioner does, and check the bundle came back whole: the archive is
        // rooted at the bundle itself (so it lands straight in /Applications), the executable bit
        // survives, and the symlink is still a symlink rather than a flattened copy.
        let unpacked = root.appendingPathComponent("unpacked", isDirectory: true)
        try fm.createDirectory(at: unpacked, withIntermediateDirectories: true)
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-xpf", archive.path, "-C", unpacked.path]
        try tar.run()
        tar.waitUntilExit()
        #expect(tar.terminationStatus == 0)
        let restored = unpacked.appendingPathComponent("Probe.app/Contents/MacOS")
        #expect(fm.isExecutableFile(atPath: restored.appendingPathComponent("Probe").path))
        let linkType = try fm.attributesOfItem(
            atPath: restored.appendingPathComponent("alias").path)[.type] as? FileAttributeType
        #expect(linkType == .typeSymbolicLink)

        // A source that isn't there fails loudly instead of staging an empty archive.
        #expect(throws: MacVMError.self) {
            try MacVMEngine.stageAppArchive(at: root.appendingPathComponent("Absent.app"), into: share)
        }
        #expect(!fm.fileExists(atPath: share.appendingPathComponent("Absent.app.tar").path))
    }

    // MARK: - Host-side input keymap + scroll

    // MARK: - Resource probe parsing (Control panel VM meters)

    // MARK: - Settings (isolated task-local defaults suite)

    // MARK: - Admission / eviction ranking

    /// Build a local `SessionSummary` with just the fields the admission policy reads. Fully qualified
    /// because `NucleicProtocol` also exports a `SessionSummary` (the wire type).
    private func summary(
        id: String, status: SessionStatus, lastUser: Date?, updated: Date,
        archived: Bool = false, hostID: String? = nil, disposition: TurnDisposition? = nil
    ) -> NucleicCore.SessionSummary {
        let session = Session(
            id: SessionID(rawValue: id), projectID: ProjectID(rawValue: "p"), backend: .claudeCode,
            title: "t", status: status, transcriptPath: "/tmp/t", archived: archived,
            lastTurnDisposition: disposition,
            lastUserMessageAt: lastUser, createdAt: updated, updatedAt: updated)
        var s = NucleicCore.SessionSummary(session, pendingApprovalCount: 0)
        s.hostID = hostID
        return s
    }

    @Test func evictionRankingKeepsDoneChatsStalestFirstAndExcludesBusy() {
        let old = Date(timeIntervalSince1970: 1_000)
        let mid = Date(timeIntervalSince1970: 2_000)
        let new = Date(timeIntervalSince1970: 3_000)
        let doneOld = summary(id: "AAAAAAAA", status: .awaitingInput, lastUser: old, updated: old)
        let doneNew = summary(id: "BBBBBBBB", status: .finished, lastUser: new, updated: new)
        let busy = summary(id: "CCCCCCCC", status: .running, lastUser: mid, updated: mid)
        let names = [doneNew, busy, doneOld].map { MacVMManager.vmName(for: $0.id) }

        let ranked = AppStore.rankEvictableVMs(among: names, summaries: [doneNew, busy, doneOld])

        // The actively-working chat's VM is never offered; done chats come back stalest-first, so the
        // engine reclaims the least-recently-used one and keeps the more recent.
        #expect(ranked == [MacVMManager.vmName(for: doneOld.id), MacVMManager.vmName(for: doneNew.id)])
    }

    // MARK: - Done reap (launch-time half: a chat that was Done when the app quit)

    // MARK: - Guidance

    // MARK: - Computer-use command builders

    // MARK: - `open_browser` shortcut

    // MARK: - Native in-guest agent (docs/MACOS_VM_NATIVE_AGENT.md)

    // MARK: - macOS 27 declarative first-boot provisioning (docs/MACOS_VM.md §4.4)

    @Test func provisionBootstrapScriptIsNetworkFreeAndReportsStatus() {
        // The host-composed bootstrap the guest runs via HID: reads the password from the share,
        // runs the provisioner, and writes a CODE/SIP/APP/LA/TCC readback + powers off. No network.
        let script = MacVMEngine.provisionBootstrapScript(user: "agent", mountTag: nil)
        #expect(script.contains("touch \"$SHARE/STARTED\""))              // "running" sentinel
        #expect(script.contains("cat \"$SHARE/password\""))               // no typed password
        #expect(script.contains("provision-macos-guest.sh"))              // runs the provisioner
        #expect(script.contains("agent ALL=(ALL) NOPASSWD: ALL"))         // grants durable sudo
        #expect(script.contains("/etc/sudoers.d/nucleic-agent"))
        #expect(!script.contains("rm -f /etc/sudoers.d/nucleic-agent"))   // survives base sealing
        #expect(script.contains("> \"$SHARE/STATUS\""))                   // writes the readback
        #expect(script.contains("Full provisioning failed (exit $CODE)")) // labels failed shutdown
        #expect(script.contains("shutdown -h now"))                       // powers off when done
        // The final terminal step clears the screen/scrollback, immediately before powering off.
        let clearAt = try! #require(script.range(of: "\nclear\n")).lowerBound
        #expect(clearAt < script.range(of: "sudo shutdown -h now")!.lowerBound)
        #expect(!script.contains("ssh"))                                // never touches SSH
        // With no custom-mountpoint device attached the whole run stays on Apple's automount.
        #expect(script.contains("SHARE=\"/Volumes/My Shared Files/nucleic-provision\""))
        #expect(!script.contains("mount_virtiofs"))
    }

    @Test func macOSGuestProvisionerRequiresHydrashellAndWritesNoTCC() throws {
        // HYDRASHELL.md §7.5 (M5, locked): hydrashell is the ONLY shell the in-guest exec surface runs, so the
        // provisioner must install the staged hydrashell to /usr/local/bin and HARD-FAIL when none is
        // staged — a hydrashell-less base has a dead exec surface (the agent refuses to run commands
        // under anything else). The staging side is MacVMEngine.resolveHydrashellBinary() → the
        // provisioning share (which likewise throws when no binary is available).
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let provisioner = repoRoot.appendingPathComponent("scripts/provision-macos-guest.sh")
        let script = try String(contentsOf: provisioner, encoding: .utf8)
        #expect(script.contains(#"sudo cp "$HYDRASHELL_SRC" /usr/local/bin/hydrashell"#))
        #expect(script.contains("UserShell /usr/local/bin/hydrashell"))  // agent account login shell
        #expect(script.contains("no hydrashell binary staged — ABORTING"))  // required, not optional
        #expect(!script.contains("SKIPPING. The in-guest agent will run commands under /bin/zsh"))
        #expect(script.contains("/etc/profile.d/nucleic-hydrashell-path.sh"))  // PATH for `hydrashell -l`

        // This TOOLCHAIN provisioner writes NO TCC rows and touches SIP not at all. Under Lane B
        // (docs/MACOS_VM_POLICY_ALTERNATIVE.md) the datastore grants ARE written under transient
        // SIP-off — but by a SEPARATE, dedicated pass (scripts/macvm-policy-grants.sh, run over vsock
        // in its own Recovery-toggled boot), which finishes and re-enables SIP BEFORE this script
        // runs. Keeping the write out of this script keeps the two concerns cleanly split: this one is
        // the SIP-on toolchain pass, and it must never itself sqlite3-INSERT into TCC.db or run
        // `csrutil`. (The Lane B write lives in macvm-policy-grants.sh, tested separately below.)
        //
        // Checked against EXECUTABLE lines only — the script keeps a comment explaining where the
        // grants come from, and that record is worth more than a whole-file substring match.
        for line in script.split(separator: "\n") {
            let code = line.drop(while: { $0 == " " })
            guard !code.hasPrefix("#") else { continue }
            for banned in ["kTCCServiceSystemPolicy", "TCC.db", "csrutil", "SIP_OFF"] {
                #expect(!code.contains(banned), "the toolchain provisioner must stay TCC/SIP-free: \(code)")
            }
        }
    }

    // MARK: - Lane B — datastore policy grants (MacVMEngine+PolicyGrants)

    /// The Lane B guest script grants exactly the five services keyed to the agent bundle id, writes
    /// them into the SYSTEM TCC.db, disables the notification SOURCES (not the alerts), and reads
    /// everything back — docs/MACOS_VM_POLICY_ALTERNATIVE.md.
    @Test func policyGrantsScriptWritesTheFiveServicesKeyedByBundleID() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = try String(
            contentsOf: repoRoot.appendingPathComponent("scripts/macvm-policy-grants.sh"),
            encoding: .utf8)
        for service in MacVMEngine.policyGrantServices {
            #expect(script.contains(service), "policy-grants script must grant \(service)")
        }
        // Keyed by BUNDLE ID (client_type 0 = allowed by bundle id), ALLOWED (auth_value 2), into the
        // SYSTEM TCC.db, always with NAMED columns (the schema gains columns across OS releases).
        #expect(script.contains("xyz.blakeslee.hydrangea.vmagent"))
        #expect(script.contains("/Library/Application Support/com.apple.TCC/TCC.db"))
        #expect(script.contains("INSERT OR REPLACE INTO access"))
        #expect(script.contains(",0,2,3,1,"))  // client_type,auth_value,auth_reason,auth_version
        // Read-back asserts auth_value AND csreq presence per service, then a single verdict marker.
        #expect(script.contains("SELECT auth_value FROM access"))
        #expect(script.contains("csreq IS NOT NULL"))
        #expect(script.contains("POLICY_GRANTS_OK"))
        // Notification SOURCES disabled surgically (docs' preferred path), never a blanket DND.
        #expect(script.contains("com.apple.tipsd"))
        #expect(script.contains("launchctl disable"))
        #expect(!script.lowercased().contains("do not disturb"))
        // `com.apple.BTMNotificationAgent` is a notification bundle id, not a launchd label — disabling
        // it was a silent no-op. It may only appear in comments now.
        for line in script.split(separator: "\n") where line.contains("launchctl") {
            #expect(!line.contains("BTMNotificationAgent"), "not a launchd label: \(line)")
        }
        #expect(!script.contains("for label in com.apple.tipsd com.apple.BTMNotificationAgent"))
    }

    // MARK: - Base seal — quiet notifications (MacVMEngine+QuietNotifications)

    // MARK: - Network-volumes consent grant (MacVMEngine+ConsentGrant)


    // MARK: - Linux guests

    @Test func bundleCompletenessIsOSAware() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("linbundle-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let bundle = MacVMBundle(root: root)
        // Lay down only the Linux artifacts (kernel + initrd + rootfs disk).
        for url in [bundle.kernelURL, bundle.initrdURL, bundle.diskImageURL] {
            fm.createFile(atPath: url.path, contents: Data("x".utf8))
        }
        #expect(bundle.isComplete(for: .linux) == true)
        #expect(bundle.isComplete(for: .macOS) == false)  // no Mac platform identity/NVRAM
        #expect(bundle.isComplete == false)  // the macOS-flavored convenience accessor
    }

    #if arch(arm64)
    /// A provision failure must leave a self-contained debug report in the bundle: the recipe, the
    /// error, and the sanitized log tails — not just an opaque "agent never answered".
    @Test func provisionFailureWritesDebugReportIntoBundle() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("lindebug-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let bundle = MacVMBundle(root: root)
        let console = "\u{1B}[6n[nucleic-bootdebug] /dev/vsock: MISSING\n"
        try Data(console.utf8).write(to: root.appendingPathComponent("provision.log"))

        let engine = MacVMEngine(storageRoot: root.appendingPathComponent("store"))
        let error = await engine.linuxProvisionFailure(
            bundle: bundle, phase: "the agent handshake",
            underlying: MacVMError.agentUnavailable("the Linux guest agent never answered"))

        let report = try String(
            contentsOf: root.appendingPathComponent("debug-report.txt"), encoding: .utf8)
        #expect(report.contains("failed phase: the agent handshake"))
        #expect(report.contains("[provision.log tail]"))
        #expect(report.contains("[nucleic-bootdebug] /dev/vsock: MISSING"))  // sanitized, kept
        #expect(!report.contains("\u{1B}"))  // escapes stripped
        #expect(report.contains("kernel:"))  // the recipe is recorded
        // The thrown error itself quotes the guest console and points at the report.
        let message = String(describing: error)
        #expect(message.contains("/dev/vsock: MISSING"))
        #expect(message.contains("debug-report.txt"))
    }

    /// Upstream-identity stamping: a cached artifact is reused only while its recorded identity still
    /// matches, and purging takes the stamp and anything derived from it along. This is what makes a
    /// republished mutable tag (`:latest`, `:26.07`) or an Ubuntu respin actually reach an install.
    @Test func upstreamStampGatesReuseAndPurgeTakesDerivedFiles() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("stamp-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let cache = dir.appendingPathComponent("vmlinuz-generic")
        let derived = dir.appendingPathComponent("vmlinux")
        try Data("kernel".utf8).write(to: cache)
        try Data("unwrapped".utf8).write(to: derived)

        // No stamp yet: an artifact predating this mechanism reads as unknown, i.e. stale.
        #expect(MacVMEngine.readUpstreamStamp(for: cache) == nil)
        MacVMEngine.writeUpstreamStamp("sha256:abc", for: cache)
        #expect(MacVMEngine.readUpstreamStamp(for: cache) == "sha256:abc")

        // Purging clears the artifact, its stamp, and the file derived from it — leaving the derived
        // copy behind is exactly how a stale kernel would survive a re-download.
        MacVMEngine.purgeCachedArtifact(cache, derived: [derived])
        #expect(fm.fileExists(atPath: cache.path) == false)
        #expect(fm.fileExists(atPath: MacVMEngine.upstreamStampURL(for: cache).path) == false)
        #expect(fm.fileExists(atPath: derived.path) == false)
    }
    #endif

    // MARK: - Common packages (MacVMPackage)

    @Test func baseMDMPolicyDecisionNeverEnrollsTwiceOrReplacesAnOrphanedCA() {
        #expect(MacVMEngine.baseMDMPolicyAction(
            guestEnrolled: false, persistedStateExists: false) == .enroll)
        #expect(MacVMEngine.baseMDMPolicyAction(
            guestEnrolled: false, persistedStateExists: true) == .enroll)
        #expect(MacVMEngine.baseMDMPolicyAction(
            guestEnrolled: true, persistedStateExists: true) == .update)
        #expect(MacVMEngine.baseMDMPolicyAction(
            guestEnrolled: true, persistedStateExists: false) == .orphanedEnrollment)
    }

    /// A reentrant run inherited umask 077 from the Terminal shell, so `cp -R` installed a root-only
    /// 0700/0600 agent bundle. launchd refused it (EX_CONFIG) while the script still reported
    /// success, and the failure only surfaced as a 300s vsock-ping timeout blamed on auto-login.
    @Test func minimalAgentBootstrapInstallsAnExecutableRunningAgent() throws {
        let script = MacVMEngine.minimalAgentBootstrapScript(user: "agent")
        let umask = try #require(script.range(of: "umask 022"))
        let copy = try #require(script.range(of: "/bin/cp -R \"$SHARE/HydrangeaVMAgent.app\""))
        #expect(umask.lowerBound < copy.lowerBound)

        let bootout = try #require(script.range(of: "launchctl bootout"))
        #expect(bootout.lowerBound < copy.lowerBound)

        let chmod = try #require(
            script.range(of: "chmod -R u=rwX,go=rX /Applications/HydrangeaVMAgent.app"))
        #expect(copy.upperBound < chmod.lowerBound)
        #expect(script.contains("chown -R root:wheel /Applications/HydrangeaVMAgent.app"))
        #expect(script.contains(
            "sudo -u \"agent\" /bin/test -x /Applications/HydrangeaVMAgent.app/Contents/MacOS/HydrangeaVMAgent"))
        #expect(script.contains("codesign -v /Applications/HydrangeaVMAgent.app"))

        // Loaded is not running: the script waits for `state = running` and fails otherwise.
        let bootstrap = try #require(script.range(of: "launchctl bootstrap"))
        let running = try #require(script.range(of: "grep -q \"state = running\""))
        #expect(bootstrap.lowerBound < running.lowerBound)
        #expect(script.contains("loaded but not running"))

        #expect(MacVMEngine.provisionBootstrapScript(user: "agent", mountTag: nil)
            .contains("umask 022"))
    }

    @Test func onlyACompleteMDMOutcomeCanMarkBasePolicyReady() {
        let base = MacVMBaseStatus(
            installed: true, accountProvisioned: true, agentInstalled: true)
        let complete = MacVMEngine.MDMOutcome(
            enrolled: true, profilesInstalled: 2, log: ["verified"])
        let updated = MacVMEngine.baseStatus(byApplying: complete, to: base)
        #expect(updated?.installed == true)
        #expect(updated?.agentInstalled == true)
        #expect(updated?.mdmEnrolled == true)
        #expect(updated?.profilesInstalled == true)

        #expect(MacVMEngine.baseStatus(byApplying: .init(
            enrolled: false, profilesInstalled: 2, log: []), to: base) == nil)
        #expect(MacVMEngine.baseStatus(byApplying: .init(
            enrolled: true, profilesInstalled: 1, log: []), to: base) == nil)

        // The MDM lane's recipe gate turns on enrollment + profiles.
        var ready = updated!
        ready.provisioned = true
        #expect(MacVMEngine.baseStatusReadyForRecipe(ready, lane: .mdm))
        ready.mdmEnrolled = false
        #expect(!MacVMEngine.baseStatusReadyForRecipe(ready, lane: .mdm))
        ready.mdmEnrolled = true
        ready.profilesInstalled = false
        #expect(!MacVMEngine.baseStatusReadyForRecipe(ready, lane: .mdm))
    }

    // MARK: - Safe UAMDM approval recognition

    @Test func uamdmClassifierNeverClicksAnUnattributedInstallButton() {
        let install = CGRect(x: 0.7, y: 0.2, width: 0.1, height: 0.04)
        let lines = [
            (text: "Install", box: install),
            (text: "Unrelated Printer Profile", box: CGRect(x: 0.2, y: 0.7, width: 0.3, height: 0.05)),
        ]
        #expect(MacVMEngine.uamdmApprovalAction(in: lines) == .unknown)
    }

    @Test func uamdmClassifierSelectsOnlyExactNucleicControls() {
        let profile = CGRect(x: 0.2, y: 0.7, width: 0.3, height: 0.05)
        let install = CGRect(x: 0.7, y: 0.2, width: 0.1, height: 0.04)
        let dontInstall = CGRect(x: 0.5, y: 0.2, width: 0.15, height: 0.04)
        let action = MacVMEngine.uamdmApprovalAction(in: [
            (text: "Nucleic MDM Enrollment", box: profile),
            (text: "Don't Install", box: dontInstall),
            (text: " Install ", box: install),
        ])
        #expect(action == .install(install))

        #expect(MacVMEngine.uamdmApprovalAction(
            in: [(text: "Nucleic MDM Enrollment", box: profile)])
            == .openEnrollmentProfile(profile))
    }

    /// Fuzziness that swallows the wrong control is worse than none: these are the neighbours on the
    /// very screens the loop drives, and none of them may read as a button it is allowed to press.
    @Test func fuzzyLabelMatchingStillRejectsTheWrongControls() {
        #expect(MacVMEngine.fuzzyEquals("Install", "Install"))
        #expect(MacVMEngine.fuzzyEquals(" Install ", "Install"))
        #expect(MacVMEngine.fuzzyEquals("lnstall", "Install"))
        #expect(MacVMEngine.fuzzyEquals("Install…", "Install"))
        // Destructive or dismissive neighbours on the same sheet.
        #expect(!MacVMEngine.fuzzyEquals("Don't Install", "Install"))
        #expect(!MacVMEngine.fuzzyEquals("Uninstall", "Install"))
        #expect(!MacVMEngine.fuzzyEquals("Installed", "Install"))
        #expect(!MacVMEngine.fuzzyEquals("Ignore", "Enroll"))
        #expect(!MacVMEngine.fuzzyEquals("Cancel", "Enroll"))
        #expect(!MacVMEngine.fuzzyEquals("Enrolled", "Enroll"))

        // Phrase search survives damage inside a wrapped sentence…
        #expect(MacVMEngine.fuzzyContains(
            "You are making changes to the System Certiflcate Trust Settings.", "Certificate Trust"))
        // …without finding phrases that simply are not there.
        #expect(!MacVMEngine.fuzzyContains(
            "Nucleic Agent Password Modify Settings", "Enter your password"))
        #expect(!MacVMEngine.fuzzyContains(
            "Nucleic MDM Enrollment Profile not installed. Double-click to review.",
            "installation failed"))

        // Phrase matching must respect word boundaries. Without that, "Enrollme[nt Installed]" is a
        // single insertion away from "not installed" — so the negation guard that protects the
        // `.installed` classification fired on a profile that HAD installed, and the loop went back to
        // clicking a row with nothing left to do.
        #expect(!MacVMEngine.fuzzyContains("Nucleic MDM Enrollment Installed", "not installed"))
        #expect(MacVMEngine.fuzzyContains("Nucleic MDM Enrollment Not Installed", "not installed"))
    }

    // MARK: - Built-in MDM policy assets

    @Test func builtInPPPCPolicyBindsToTheActuallyStagedAgentRequirement() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let urls = try #require(MacVMEngine.builtInMDMPolicyProfileURLs(
            bundleResourceURL: nil, devRepoRoot: repoRoot))
        let original = try urls.map { try Data(contentsOf: $0) }
        let requirement = #"identifier "xyz.blakeslee.hydrangea.vmagent" and cdhash H"1234""#
        let rewritten = try MacVMEngine.policyProfiles(
            original, agentCodeRequirement: requirement)
        #expect(rewritten[1] == original[1]) // notification policy has no PPPC requirement

        let root = try PropertyListSerialization.propertyList(
            from: rewritten[0], options: [], format: nil) as? [String: Any]
        let payloads = try #require(root?["PayloadContent"] as? [[String: Any]])
        let tcc = try #require(payloads.first {
            $0["PayloadType"] as? String == "com.apple.TCC.configuration-profile-policy"
        })
        let services = try #require(tcc["Services"] as? [String: Any])
        for name in ["SystemPolicyAllFiles", "SystemPolicyNetworkVolumes"] {
            let entries = try #require(services[name] as? [[String: Any]])
            #expect(entries.count == 1)
            #expect(entries[0]["CodeRequirement"] as? String == requirement)
        }
    }

    // MARK: - MDM failure diagnostics (docs/MACOS_VM_PROVISIONING_REPAIR_PLAN.md, Workstream 0)

    @Test func configurationProfileIdentifierRejectsNestedOrMalformedPayloads() throws {
        let nestedOnly = try PropertyListSerialization.data(
            fromPropertyList: [
                "PayloadType": "Configuration",
                "PayloadContent": [["PayloadIdentifier": "nested.is.not.enough"]],
            ], format: .xml, options: 0)
        #expect(throws: MacVMEngine.MDMOrchestrationError.self) {
            _ = try MacVMEngine.configurationProfileIdentifiers(in: [nestedOnly])
        }
        #expect(throws: MacVMEngine.MDMOrchestrationError.self) {
            _ = try MacVMEngine.configurationProfileIdentifiers(in: [Data("not a plist".utf8)])
        }
    }

    // MARK: - Failed-provisioning wedge (base without the in-guest agent)

    /// Clone-time admission duplicates the current-recipe publication invariant: neither a stale
    /// base, an agentless base, nor one missing mandatory policy may produce a session clone.
    @Test func ensureBaseBundleRefusesAnIncompleteControlPlane() async throws {
        // A fresh defaults suite so a developer machine's `basePrebuiltPath` can't reroute the lookup.
        let suite = UserDefaults(suiteName: "macvm-base-\(UUID().uuidString)")!
        try await ContainerServiceSettings.withDefaults(suite) {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("macvm-base-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let engine = MacVMEngine(storageRoot: root)
            let baseDir = root.appendingPathComponent("base", isDirectory: true)
            try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
            let bundle = MacVMBundle(root: baseDir)
            for artifact in [
                bundle.hardwareModelURL, bundle.machineIdentifierURL,
                bundle.auxiliaryStorageURL, bundle.diskImageURL,
            ] {
                try Data().write(to: artifact)
            }

            func writeStatus(
                agentInstalled: Bool, mdmReady: Bool,
                recipe: Int = MacVMEngine.macOSProvisioningRecipe
            ) throws {
                let json: [String: Any] = [
                    "installed": true, "accountProvisioned": true, "provisioned": true,
                    "agentInstalled": agentInstalled, "mdmEnrolled": mdmReady,
                    "profilesInstalled": mdmReady, "provisioningRecipe": recipe,
                ]
                try JSONSerialization.data(withJSONObject: json).write(to: bundle.metadataURL)
            }

            try writeStatus(agentInstalled: false, mdmReady: false)
            await #expect(throws: MacVMError.self) {
                _ = try await engine.ensureBaseBundle(for: .macOS)
            }
            try writeStatus(agentInstalled: true, mdmReady: false)
            await #expect(throws: MacVMError.self) {
                _ = try await engine.ensureBaseBundle(for: .macOS)
            }

            // Even a complete old control plane cannot race ahead of recipe-13 Xcode verification.
            try writeStatus(
                agentInstalled: true, mdmReady: true,
                recipe: MacVMEngine.macOSProvisioningRecipe - 1)
            try Data("persisted MDM identity fixture".utf8).write(to: bundle.mdmStateURL)
            await #expect(throws: MacVMError.self) {
                _ = try await engine.ensureBaseBundle(for: .macOS)
            }

            try writeStatus(agentInstalled: true, mdmReady: true)
            // This pass now fails only because its host MDM identity fixture was removed.
            try FileManager.default.removeItem(at: bundle.mdmStateURL)
            await #expect(throws: MacVMError.self) {
                _ = try await engine.ensureBaseBundle(for: .macOS)
            }
            try Data("persisted MDM identity fixture".utf8).write(to: bundle.mdmStateURL)
            let resolved = try await engine.ensureBaseBundle(for: .macOS)
            #expect(resolved.root == baseDir)
        }
    }

    // MARK: - Registry change stream (plan item 7, docs/MAIN_THREAD_PERFORMANCE_PLAN.md)

    // MARK: - Force cancel / force delete

    /// A force-cancelled pass must not be able to write `bundle.json` back as it unwinds — otherwise the
    /// bundle the operator just deleted reappears half-built and the panel reports it as installed.
    /// The same flag must be cleared by the next deliberate pass, or every later build would silently
    /// fail to record its own progress.
    @Test func forceCancelStopsBundleWritesUntilTheNextDeliberatePass() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("macvm-forcecancel-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = MacVMEngine(storageRoot: root)
        let baseDir = root.appendingPathComponent("base", isDirectory: true)
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        let bundle = MacVMBundle(root: baseDir)

        var status = MacVMBaseStatus()
        status.installed = true
        await engine.writeBaseStatus(bundle, status)
        #expect(await engine.readBaseStatus(bundle).installed, "a normal pass records its status")

        // Force-cancel, then simulate the unwinding pass trying to write again after a delete.
        let summary = await engine.forceCancelBaseWork()
        #expect(summary.contains("Nothing was holding"), "fresh engine holds nothing: \(summary)")
        try FileManager.default.removeItem(at: bundle.metadataURL)
        await engine.writeBaseStatus(bundle, status)
        #expect(
            !FileManager.default.fileExists(atPath: bundle.metadataURL.path),
            "a cancelled pass must not resurrect bundle.json")

        // A new deliberate pass clears the latch. `buildBaseImage` is the real clearer, but it needs a
        // VM; assert the invariant at the flag level so a future pass that forgets to reset it is caught.
        await engine.clearBaseWorkCancelledForTesting()
        await engine.writeBaseStatus(bundle, status)
        #expect(
            await engine.readBaseStatus(bundle).installed,
            "the next deliberate pass must be able to record status again")
    }

    /// Recipe 21 renamed the guest agent, so a macOS clone cut from an older base (or from before
    /// clones recorded a recipe at all) still runs the old agent identity and must be re-cut on its
    /// next boot. Linux clones are not keyed on the macOS recipe.
    @Test func cloneFromAnOlderRecipeOrWithNoneIsStale() {
        let current = MacVMEngine.macOSProvisioningRecipe
        #expect(MacVMEngine.cloneIsStale(MacVMBaseStatus(), os: .macOS), "no recorded recipe")
        #expect(MacVMEngine.cloneIsStale(
            MacVMBaseStatus(provisioningRecipe: current - 1), os: .macOS))
        #expect(MacVMEngine.cloneIsStale(MacVMBaseStatus(provisioningRecipe: 20), os: .macOS))
        #expect(!MacVMEngine.cloneIsStale(MacVMBaseStatus(provisioningRecipe: current), os: .macOS))
        #expect(!MacVMEngine.cloneIsStale(MacVMBaseStatus(), os: .linux))
        #expect(!MacVMEngine.cloneIsStale(MacVMBaseStatus(provisioningRecipe: 1), os: .linux))
    }
}

// MARK: - The engine's branded helpers with the app's branding

// The base pipeline's static helpers take the guest and base-image branding explicitly since the
// D4+M3 move (an SDK engine names no product). These tests pin the app's behaviour, so they call them
// through these spellings, which pass `VMGuestBranding.nucleic` and `MacVMEngine.baseImageBranding`.
// `MacOSBaseImageGoldenTests` calls the branded forms directly.
extension MacVMEngine {
    static func uamdmApprovalAction(
        in lines: [(text: String, box: CGRect)], profile: ProfileTarget? = nil
    ) -> UAMDMApprovalAction {
        uamdmApprovalAction(in: lines, profile: profile, branding: baseImageBranding)
    }

    static func verifyTextRecognition() async -> String? {
        await verifyTextRecognition(branding: baseImageBranding)
    }

    static func mdmPolicyPassMount(hostDirectory: String) -> MacVMSpec.Mount {
        mdmPolicyPassMount(hostDirectory: hostDirectory, guest: .nucleic)
    }

    static func policyGrantsRemoteBody(
        scriptBase64: String, csreqHex: String?, requireCsreq: Bool, user: String, verifyOnly: Bool
    ) -> String {
        policyGrantsRemoteBody(
            scriptBase64: scriptBase64, csreqHex: csreqHex, requireCsreq: requireCsreq, user: user,
            verifyOnly: verifyOnly, guest: .nucleic)
    }

    static func builtInMDMPolicyProfileURLs(bundleResourceURL: URL?, devRepoRoot: URL?) -> [URL]? {
        builtInMDMPolicyProfileURLs(
            in: nucleicMDMPolicyProfileDirectories(
                bundleResourceURL: bundleResourceURL, devRepoRoot: devRepoRoot),
            guest: .nucleic)
    }

    static func screenshotCommand() -> String { screenshotCommand(guest: .nucleic) }

    static func linuxLaunchBinaryCommand(
        candidates: [String], url: String? = nil, args: [String] = []
    ) -> String {
        linuxLaunchBinaryCommand(
            candidates: candidates, url: url, args: args,
            desktopUser: VMGuestBranding.nucleic.guestPaths.linuxDesktopUser)
    }

    static func baseReadinessScript(mountPoint: String, mountScript: String) -> String {
        baseReadinessScript(mountPoint: mountPoint, mountScript: mountScript, guest: .nucleic)
    }

    static func policyProfiles(_ profiles: [Data], agentCodeRequirement: String) throws -> [Data] {
        try policyProfiles(
            profiles, agentCodeRequirement: agentCodeRequirement,
            agentBundleIdentifier: VMGuestBranding.nucleic.agent.bundleIdentifier)
    }

    #if arch(arm64)
    static func provisionBootstrapScript(user: String, mountTag: String?) -> String {
        provisionBootstrapScript(user: user, mountTag: mountTag, guest: .nucleic)
    }

    static func minimalAgentBootstrapScript(user: String) -> String {
        minimalAgentBootstrapScript(user: user, guest: .nucleic, branding: baseImageBranding)
    }

    static func hostPathRecreationScript(
        os: GuestOS, mounts: [MacVMSpec.Mount], forceRemount: Bool = false
    ) -> String? {
        hostPathRecreationScript(os: os, mounts: mounts, guest: .nucleic, forceRemount: forceRemount)
    }

    static func bootstrapCacheName(initScript: Data?) -> String {
        bootstrapCacheName(initScript: initScript, guest: .nucleic)
    }
    #endif
}
