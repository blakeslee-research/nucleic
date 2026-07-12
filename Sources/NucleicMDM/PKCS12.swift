import Crypto
import Foundation
import SwiftASN1
import X509
import _CryptoExtras

/// Builds a PKCS#12 (RFC 7292) bundle — the device identity baked into the enrollment profile's
/// `com.apple.security.pkcs12` payload (docs/MACOS_VM_MDM.md §4). swift-certificates ships no PKCS#12
/// serializer, so this is hand-rolled DER:
///
///   • **cert bag** — the device leaf, plaintext (a `certBag` inside a `data` SafeContents);
///   • **shrouded key bag** — the RSA private key as an `EncryptedPrivateKeyInfo` using **PBES2**
///     (PBKDF2-HMAC-SHA256 → AES-256-CBC), the modern scheme macOS 27 imports without the legacy
///     3DES/PKCS#12-KDF path;
///   • **MAC** — a `MacData` over the AuthenticatedSafe, HMAC-SHA-256 keyed by the **PKCS#12 v1 KDF**
///     (RFC 7292 App. B, the one place the old KDF is unavoidable).
///
/// The output is byte-verifiable on-host: `openssl pkcs12 -info -in x.p12 -passin pass:…` and
/// `security import x.p12 -P …` both accept it (the P0 spike does exactly this).
public enum PKCS12 {
    // OIDs (RFC 7292 / RFC 8018 / NIST).
    private enum OID {
        static let data = "1.2.840.113549.1.7.1"
        static let pkcs8ShroudedKeyBag = "1.2.840.113549.1.12.10.1.2"
        static let certBag = "1.2.840.113549.1.12.10.1.3"
        static let x509Certificate = "1.2.840.113549.1.9.22.1"
        static let localKeyID = "1.2.840.113549.1.9.21"
        static let friendlyName = "1.2.840.113549.1.9.20"
        static let pbes2 = "1.2.840.113549.1.5.13"
        static let pbkdf2 = "1.2.840.113549.1.5.12"
        static let hmacWithSHA256 = "1.2.840.113549.2.9"
        static let aes256CBC = "2.16.840.1.101.3.4.1.42"
        static let sha256 = "2.16.840.1.101.3.4.2.1"
    }

    public enum PKCS12Error: Error, CustomStringConvertible {
        case crypto(String)
        public var description: String { if case .crypto(let s) = self { return "PKCS#12 build failed: \(s)" }; return "" }
    }

    /// Export `certificate` + `privateKey` as a password-protected PKCS#12 blob.
    ///
    /// - Parameters:
    ///   - certificate: the device leaf cert.
    ///   - privateKey: its RSA private key (PKCS#8 DER is shrouded).
    ///   - password: the import password (also placed in the profile's `Password` key).
    ///   - iterations: KDF/MAC iteration count.
    ///   - randomBytes: injectable RNG for salts/IV (tests pass a deterministic source).
    public static func export(
        certificate: Certificate,
        privateKey: _RSA.Signing.PrivateKey,
        password: String,
        iterations: Int = 2048,
        randomBytes: (Int) -> [UInt8] = PKCS12.secureRandom
    ) throws -> Data {
        // --- cert bag (plaintext) ---
        var certSer = DER.Serializer()
        try certificate.serialize(into: &certSer)
        let certDER = certSer.serializedBytes
        let localKeyID = Array(SHA256.hash(data: certDER).prefix(20))  // link key↔cert

        let certBagValue = DERBuilder.sequence([
            DERBuilder.oid(OID.x509Certificate),
            DERBuilder.explicit(0, DERBuilder.octetString(certDER)),
        ])
        let certBag = safeBag(
            bagID: OID.certBag, bagValue: certBagValue, localKeyID: localKeyID,
            friendlyName: "Nucleic Device Identity")
        let certSafeContents = DERBuilder.sequence([certBag])
        let certContentInfo = dataContentInfo(certSafeContents)

        // --- shrouded key bag (PBES2) ---
        // The shrouded bag wraps a PKCS#8 PrivateKeyInfo (swift-crypto's plain `derRepresentation`
        // and PEM are PKCS#1, so use the explicit PKCS#8 accessor).
        let pkcs8 = Array(privateKey.pkcs8DERRepresentation)
        let epki = try encryptPKCS8(
            pkcs8, password: password, iterations: iterations, randomBytes: randomBytes)
        let keyBag = safeBag(
            bagID: OID.pkcs8ShroudedKeyBag, bagValue: epki, localKeyID: localKeyID,
            friendlyName: "Nucleic Device Identity")
        let keySafeContents = DERBuilder.sequence([keyBag])
        let keyContentInfo = dataContentInfo(keySafeContents)

        // --- AuthenticatedSafe = SEQUENCE OF ContentInfo ---
        let authSafe = DERBuilder.sequence([certContentInfo, keyContentInfo])

        // --- MacData over the AuthenticatedSafe bytes ---
        let macSalt = randomBytes(8)
        let macKey = pkcs12KDFSHA256(
            password: password, salt: macSalt, id: 3, iterations: iterations, keyLength: 32)
        let mac = Array(
            HMAC<SHA256>.authenticationCode(
                for: authSafe, using: SymmetricKey(data: macKey)))
        let digestInfo = DERBuilder.sequence([
            DERBuilder.sequence([DERBuilder.oid(OID.sha256), DERBuilder.null()]),
            DERBuilder.octetString(mac),
        ])
        let macData = DERBuilder.sequence([
            digestInfo, DERBuilder.octetString(macSalt), DERBuilder.integer(iterations),
        ])

        // --- PFX ::= SEQUENCE { version(3), authSafe ContentInfo(data), macData } ---
        let authSafeContentInfo = dataContentInfo(authSafe)
        let pfx = DERBuilder.sequence([
            DERBuilder.integer(3), authSafeContentInfo, macData,
        ])
        return Data(pfx)
    }

