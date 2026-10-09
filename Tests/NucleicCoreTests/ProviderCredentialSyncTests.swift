import Foundation
import Testing
import HydrangeaProtocol

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

@testable import NucleicCore

/// Provider logins converging across the user's Macs: the sign-in lineage clock, the landing
/// decision it drives, who may send what to whom, and which Mac rotates the shared refresh token.
/// Everything here is a pure decision or a wire shape, so no test touches a real Keychain or HOME.
@Suite struct ProviderCredentialSyncTests {
    private func isolatedLineage() -> CredentialLineageStore {
        CredentialLineageStore(suiteName: "nucleic.tests.lineage.\(UUID().uuidString)")
    }

    private func stub(_ kind: CredentialKind) -> SealedCredentialRecord {
        SealedCredentialRecord(
            kind: kind, updatedAt: Date(timeIntervalSince1970: 1),
            box: SealedCredentialBox(ephemeralPublicKey: Data(), ciphertext: Data()))
    }

    // MARK: - Lineage clock

    @Test func lineageOrdersSignInsAndTreatsMissingAsUnordered() {
        let early = Date(timeIntervalSince1970: 100)
        let late = Date(timeIntervalSince1970: 200)
        #expect(CredentialLineageStore.order(incoming: nil, local: late) == .unstamped)
        #expect(CredentialLineageStore.order(incoming: early, local: nil) == .newer)
        #expect(CredentialLineageStore.order(incoming: late, local: early) == .newer)
        #expect(CredentialLineageStore.order(incoming: early, local: late) == .older)
        #expect(CredentialLineageStore.order(incoming: late, local: late) == .same)
    }

    @Test func establishingNeverMovesTheClockBackwards() {
        let store = isolatedLineage()
        let held = Date(timeIntervalSince1970: 2_000)
        store.record(held, for: .claudeOAuth)
        // A wall clock behind the held lineage still mints a strictly newer one.
        let minted = store.markEstablished(.claudeOAuth, at: Date(timeIntervalSince1970: 1_000))
        #expect(minted > held)
        #expect(store.revision(of: .claudeOAuth) == minted)
        // Kinds are independent.
        #expect(store.revision(of: .codexAuth) == nil)
    }

    // MARK: - Landing decision

