import Foundation
import Testing
import HydrangeaProtocol
import NucleicCore

@testable import NucleicApp

/// Tenancy plan §7.1.4, part T-E: the pairing sheet's decision builder. The sheet's rules live in
/// `PairingDecisionBuilder` and `GuestGrantDraft`, so these tests drive the rows of the plan's
/// preselection and validation rules without a view: what is preselected for which request, which
/// `PairingDecision` each choice yields, and which guest choices are refused.
@Suite("Pairing request sheet decisions")
struct PairingRequestSheetDecisionTests {

    private static let unknownKind = PeerKind(rawValue: "toaster")

    /// `ticking` stands for the user ticking those rights in the editor: a request no longer
    /// starts with a right ticked unless this build acts on it.
    private static func builder(
        _ kind: PeerKind, asking grants: [DeviceGrant] = [], ticking ticked: [DeviceGrant] = []
    ) -> PairingDecisionBuilder {
        var built = PairingDecisionBuilder(kind: kind, requestedGrants: grants)
        built.draft.rights.formUnion(ticked)
        return built
    }

    // MARK: Preselection

    // MARK: Requested rights

    @Test("Unknown requested rights are counted, never listed and never signed")
    func unknownRequestedRightsAreCounted() {
        let one = DeviceGrant(rawValue: "x.evil <b>name</b>")
        let two = DeviceGrant(rawValue: "x.other")
        let built = Self.builder(.headless, asking: [.meshView, one, two, one])
        #expect(built.unknownRequestedCount == 2)
        let text = built.askedForText
        #expect(text == "See sessions and 2 rights this version of Nucleic does not know")
        #expect(text?.contains("evil") == false)
        #expect(text?.contains("x.other") == false)
        var guest = built
        guest.draft.allProjects = true
        guard case .guest(let terms) = guest.decision else {
            Issue.record("expected a guest decision")
            return
        }
        #expect(!terms.grants.contains(one) && !terms.grants.contains(two))
        // Ticking everything the editor offers still cannot carry one in.
        guest.draft.rights = Set(DeviceGrant.known)
        guest.draft.credentialKinds = [CredentialKind.githubToken.rawValue]
        if case .guest(let all) = guest.decision {
            #expect(Set(all.grants) == Set(DeviceGrant.known))
        }
        // Only unknown rights asked for: just the count, singular or plural.
        #expect(Self.builder(.headless, asking: [two]).askedForText
            == "1 right this version of Nucleic does not know")
        #expect(Self.builder(.headless).askedForText == nil)
    }

    // MARK: Decisions

    // MARK: Refusals

    @Test("Caps are refused rather than signed")
    func capsAreRefused() {
        var projects = Self.builder(.headless, asking: [.meshView])
        projects.draft.projectKeys = Set(
            (0...GuestGrant.maximumProjectCount).map { "project.\($0)" })
        #expect(projects.issue == .tooManyProjects)
        #expect(projects.decision == nil)
        // "All projects" needs no list, so the cap does not apply to it.
        projects.draft.allProjects = true
        #expect(projects.issue == nil)

        var kinds = Self.builder(.headless, asking: [.credentialsReceive], ticking: [.credentialsReceive])
        kinds.draft.credentialKinds = Set(
            (0...GuestGrant.maximumKindCount).map { "kind.\($0)" })
        #expect(kinds.issue == .tooManyCredentialKinds)
        #expect(kinds.decision == nil)

        var rights = Self.builder(.headless)
        rights.draft.rights = Set(
            (0...GuestGrant.maximumGrantCount).map { DeviceGrant(rawValue: "x.\($0)") })
        #expect(rights.issue == .tooManyRights)
        #expect(rights.decision == nil)
    }

    // MARK: Member is never the fallback

    @Test("Once Guest is chosen, the decision is never .member, valid or not")
    func guestNeverYieldsMember() {
        let kinds: [PeerKind] = [.mac, .iphone, .cloud, .headless, Self.unknownKind]
        let requests: [[DeviceGrant]] = [
            [], [.meshView], [.credentialsReceive], DeviceGrant.known,
        ]
        for kind in kinds {
            for asked in requests {
                var built = Self.builder(kind, asking: asked)
                built.choice = .guest
                #expect(built.decision != .member)
                // Refused guest terms give nil, not a member.
                if built.draft.issue != nil { #expect(built.decision == nil) }
                built.draft.allProjects = true
                built.draft.credentialKinds = [CredentialKind.githubToken.rawValue]
                #expect(built.decision != .member)
                if case .guest = built.decision {} else { Issue.record("expected a guest decision") }
            }
        }
    }

    // MARK: The draft, as the Edit sheet uses it

    // MARK: Plain wording

    // MARK: The Return key

    // MARK: A stale Edit or Confirm sheet

    @Test("A sheet on the live revision may save")
    func staleCheckCurrent() {
        #expect(GuestGrantStaleCheck.evaluate(
            openedRevision: 3, liveIsGuest: true, liveRevision: 3) == .current)
        // A guest still waiting for its first grant, still waiting.
        #expect(GuestGrantStaleCheck.evaluate(
            openedRevision: nil, liveIsGuest: true, liveRevision: nil) == .current)
        #expect(GuestGrantStaleCheck.current.message == nil)
    }

    // MARK: Fingerprints

    // MARK: Who presents the sheet

}
