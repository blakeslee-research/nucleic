#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import XCTest

@testable import HydrangeaWorkspacesMDM
import HydrangeaWorkspaces

final class MDMSignatureVerifierTests: XCTestCase {
    func testTamperedBodyFailsVerification() async throws {
        let ca = try MDMCertificateAuthority.generate(branding: .testFixture)
        let identity = try MDMDeviceIdentity.issue(from: ca, branding: .testFixture)
        let sig = try MDMSignatureVerifier.sign(body: Data("original".utf8), identity: identity)
        let ok = await MDMSignatureVerifier.verify(
            body: Data("tampered".utf8), detachedCMS: sig, ca: ca)
        XCTAssertFalse(ok)
    }

    func testSignatureFromForeignCAFails() async throws {
        let ca = try MDMCertificateAuthority.generate(branding: .testFixture)
        let otherCA = try MDMCertificateAuthority.generate(branding: .testFixture)
        let foreign = try MDMDeviceIdentity.issue(from: otherCA, branding: .testFixture)
        let body = Data("body".utf8)
        let sig = try MDMSignatureVerifier.sign(body: body, identity: foreign)
        // Signature is cryptographically valid but does not chain to our CA.
        let ok = await MDMSignatureVerifier.verify(body: body, detachedCMS: sig, ca: ca)
        XCTAssertFalse(ok)
    }
}

final class MDMServerControllerTests: XCTestCase {
    /// The enroll script establishes NO trust of its own. Both routes it has historically tried are
    /// closed: `security add-trusted-cert` raises a SecurityAgent sheet a root CLI can never focus,
    /// and a manually installed root PROFILE has not been auto-trusted for TLS since macOS Ventura.
    /// Trust is written to the admin domain during the preceding minimal-agent boot, so all this
    /// script does is make the server's DNS name resolve.
    func testEnrollScriptOnlyPinsTheHostAndTrustsNothing() throws {
        let controller = try MDMServerController.makeFresh(branding: .testFixture)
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
            MacOSBaseImageBranding.testFixture.artifactFileNames.enrollmentProfile,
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

    func testPersistedControllerRoundTripsIdentityAndRestrictsFilePermissions() async throws {
        let controller = try MDMServerController.makeFresh(
            branding: .testFixture,
            config: .generate(branding: .testFixture, port: 9443, topicUUID: UUID(
                uuidString: "11111111-2222-3333-4444-555555555555")!))
            .withProfileIdentifiers([
                "com.example.pppc.vmagent",
                "com.example.notifications.suppress",
            ])
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mdm-state-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let stateURL = dir.appendingPathComponent("mdm-state.json")

        try controller.writePersistedState(to: stateURL)
        let restored = try MDMServerController.loadPersistedState(
            from: stateURL, branding: .testFixture)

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
}
