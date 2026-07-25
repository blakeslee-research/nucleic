import Crypto
import Foundation
import XCTest

@testable import NucleicMDM

final class MDMSignatureVerifierTests: XCTestCase {
    func testValidSignatureVerifies() async throws {
        let ca = try MDMCertificateAuthority.generate()
        let identity = try MDMDeviceIdentity.issue(from: ca)
        let body = Data("<plist>checkin</plist>".utf8)
        let sig = try MDMSignatureVerifier.sign(body: body, identity: identity)
        let ok = await MDMSignatureVerifier.verify(body: body, detachedCMS: sig, ca: ca)
        XCTAssertTrue(ok)
    }

    func testTamperedBodyFailsVerification() async throws {
        let ca = try MDMCertificateAuthority.generate()
        let identity = try MDMDeviceIdentity.issue(from: ca)
        let sig = try MDMSignatureVerifier.sign(body: Data("original".utf8), identity: identity)
        let ok = await MDMSignatureVerifier.verify(
            body: Data("tampered".utf8), detachedCMS: sig, ca: ca)
        XCTAssertFalse(ok)
    }

    func testSignatureFromForeignCAFails() async throws {
        let ca = try MDMCertificateAuthority.generate()
        let otherCA = try MDMCertificateAuthority.generate()
        let foreign = try MDMDeviceIdentity.issue(from: otherCA)
        let body = Data("body".utf8)
        let sig = try MDMSignatureVerifier.sign(body: body, identity: foreign)
        // Signature is cryptographically valid but does not chain to our CA.
        let ok = await MDMSignatureVerifier.verify(body: body, detachedCMS: sig, ca: ca)
        XCTAssertFalse(ok)
    }
}

