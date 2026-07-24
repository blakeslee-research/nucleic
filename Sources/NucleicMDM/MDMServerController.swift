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
    /// opens the enrollment profile (the GUI Install approval that follows is driven by the host
    /// computer-use surface).
    ///
    /// It runs **as the console (agent) user**, not under a single `sudo bash`: `open` must register
    /// the downloaded profile in the *console user's* System Settings ▸ Device Management (run as root
    /// it registers for root, and the GUI shows nothing to approve — finding 1). Only the `/etc/hosts`
    /// pin needs privilege, via the agent account's passwordless sudo.
    ///
    /// It **does** run `security add-trusted-cert`, restored after a live run proved the CA cannot
    /// bootstrap itself from inside the enrollment profile: with only the in-profile
    /// `com.apple.security.root` payload, installation failed with "The certificate could not be
    /// verified (authentication error)" — the identity/check-in TLS is validated before that payload is
    /// in effect, exactly as docs/MACOS_VM_MDM.md §2.3 warned. The root payload is kept as well (it is
    /// harmless and makes the trust durable in the sealed base), but the System-keychain trust is what
    /// actually lets the install succeed.
    ///
    /// That trust step raises a SecurityAgent prompt on macOS 27 that no `authorizationdb` override
    /// suppresses (§8.0), and the host surface's approval loop only runs after this script returns — so
    /// the trust step and the `open` that must follow it are launched **detached**: the script pins
    /// `/etc/hosts`, backgrounds `add-trusted-cert` + `open`, and returns `MDM_ENROLL_STAGED`
    /// immediately, leaving the trust sheet up for the surface to answer (proven to work: the generic
    /// password-sheet handler autofills and submits with Return). Completion and the trust exit status
    /// are reported through the `mdm-enroll.done` sentinel on the share.
    ///
    /// The background block writes only to a log file on the share, never the exec channel's stdio, so
    /// the agent's exec session sees the shell exit promptly and the detached work survives (the base
    /// build runs it non-interactively, so no SIGHUP reaches the background job on exit).
    public func enrollScript() -> String {
        """
        #!/bin/bash
        # Nucleic MDM enroll — staged + run by provisioning (docs/MACOS_VM_MDM.md §4). Console user,
        # SIP-on; privileged steps use passwordless sudo. Deliberately not one `sudo bash`, and the
        # GUI-prompting steps are detached so the host surface can answer their SecurityAgent sheets.
        set -uo pipefail
        SHARE="$(cd "$(dirname "$0")" && pwd)"
        CA_CERT="$SHARE/\(Artifact.caCert)"
        PROFILE="$SHARE/\(Artifact.profile)"
        HOSTNAME_PIN="\(config.serverDNSName)"
        DONE="$SHARE/\(Artifact.enrollDoneSentinel)"
        BGLOG="$SHARE/\(Artifact.enrollBackgroundLog)"
        rm -f "$DONE"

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

        # Trust the CA root in the System keychain BEFORE the profile is installed. The in-profile root
        # payload alone is NOT enough — installation fails with "The certificate could not be verified"
        # because the identity/check-in TLS is validated before that payload takes effect (§2.3). This
        # raises a SecurityAgent trust-settings prompt on macOS 27 that only the host surface can
        # answer, so run it — and the profile open that must follow it — DETACHED, redirected to a log
        # so the exec channel's stdio closes and this script can return. Completion + trust rc land in
        # the sentinel the host reads.
        {
          TRUST_RC=0
          sudo /usr/bin/security add-trusted-cert -d -r trustRoot \\
            -k /Library/Keychains/System.keychain "$CA_CERT" || TRUST_RC=$?
          echo "[mdm-enroll] add-trusted-cert exit $TRUST_RC"
          if open "$PROFILE"; then
            echo "[mdm-enroll] opened enrollment profile"
          else
            echo "[mdm-enroll] WARN: open returned $? (the profile may still have queued)"
          fi
          printf 'trust_rc=%s\\n' "$TRUST_RC" > "$DONE"
        } >> "$BGLOG" 2>&1 &
        disown 2>/dev/null || true
        echo "MDM_ENROLL_STAGED"
        """
    }

    /// Write all three artifacts into `directory` (the virtiofs share). Returns the enroll-script path.
    @discardableResult
    public func stageArtifacts(
        into directory: URL, uuids: MDMEnrollmentProfile.UUIDs = MDMEnrollmentProfile.UUIDs()
    ) throws -> URL {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        try caCertificateDER().write(to: directory.appendingPathComponent(Artifact.caCert))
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
