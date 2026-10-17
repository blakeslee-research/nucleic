#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import HydrangeaWorkspaces
import SwiftASN1
import Testing
import X509
import _CryptoExtras

@testable import HydrangeaWorkspacesMDM

/// Byte-for-byte pins for every byte the MDM half of the macOS base-image pipeline chooses
/// (`hydrangea/fixtures/macos-base/v1/`, hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md §2.3.2).
///
/// The corpus was captured from the app's code before the module moved (C1 M1), and the embedding
/// app's branding is the corpus's own `branding.json`: this test renders with that value and must
/// reproduce every file. The app's test (`MacOSBaseImageGoldenTests`) pins that its constant equals
/// `branding.json`, so together they prove the move changed no byte a guest sees.
///
/// Key material is not pinned: a macOS base is not bit-reproducible anyway, and the corpus is
/// published with the SDK, where a private key would trip the secret scanners. So the CA is
/// generated at a fixed clock and the outputs are normalized — the CA certificate, the PKCS#12 and
/// its password become `PLACEHOLDER:` values, certificates are pinned by subject, issuer, validity
/// offsets and extension shape, and the trust-settings fingerprint key is replaced. Payload UUIDs and
/// the topic are fixed inputs.
///
/// After an intentional change, regenerate from the `hydrangea/` package root with
///
///     HYDRANGEA_UPDATE_MACOS_BASE_FIXTURES=1 swift test --filter MacOSBaseGoldenCorpusTests
///
/// and review the diff as a change to what every existing base's guest was given. A change to a
/// pinned byte of an enrolled base's profile means existing bases must re-enroll.
@Suite struct MacOSBaseGoldenCorpusTests {
    static let corpus: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // HydrangeaWorkspacesMDMTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // package root
        .appendingPathComponent("fixtures/macos-base/v1", isDirectory: true)

    static var regenerate: Bool {
        ProcessInfo.processInfo.environment["HYDRANGEA_UPDATE_MACOS_BASE_FIXTURES"] == "1"
    }

    /// The rendered files, in the order the test reports them.
    static let renderedFiles = [
        "enrollment-profile.plist", "certificates.json", "mdm-configuration.json",
        "persisted-state.json", "mdm-enroll.sh", "open-enrollment-profile-command.txt",
        "artifact-file-names.json", "admin-trust-settings.plist",
    ]

    static func corpusBranding() throws -> MacOSBaseImageBranding {
        try JSONDecoder().decode(
            MacOSBaseImageBranding.self,
            from: Data(contentsOf: corpus.appendingPathComponent("branding.json")))
    }

    @Test func theCorpusBrandingRendersEveryFileByteForByte() throws {
        let rendered = try MacOSBaseGoldenCorpus.render(branding: Self.corpusBranding())
        #expect(rendered.keys.sorted() == Self.renderedFiles.sorted())
        for name in Self.renderedFiles {
            let url = Self.corpus.appendingPathComponent(name)
            let bytes = try #require(rendered[name])
            if Self.regenerate {
                try bytes.write(to: url)
                continue
            }
            let pinned = try Data(contentsOf: url)
            #expect(
                bytes == pinned,
                "\(name) differs from the corpus:\n\(String(decoding: bytes, as: UTF8.self))")
        }
    }

    /// No pinned string survives a different branding: every brand byte the pipeline writes comes
    /// from the branding value, none from a literal left in the module.
    @Test func aDifferentBrandingLeavesNoCorpusBrandString() throws {
        let corpus = try Self.corpusBranding()
        let rendered = try MacOSBaseGoldenCorpus.render(branding: .testFixture)
        let brandStrings = [
            corpus.mdmServerDNSName, corpus.organization, corpus.deviceName,
            corpus.rootCACommonName, corpus.signingCommonName, corpus.deviceIdentityCommonName,
            corpus.enrollmentProfileIdentifier, corpus.enrollmentProfileDescription,
            corpus.payloadDisplayNames.profile, corpus.payloadDisplayNames.rootCertificate,
            corpus.payloadDisplayNames.deviceIdentity, corpus.payloadDisplayNames.management,
            corpus.pkcs12FriendlyName, corpus.artifactFileNames.caCertificate,
            corpus.artifactFileNames.enrollmentProfile,
            corpus.artifactFileNames.deviceIdentityPKCS12, corpus.enrollScriptHeader,
        ].filter { !$0.isEmpty && !Self.sharedWithFixture.contains($0) }
        for (name, bytes) in rendered {
            let text = String(decoding: bytes, as: UTF8.self)
            for brand in brandStrings {
                #expect(!text.contains(brand), "\(name) still contains \(brand)")
            }
        }
        // The DER subjects are base64 in the JSON; check the decoded certificate names directly.
        let certificatesJSON = try #require(rendered["certificates.json"])
        let certificates = try #require(
            try JSONSerialization.jsonObject(with: certificatesJSON) as? [String: Any])
        for case let certificate as [String: Any] in certificates.values {
            let subjectDER = try #require(certificate["subjectDER"] as? String)
            let der = try #require(Data(base64Encoded: subjectDER))
            let text = String(decoding: der, as: UTF8.self)
            for brand in brandStrings { #expect(!text.contains(brand)) }
        }
    }

    /// Strings the test fixture deliberately shares with any branding (the enroll script's name).
    static let sharedWithFixture: Set<String> = [
        MacOSBaseImageBranding.testFixture.artifactFileNames.enrollScript
    ]
}