final class MDMServerControllerTests: XCTestCase {
    func testStageArtifactsWritesAllThree() throws {
        let controller = try MDMServerController.makeFresh()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-mdm-artifacts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = try controller.stageArtifacts(into: dir)

        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: dir.appendingPathComponent(MDMServerController.Artifact.caCert).path))
        // The STAGED profile is CMS-signed (DER), not a bare plist — System Settings shows it as
        // verified rather than "Not Signed", and certificate payloads in a signed profile are trusted
        // rather than merely installed. The plist is recoverable from the signature's payload.
        let staged = try Data(
            contentsOf: dir.appendingPathComponent(MDMServerController.Artifact.profile))
        XCTAssertEqual(staged.first, 0x30, "a CMS SignedData is a DER SEQUENCE")
        XCTAssertThrowsError(try MDMPlist.parse(staged), "staged profile must be signed, not raw XML")

        // The unsigned form remains available and is the real profile content.
        let dict = try MDMPlist.parse(try controller.unsignedEnrollmentProfile())
        XCTAssertEqual(dict["PayloadType"] as? String, "Configuration")

        let scriptText = try String(contentsOf: script, encoding: .utf8)
        XCTAssertTrue(scriptText.contains("/etc/hosts"))
        XCTAssertTrue(scriptText.contains(controller.config.serverDNSName))
        XCTAssertTrue(scriptText.contains("MDM_ENROLL_STAGED"))
    }

    /// The enroll script establishes NO trust of its own. Both routes it has historically tried are
    /// closed: `security add-trusted-cert` raises a SecurityAgent sheet a root CLI can never focus,
    /// and a manually installed root PROFILE has not been auto-trusted for TLS since macOS Ventura.
    /// Trust is written to the admin domain during the preceding minimal-agent boot, so all this
    /// script does is make the server's DNS name resolve.
    func testEnrollScriptOnlyPinsTheHostAndTrustsNothing() throws {
        let controller = try MDMServerController.makeFresh()
        let script = controller.enrollScript()

        // Checked against the script's EXECUTABLE lines only. The script carries a comment recording
        // why each of these routes is closed, and that record is worth more than the convenience of a
        // whole-file substring match — a future reader reaching for one of them should find the reason
        // in place rather than rediscover it over thirteen live runs.
        func assertNeverInvoked(_ needle: String, _ why: String) {
            for line in script.split(separator: "\n") {
                let code = line.drop(while: { $0 == " " })
                guard !code.hasPrefix("#") else { continue }
                XCTAssertFalse(code.contains(needle), "\(why): \(code)")
            }
        }
        assertNeverInvoked(
            "add-trusted-cert",
            "the CLI trust sheet is un-driveable; trust comes from the minimal-agent boot")
        assertNeverInvoked(
            MDMServerController.Artifact.rootProfile,
            "installing the root profile manually cannot establish TLS trust on Ventura or later")
        assertNeverInvoked(
            MDMServerController.Artifact.profile,
            "the enrollment profile is opened by the host, after the pre-flight passes")
        // Synchronous: nothing prompts, so no backgrounding or sentinel.
        XCTAssertFalse(script.contains("disown"))
        XCTAssertFalse(script.contains("BGLOG"))
        XCTAssertTrue(script.contains("MDM_ENROLL_STAGED"))

        // What it must still do: pin the server name to the discovered gateway.
        XCTAssertTrue(script.contains("/etc/hosts"))
        XCTAssertTrue(script.contains(controller.config.serverDNSName))

        // Console-user canary present; script is not wrapped in sudo and tolerates `open`'s exit.
        XCTAssertTrue(script.contains("stat -f%Su /dev/console"))
        XCTAssertFalse(script.contains("set -euo pipefail"))
        XCTAssertTrue(script.contains("set -uo pipefail"))
    }

    /// The root profile generator is retained for hand diagnosis, but it must NOT be staged: staging
    /// it is what invited the dead end of trying to bootstrap trust from a manual profile install.
    func testRootProfileIsGeneratableButNotStaged() throws {
        let controller = try MDMServerController.makeFresh()
        let data = try controller.rootProfile()
        let dict = try MDMPlist.parse(data)  // plain plist ⇒ unsigned
        XCTAssertEqual(dict["PayloadType"] as? String, "Configuration")
        XCTAssertEqual(dict["PayloadDisplayName"] as? String, "Nucleic MDM Root CA")
        XCTAssertEqual(dict["PayloadScope"] as? String, "System")

        let payloads = try XCTUnwrap(dict["PayloadContent"] as? [[String: Any]])
        XCTAssertEqual(payloads.count, 1, "the root profile carries only the CA")
        XCTAssertEqual(payloads[0]["PayloadType"] as? String, "com.apple.security.root")
        XCTAssertEqual(
            Array(try XCTUnwrap(payloads[0]["PayloadContent"] as? Data)),
            try controller.ca.rootCertificateDER())

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-root-profile-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try controller.stageArtifacts(into: dir)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: dir.appendingPathComponent(MDMServerController.Artifact.rootProfile).path),
            "the root profile must not be staged into the guest share")
        // The bare `.cer` IS staged — the host's pre-flight verifies trust against it in the guest.
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: dir.appendingPathComponent(MDMServerController.Artifact.caCert).path))
    }

    /// The enrollment profile must be CMS-signed by a CA-issued leaf, and the signature must
    /// encapsulate the profile (attached) so the plist travels inside it.
    func testEnrollmentProfileIsCMSSignedAndEncapsulatesThePlist() throws {
        let controller = try MDMServerController.makeFresh()
        let signed = try controller.enrollmentProfile()
        let unsigned = try controller.unsignedEnrollmentProfile()

        XCTAssertNotEqual(signed, unsigned, "the staged profile must be signed")
        XCTAssertEqual(signed.first, 0x30)
        // ContentInfo for id-signedData (1.2.840.113549.1.7.2) appears in the DER header.
        let signedDataOID: [UInt8] = [0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x02]
        XCTAssertNotNil(
            Array(signed.prefix(32)).firstRange(of: signedDataOID),
            "profile must be a CMS SignedData")
        // Attached, not detached: the encapsulated content carries the whole plist, so the signed blob
        // is comfortably larger than the plist it wraps.
        XCTAssertGreaterThan(signed.count, unsigned.count)
    }

    /// The staged profile is always the SIGNED one. This used to fall back to the unsigned plist on a
    /// signing failure, on the theory that "an unsigned profile still installs" — but an unsigned
    /// enrollment profile is exactly what macOS refuses with an authentication error, so the fallback
    /// could only convert a precise host-side bug into an unattributable failure inside the guest.
    func testStagedEnrollmentProfileIsAlwaysTheSignedForm() throws {
        let controller = try MDMServerController.makeFresh()
        let staged = try controller.enrollmentProfile()
        XCTAssertThrowsError(
            try MDMPlist.parse(staged),
            "the staged profile must be CMS-signed, never a bare plist")
        XCTAssertNoThrow(try controller.unsignedEnrollmentProfile())
    }

    /// The admin trust-settings file is the fallback for a platform with no non-interactive trust API
    /// left, so its shape is the whole contract — a wrong key name fails *silently* in the guest
    /// (trustd just ignores the entry) rather than erroring. Pinned against the layout Security itself
    /// writes for `add-trusted-cert -r trustRoot`.
    func testAdminTrustSettingsMatchesTheSecurityFrameworkLayout() throws {
        let controller = try MDMServerController.makeFresh()
        let plist = try controller.adminTrustSettingsPlist(now: Date(timeIntervalSince1970: 1_700_000))
        let root = try XCTUnwrap(
            try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any])

        XCTAssertEqual(root["trustVersion"] as? Int, 1)
        let trustList = try XCTUnwrap(root["trustList"] as? [String: Any])
        XCTAssertEqual(trustList.count, 1, "exactly one certificate is trusted")

        // Keyed by the certificate's SHA-1 fingerprint in upper-case hex.
        let key = try XCTUnwrap(trustList.keys.first)
        XCTAssertEqual(key.count, 40, "SHA-1 hex is 40 characters")
        XCTAssertEqual(key, key.uppercased())
        XCTAssertTrue(key.allSatisfy(\.isHexDigit))
        let expected = Insecure.SHA1.hash(data: try controller.caCertificateDER())
            .map { String(format: "%02X", $0) }.joined()
        XCTAssertEqual(key, expected, "the key must be the SHA-1 of the DER we stage as the .cer")

        let entry = try XCTUnwrap(trustList[key] as? [String: Any])
        XCTAssertNotNil(entry["issuerName"] as? Data)
        XCTAssertNotNil(entry["serialNumber"] as? Data)
        XCTAssertEqual(entry["modDate"] as? Date, Date(timeIntervalSince1970: 1_700_000))

        // A lone blanket result and no policy scoping — `add-trusted-cert` with no `-p` writes this,
        // and any `kSecTrustSettingsPolicy` here would narrow trust to one policy instead of all.
        let settings = try XCTUnwrap(entry["trustSettings"] as? [[String: Any]])
        XCTAssertEqual(settings.count, 1)
        XCTAssertEqual(settings[0]["kSecTrustSettingsResult"] as? Int, 1)  // ResultTrustRoot
        XCTAssertNil(settings[0]["kSecTrustSettingsPolicy"])

        // The root's own serial, so the entry actually describes the certificate we trust.
        let recordedSerial: [UInt8] = Array(try XCTUnwrap(entry["serialNumber"] as? Data))
        let actualSerial: [UInt8] = Array(controller.ca.rootCertificate.serialNumber.bytes)
        XCTAssertEqual(recordedSerial, actualSerial)
    }

    func testCACertificateDERIsAValidCertificate() throws {
        let controller = try MDMServerController.makeFresh()
        let der = try controller.caCertificateDER()
        XCTAssertEqual(der.first, 0x30)  // SEQUENCE
        XCTAssertGreaterThan(der.count, 300)
    }

    func testQueueInstallProfilesEnqueuesAndReturnsBatchIDs() async throws {
        let controller = try MDMServerController.makeFresh()
        let ids = await controller.queueInstallProfiles([Data("a".utf8), Data("b".utf8)])
        let count = await controller.queue.pendingCount
        XCTAssertEqual(count, 2)
        XCTAssertEqual(Set(ids).count, 2)
    }

    func testPersistedControllerRoundTripsIdentityAndRestrictsFilePermissions() async throws {
        let controller = try MDMServerController.makeFresh(
            config: .generate(port: 9443, topicUUID: UUID(
                uuidString: "11111111-2222-3333-4444-555555555555")!))
            .withProfileIdentifiers([
                "xyz.blakeslee.nucleic.pppc.vmagent",
                "xyz.blakeslee.nucleic.notifications.suppress",
            ])
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-mdm-state-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let stateURL = dir.appendingPathComponent("mdm-state.json")

        try controller.writePersistedState(to: stateURL)
        let restored = try MDMServerController.loadPersistedState(from: stateURL)

        XCTAssertEqual(restored.config, controller.config)
        XCTAssertEqual(try restored.caCertificateDER(), try controller.caCertificateDER())
        XCTAssertEqual(
            try restored.deviceIdentity.persisted().certificatePEM,
            try controller.deviceIdentity.persisted().certificatePEM)
        XCTAssertEqual(restored.deviceIdentity.password, controller.deviceIdentity.password)
        XCTAssertEqual(restored.profileIdentifiers, controller.profileIdentifiers)

        // The reloaded private key still signs as the same device identity under the persisted CA.
        let body = Data("persisted identity".utf8)
        let signature = try MDMSignatureVerifier.sign(body: body, identity: restored.deviceIdentity)
        let signatureVerified = await MDMSignatureVerifier.verify(
            body: body, detachedCMS: signature, ca: restored.ca)
        XCTAssertTrue(signatureVerified)

        let attrs = try FileManager.default.attributesOfItem(atPath: stateURL.path)
        let permissions = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(permissions.map { $0 & 0o777 }, 0o600)
    }

    func testPersistedControllerRejectsUnknownVersion() throws {
        let controller = try MDMServerController.makeFresh()
        var state = try controller.persisted()
        state.version = 999
        XCTAssertThrowsError(try MDMServerController(persisted: state)) { error in
            XCTAssertTrue(String(describing: error).contains("version 999"))
        }
    }
}