    // MARK: - Building blocks

    /// A `ContentInfo` of type `data` wrapping the given DER as an OCTET STRING in `[0] EXPLICIT`.
    private static func dataContentInfo(_ innerDER: [UInt8]) -> [UInt8] {
        DERBuilder.sequence([
            DERBuilder.oid(OID.data),
            DERBuilder.explicit(0, DERBuilder.octetString(innerDER)),
        ])
    }

    /// A `SafeBag ::= SEQUENCE { bagId, [0] EXPLICIT bagValue, SET OF attributes }`.
    private static func safeBag(
        bagID: String, bagValue: [UInt8], localKeyID: [UInt8], friendlyName: String
    ) -> [UInt8] {
        // friendlyName is a BMPString (UTF-16BE); localKeyID an OCTET STRING. Both as PKCS12Attribute
        // { attrId OID, attrValues SET OF }.
        let nameAttr = DERBuilder.sequence([
            DERBuilder.oid(OID.friendlyName),
            DERBuilder.set([bmpString(friendlyName)]),
        ])
        let idAttr = DERBuilder.sequence([
            DERBuilder.oid(OID.localKeyID),
            DERBuilder.set([DERBuilder.octetString(localKeyID)]),
        ])
        return DERBuilder.sequence([
            DERBuilder.oid(bagID),
            DERBuilder.explicit(0, bagValue),
            DERBuilder.set([nameAttr, idAttr]),
        ])
    }

    /// Encrypt PKCS#8 bytes into an `EncryptedPrivateKeyInfo` using PBES2 (PBKDF2-HMAC-SHA256 +
    /// AES-256-CBC).
    private static func encryptPKCS8(
        _ pkcs8: [UInt8], password: String, iterations: Int, randomBytes: (Int) -> [UInt8]
    ) throws -> [UInt8] {
        let salt = randomBytes(16)
        let iv = randomBytes(16)
        let derived: SymmetricKey
        do {
            // PKCS#12 conventionally uses a modest iteration count (openssl's default is 2048); the
            // unchecked entry point lets us pick it (the checked one floors at 210k).
            derived = try KDF.Insecure.PBKDF2.deriveKey(
                from: Array(password.utf8), salt: salt, using: .sha256,
                outputByteCount: 32, unsafeUncheckedRounds: iterations)
        } catch { throw PKCS12Error.crypto("PBKDF2: \(error)") }
        let ciphertext: Data
        do {
            ciphertext = try AES._CBC.encrypt(
                pkcs8, using: derived, iv: try AES._CBC.IV(ivBytes: iv))
        } catch { throw PKCS12Error.crypto("AES-CBC: \(error)") }

        // PBKDF2-params ::= SEQUENCE { salt OCTET STRING, iterationCount INTEGER, prf }
        let prf = DERBuilder.sequence([DERBuilder.oid(OID.hmacWithSHA256), DERBuilder.null()])
        let pbkdf2Params = DERBuilder.sequence([
            DERBuilder.octetString(salt), DERBuilder.integer(iterations), prf,
        ])
        let keyDerivationFunc = DERBuilder.sequence([DERBuilder.oid(OID.pbkdf2), pbkdf2Params])
        // encryptionScheme AES-256-CBC { OID, IV OCTET STRING }
        let encScheme = DERBuilder.sequence([DERBuilder.oid(OID.aes256CBC), DERBuilder.octetString(iv)])
        let pbes2Params = DERBuilder.sequence([keyDerivationFunc, encScheme])
        let algID = DERBuilder.sequence([DERBuilder.oid(OID.pbes2), pbes2Params])
        // EncryptedPrivateKeyInfo ::= SEQUENCE { algID, encryptedData OCTET STRING }
        return DERBuilder.sequence([algID, DERBuilder.octetString(Array(ciphertext))])
    }

