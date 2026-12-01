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
    private static let projectA = "project.aaaaaaaa"
    private static let projectB = "project.remote:github.com/example/b"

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

    @Test("Member is preselected for mac and for iphone that ask for nothing")
    func memberPreselected() {
        #expect(Self.builder(.mac).choice == .member)
        #expect(Self.builder(.iphone).choice == .member)
        #expect(Self.builder(.mac).preselectsMember)
        #expect(Self.builder(.iphone).preselectsMember)
    }

    @Test("Guest is preselected for every other kind, requesting nothing")
    func guestPreselectedForOtherKinds() {
        #expect(Self.builder(.headless).choice == .guest)
        #expect(Self.builder(.cloud).choice == .guest)
        #expect(Self.builder(Self.unknownKind).choice == .guest)
        #expect(Self.builder(PeerKind(rawValue: "")).choice == .guest)
        #expect(!Self.builder(.headless).preselectsMember)
    }

    @Test("Guest is preselected for mac and iphone once they request any right")
    func guestPreselectedWhenRightsRequested() {
        #expect(Self.builder(.mac, asking: [.meshView]).choice == .guest)
        #expect(Self.builder(.iphone, asking: [.meshDispatch]).choice == .guest)
        // An unknown right is still a request for rights.
        #expect(Self.builder(.mac, asking: [DeviceGrant(rawValue: "x.future")]).choice == .guest)
        #expect(Self.builder(.headless, asking: [.meshView]).choice == .guest)
    }

    @Test("The preselection is the same function for a request as for its parts")
    func preselectionFromRequest() {
        let phone = MacPairRequest(
            requestID: UUID(), deviceID: "d1", label: "Phone", staticPublicKey: nil,
            kind: .iphone)
        #expect(PairingDecisionBuilder(request: phone).choice == .member)
        // A Mac asking for no rights preselects Member. Built with `kind: .mac` explicitly: the
        // initializer's default kind now preselects Guest (T3 fix-ups, `MacPairRequest`'s default).
        let legacy = MacPairRequest(
            requestID: UUID(), deviceID: "d2", label: "Mac", staticPublicKey: nil, kind: .mac)
        #expect(PairingDecisionBuilder(request: legacy).choice == .member)
        let agent = MacPairRequest(
            requestID: UUID(), deviceID: "d3", label: "Agent", staticPublicKey: nil,
            kind: .headless, requestedGrants: [.meshView])
        let built = PairingDecisionBuilder(request: agent)
        #expect(built.choice == .guest)
        #expect(built.requestedGrants == [.meshView])
    }

    // MARK: Requested rights

    @Test("Only a requested right this build acts on starts checked")
    func requestedRightsStartChecked() {
        let future = DeviceGrant(rawValue: "x.future")
        let built = Self.builder(
            .headless, asking: [.meshView, .meshDispatch, .meshRunner, .credentialsReceive, future])
        #expect(built.draft.rights == [.meshView])
        // The others are known and were asked for, so the sheet tags them and says they are
        // unticked; the unknown one is only counted.
        #expect(built.requestedButNotActedOn == [.meshDispatch, .meshRunner, .credentialsReceive])
        #expect(built.unknownRequestedGrants == [future])
        #expect(built.unknownRequestedCount == 1)
    }

    @Test("A request for rights this build does not act on starts with nothing checked")
    func notInUseRightsStartUnchecked() {
        for right in DeviceGrant.known where !GuestRightText.isInUse(right) {
            let built = Self.builder(.headless, asking: [right])
            #expect(built.draft.rights.isEmpty)
            // Nothing ticked is answerable as a guest with no rights, not refused and not a member.
            #expect(built.decision == .guest(GuestGrantTerms(grants: [])))
        }
        // The user can still tick one knowingly, and it is then signed.
        var ticked = Self.builder(.headless, asking: [.meshDispatch])
        ticked.draft.rights.insert(.meshDispatch)
        ticked.draft.allProjects = true
        #expect(ticked.decision == .guest(
            GuestGrantTerms(grants: [.meshDispatch], projects: [GuestGrant.allProjects])))
    }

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

    @Test("Asked-for text names known rights once, in this build's order")
    func askedForTextNamesKnownRights() {
        let built = Self.builder(.headless, asking: [.meshDispatch, .meshView, .meshView])
        #expect(built.askedForText == "See sessions, Start and steer work")
    }

    @Test("A request for nothing starts with nothing checked and nothing chosen")
    func noRequestStartsEmpty() {
        let built = Self.builder(.headless)
        #expect(built.draft.rights.isEmpty)
        #expect(!built.draft.allProjects)
        #expect(built.draft.projectKeys.isEmpty)
        #expect(built.draft.credentialKinds.isEmpty)
    }

    // MARK: Decisions

    @Test("Member answers .member")
    func memberDecision() {
        #expect(Self.builder(.mac).decision == .member)
        // Member is always answerable, even for a request that asked for rights.
        var asked = Self.builder(.headless, asking: [.meshView])
        asked.choice = .member
        #expect(asked.decision == .member)
        #expect(asked.issue == nil)
    }

    @Test("Guest answers .guest with exactly the chosen terms")
    func guestDecision() {
        var built = Self.builder(.headless, asking: [.meshView])
        built.draft.projectKeys = [Self.projectA]
        #expect(built.decision == .guest(
            GuestGrantTerms(grants: [.meshView], projects: [Self.projectA])))
    }

    @Test("A guest with no rights at all is answerable and carries empty terms")
    func grantlessGuestDecision() {
        let built = Self.builder(.headless)
        #expect(built.choice == .guest)
        #expect(built.decision == .guest(GuestGrantTerms(grants: [])))
    }

    @Test("Unticking a requested right removes it from the answer")
    func uncheckedRightIsDropped() {
        var built = Self.builder(.headless, asking: [.meshView, .meshDispatch])
        built.draft.projectKeys = [Self.projectA]
        built.draft.rights.remove(.meshDispatch)
        #expect(built.decision == .guest(
            GuestGrantTerms(grants: [.meshView], projects: [Self.projectA])))
    }

    @Test("All projects stands alone in the terms, even with projects also ticked")
    func allProjectsStandsAlone() {
        var built = Self.builder(.headless, asking: [.meshView])
        built.draft.projectKeys = [Self.projectA, Self.projectB]
        built.draft.allProjects = true
        #expect(built.decision == .guest(
            GuestGrantTerms(grants: [.meshView], projects: [GuestGrant.allProjects])))
    }

    @Test("Credential kinds ride only with Receive credentials")
    func credentialKindsOnlyWithTheRight() {
        var built = Self.builder(.headless, asking: [.credentialsReceive], ticking: [.credentialsReceive])
        built.draft.credentialKinds = [CredentialKind.githubToken.rawValue]
        #expect(built.decision == .guest(
            GuestGrantTerms(
                grants: [.credentialsReceive], kinds: [CredentialKind.githubToken.rawValue])))
        // Untick the right: the kind selection is dropped, not signed.
        built.draft.rights.remove(.credentialsReceive)
        #expect(built.decision == .guest(GuestGrantTerms(grants: [])))
    }

    @Test("Projects ride only with a project-scoped right")
    func projectsOnlyWithAScopedRight() {
        var built = Self.builder(.headless, asking: [.credentialsReceive], ticking: [.credentialsReceive])
        built.draft.credentialKinds = [CredentialKind.githubToken.rawValue]
        built.draft.projectKeys = [Self.projectA]
        built.draft.allProjects = true
        let decision = built.decision
        #expect(decision == .guest(
            GuestGrantTerms(
                grants: [.credentialsReceive], projects: [],
                kinds: [CredentialKind.githubToken.rawValue])))
    }

    // MARK: Refusals

    @Test("A project-scoped right with no project chosen is refused")
    func scopedRightNeedsAProject() {
        for right in GuestGrantDraft.projectScopedRights {
            let built = Self.builder(.headless, asking: [right], ticking: [right])
            #expect(built.issue == .chooseProjects)
            #expect(built.decision == nil)
        }
    }

    @Test("Receive credentials with no kind chosen is refused")
    func credentialsNeedAKind() {
        let built = Self.builder(.headless, asking: [.credentialsReceive], ticking: [.credentialsReceive])
        #expect(built.issue == .chooseCredentialKinds)
        #expect(built.decision == nil)
    }

    @Test("Choosing All projects, or a project, satisfies a scoped right")
    func projectChoiceClearsTheRefusal() {
        var all = Self.builder(.headless, asking: [.meshView])
        all.draft.allProjects = true
        #expect(all.issue == nil)
        #expect(all.decision != nil)

        var one = Self.builder(.headless, asking: [.meshView])
        one.draft.projectKeys = [Self.projectA]
        #expect(one.issue == nil)
        #expect(one.decision != nil)
    }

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

    @Test("Switching Member to Guest and back keeps the ticked rights")
    func switchingKeepsTheDraft() {
        var built = Self.builder(.mac)
        #expect(built.choice == .member)
        built.choice = .guest
        built.draft.rights = [.meshView]
        built.draft.allProjects = true
        let asGuest = built.decision
        built.choice = .member
        #expect(built.decision == .member)
        built.choice = .guest
        #expect(built.decision == asGuest)
    }

    @Test("A Member answer is not blocked by guest refusals")
    func memberIgnoresGuestRefusals() {
        var built = Self.builder(.headless, asking: [.meshView, .credentialsReceive])
        #expect(built.issue != nil)
        built.choice = .member
        #expect(built.issue == nil)
        #expect(built.decision == .member)
    }

    // MARK: The draft, as the Edit sheet uses it

    @Test("A draft built from terms signs the same terms back")
    func draftRoundTrip() {
        let terms = GuestGrantTerms(
            grants: [.meshView, .credentialsReceive],
            projects: [Self.projectB, Self.projectA],
            kinds: [CredentialKind.githubToken.rawValue])
        #expect(GuestGrantDraft(terms: terms).terms == terms)

        let all = GuestGrantTerms(grants: [.meshView], projects: [GuestGrant.allProjects])
        let draft = GuestGrantDraft(terms: all)
        #expect(draft.allProjects)
        #expect(draft.projectKeys.isEmpty)
        #expect(draft.terms == all)
    }

    @Test("A right this build does not know survives an edit round trip")
    func unknownRightSurvivesEditing() {
        let future = DeviceGrant(rawValue: "x.future")
        let terms = GuestGrantTerms(grants: [future, .meshView], projects: [Self.projectA])
        #expect(GuestGrantDraft(terms: terms).terms == terms)
    }

    // MARK: Plain wording

    @Test("Only viewing is marked as in use on this build")
    func onlyViewingIsInUse() {
        #expect(GuestRightText.isInUse(.meshView))
        for right in DeviceGrant.known where right != .meshView {
            #expect(!GuestRightText.isInUse(right))
        }
        #expect(!GuestRightText.isInUse(DeviceGrant(rawValue: "x.future")))
        #expect(GuestRightText.notInUse == "Not yet in use on this build")
    }

    @Test("Unknown rights and the viewing right are described in plain words")
    func rightDescriptions() {
        let future = DeviceGrant(rawValue: "x.future")
        #expect(GuestRightText.summary(future) == "This version of Nucleic does not know this right.")
        let viewing = GuestRightText.summary(.meshView)
        #expect(viewing.contains("names of your Macs"))
        #expect(viewing.contains("projects each one is running"))
    }

    // MARK: The Return key

    @Test("Member is never the default action, whatever was preselected")
    func memberIsNeverTheDefaultAction() {
        let kinds: [PeerKind] = [.mac, .iphone, .cloud, .headless, Self.unknownKind]
        for kind in kinds {
            var built = Self.builder(kind)
            built.choice = .member
            #expect(!built.addIsDefaultAction)
        }
        // The preselection itself is not a default key.
        #expect(Self.builder(.mac).choice == .member)
        #expect(!Self.builder(.mac).addIsDefaultAction)
        #expect(!Self.builder(.iphone).addIsDefaultAction)
    }

    @Test("A guest with signable rights makes the add button the default; a refused one does not")
    func guestDefaultActionNeedsAValidDraft() {
        var built = Self.builder(.headless, asking: [.meshView])
        #expect(built.choice == .guest)
        // meshView ticked, no project yet: refused, so nothing is armed.
        #expect(built.decision == nil)
        #expect(!built.addIsDefaultAction)
        built.draft.allProjects = true
        #expect(built.addIsDefaultAction)
        // Switching to Member takes the default key away again.
        built.choice = .member
        #expect(!built.addIsDefaultAction)
    }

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

    @Test("A grant that moved on since the sheet opened refuses the save")
    func staleCheckChanged() {
        // Another Mac signed revision 4 (it may have removed a right): saving from revision 3
        // would put the right back.
        #expect(GuestGrantStaleCheck.evaluate(
            openedRevision: 3, liveIsGuest: true, liveRevision: 4) == .changed)
        // Another Mac confirmed a guest this sheet saw waiting.
        #expect(GuestGrantStaleCheck.evaluate(
            openedRevision: nil, liveIsGuest: true, liveRevision: 1) == .changed)
        // A lower live revision is just as different: the sheet is not on what the store holds.
        #expect(GuestGrantStaleCheck.evaluate(
            openedRevision: 5, liveIsGuest: true, liveRevision: 2) == .changed)
        #expect(GuestGrantStaleCheck.changed.message?.contains("changed on another Mac") == true)
    }

    @Test("A device that is no longer a guest refuses the save")
    func staleCheckGone() {
        #expect(GuestGrantStaleCheck.evaluate(
            openedRevision: 3, liveIsGuest: nil, liveRevision: nil) == .gone)
        #expect(GuestGrantStaleCheck.evaluate(
            openedRevision: 3, liveIsGuest: false, liveRevision: 3) == .gone)
        #expect(GuestGrantStaleCheck.gone.message != nil)
    }

    // MARK: Fingerprints

    @Test("The device's own fingerprint is grouped the way the accepting sheet groups it")
    func fingerprintFormat() {
        let key = Data(repeating: 7, count: 32)
        let raw = DeviceIdentity.fingerprint(ofStaticKey: key)
        let request = MacPairRequest(
            requestID: UUID(), deviceID: "d", label: "L", staticPublicKey: key)
        #expect(PairingFingerprintText.grouped(raw) == request.fingerprint)
        // From the full host ID (SHA-256 hex of the same key).
        let hostID = DeviceIdentity.hostID(ofStaticKey: key)
        #expect(PairingFingerprintText.ownFingerprint(hostID: hostID) == request.fingerprint)
        #expect(PairingFingerprintText.ownFingerprint(hostID: nil) == nil)
        #expect(PairingFingerprintText.ownFingerprint(hostID: "abc") == nil)
    }

    // MARK: Who presents the sheet

    @Test("One host presents a request, and a main window stands aside for an open QR sheet")
    @MainActor
    func presenterClaims() {
        let presenter = PairingSheetPresenter()
        let request = UUID()
        let windowA = PairingSheetPresenter.Host.window(UUID())
        let windowB = PairingSheetPresenter.Host.window(UUID())

        #expect(presenter.claim(request, for: windowA) == .claimed)
        #expect(presenter.claim(request, for: windowA) == .held)
        #expect(presenter.claim(request, for: windowB) == .refused)
        #expect(presenter.claim(request, for: .qrSheet) == .refused)
        #expect(presenter.isClaimant(windowA, for: request))
        #expect(!presenter.isClaimant(windowB, for: request))

        // The claim is a request's: a new request is not presented by a leftover claim.
        let next = UUID()
        #expect(!presenter.isClaimant(windowA, for: next))

        // The holder goes away with the request still waiting: another window may take it.
        presenter.release(windowA)
        #expect(presenter.claim(request, for: windowB) == .claimed)

        // A QR sheet open: windows refuse, the QR sheet claims.
        let other = PairingSheetPresenter()
        other.qrSheetAppeared()
        #expect(other.claim(request, for: windowA) == .refused)
        #expect(other.claim(request, for: .qrSheet) == .claimed)
        #expect(other.claim(request, for: windowA) == .refused)
        other.qrSheetDisappeared()
        other.release(.qrSheet)
        #expect(other.claim(request, for: windowA) == .claimed)
    }
}
