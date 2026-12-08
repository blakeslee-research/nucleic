import Foundation
import Testing

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

import HydrangeaPluginKit
import HydrangeaProtocol

@testable import HydrangeaPluginCodex

struct CodexOAuthTests {
    // MARK: - PKCE / URL

    @Test func challengeIsBase64URLSHA256OfVerifier() {
        let pkce = CodexOAuth.PKCE(verifier: "codex-verifier-abcdef", state: "st")
        let expected = CodexOAuth.base64URL(Data(SHA256.hash(data: Data(pkce.verifier.utf8))))
        #expect(pkce.challenge == expected)
        #expect(!pkce.challenge.contains("="))
    }

    // MARK: - Helpers

    // MARK: - auth.json shaping

    // MARK: - Exchange / refresh over an injected transport

}