    /// A BMPString (UTF-16BE) TLV — PKCS#12 friendly names use tag 0x1E.
    private static func bmpString(_ s: String) -> [UInt8] {
        var bytes: [UInt8] = []
        for u in s.unicodeScalars {
            let v = UInt16(exactly: u.value) ?? UInt16(0xFFFD)
            bytes.append(UInt8(v >> 8))
            bytes.append(UInt8(v & 0xFF))
        }
        return DERBuilder.primitive(ASN1Identifier(tagWithNumber: 30, tagClass: .universal)) {
            $0.append(contentsOf: bytes)
        }
    }

    // MARK: - PKCS#12 v1 KDF (RFC 7292 Appendix B.2) for the MAC key

    /// Derive `keyLength` bytes per the PKCS#12 KDF with SHA-256 (u=32, v=64). `id` = 3 for MAC key.
    /// The password is the BMPString encoding **including** the trailing 0x0000 terminator.
    static func pkcs12KDFSHA256(
        password: String, salt: [UInt8], id: UInt8, iterations: Int, keyLength: Int
    ) -> [UInt8] {
        let u = 32, v = 64
        // BMP password with a two-byte null terminator.
        var pwd: [UInt8] = []
        for scalar in password.unicodeScalars {
            let value = UInt16(exactly: scalar.value) ?? UInt16(0xFFFD)
            pwd.append(UInt8(value >> 8)); pwd.append(UInt8(value & 0xFF))
        }
        pwd.append(0); pwd.append(0)

        let D = [UInt8](repeating: id, count: v)
        let S = fill(salt, toMultipleOf: v)
        let P = fill(pwd, toMultipleOf: v)
        var I = S + P

        var result: [UInt8] = []
        let blocks = (keyLength + u - 1) / u
        for _ in 0..<blocks {
            var A = Array(SHA256.hash(data: D + I))
            for _ in 1..<max(iterations, 1) { A = Array(SHA256.hash(data: A)) }
            result.append(contentsOf: A)

            // B = A expanded to v bytes.
            let B = fill(A, toMultipleOf: v).prefix(v)
            // I_j = (I_j + B + 1) mod 2^(8v), for each v-byte block of I.
            var newI: [UInt8] = []
            newI.reserveCapacity(I.count)
            var j = 0
            while j < I.count {
                let block = Array(I[j..<j + v])
                newI.append(contentsOf: addMod(block, Array(B)))
                j += v
            }
            I = newI
        }
        return Array(result.prefix(keyLength))
    }

    /// Repeat `bytes` (a non-empty buffer) to the smallest positive multiple of `n`.
    private static func fill(_ bytes: [UInt8], toMultipleOf n: Int) -> [UInt8] {
        guard !bytes.isEmpty else { return [UInt8](repeating: 0, count: n) }
        let count = ((bytes.count + n - 1) / n) * n
        var out = [UInt8](); out.reserveCapacity(count)
        while out.count < count { out.append(bytes[out.count % bytes.count]) }
        return out
    }

    /// (a + b + 1) mod 2^(8*len), big-endian, both `len` bytes.
    private static func addMod(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: a.count)
        var carry = 1
        var i = a.count - 1
        while i >= 0 {
            let sum = Int(a[i]) + Int(b[i]) + carry
            out[i] = UInt8(sum & 0xFF)
            carry = sum >> 8
            i -= 1
        }
        return out
    }

    /// Cryptographically secure random bytes (default RNG).
    public static func secureRandom(_ count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        return bytes
    }
}
