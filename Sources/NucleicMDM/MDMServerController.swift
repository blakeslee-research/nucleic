import Foundation
import X509

/// The one object the host (provisioning / spike / Mode B) talks to. It owns the CA, the deployment
/// config, the baked device identity, and the command queue, and it produces the three artifacts the
/// guest needs staged over virtiofs (docs/MACOS_VM_MDM.md §5):
///
///   1. the **CA root** (`nucleic-mdm-ca.cer`) — trusted before enrollment so TLS/enrollment validate;
///   2. the **enrollment profile** (`nucleic-mdm-enroll.mobileconfig`) — the PKCS#12 identity + MDM;
///   3. the **enroll script** (`mdm-enroll.sh`) — pins `/etc/hosts`, trusts the CA, opens the profile.
///
/// The Darwin HTTPS server (`NucleicMDMServer`) is created via ``makeServer()`` behind
/// `#if canImport(Network)`; everything else is cross-platform so the artifact generation + the queue
/// are unit-testable on Linux CI.
public struct MDMServerController: Sendable {
    public let ca: MDMCertificateAuthority
    public let config: MDMConfiguration
    public let deviceIdentity: MDMDeviceIdentity
    /// Top-level policy identifiers last verified in the enrolled base. Empty before first success.
    public let profileIdentifiers: [String]
    public let queue: MDMCommandQueue

    /// Staged-artifact filenames (shared by the generator here and the enroll script).
    public enum Artifact {
        public static let caCert = "nucleic-mdm-ca.cer"
        /// The CA root as its own installable profile, opened and installed BEFORE ``profile`` so the
        /// guest trusts the CA by the time the enrollment profile is validated.
        public static let rootProfile = "nucleic-mdm-ca.mobileconfig"
        public static let profile = "nucleic-mdm-enroll.mobileconfig"
        public static let enrollScript = "mdm-enroll.sh"
        /// Written by the enroll script's detached trust+open block when it finishes; carries
        /// `trust_rc=<n>`. The host reads it to confirm the CA-trust step completed (and with what
        /// status) after the surface has answered its prompt.
        public static let enrollDoneSentinel = "mdm-enroll.done"
        /// stdout/stderr of that detached block, kept on the share for diagnostics.
        public static let enrollBackgroundLog = "mdm-enroll.bg.log"
    }

    /// Create a controller with a fresh CA + identity (base build). Reuse ``init(ca:config:…)`` with a
    /// persisted CA for Mode B so a live clone's baked identity still verifies.
    public static func makeFresh(
        config: MDMConfiguration = .generate(), now: Date = Date()
    ) throws -> MDMServerController {
        let ca = try MDMCertificateAuthority.generate(now: now)
        let identity = try MDMDeviceIdentity.issue(from: ca, deviceName: config.deviceName, now: now)
        return MDMServerController(
            ca: ca, config: config, deviceIdentity: identity, queue: MDMCommandQueue())
    }

    public init(
        ca: MDMCertificateAuthority, config: MDMConfiguration,
        deviceIdentity: MDMDeviceIdentity, profileIdentifiers: [String] = [],
        queue: MDMCommandQueue = MDMCommandQueue()
    ) {
        self.ca = ca
        self.config = config
        self.deviceIdentity = deviceIdentity
        self.profileIdentifiers = profileIdentifiers
        self.queue = queue
    }

    // MARK: - Persistence

    /// Complete host-side state required to contact an enrolled base or one of its clones later.
    /// Versioning makes future migrations explicit instead of silently replacing a trusted identity.
    public struct Persisted: Codable, Sendable {
        public var version: Int
        public var ca: MDMCertificateAuthority.Persisted
        public var config: MDMConfiguration
        public var deviceIdentity: MDMDeviceIdentity.Persisted
        public var profileIdentifiers: [String]

        public init(
            version: Int = 1, ca: MDMCertificateAuthority.Persisted,
            config: MDMConfiguration, deviceIdentity: MDMDeviceIdentity.Persisted,
            profileIdentifiers: [String] = []
        ) {
            self.version = version
            self.ca = ca
            self.config = config
            self.deviceIdentity = deviceIdentity
            self.profileIdentifiers = profileIdentifiers
        }
    }

    public enum PersistenceError: Error, CustomStringConvertible {
        case unsupportedVersion(Int)

        public var description: String {
            switch self {
            case .unsupportedVersion(let version):
                return "unsupported MDM controller state version \(version)"
            }
        }
    }

    public func persisted() throws -> Persisted {
        try Persisted(
            ca: ca.persisted(), config: config, deviceIdentity: deviceIdentity.persisted(),
            profileIdentifiers: profileIdentifiers)
    }

