import Foundation
import Testing
import HydrangeaProtocol

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

@testable import NucleicCore

/// Tenancy wave T3 (plan §7.1.2 table F, part T-D): nothing is sealed to a guest, whatever kind it
/// declares. The type that carries the recipient (`ProjectKeyRecipient`) and the entry point that
/// answers a wire `credentialNeeded` (`sealedEnvelope(answering:requestedBy:)`) are both exercised
/// here, since a regression in either alone would seal a guest the Mac's logins or a project key.
@Suite struct CredentialProviderGuestTests {
    private static let at = Date(timeIntervalSince1970: 1_700_000_000)

    private func providerHoldingAProjectKeyBundle() -> CredentialProvider {
        let bundle = HydrangeaProjectKeyBundle(
            producerDeviceID: "mac-a", producerRevision: 1, revisedAt: Self.at,
            projects: [HydrangeaProjectKeyBundle.Project(
                projectUUID: UUID(),
                generations: [HydrangeaProjectKeyBundle.Generation(
                    generation: 1, keyBytes: Data(repeating: 0xA1, count: 32))],
                activeGeneration: 1, revisedAt: Self.at)])
        return CredentialProvider(deviceID: "mac-a", tombstones: [], projectKeyBundle: bundle)
    }

    @Test func aGuestCloudRecipientAuthorizesNoProjectKey() {
        let key = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let member = CredentialProvider.ProjectKeyRecipient(
            deviceID: "runner", kind: .cloud, learnedSealingPublicKey: key)
        let guest = CredentialProvider.ProjectKeyRecipient(
            deviceID: "runner", kind: .cloud, learnedSealingPublicKey: key, isGuest: true)

        // The three-argument form keeps meaning "a member", so existing call sites are unchanged.
        #expect(!member.isGuest)
        #expect(member.mayReceiveProjectKeys)
        #expect(member.authorizesProjectKeys(sealingTo: key))

        #expect(guest.isGuest)
        #expect(!guest.mayReceiveProjectKeys)
        #expect(!guest.authorizesProjectKeys(sealingTo: key))
    }

    @Test func aGuestRecipientIsAnsweredNothingForProjectKeys() throws {
        let provider = providerHoldingAProjectKeyBundle()
        let runner = Curve25519.KeyAgreement.PrivateKey()
        let key = runner.publicKey.rawRepresentation
        let need = WireCredentialNeed(kinds: [.hydrangeaProjectKeyBundle], sealingPublicKey: key)

        // The member runner with the learned key gets the bundle: the contrast that makes the nil
        // below mean "the guest flag", not "the provider holds nothing".
        let member = CredentialProvider.ProjectKeyRecipient(
            deviceID: "runner", kind: .cloud, learnedSealingPublicKey: key)
        let answered = try #require(
            provider.sealedEnvelope(answering: need, requestedBy: member))
        #expect(answered.records.map(\.kind) == [.hydrangeaProjectKeyBundle])

        let guestRunner = CredentialProvider.ProjectKeyRecipient(
            deviceID: "runner", kind: .cloud, learnedSealingPublicKey: key, isGuest: true)
        #expect(provider.sealedEnvelope(answering: need, requestedBy: guestRunner) == nil)

        // A guest that declares `mac` is no better off.
        let guestMac = CredentialProvider.ProjectKeyRecipient(
            deviceID: "mac", kind: .mac, learnedSealingPublicKey: key, isGuest: true)
        #expect(provider.sealedEnvelope(answering: need, requestedBy: guestMac) == nil)
    }
}

// Joins the serialized credential-mesh suite: it mutates `XAI_API_KEY`, as that suite's own
// environment-backed tests do.
extension CredentialMeshTests {
    /// The kinds that are not recipient-restricted (a provider login, an API key) are answered
    /// "exactly as before" to any attributed requester, so the guest test has to come before them:
    /// a guest that declares `mac` or `cloud` is sealed none of them either.
    @Test func aGuestRecipientIsSealedNoProviderLoginOrKey() throws {
        guard XAIControlAPIKeyStore.load() == nil else { return }  // a real key: not env-only
        setenv("XAI_API_KEY", "xai-guest-test", 1)
        defer { unsetenv("XAI_API_KEY") }
        let lineage = CredentialLineageStore(
            suiteName: "nucleic.tests.lineage.\(UUID().uuidString)")
        _ = lineage.markEstablished(.xaiAPIKey)
        let provider = CredentialProvider(deviceID: "mac-a", tombstones: [], lineage: lineage)
        let runner = Curve25519.KeyAgreement.PrivateKey()
        let key = runner.publicKey.rawRepresentation
        let need = WireCredentialNeed(kinds: [.xaiAPIKey], sealingPublicKey: key)

        // The member runner is answered: runners still receive an environment-held key.
        let member = CredentialProvider.ProjectKeyRecipient(
            deviceID: "runner", kind: .cloud, learnedSealingPublicKey: key)
        #expect(provider.sealedEnvelope(answering: need, requestedBy: member) != nil)

        for kind in [PeerKind.cloud, .mac, .headless, .iphone] {
            let guest = CredentialProvider.ProjectKeyRecipient(
                deviceID: "guest", kind: kind, learnedSealingPublicKey: key, isGuest: true)
            #expect(
                provider.sealedEnvelope(answering: need, requestedBy: guest) == nil,
                "a guest declaring \(kind.rawValue) must be sealed nothing")
        }
    }
}
