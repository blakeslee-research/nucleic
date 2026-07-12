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
    public let queue: MDMCommandQueue

    /// Staged-artifact filenames (shared by the generator here and the enroll script).
    public enum Artifact {
        public static let caCert = "nucleic-mdm-ca.cer"
        public static let profile = "nucleic-mdm-enroll.mobileconfig"
        public static let enrollScript = "mdm-enroll.sh"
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
        deviceIdentity: MDMDeviceIdentity, queue: MDMCommandQueue = MDMCommandQueue()
    ) {
        self.ca = ca
        self.config = config
        self.deviceIdentity = deviceIdentity
        self.queue = queue
    }

    // MARK: - Artifacts

    /// The enrollment `.mobileconfig` bytes.
    public func enrollmentProfile(uuids: MDMEnrollmentProfile.UUIDs = MDMEnrollmentProfile.UUIDs())
        throws -> Data
    {
        try MDMEnrollmentProfile.make(config: config, identity: deviceIdentity, uuids: uuids)
    }

    /// The CA root certificate in DER (`.cer`).
    public func caCertificateDER() throws -> Data {
        Data(try ca.rootCertificateDER())
    }

    /// The in-guest enroll script (runs as root during provisioning). Discovers the vmnet gateway,
    /// pins the server DNS name to it, trusts the CA root in the System keychain, and opens the
    /// enrollment profile (the GUI approval that follows is driven by the host computer-use surface).
    public func enrollScript() -> String {
        """
        #!/bin/bash
        # Nucleic MDM enroll — staged + run by provisioning (docs/MACOS_VM_MDM.md §4). Root, SIP-on.
        set -euo pipefail
        SHARE="$(cd "$(dirname "$0")" && pwd)"
        CA_CERT="$SHARE/\(Artifact.caCert)"
        PROFILE="$SHARE/\(Artifact.profile)"
        HOSTNAME_PIN="\(config.serverDNSName)"

        echo "[mdm-enroll] discovering vmnet gateway…"
        GW="$(route -n get default 2>/dev/null | awk '/gateway:/{print $2}')"
        if [ -z "${GW:-}" ]; then
          echo "[mdm-enroll] ERROR: no default gateway (vmnet NAT down?)" >&2; exit 1
        fi
        # Pin the server DNS name to the gateway so the profile's stable URL resolves (the vmnet
        # subnet is not fixed across clones — /etc/hosts is root-writable with SIP on).
        if grep -q "[[:space:]]$HOSTNAME_PIN\\$" /etc/hosts 2>/dev/null; then
          sed -i '' "/[[:space:]]$HOSTNAME_PIN\\$/d" /etc/hosts || true
        fi
        printf '%s %s\\n' "$GW" "$HOSTNAME_PIN" >> /etc/hosts
        echo "[mdm-enroll] pinned $HOSTNAME_PIN -> $GW"

        # Trust the CA root in the System keychain BEFORE enrolling (root payloads inside a manually
        # installed profile are not auto-trusted on modern macOS; see §2.3).
        security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain "$CA_CERT"
        echo "[mdm-enroll] CA root trusted"

        # Open the enrollment profile — this queues it in System Settings ▸ Device Management. The
        # host computer-use surface then drives the Install ▸ password approval (UAMDM).
        open "$PROFILE"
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

    /// Queue `InstallProfile` for each payload (the notification-fix profiles in Mode A).
    public func queueInstallProfiles(_ profiles: [Data]) async {
        await queue.enqueue(profiles.map { MDMCommand.installProfile($0) })
    }

    // MARK: - Server (Darwin only)

    #if canImport(Network)
    /// Build the HTTPS server bound to this controller's CA/identity/queue.
    public func makeServer(
        requireValidSignature: Bool = false,
        log: @escaping NucleicMDMServer.LogSink = { _ in }
    ) -> NucleicMDMServer {
        NucleicMDMServer(
            config: config, ca: ca, deviceIdentity: deviceIdentity, queue: queue,
            requireValidSignature: requireValidSignature, log: log)
    }
    #endif
}
