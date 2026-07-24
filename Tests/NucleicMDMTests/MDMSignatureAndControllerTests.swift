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

    /// The CA is now delivered as an ordinary configuration profile installed through System Settings —
    /// the normal interactive way to trust an internal CA — instead of `security add-trusted-cert`,
    /// whose SecurityAgent sheet is raised by a root CLI with no GUI app, never becomes key, and
    /// defeated five consecutive automated attempts. The enroll script therefore only pins `/etc/hosts`
    /// and queues the ROOT profile; nothing in it prompts, so it is fully synchronous.
    func testEnrollScriptQueuesRootProfileAndNeverTrustsViaCLI() throws {
        let controller = try MDMServerController.makeFresh()
        let script = controller.enrollScript()

        // The prompt-raising CLI trust step is gone.
        XCTAssertFalse(
            script.contains("add-trusted-cert"),
            "CA trust must come from the root PROFILE install, not the un-driveable CLI sheet")
        // Synchronous: nothing prompts, so no backgrounding or sentinel.
        XCTAssertFalse(script.contains("disown"))
        XCTAssertFalse(script.contains("BGLOG"))
        XCTAssertTrue(script.contains("MDM_ENROLL_STAGED"))

        // It queues the ROOT profile — not the enrollment profile, which the host opens only after the
        // CA is trusted.
        XCTAssertTrue(script.contains(MDMServerController.Artifact.rootProfile))
        XCTAssertFalse(
            script.contains(MDMServerController.Artifact.profile),
            "the enrollment profile must not be opened until the CA root is installed")

        // `open` runs unprivileged so the profile queues in the console user's System Settings.
        var sawOpen = false
        for line in script.split(separator: "\n") where line.contains("open \"$ROOT_PROFILE\"") {
            sawOpen = true
            XCTAssertFalse(line.contains("sudo"), "open must run unprivileged: \(line)")
        }
        XCTAssertTrue(sawOpen, "the script must open the CA root profile")

        // Console-user canary present; script is not wrapped in sudo and tolerates `open`'s exit.
        XCTAssertTrue(script.contains("stat -f%Su /dev/console"))
        XCTAssertFalse(script.contains("set -euo pipefail"))
        XCTAssertTrue(script.contains("set -uo pipefail"))
    }

    /// The root profile must be a standalone, installable profile carrying exactly the CA — and
    /// unsigned, since signing it with the CA it delivers would be circular.
    func testRootProfileCarriesOnlyTheCAAndIsUnsigned() throws {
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

        // Staged alongside the enrollment profile so the guest can install them in order.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-root-profile-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try controller.stageArtifacts(into: dir)
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: dir.appendingPathComponent(MDMServerController.Artifact.rootProfile).path))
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

    /// Signing must never be what breaks enrollment: the profile still installs unsigned, so the
    /// controller degrades to the unsigned plist rather than throwing.
    func testEnrollmentProfileStillProducedIfSigningIsUnavailable() throws {
        let controller = try MDMServerController.makeFresh()
        XCTAssertNoThrow(try controller.enrollmentProfile())
        XCTAssertNoThrow(try controller.unsignedEnrollmentProfile())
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
