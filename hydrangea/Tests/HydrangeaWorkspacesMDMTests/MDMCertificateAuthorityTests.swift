#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import X509
import XCTest
import _CryptoExtras

@testable import HydrangeaWorkspacesMDM
import HydrangeaWorkspaces

final class MDMCertificateAuthorityTests: XCTestCase {
    func testDeviceCertificateFromCSR() throws {
        let ca = try MDMCertificateAuthority.generate(branding: .testFixture)
        // A device-side keypair + CSR (mimics what mdmclient's SCEP client produces).
        let deviceKey = try _RSA.Signing.PrivateKey(keySize: .bits2048)
        let deviceCertKey = Certificate.PrivateKey(deviceKey)
        let subject = try DistinguishedName { CommonName("Example macOS Guest") }
        let csr = try CertificateSigningRequest(
            version: .v1, subject: subject, privateKey: deviceCertKey,
            attributes: CertificateSigningRequest.Attributes(),
            signatureAlgorithm: .sha256WithRSAEncryption)
        let deviceCert = try ca.issueDeviceCertificate(
            fromCSR: csr, fallbackCommonName: "Managed Device")
        XCTAssertEqual(deviceCert.issuer, ca.rootCertificate.subject)
        XCTAssertEqual(deviceCert.subject, subject)
        let eku = try ExtendedKeyUsage(
            XCTUnwrap(
                deviceCert.extensions.first { $0.oid == .X509ExtensionID.extendedKeyUsage }))
        XCTAssertTrue(eku.contains(.clientAuth))
    }

    /// Serials must be unique per issuer: X.509 identifies a cert by (issuer, serialNumber) and the
    /// keychain keys lookups on that pair. Every leaf used to be stamped serial 2, so the device
    /// identity and the TLS server cert collided — a live macOS 27 run failed profile installation
    /// with "The certificate could not be verified (authentication error)".
    func testEveryIssuedLeafGetsADistinctSerial() throws {
        let ca = try MDMCertificateAuthority.generate(branding: .testFixture)
        var serials: Set<[UInt8]> = []
        for i in 0..<8 {
            serials.insert(Array(try ca.issueServerCertificate(dnsName: "s\(i).host")
                .certificate.serialNumber.bytes))
        }
        let deviceKey = try _RSA.Signing.PrivateKey(keySize: .bits2048)
        let csr = try CertificateSigningRequest(
            version: .v1, subject: try DistinguishedName { CommonName("Device") },
            privateKey: Certificate.PrivateKey(deviceKey),
            attributes: CertificateSigningRequest.Attributes(),
            signatureAlgorithm: .sha256WithRSAEncryption)
        serials.insert(Array(try ca.issueDeviceCertificate(
            fromCSR: csr, fallbackCommonName: "Managed Device").serialNumber.bytes))

        XCTAssertEqual(serials.count, 9, "every issued leaf must carry a distinct serial")
        // The root keeps serial 1, and no leaf may collide with it.
        XCTAssertEqual(Array(ca.rootCertificate.serialNumber.bytes), [1])
        XCTAssertFalse(serials.contains([1]))
        // Positive, minimally-encoded, and wide enough to be collision-free.
        for s in serials {
            XCTAssertEqual(s.count, 16)
            XCTAssertLessThan(s[0], 0x80, "serial must encode as a positive ASN.1 INTEGER")
            XCTAssertNotEqual(s[0], 0, "no redundant leading zero octet")
        }
    }
}
