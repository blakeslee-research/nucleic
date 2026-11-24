import AppKit
import SwiftUI
import NucleicCore
import HydrangeaProtocol
import HydrangeaMesh

// Tenancy plan §4 and §7.1 (wave T3), part T-E. Every new device, whatever kind it declares, meets
// this sheet. The user decides Member or Guest (and, for a guest, which rights and which
// projects), or declines. It replaces the old "Let <name> join?" alert.

// MARK: - The decision

/// What the sheet's choices add up to. A small pure value, so the rules (what is preselected for
/// which request, what each choice answers, which choices are refused) are driven by tests and
/// not read out of the view.
///
/// The one invariant the view relies on: once the choice is Guest, `decision` is never `.member`.
/// A guest whose rights cannot be signed yields nil (the button is disabled), not a member.
struct PairingDecisionBuilder: Equatable, Sendable {
    enum Choice: Equatable, Sendable {
        case member
        case guest
    }

    /// What the device declares itself to be. A claim, never a right.
    let kind: PeerKind
    /// The rights the device asked for in its pairing request.
    let requestedGrants: [DeviceGrant]
    var choice: Choice
    var draft: GuestGrantDraft

    /// Member is preselected only for a device that declares `mac` or `iphone` and asks for no
    /// rights (decision u, T3-7): the two kinds the owner's own devices declare, and no request
    /// that says it wants to be treated as a guest. Everything else, an unknown kind and any
    /// request for rights included, starts as Guest.
    static func preselectedChoice(kind: PeerKind, requestedGrants: [DeviceGrant]) -> Choice {
        guard requestedGrants.isEmpty, kind == .mac || kind == .iphone else { return .guest }
        return .member
    }

    init(kind: PeerKind, requestedGrants: [DeviceGrant]) {
        self.kind = kind
        self.requestedGrants = requestedGrants
        self.choice = Self.preselectedChoice(kind: kind, requestedGrants: requestedGrants)
        // Only a right this build acts on starts ticked, and only when the device asked for it. A
        // ticked right is signed into the grant and raises the device's pinned scope, so one that
        // does nothing today would start working in a later build without the user looking
        // again: the others are shown unticked, tagged "Asked for", for the user to tick
        // knowingly. A right this build does not know is never ticked, and never reaches the
        // terms.
        var draft = GuestGrantDraft()
        draft.rights = Set(requestedGrants.filter {
            DeviceGrant.known.contains($0) && GuestRightText.isInUse($0)
        })
        self.draft = draft
    }

    init(request: MacPairRequest) {
        self.init(kind: request.kind, requestedGrants: request.requestedGrants)
    }

    /// Whether the preselection is Member, for the sheet's wording.
    var preselectsMember: Bool {
        Self.preselectedChoice(kind: kind, requestedGrants: requestedGrants) == .member
    }

    /// Whether the add button is the sheet's default action (the Return key). It never is for
    /// Member: the preselection saves a click, it does not make one key press a trust decision, and
    /// a client that omits its kind reads as an iPhone. For Guest it is, once the draft can be
    /// signed. Escape is always "Don't allow".
    var addIsDefaultAction: Bool {
        choice == .guest && decision != nil
    }

    /// Rights the device asked for that this build does not know, and so did not tick.
    var unknownRequestedGrants: [DeviceGrant] {
        requestedGrants.filter { !DeviceGrant.known.contains($0) }
    }

    /// How many distinct rights the device asked for that this build does not know. A count,
    /// never the strings: they are whatever the device chose to send.
    var unknownRequestedCount: Int {
        Set(unknownRequestedGrants).count
    }

    /// The rights this build knows that the device asked for, in the build's own order and
    /// without repeats.
    var requestedKnownGrants: [DeviceGrant] {
        DeviceGrant.known.filter { requestedGrants.contains($0) }
    }

    /// Asked for, known to this build, but not acted on yet: shown unticked.
    var requestedButNotActedOn: [DeviceGrant] {
        requestedKnownGrants.filter { !GuestRightText.isInUse($0) }
    }

    /// "See sessions and 2 rights this version of Nucleic does not know"; nil when nothing was
    /// asked for. Known rights by name, unknown ones only counted.
    var askedForText: String? {
        guard !requestedGrants.isEmpty else { return nil }
        let names = requestedKnownGrants.map(GuestRightText.title)
        let unknown = unknownRequestedCount
        guard unknown > 0 else { return names.joined(separator: ", ") }
        let tail = "\(unknown) right\(unknown == 1 ? "" : "s") this version of Nucleic does not know"
        return names.isEmpty ? tail : names.joined(separator: ", ") + " and " + tail
    }