/// Renders the corpus files for a branding with fixed inputs. Kept in the test target: it is a
/// harness over the module's public API, not something a host calls.
enum MacOSBaseGoldenCorpus {
    /// 2026-01-01T00:00:00Z.
    static let clock = Date(timeIntervalSince1970: 1_767_225_600)
    static let topicUUID = UUID(uuidString: "6F1A2B3C-4D5E-4F60-8172-8394A5B6C7D8")!
    static let uuids = MDMEnrollmentProfile.UUIDs(
        profile: UUID(uuidString: "11111111-1111-4111-8111-111111111111")!,
        identity: UUID(uuidString: "22222222-2222-4222-8222-222222222222")!,
        mdm: UUID(uuidString: "33333333-3333-4333-8333-333333333333")!,
        root: UUID(uuidString: "44444444-4444-4444-8444-444444444444")!)
    static let guestShareDirectory = "/Volumes/My Shared Files/mdm"
    static let ipSANs = ["192.168.64.1"]

    static func render(branding: MacOSBaseImageBranding) throws -> [String: Data] {
        var files: [String: Data] = [:]

        let config = MDMConfiguration.generate(branding: branding, topicUUID: topicUUID)
        let ca = try MDMCertificateAuthority.generate(branding: branding, now: clock)
        let identity = try MDMDeviceIdentity.issue(from: ca, branding: branding, now: clock)
        let controller = MDMServerController(
            ca: ca, config: config, deviceIdentity: identity, branding: branding)
        let signing = try ca.issueProfileSigningCertificate(
            commonName: branding.signingCommonName, now: clock)
        let server = try ca.issueServerCertificate(
            dnsName: config.serverDNSName, ipSANs: ipSANs, now: clock)
        let anonymousKey = try _RSA.Signing.PrivateKey(keySize: .bits2048)
        let anonymousCSR = try CertificateSigningRequest(
            version: .v1, subject: DistinguishedName(),
            privateKey: Certificate.PrivateKey(anonymousKey),
            attributes: CertificateSigningRequest.Attributes(),
            signatureAlgorithm: .sha256WithRSAEncryption)
        let anonymousDevice = try ca.issueDeviceCertificate(
            fromCSR: anonymousCSR, fallbackCommonName: branding.deviceIdentityCommonName, now: clock)

        // The enrollment profile, its key material replaced.
        var profile = try MDMPlist.parse(try controller.enrollmentProfile(uuids: uuids))
        var payloads = try #require(profile["PayloadContent"] as? [[String: Any]])
        let caDER = try controller.caCertificateDER()
        for index in payloads.indices {
            switch payloads[index]["PayloadType"] as? String {
            case "com.apple.security.root":
                #expect(payloads[index]["PayloadContent"] as? Data == caDER)
                payloads[index]["PayloadContent"] = Data("PLACEHOLDER:ca-certificate-der".utf8)
            case "com.apple.security.pkcs12":
                #expect(payloads[index]["Password"] as? String == identity.password)
                payloads[index]["PayloadContent"] = Data("PLACEHOLDER:device-identity-pkcs12".utf8)
                payloads[index]["Password"] = "PLACEHOLDER:device-identity-password"
            default:
                break
            }
        }
        profile["PayloadContent"] = payloads
        files["enrollment-profile.plist"] = try MDMPlist.serialize(profile)

        let pkcs12 = [UInt8](try identity.pkcs12(friendlyName: branding.pkcs12FriendlyName))
        files["certificates.json"] = try json([
            "rootCA": try describe(ca.rootCertificate),
            "profileSigning": try describe(signing.certificate),
            "deviceIdentity": try describe(identity.certificate),
            "deviceIdentityFromEmptyCSR": try describe(anonymousDevice),
            "serverTLS": try describe(server.certificate),
            "deviceIdentityPKCS12FriendlyNames": friendlyNames(pkcs12),
        ])

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        files["mdm-configuration.json"] = try encoder.encode(config) + Data("\n".utf8)
        var persisted = try controller.persisted()
        persisted.ca.rootCertPEM = "PLACEHOLDER:root-certificate-pem"
        persisted.ca.rootKeyPEM = "PLACEHOLDER:root-key-pem"
        persisted.deviceIdentity.certificatePEM = "PLACEHOLDER:device-certificate-pem"
        persisted.deviceIdentity.privateKeyPEM = "PLACEHOLDER:device-key-pem"
        persisted.deviceIdentity.password = "PLACEHOLDER:device-identity-password"
        files["persisted-state.json"] = try encoder.encode(persisted) + Data("\n".utf8)

        files["mdm-enroll.sh"] = Data(controller.enrollScript().utf8)
        files["open-enrollment-profile-command.txt"] = Data(
            (controller.openEnrollmentProfileCommand(guestShareDirectory: guestShareDirectory)
                + "\n").utf8)
        let names = controller.artifactFileNames
        files["artifact-file-names.json"] = try json([
            "caCertificate": names.caCertificate,
            "enrollmentProfile": names.enrollmentProfile,
            "enrollScript": names.enrollScript,
            "deviceIdentityPKCS12": names.deviceIdentityPKCS12,
        ])

        var trust = try MDMPlist.parse(try controller.adminTrustSettingsPlist(now: clock))
        let trustList = try #require(trust["trustList"] as? [String: Any])
        #expect(trustList.count == 1)
        trust["trustList"] = ["PLACEHOLDER:SHA1-FINGERPRINT": try #require(trustList.values.first)]
        files["admin-trust-settings.plist"] = try MDMPlist.serialize(trust)
        return files
    }

    static func json(_ object: Any) throws -> Data {
        try JSONSerialization.data(
            withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            + Data("\n".utf8)
    }

    static func describe(_ certificate: Certificate) throws -> [String: Any] {
        var serializer = DER.Serializer()
        try serializer.serialize(certificate.subject)
        return [
            "subject": String(describing: certificate.subject),
            "subjectDER": Data(serializer.serializedBytes).base64EncodedString(),
            "issuer": String(describing: certificate.issuer),
            "notBeforeOffsetSeconds": Int(certificate.notValidBefore.timeIntervalSince(clock)),
            "notAfterOffsetSeconds": Int(certificate.notValidAfter.timeIntervalSince(clock)),
            "serialNumberLength": certificate.serialNumber.bytes.count,
            "signatureAlgorithm": String(describing: certificate.signatureAlgorithm),
            "extensions": certificate.extensions.map { ext -> [String: Any] in
                var entry: [String: Any] = ["oid": ext.oid.description, "critical": ext.critical]
                if let value = try? BasicConstraints(ext) { entry["value"] = String(describing: value) }
                if let value = try? KeyUsage(ext) { entry["value"] = String(describing: value) }
                if let value = try? ExtendedKeyUsage(ext) { entry["value"] = String(describing: value) }
                if let value = try? SubjectAlternativeNames(ext) {
                    entry["value"] = String(describing: value)
                }
                return entry
            },
        ]
    }

    /// The `friendlyName` bag attributes (OID 1.2.840.113549.1.9.20, a BMPString) in a PKCS#12.
    static func friendlyNames(_ der: [UInt8]) -> [String] {
        let oid: [UInt8] = [0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x09, 0x14]
        var names: [String] = []
        var index = 0
        while index + oid.count + 4 <= der.count {
            guard Array(der[index..<(index + oid.count)]) == oid else {
                index += 1
                continue
            }
            var cursor = index + oid.count + 2  // SET tag + short length
            let length = Int(der[cursor + 1])  // BMPString tag, then its short length
            cursor += 2
            names.append(
                String(data: Data(der[cursor..<(cursor + length)]), encoding: .utf16BigEndian) ?? "")
            index = cursor + length
        }
        return names
    }
}