    @Test func newerSignInReplacesWhateverTheTokenClocksSay() {
        #expect(CredentialProvider.landingDecision(
            for: .claudeOAuth, incoming: Date(timeIntervalSince1970: 200),
            local: Date(timeIntervalSince1970: 100),
            holdsMaterial: true, holdsIdenticalMaterial: false, unstampedIsDeliberate: false)
            == .land(supersedes: true, establishes: false))
    }

    @Test func olderSignInNeverLands() {
        #expect(CredentialProvider.landingDecision(
            for: .codexAuth, incoming: Date(timeIntervalSince1970: 100),
            local: Date(timeIntervalSince1970: 200),
            holdsMaterial: true, holdsIdenticalMaterial: false, unstampedIsDeliberate: true)
            == .refuse)
    }

    @Test func sameSignInFallsBackToTheTokenClock() {
        let lineage = Date(timeIntervalSince1970: 100)
        #expect(CredentialProvider.landingDecision(
            for: .grokAuth, incoming: lineage, local: lineage,
            holdsMaterial: true, holdsIdenticalMaterial: false, unstampedIsDeliberate: false)
            == .land(supersedes: false, establishes: false))
    }

    /// Two Macs pushing the same login at each other must stop after one exchange.
    @Test func identicalMaterialNeverReportsALanding() {
        let lineage = Date(timeIntervalSince1970: 100)
        #expect(CredentialProvider.landingDecision(
            for: .claudeOAuth, incoming: lineage, local: lineage,
            holdsMaterial: true, holdsIdenticalMaterial: true, unstampedIsDeliberate: false)
            == .unchanged)
        #expect(CredentialProvider.landingDecision(
            for: .anthropicAPIKey, incoming: nil, local: nil,
            holdsMaterial: true, holdsIdenticalMaterial: true, unstampedIsDeliberate: true)
            == .unchanged)
        // Same bytes under a newer lineage: adopt the lineage, write nothing.
        let newer = Date(timeIntervalSince1970: 200)
        #expect(CredentialProvider.landingDecision(
            for: .claudeOAuth, incoming: newer, local: lineage,
            holdsMaterial: true, holdsIdenticalMaterial: true, unstampedIsDeliberate: false)
            == .adoptLineage(newer))
    }

    /// Runners and phones don't stamp lineage; their rotating logins keep the newest-token rule.
    @Test func unstampedRotatingLoginKeepsTheTokenRule() {
        #expect(CredentialProvider.landingDecision(
            for: .claudeOAuth, incoming: nil, local: Date(timeIntervalSince1970: 100),
            holdsMaterial: true, holdsIdenticalMaterial: false, unstampedIsDeliberate: false)
            == .land(supersedes: false, establishes: false))
    }

    @Test func unstampedKeyFromAPhoneIsADeliberateSet() {
        #expect(CredentialProvider.landingDecision(
            for: .openAIAPIKey, incoming: nil, local: Date(timeIntervalSince1970: 100),
            holdsMaterial: true, holdsIdenticalMaterial: false, unstampedIsDeliberate: true)
            == .land(supersedes: true, establishes: true))
    }

    /// A Mac's unstamped key predates lineage (or comes from an older build): it may fill an empty
    /// slot, but must never overwrite a key this Mac already holds.
    @Test func unstampedKeyFromAMacOnlyFillsAnEmptySlot() {
        #expect(CredentialProvider.landingDecision(
            for: .xaiAPIKey, incoming: nil, local: nil,
            holdsMaterial: true, holdsIdenticalMaterial: false, unstampedIsDeliberate: false)
            == .refuse)
        #expect(CredentialProvider.landingDecision(
            for: .xaiAPIKey, incoming: nil, local: nil,
            holdsMaterial: false, holdsIdenticalMaterial: false, unstampedIsDeliberate: false)
            == .land(supersedes: false, establishes: false))
    }

    @Test func kindsOutsideProviderSyncKeepTheirOwnRule() {
        #expect(CredentialProvider.landingDecision(
            for: .gitCredentialBundle, incoming: nil, local: nil,
            holdsMaterial: true, holdsIdenticalMaterial: true, unstampedIsDeliberate: false)
            == .land(supersedes: false, establishes: false))
    }

    // MARK: - Wire

    @Test func lineageIsOmittedFromTheWireWhenAbsent() throws {
        let plain = try JSONEncoder().encode(stub(.claudeOAuth))
        #expect(!String(decoding: plain, as: UTF8.self).contains("lineage"))

        let stamped = SealedCredentialRecord(
            kind: .claudeOAuth, updatedAt: Date(timeIntervalSince1970: 1),
            box: SealedCredentialBox(ephemeralPublicKey: Data(), ciphertext: Data()),
            lineage: Date(timeIntervalSince1970: 42))
        let decoded = try JSONDecoder().decode(
            SealedCredentialRecord.self, from: JSONEncoder().encode(stamped))
        #expect(decoded == stamped)
        // An older receiver's view: the field is simply absent.
        let legacy = try JSONDecoder().decode(SealedCredentialRecord.self, from: plain)
        #expect(legacy.lineage == nil)
    }

    // MARK: - Who sends and lands what

    @MainActor
    @Test func aMacAsksForAndIsSentTheProviderLogins() {
        for kind in CredentialLineageStore.macSyncedKinds {
            #expect(AppStore.managedCredentialKinds(for: .mac, offeringProjectKeys: false)
                .contains(kind))
            #expect(!AppStore.managedCredentialKinds(for: .cloud, offeringProjectKeys: true)
                .contains(kind))
            #expect(!AppStore.managedCredentialKinds(for: .iphone, offeringProjectKeys: true)
                .contains(kind))
        }
    }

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

    @MainActor
    @Test func theLowestConnectedMacHoldingTheLoginRotatesIt() {
        // Every Mac computes the same holder from its own view.
        let view = (connected: Set(["m-b", "m-c", "phone"]),
                    macs: Set(["m-a", "m-b", "m-c"]),
                    holders: Set(["m-a", "m-b", "m-c", "phone"]))
        #expect(AppStore.electRefresher(
            me: "m-a", connected: view.connected, pairedMacs: view.macs, holders: view.holders)
            == "m-a")
        #expect(AppStore.electRefresher(
            me: "m-c", connected: ["m-a", "m-b"], pairedMacs: view.macs, holders: view.holders)
            == "m-a")
    }

    @MainActor
    @Test func aMacThatIsOfflineOrLacksTheLoginIsNeverElected() {
        let macs: Set = ["m-a", "m-b", "m-c"]
        // m-a is paired but not connected; m-b is connected but never received the login.
        #expect(AppStore.electRefresher(
            me: "m-c", connected: ["m-b"], pairedMacs: macs, holders: ["m-a", "m-c"]) == "m-c")
        // Phones and runners never rotate it, whatever their IDs.
        #expect(AppStore.electRefresher(
            me: "m-c", connected: ["0-phone"], pairedMacs: macs, holders: ["0-phone"]) == "m-c")
    }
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
