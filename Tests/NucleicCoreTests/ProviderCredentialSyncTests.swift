import Foundation
import Testing
import HydrangeaProtocol

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

@testable import NucleicCore

@Suite struct ProviderCredentialSyncTests {
    private func stub(_ kind: CredentialKind) -> SealedCredentialRecord {
        SealedCredentialRecord(
            kind: kind, updatedAt: Date(timeIntervalSince1970: 1),
            box: SealedCredentialBox(ephemeralPublicKey: Data(), ciphertext: Data()))
    }

    // MARK: - Lineage clock

    // MARK: - Landing decision

    @Test func olderSignInNeverLands() {
        #expect(CredentialProvider.landingDecision(
            for: .codexAuth, incoming: Date(timeIntervalSince1970: 100),
            local: Date(timeIntervalSince1970: 200),
            holdsMaterial: true, holdsIdenticalMaterial: false, unstampedIsDeliberate: true)
            == .refuse)
    }

    // MARK: - Wire

    // MARK: - Who sends and lands what

    @MainActor
    @Test func cockpitLandsMacLoginsButOnlyAPhonesKeys() {
        let envelope = SealedCredentialEnvelope(records: [
            stub(.claudeOAuth), stub(.anthropicAPIKey), stub(.gitCredentialBundle),
        ])
        func kinds(_ sender: PeerKind?) -> [CredentialKind] {
            AppStore.cockpitAdmissibleProvision(envelope, senderKind: sender).records.map(\.kind)
        }
        #expect(kinds(.mac) == [.claudeOAuth, .anthropicAPIKey, .gitCredentialBundle])
        // A phone's rotating login is a mirror of some Mac's; its key is a deliberate set.
        #expect(kinds(.iphone) == [.anthropicAPIKey, .gitCredentialBundle])
        // A runner or an unknown device lands no provider login at all.
        #expect(kinds(.cloud) == [.gitCredentialBundle])
        #expect(kinds(nil) == [.gitCredentialBundle])
    }

    // MARK: - Refresher election

}

// Joins the serialized credential-mesh suite: it mutates `XAI_API_KEY`, as that suite's own
// environment-backed tests do.
extension CredentialMeshTests {
    /// A key held only in the process environment has no store a mesh-wide deletion could clear,
    /// so it is never sealed to a peer Mac; a runner still receives it. Mac-bound records carry
    /// this Mac's sign-in lineage.
    @Test func environmentOnlyKeysStayOffOtherMacsAndLineageRidesTheSeal() throws {
        guard XAIControlAPIKeyStore.load() == nil else { return }  // a real key: not env-only
        setenv("XAI_API_KEY", "xai-env-only", 1)
        defer { unsetenv("XAI_API_KEY") }
        let lineage = CredentialLineageStore(
            suiteName: "nucleic.tests.lineage.\(UUID().uuidString)")
        let established = lineage.markEstablished(.xaiAPIKey)
        let provider = CredentialProvider(deviceID: "mac-a", tombstones: [], lineage: lineage)
        let recipient = Curve25519.KeyAgreement.PrivateKey()
        let need = WireCredentialNeed(
            kinds: [.xaiAPIKey], sealingPublicKey: recipient.publicKey.rawRepresentation)

        #expect(provider.sealedEnvelope(for: need, forMacPeer: true) == nil)
        let toRunner = try #require(provider.sealedEnvelope(for: need, forMacPeer: false))
        let record = try #require(toRunner.records.first)
        #expect(record.lineage == established)
        #expect(String(decoding: try record.box.open(
            with: recipient, additionalData: record.additionalData), as: UTF8.self)
            == "xai-env-only")
    }
}
