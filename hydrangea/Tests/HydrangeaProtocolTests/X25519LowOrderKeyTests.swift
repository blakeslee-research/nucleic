import Foundation
import Testing

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

@testable import HydrangeaProtocol

/// GHSA-rch3-xxjq-365j: swift-crypto's BoringSSL backend (Linux, Windows) through 5.1.1 returns
/// an all-zero X25519 shared secret for a low-order peer key; CryptoKit refuses it. Every
/// agreement in HydrangeaProtocol must refuse it on both backends.
@Suite struct X25519LowOrderKeyTests {
    /// Low-order points on Curve25519, as little-endian u-coordinates. These are the points
    /// the RFC 7748 §6.1 check is there to catch; each one gives an all-zero secret
    /// whatever the private scalar is.
    static let lowOrderPoints: [Data] = [
        "0000000000000000000000000000000000000000000000000000000000000000",
        "0100000000000000000000000000000000000000000000000000000000000000",
        "e0eb7a7c3b41b8ae1656e3faf19fc46ada098deb9c32b1fd866205165f49b800",
        "5f9c95bca3508c24b1d0b1559c83ef5b04445cc4581c8e86d8224eddd09f1157",
        "ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f",
    ].map { hex in
        Data(stride(from: 0, to: hex.count, by: 2).map { i -> UInt8 in
            let start = hex.index(hex.startIndex, offsetBy: i)
            return UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16)!
        })
    }

    @Test(arguments: lowOrderPoints)
    func noiseAgreementRefusesLowOrderKey(_ point: Data) {
        #expect(throws: (any Error).self) {
            _ = try NoiseDH.agree(NoiseDH.generate(), point)
        }
    }

    @Test(arguments: lowOrderPoints)
    func sealingToLowOrderKeyIsRefused(_ point: Data) {
        #expect(throws: SealedCredentialBox.SealedCredentialError.malformedKey) {
            _ = try SealedCredentialBox.seal(Data("secret".utf8), to: point)
        }
    }

    @Test(arguments: lowOrderPoints)
    func openingBoxWithLowOrderEphemeralIsRefused(_ point: Data) throws {
        // An attacker who picks a low-order ephemeral knows the all-zero shared secret, so it
        // can build a box that the unchecked open path would accept.
        let zeroKey = SharedSecretKDFProbe.key(ephemeral: point)
        let forged = try ChaChaPoly.seal(Data("forged".utf8), using: zeroKey).combined
        let box = SealedCredentialBox(ephemeralPublicKey: point, ciphertext: forged)
        let recipient = Curve25519.KeyAgreement.PrivateKey()
        #expect(throws: SealedCredentialBox.SealedCredentialError.decryptFailed) {
            _ = try box.open(with: recipient)
        }
    }

    @Test func ordinaryAgreementStillWorks() throws {
        let a = NoiseDH.generate()
        let b = NoiseDH.generate()
        let ab = try NoiseDH.agree(a, b.publicKey.rawRepresentation)
        let ba = try NoiseDH.agree(b, a.publicKey.rawRepresentation)
        #expect(ab == ba)
        #expect(ab.count == 32)
    }
}

/// Builds the key the unchecked path would derive from an all-zero secret, which the
/// attacker can compute without the recipient's private key. The salt, and the info
/// minus the recipient key, follow `SealedCredentialBox.deriveKey`. The forged box only has
/// to look plausible: open must refuse the agreement before it reaches the AEAD.
private enum SharedSecretKDFProbe {
    static func key(ephemeral: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(repeating: 0, count: 32)),
            salt: Data(SealedCredentialBox.context.utf8),
            info: ephemeral,
            outputByteCount: 32)
    }
}