    /// Return the same cryptographic identity and live queue with a newly verified policy inventory.
    public func withProfileIdentifiers(_ identifiers: [String]) -> MDMServerController {
        MDMServerController(
            ca: ca, config: config, deviceIdentity: deviceIdentity,
            profileIdentifiers: identifiers, queue: queue)
    }

    public init(persisted state: Persisted, queue: MDMCommandQueue = MDMCommandQueue()) throws {
        guard state.version == 1 else {
            throw PersistenceError.unsupportedVersion(state.version)
        }
        self.init(
            ca: try MDMCertificateAuthority(persisted: state.ca), config: state.config,
            deviceIdentity: try MDMDeviceIdentity(persisted: state.deviceIdentity),
            profileIdentifiers: state.profileIdentifiers, queue: queue)
    }

    /// Atomically write the controller state and restrict it to the current host user. This file
    /// contains the CA and device private keys; it belongs beside the base, never in the guest share.
    public func writePersistedState(to url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(persisted()).write(to: url, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public static func loadPersistedState(
        from url: URL, queue: MDMCommandQueue = MDMCommandQueue()
    ) throws -> MDMServerController {
        let state = try JSONDecoder().decode(Persisted.self, from: Data(contentsOf: url))
        return try MDMServerController(persisted: state, queue: queue)
    }

    // MARK: - Artifacts

    /// The enrollment `.mobileconfig` bytes.
    /// The CA root as a standalone, installable configuration profile. Unsigned by necessity: signing
    /// it with the CA it carries would be circular.
    public func rootProfile(uuids: MDMEnrollmentProfile.RootUUIDs = MDMEnrollmentProfile.RootUUIDs())
        throws -> Data
    {
        try MDMEnrollmentProfile.makeRootProfile(
            caCertificateDER: caCertificateDER(), organization: config.organization, uuids: uuids)
    }

    /// The enrollment profile as a plain XML plist (unsigned) — the inspectable form.
    public func unsignedEnrollmentProfile(
        uuids: MDMEnrollmentProfile.UUIDs = MDMEnrollmentProfile.UUIDs()
    ) throws -> Data {
        try MDMEnrollmentProfile.make(
            config: config, identity: deviceIdentity,
            caCertificateDER: caCertificateDER(), uuids: uuids)
    }

    /// The enrollment `.mobileconfig` to stage: CMS-signed by a CA-issued leaf so System Settings shows
    /// it as verified rather than "Not Signed", and so its certificate payloads are trusted rather than
    /// merely installed. Falls back to the unsigned plist if signing fails — an unsigned profile still
    /// installs, so a signing problem must not be the thing that breaks enrollment.
    public func enrollmentProfile(uuids: MDMEnrollmentProfile.UUIDs = MDMEnrollmentProfile.UUIDs())
        throws -> Data
    {
        let unsigned = try unsignedEnrollmentProfile(uuids: uuids)
        return (try? MDMProfileSigner.sign(profile: unsigned, using: ca)) ?? unsigned
    }

    /// The CA root certificate in DER (`.cer`).
    public func caCertificateDER() throws -> Data {
        Data(try ca.rootCertificateDER())
    }

    /// The in-guest enroll script. Discovers the vmnet gateway, pins the server DNS name to it, and
    /// queues the **CA root profile** for installation. The host then drives System Settings to install
    /// it and only afterwards opens the enrollment profile (``openEnrollmentProfileCommand``).
    ///
    /// It runs **as the console (agent) user**, not under a single `sudo bash`: `open` must register
    /// the downloaded profile in the *console user's* System Settings ▸ Device Management (run as root
    /// it registers for root, and the GUI shows nothing to approve — finding 1). Only the `/etc/hosts`
    /// pin needs privilege, via the agent account's passwordless sudo.
    ///
    /// It no longer runs `security add-trusted-cert`. That command's SecurityAgent sheet is raised by a
    /// root CLI with no GUI app: it never becomes key, and five consecutive automated attempts typed
    /// into nothing while the sheet sat inactive (the operator had to click it by hand). Delivering the
    /// CA as an ordinary configuration profile — the normal interactive way to trust an internal CA —
    /// routes the approval through System Settings instead, whose install sheet the surface already
    /// drives successfully. Nothing in this script prompts, so it stays synchronous.
    public func enrollScript() -> String {
        """
        #!/bin/bash
        # Nucleic MDM enroll — staged + run by provisioning (docs/MACOS_VM_MDM.md §4). Console user,
        # SIP-on; only the /etc/hosts pin uses passwordless sudo. Deliberately not one `sudo bash`.
        set -uo pipefail
        SHARE="$(cd "$(dirname "$0")" && pwd)"
        ROOT_PROFILE="$SHARE/\(Artifact.rootProfile)"
        HOSTNAME_PIN="\(config.serverDNSName)"

        # The console user must be the agent account for `open` to reach a real System Settings, and
        # for the surface to find the enrollment row. A mismatch means auto-login didn't take — report
        # it (this is the auto-login canary) but continue; the surface still has a chance.
        CONSOLE_USER="$(/usr/bin/stat -f%Su /dev/console 2>/dev/null || echo unknown)"
        echo "[mdm-enroll] console user: $CONSOLE_USER (running as $(/usr/bin/id -un))"

        echo "[mdm-enroll] discovering vmnet gateway…"
        GW="$(route -n get default 2>/dev/null | awk '/gateway:/{print $2}')"
        if [ -z "${GW:-}" ]; then
          echo "[mdm-enroll] ERROR: no default gateway (vmnet NAT down?)" >&2; exit 1
        fi
        # Pin the server DNS name to the gateway so the profile's stable URL resolves (the vmnet
        # subnet is not fixed across clones — /etc/hosts is root-writable with SIP on).
        sudo /usr/bin/sed -i '' "/[[:space:]]$HOSTNAME_PIN\\$/d" /etc/hosts 2>/dev/null || true
        printf '%s %s\\n' "$GW" "$HOSTNAME_PIN" | sudo /usr/bin/tee -a /etc/hosts >/dev/null
        if ! grep -q "[[:space:]]$HOSTNAME_PIN\\$" /etc/hosts; then
          echo "[mdm-enroll] ERROR: could not pin $HOSTNAME_PIN in /etc/hosts" >&2; exit 1
        fi
        echo "[mdm-enroll] pinned $HOSTNAME_PIN -> $GW"

        # Queue the CA ROOT profile for installation. The host then drives System Settings ▸ Device
        # Management to install it, and only afterwards opens the enrollment profile.
        #
        # This replaces the CLI keychain-trust command, whose SecurityAgent sheet is raised by a root
        # process with no GUI app: it never becomes key, and five consecutive automated attempts typed
        # into nothing. The profile-install sheet belongs to System Settings and is already proven
        # driveable. Nothing here prompts, so the script stays synchronous — no backgrounding.
        if open "$ROOT_PROFILE"; then
          echo "[mdm-enroll] opened CA root profile"
        else
          echo "[mdm-enroll] WARN: open returned $? (the profile may still have queued)" >&2
        fi
        echo "MDM_ENROLL_STAGED"
        """
    }

    /// The guest command that queues the **enrollment** profile, run only once the CA root profile is
    /// installed and trusted. Kept beside the enroll script so the staged path is defined in one place.
    public func openEnrollmentProfileCommand(guestShareDirectory: String) -> String {
        let path = "\(guestShareDirectory)/\(Artifact.profile)"
        return "open '\(path)' && echo MDM_ENROLL_PROFILE_OPENED"
    }

    /// Write the staged artifacts into `directory` (the virtiofs share). Returns the enroll-script path.
    @discardableResult
    public func stageArtifacts(
        into directory: URL, uuids: MDMEnrollmentProfile.UUIDs = MDMEnrollmentProfile.UUIDs()
    ) throws -> URL {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        try caCertificateDER().write(to: directory.appendingPathComponent(Artifact.caCert))
        try rootProfile().write(to: directory.appendingPathComponent(Artifact.rootProfile))
        try enrollmentProfile(uuids: uuids).write(
            to: directory.appendingPathComponent(Artifact.profile))
        let scriptURL = directory.appendingPathComponent(Artifact.enrollScript)
        try enrollScript().write(to: scriptURL, atomically: true, encoding: .utf8)
        return scriptURL
    }

    // MARK: - Queue helpers

    /// Queue `InstallProfile` for each payload and return the command UUIDs for exact verification.
    @discardableResult
    public func queueInstallProfiles(_ profiles: [Data]) async -> [String] {
        let commands = profiles.map { MDMCommand.installProfile($0) }
        await queue.enqueue(commands)
        return commands.map(\.uuid)
    }

    // MARK: - Server (Darwin only)

    #if canImport(Network)
    /// Build the HTTPS server bound to this controller's CA/identity/queue.
    public func makeServer(
        requireValidSignature: Bool = false,
        debug: MDMDebugLog? = nil,
        log: @escaping NucleicMDMServer.LogSink = { _ in }
    ) -> NucleicMDMServer {
        NucleicMDMServer(
            config: config, ca: ca, deviceIdentity: deviceIdentity, queue: queue,
            requireValidSignature: requireValidSignature, debug: debug, log: log)
    }
    #endif
}