    /// Why the answer cannot be given yet. Only a guest's rights can be refused; Member never is.
    var issue: GuestGrantDraft.Issue? {
        choice == .guest ? draft.issue : nil
    }

    /// The answer for the current choice: `.member` for Member, `.guest(terms)` for a Guest whose
    /// rights can be signed, nil for a Guest whose cannot. Declining is `PairingDecision.decline`
    /// and is always available.
    var decision: PairingDecision? {
        switch choice {
        case .member:
            return .member
        case .guest:
            guard let terms = draft.terms else { return nil }
            return .guest(terms)
        }
    }
}

// MARK: - The sheet

/// The pairing sheet: the device's declared name and kind, its key fingerprint, Member or Guest,
/// and for a guest the rights and projects. Presented by exactly one host at a time
/// (`PairingSheetPresenter`): `PairingQRSheet` while the pairing QR is open, so answering cannot
/// close that window (which would end pairing and decline the request), and otherwise the app's
/// main window (`AppWidePairingSheet`), so a request raised by a phone's "Add a device" is seen
/// without the Remote Access settings ever being opened. Only its buttons answer: the system
/// cannot dismiss it, because presentation is not a trust decision, and the node's own timeout
/// stays authoritative.
struct PairingRequestSheet: View {
    @Environment(AppStore.self) private var store

    let request: MacPairRequest
    @State private var builder: PairingDecisionBuilder
    @State private var projects: [GuestProjectKey]?
    @State private var answered = false

    init(request: MacPairRequest) {
        self.request = request
        _builder = State(initialValue: PairingDecisionBuilder(request: request))
    }

    private var kindName: String { request.kind.displayName }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add “\(request.label)”?")
                .font(.title3.bold())
                .accessibilityAddTraits(.isHeader)

            identityBox

            VStack(spacing: 8) {
                PairingChoiceRow(
                    title: "Member",
                    detail: "One of your own Macs or phones. Full access: it can see and control all your sessions and projects, and a Mac you add this way also receives your sign-ins and Git access.",
                    selected: builder.choice == .member
                ) { builder.choice = .member }
                PairingChoiceRow(
                    title: "Guest",
                    detail: "A program or device that isn't yours. It gets only the rights you tick below, for only the projects you choose.",
                    selected: builder.choice == .guest
                ) { builder.choice = .guest }
            }

