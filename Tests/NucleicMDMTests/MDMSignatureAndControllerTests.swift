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
        let profile = try Data(
            contentsOf: dir.appendingPathComponent(MDMServerController.Artifact.profile))
        let dict = try MDMPlist.parse(profile)
        XCTAssertEqual(dict["PayloadType"] as? String, "Configuration")

        let scriptText = try String(contentsOf: script, encoding: .utf8)
        XCTAssertTrue(scriptText.contains("/etc/hosts"))
        XCTAssertTrue(scriptText.contains(controller.config.serverDNSName))
        XCTAssertTrue(scriptText.contains("MDM_ENROLL_STAGED"))
    }

    /// With the CA root now delivered inside the enrollment profile, the enroll script no longer runs
    /// `security add-trusted-cert` at all — which removes the SecurityAgent trust-settings prompt that
    /// stalled four consecutive live runs (docs/MACOS_VM_MDM.md §8.0). It just pins `/etc/hosts` and
    /// opens the profile as the console user; nothing here prompts, so it is fully synchronous.
    func testEnrollScriptOpensProfileAsConsoleUserWithoutTrustStep() throws {
        let controller = try MDMServerController.makeFresh()
        let script = controller.enrollScript()

        // The prompt-raising trust step is gone entirely (the profile carries the root instead).
        XCTAssertFalse(
            script.contains("add-trusted-cert"),
            "the CA-trust step must be removed — the profile's embedded root establishes trust")
        // Synchronous: no backgrounding, no sentinel.
        XCTAssertFalse(script.contains("&\n"))
        XCTAssertFalse(script.contains("disown"))

        // `open` must NOT be under sudo — it runs as the console user so the profile queues in their
        // System Settings.
        var sawOpen = false
        for line in script.split(separator: "\n") where line.contains("open \"$PROFILE\"") {
            sawOpen = true
            XCTAssertFalse(line.contains("sudo"), "open must run unprivileged: \(line)")
        }
        XCTAssertTrue(sawOpen, "the script must open the enrollment profile")

        // Console-user canary present; script is not wrapped in sudo and tolerates `open`'s exit.
        XCTAssertTrue(script.contains("stat -f%Su /dev/console"))
        XCTAssertFalse(script.contains("set -euo pipefail"))
        XCTAssertTrue(script.contains("set -uo pipefail"))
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