            switch builder.choice {
            case .guest:
                ScrollView {
                    GuestGrantEditor(
                        draft: $builder.draft, projects: projects,
                        requested: builder.requestedGrants)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 300)
                .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                if !builder.requestedButNotActedOn.isEmpty {
                    Text("It also asked for \(builder.requestedButNotActedOn.map(GuestRightText.title).joined(separator: ", ")). This build doesn't act on \(builder.requestedButNotActedOn.count == 1 ? "that" : "those") yet, so \(builder.requestedButNotActedOn.count == 1 ? "it isn't" : "they aren't") ticked. Tick \(builder.requestedButNotActedOn.count == 1 ? "it" : "them") only if you want \(builder.requestedButNotActedOn.count == 1 ? "it" : "them") recorded in the guest's rights.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if builder.unknownRequestedCount > 0 {
                    Text("It also asked for \(builder.unknownRequestedCount) right\(builder.unknownRequestedCount == 1 ? "" : "s") this version of Nucleic doesn't know, so \(builder.unknownRequestedCount == 1 ? "it isn't" : "none is") granted.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            case .member:
                memberNotes
            }

            HStack {
                Button("Don't allow") { answer(.decline) }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityHint("Turns this device away. Nothing is added.")
                Spacer()
                addButton
            }
        }
        .padding(20)
        .frame(width: 500)
        .interactiveDismissDisabled(true)
        .task { projects = await store.guestProjectKeys() }
    }

    // MARK: Pieces

    /// What the device says about itself, kept apart from what Nucleic verified: the name and the
    /// kind are claims, the fingerprint is derived from the key the connection authenticated.
    private var identityBox: some View {
        VStack(alignment: .leading, spacing: 6) {
            identityRow("Name it gave", request.label)
            identityRow("It says it is", "\(kindName)")
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Key fingerprint")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(width: 96, alignment: .leading)
                Text(request.fingerprint)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Key fingerprint \(request.fingerprint)")
            if let asked = builder.askedForText {
                identityRow("It asked for", asked)
            }
            Text("The name and the kind are the device's own claims; Nucleic hasn't checked them. The fingerprint comes from the key the device connected with. If the device shows its own fingerprint, check that it matches before you continue.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }

    private func identityRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption).foregroundStyle(.secondary)
                .frame(width: 96, alignment: .leading)
            Text(value)
                .font(.callout)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    /// "Add as member" or "Add as guest". The Return key answers only for a guest whose rights can
    /// be signed (`addIsDefaultAction`): for Member the button is plain and the user clicks it.
    @ViewBuilder
    private var addButton: some View {
        let isMember = builder.choice == .member
        let button = Button(isMember ? "Add as member" : "Add as guest") {
            if let decision = builder.decision { answer(decision) }
        }
        .disabled(builder.decision == nil || answered)
        .accessibilityHint(
            isMember
                ? "Gives this device full access."
                : "Gives this device only the rights you ticked.")
        if builder.addIsDefaultAction {
            button
                .keyboardShortcut(KeyboardShortcut.defaultAction)
                .buttonStyle(.borderedProminent)
        } else {
            button.buttonStyle(.bordered)
        }
    }

    /// Said when Member is chosen for a request the sheet did not preselect it for, so the wider
    /// answer is never given without having been read.
    @ViewBuilder
    private var memberNotes: some View {
        if !builder.requestedGrants.isEmpty {
            Label("This device asked for specific rights only. A member gets full access, not just those.",
                  systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        if !builder.preselectsMember && builder.requestedGrants.isEmpty {
            Label("Nucleic can't tell what this device is. Choose Member only if it is your own.",
                  systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// One answer, once. The store ignores a stale request ID too, but a second click must not
    /// race the first.
    private func answer(_ decision: PairingDecision) {
        guard !answered else { return }
        answered = true
        store.answerPendingPairing(requestID: request.requestID, decision: decision)
    }
}

/// One of the two radio-style choices: a whole-row button that reads as a selected option to
/// VoiceOver.
private struct PairingChoiceRow: View {
    let title: String
    let detail: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).fontWeight(.medium)
                    Text(detail)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                selected ? Color.accentColor.opacity(0.10) : Color.secondary.opacity(0.06),
                in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(selected ? Color.accentColor.opacity(0.6) : Color.clear, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

// MARK: - Who presents it

/// Decides which one host presents the pairing sheet for a request, so it is never up twice.
///
/// There are two kinds of host. `PairingQRSheet` presents it while the pairing QR is open: the
/// user is looking at that window, and answering must not close it. Every main window presents it
/// otherwise (`AppWidePairingSheet`), and `WindowGroup` can have several. A request is claimed by
/// whichever host asks first; a main window never claims while a QR sheet is open, and a
/// request already held by a host stays with it. The claim belongs to a request ID, so a claim
/// left over from an ended request never matches the next one.
@MainActor
@Observable
final class PairingSheetPresenter {
    static let shared = PairingSheetPresenter()

    enum Host: Hashable {
        case qrSheet
        case window(UUID)
    }

    enum Claim: Equatable {
        /// This call made `host` the presenter.
        case claimed
        /// `host` already held the request.
        case held
        /// Another host presents it, or a main window stood aside for an open QR sheet.
        case refused
    }

    private(set) var claimedRequestID: UUID?
    private(set) var claimant: Host?
    private var openQRSheets = 0

    init() {}

    var qrSheetIsOpen: Bool { openQRSheets > 0 }

    func qrSheetAppeared() { openQRSheets += 1 }
    func qrSheetDisappeared() { openQRSheets = max(0, openQRSheets - 1) }

    @discardableResult
    func claim(_ requestID: UUID, for host: Host) -> Claim {
        if claimedRequestID == requestID, let claimant {
            return claimant == host ? .held : .refused
        }
        if case .window = host, qrSheetIsOpen { return .refused }
        claimedRequestID = requestID
        claimant = host
        return .claimed
    }

    /// Whether `host` is the one presenting `requestID` right now.
    func isClaimant(_ host: Host, for requestID: UUID) -> Bool {
        claimedRequestID == requestID && claimant == host
    }

    /// `host` went away (its window closed, its QR sheet dismissed): free the claim so another
    /// main window can take a request that is still waiting.
    func release(_ host: Host) {
        guard claimant == host else { return }
        claimant = nil
        claimedRequestID = nil
    }
}

/// Bringing the app's main window to the user, for a prompt that must be answered in time.
@MainActor
enum PairingWindowFronting {
    private static func isMainWindow(_ window: NSWindow) -> Bool {
        window.canBecomeMain
            && window.identifier?.rawValue.hasPrefix(NucleicApp.mainWindowID) == true
    }

    /// A main window the user can see or has minimised to the Dock.
    static var hasMainWindowOnScreen: Bool {
        NSApp.windows.contains { isMainWindow($0) && ($0.isVisible || $0.isMiniaturized) }
    }

    /// Activate the app and front its main window, opening one through `openWindow` when none
    /// exists (background mode, window closed). A minimised window is restored first.
    static func front(openWindow: () -> Void) {
        for window in NSApp.windows where isMainWindow(window) && window.isMiniaturized {
            window.deminiaturize(nil)
        }
        BackgroundService.showMainWindow(openWindow: openWindow)
    }
}

/// Presents the pairing sheet app-wide: from every main window, whenever the store holds a
/// request and no QR sheet is presenting it. It is what lets a phone's "Add a device" reach the
/// user, since that opens a pairing window on this Mac with no QR sheet. Applied once, to the
/// root view of the main window, beside the other app-level prompts.
///
/// One window at a time: `PairingSheetPresenter` hands the request to the first window that
/// claims it. That window also brings the app forward, so a request that arrives while Nucleic is
/// in the background is not left waiting behind other apps. The sheet has no dismiss path of its
/// own (`interactiveDismissDisabled` in the sheet, and the binding's setter ignores a dismissal):
/// only its buttons answer.
struct AppWidePairingSheet: ViewModifier {
    @Environment(AppStore.self) private var store
    @Environment(\.openWindow) private var openWindow
    @State private var token = UUID()

    private var host: PairingSheetPresenter.Host { .window(token) }

    func body(content: Content) -> some View {
        let presenter = PairingSheetPresenter.shared
        content
            .sheet(item: Binding<MacPairRequest?>(
                get: {
                    guard let request = store.pendingMacPairRequest,
                          presenter.isClaimant(host, for: request.requestID)
                    else { return nil }
                    return request
                },
                set: { _ in }
            )) { request in
                PairingRequestSheet(request: request)
            }
            .onChange(of: store.pendingMacPairRequest?.requestID, initial: true) {
                claimPendingRequest()
            }
            // A host that held the request went away while it was still waiting: try again.
            .onChange(of: presenter.claimant) {
                claimPendingRequest()
            }
            .onDisappear { presenter.release(host) }
    }

    private func claimPendingRequest() {
        guard let request = store.pendingMacPairRequest else { return }
        if PairingSheetPresenter.shared.claim(request.requestID, for: host) == .claimed {
            PairingWindowFronting.front { openWindow(id: NucleicApp.mainWindowID) }
        }
    }
}

extension View {
    /// See `AppWidePairingSheet`.
    func presentsPairingRequests() -> some View {
        modifier(AppWidePairingSheet())
    }
}

/// The menu-bar item's icon, plus the one job the background mode needs of it: with the main
/// window closed there is no root view to present the pairing sheet, so when a request arrives it
/// opens the main window (`BackgroundService.showMainWindow`), whose `AppWidePairingSheet` then
/// takes the request. It does nothing while a main window is on screen (that window's modifier
/// handles it) or while the QR sheet is open (it presents the request).
struct PairingRequestMenuBarLabel: View {
    @Environment(AppStore.self) private var store
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Image(systemName: "point.3.filled.connected.trianglepath.dotted")
            .onChange(of: store.pendingMacPairRequest?.requestID) {
                guard store.pendingMacPairRequest != nil,
                      !PairingSheetPresenter.shared.qrSheetIsOpen,
                      !PairingWindowFronting.hasMainWindowOnScreen
                else { return }
                PairingWindowFronting.front { openWindow(id: NucleicApp.mainWindowID) }
            }
    }
}

// MARK: - The device's own fingerprint

/// The fingerprint in the form the pairing sheet shows: upper case, in groups of four. The one
/// format on both ends, so a person can compare what two screens say.
enum PairingFingerprintText {
    /// `MacPairRequest.fingerprint`'s grouping, for a raw lower-case hex fingerprint.
    static func grouped(_ raw: String) -> String {
        let characters = Array(raw.uppercased())
        return stride(from: 0, to: characters.count, by: 4).map { start in
            String(characters[start..<min(start + 4, characters.count)])
        }.joined(separator: " ")
    }

    /// This Mac's own key fingerprint from its full host ID (SHA-256 of its static key, hex): the
    /// fingerprint the accepting Mac derives is that hash's first 8 bytes, 16 hex characters.
    static func ownFingerprint(hostID: String?) -> String? {
        guard let hostID, hostID.count >= 16 else { return nil }
        return grouped(String(hostID.prefix(16)))
    }
}
