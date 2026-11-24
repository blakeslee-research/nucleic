import SwiftUI
import NucleicCore
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaNode

// Tenancy plan §7.1 (wave T3), part T-E. A guest is a device the user paired with limited rights.
// This file holds what the pairing sheet and the Edit and Confirm sheet share: the rights and
// project editor, the pure draft it edits (so the rules live in a value the tests can drive), the
// plain-language descriptions of each right, and the sheet that signs a new revision.

// MARK: - The rights, in plain words

/// What each right means to the person choosing it, and whether this build acts on it.
///
/// A right a guest holds that T3 does not act on is shown, not hidden, and marked as not yet in
/// use (supervisor decision T3-4), so the user is never told a guest can do less than its grant
/// says, nor more than the build does.
enum GuestRightText {
    static func title(_ right: DeviceGrant) -> String {
        switch right {
        case .meshView: "See sessions"
        case .meshDispatch: "Start and steer work"
        case .meshRunner: "Run work for you"
        case .credentialsReceive: "Receive credentials"
        default: right.rawValue
        }
    }

    static func summary(_ right: DeviceGrant) -> String {
        switch right {
        case .meshView:
            "Read your sessions, transcripts and dashboard for the projects you choose. It can also see the names of your Macs and the projects each one is running."
        case .meshDispatch:
            "Start chats on your Macs and send them input."
        case .meshRunner:
            "Be handed chats to run on its own machine."
        case .credentialsReceive:
            "Have sign-ins and keys sent to it, sealed, for the kinds you choose."
        default:
            "This version of Nucleic does not know this right."
        }
    }

    /// Only viewing is acted on by this build. Every other right, a right this build does not
    /// name included, is recorded in the grant and changes nothing yet.
    static func isInUse(_ right: DeviceGrant) -> Bool { right == .meshView }

    static let notInUse = "Not yet in use on this build"

    static let notInUseHelp =
        "The right is recorded in the guest's grant, but nothing on this build acts on it yet."

    /// Whether the right is a known one this build describes.
    static func isKnown(_ right: DeviceGrant) -> Bool { DeviceGrant.known.contains(right) }
}

/// The credential kinds a guest can be sent (tenancy plan §3.9). Project keys never appear: they
/// travel per dispatch. `grok-config` carries no secret, so it is not offered either.
enum GuestCredentialKindText {
    struct Entry: Sendable {
        let kind: String
        let title: String
    }

    static let grantable: [Entry] = [
        Entry(kind: CredentialKind.claudeOAuth.rawValue, title: "Claude sign-in"),
        Entry(kind: CredentialKind.codexAuth.rawValue, title: "Codex sign-in"),
        Entry(kind: CredentialKind.grokAuth.rawValue, title: "Grok sign-in"),
        Entry(kind: CredentialKind.anthropicAPIKey.rawValue, title: "Anthropic API key"),
        Entry(kind: CredentialKind.openAIAPIKey.rawValue, title: "OpenAI API key"),
        Entry(kind: CredentialKind.xaiAPIKey.rawValue, title: "xAI API key"),
        Entry(kind: CredentialKind.githubToken.rawValue, title: "GitHub token"),
        Entry(kind: CredentialKind.gitCredentialBundle.rawValue, title: "Git identity (token or SSH key)"),
    ]

    static func title(_ kind: String) -> String {
        grantable.first { $0.kind == kind }?.title ?? kind
    }

    /// Whether this version offers the kind. A grant signed elsewhere can name a kind it does not.
    static func isOffered(_ kind: String) -> Bool {
        grantable.contains { $0.kind == kind }
    }
}

// MARK: - The draft

/// What the user has ticked for a guest, before it becomes `GuestGrantTerms`. A pure value, shared
/// by the pairing sheet's decision builder and the Edit sheet, so one set of rules decides which
/// choices are refused and what each choice signs.
struct GuestGrantDraft: Equatable, Sendable {
    var rights: Set<DeviceGrant> = []
    /// "All projects": when on, the individual keys are ignored and the terms say `all` alone.
    var allProjects = false
    /// `SharedProjectIdentity.key` strings, as `GuestGrant.projects` holds them.
    var projectKeys: Set<String> = []
    /// Credential kinds, meaningful only while `credentials.receive` is ticked.
    var credentialKinds: Set<String> = []

    init() {}

    /// A draft that reproduces `terms`, for editing a grant already signed.
    init(terms: GuestGrantTerms) {
        rights = Set(terms.grants)
        allProjects = terms.projects.contains(GuestGrant.allProjects)
        projectKeys = Set(terms.projects.filter { $0 != GuestGrant.allProjects })
        credentialKinds = Set(terms.kinds)
    }

    /// The rights whose reach is a set of projects.
    static let projectScopedRights: [DeviceGrant] = [.meshView, .meshDispatch, .meshRunner]

    /// Why the draft cannot be signed as it stands. Each is a right that names nothing, or a list
    /// past the grant's caps; none of them widens anything.
    enum Issue: Equatable, Sendable {
        case chooseProjects
        case chooseCredentialKinds
        case tooManyProjects
        case tooManyCredentialKinds
        case tooManyRights

        var message: String {
            switch self {
            case .chooseProjects:
                "Choose at least one project, or All projects, or untick the rights that need one."
            case .chooseCredentialKinds:
                "Choose at least one kind of credential, or untick Receive credentials."
            case .tooManyProjects:
                "A guest can be given at most \(GuestGrant.maximumProjectCount) projects. Choose All projects or fewer."
            case .tooManyCredentialKinds:
                "A guest can be given at most \(GuestGrant.maximumKindCount) kinds of credential."
            case .tooManyRights:
                "A guest can hold at most \(GuestGrant.maximumGrantCount) rights."
            }
        }
    }

    /// Whether any ticked right is scoped to projects, which is when the project choice applies.
    var needsProjects: Bool {
        rights.contains { Self.projectScopedRights.contains($0) }
    }

    var needsCredentialKinds: Bool { rights.contains(.credentialsReceive) }

    var issue: Issue? {
        if rights.count > GuestGrant.maximumGrantCount { return .tooManyRights }
        if needsProjects {
            if !allProjects {
                if projectKeys.isEmpty { return .chooseProjects }
                if projectKeys.count > GuestGrant.maximumProjectCount { return .tooManyProjects }
            }
        }
        if needsCredentialKinds {
            if credentialKinds.isEmpty { return .chooseCredentialKinds }
            if credentialKinds.count > GuestGrant.maximumKindCount { return .tooManyCredentialKinds }
        }
        return nil
    }

    /// The terms this draft signs; nil exactly when `issue` is set. Selections that belong to a
    /// right that is no longer ticked are dropped, and "All projects" stands alone.
    var terms: GuestGrantTerms? {
        guard issue == nil else { return nil }
        let projects: [String]
        if !needsProjects {
            projects = []
        } else if allProjects {
            projects = [GuestGrant.allProjects]
        } else {
            projects = Array(projectKeys)
        }
        return GuestGrantTerms(
            grants: Array(rights),
            projects: projects,
            kinds: needsCredentialKinds ? Array(credentialKinds) : [])
    }
}

// MARK: - A stale Edit or Confirm sheet

/// What a save finds when it compares the guest as the sheet opened on it with the guest as the
/// store holds it now. Saving signs the next revision from the sheet's contents, so a sheet that
/// opened on an older revision would write back a right that another Mac has since removed. A
/// pure decision, so a test can drive it.
enum GuestGrantStaleCheck: Equatable, Sendable {
    /// The live grant is still the revision the sheet opened on: saving is safe.
    case current
    /// The grant changed (another Mac signed a revision, or confirmed a guest this sheet saw
    /// waiting): do not save; reload from the live grant.
    case changed
    /// The device is no longer a guest on this Mac (revoked, or gone): nothing to save to.
    case gone

    /// `openedRevision` is the revision the sheet opened on, nil for a guest waiting for a first
    /// grant. `liveIsGuest` is nil when the device is no longer paired at all.
    static func evaluate(
        openedRevision: UInt64?, liveIsGuest: Bool?, liveRevision: UInt64?
    ) -> GuestGrantStaleCheck {
        guard liveIsGuest == true else { return .gone }
        return liveRevision == openedRevision ? .current : .changed
    }

    /// The same, from the revision the sheet opened on and the pin the store holds now.
    static func evaluate(openedRevision: UInt64?, live: PairedDevice?) -> GuestGrantStaleCheck {
        evaluate(
            openedRevision: openedRevision, liveIsGuest: live?.isGuest,
            liveRevision: live?.grant?.revision)
    }

    /// What the sheet says when it declines to save.
    var message: String? {
        switch self {
        case .current:
            nil
        case .changed:
            "This guest's rights were changed on another Mac. The sheet now shows the current rights and nothing was saved. Make your change again if you still want it."
        case .gone:
            "This device is no longer a guest on this Mac, so nothing was saved."
        }
    }
}

// MARK: - Plain descriptions of a signed grant

/// One-line readings of a guest's grant, for the Guests group and the Mesh Viewer's section.
enum GuestGrantSummary {
    /// "See sessions · Start and steer work (not yet in use on this build)". A grantless guest
    /// reads "No rights yet".
    static func rightsText(_ grant: GuestGrant?) -> String {
        guard let grant else { return "No rights yet" }
        if grant.grants.isEmpty { return "No rights" }
        return grant.grants.map { right in
            let title = GuestRightText.title(right)
            return GuestRightText.isInUse(right) ? title : "\(title) (\(GuestRightText.notInUse.lowercased()))"
        }.joined(separator: " · ")
    }

    /// Which projects the grant reaches, by name where this Mac knows the key; nil when no right
    /// in the grant is scoped to projects.
    static func projectsText(_ grant: GuestGrant?, names: [String: String]) -> String? {
        guard let grant,
              grant.grants.contains(where: { GuestGrantDraft.projectScopedRights.contains($0) })
        else { return nil }
        if grant.coversAllProjects { return "All projects" }
        if grant.projects.isEmpty { return "No projects" }
        return grant.projects.map { names[$0] ?? "a project this Mac doesn't have" }
            .joined(separator: ", ")
    }

    static func kindsText(_ grant: GuestGrant?) -> String? {
        guard let grant, grant.holds(.credentialsReceive), !grant.kinds.isEmpty else { return nil }
        return grant.kinds.map(GuestCredentialKindText.title).joined(separator: ", ")
    }

    /// "Revision 2": the guest learns a changed grant when it reconnects.
    static func revisionText(_ grant: GuestGrant?) -> String? {
        grant.map { "Revision \($0.revision)" }
    }

    /// What the device says it is, as a claim.
    static func declaredKindText(_ device: PairedDevice) -> String {
        "Says it is \(kindPhrase(device.kind))"
    }

    /// "a Mac", "an iPhone", "a Headless".
    static func kindPhrase(_ kind: PeerKind) -> String {
        "\(article(for: kind.displayName)) \(kind.displayName)"
    }

    private static func article(for word: String) -> String {
        guard let first = word.lowercased().first else { return "a" }
        return "aeiou".contains(first) ? "an" : "a"
    }

    /// Project key to display name, from the Mac's own projects.
    static func names(_ keys: [GuestProjectKey]) -> [String: String] {
        Dictionary(keys.map { ($0.key, $0.name) }, uniquingKeysWith: { first, _ in first })
    }
}

// MARK: - The editor

/// The rights and project editor, shared by the pairing sheet (Guest choice) and the Edit and
/// Confirm sheet. Rights a device asked for are tagged; rights this build does not act on carry
/// "Not yet in use on this build".
struct GuestGrantEditor: View {
    @Binding var draft: GuestGrantDraft
    /// The Mac's projects a grant can name; nil while they load.
    let projects: [GuestProjectKey]?
    /// Rights the device asked for in its pairing request; empty when editing.
    var requested: [DeviceGrant] = []

    /// Every right this build knows, then any other right the grant already holds, so editing a
    /// grant never silently drops a right it does not describe.
    private var listedRights: [DeviceGrant] {
        let extras = draft.rights.filter { !GuestRightText.isKnown($0) }
            .sorted { $0.rawValue < $1.rawValue }
        return DeviceGrant.known + extras
    }

    /// Kinds in the draft that this version does not offer; they stay in the grant as they are.
    private var unknownCredentialKinds: [String] {
        draft.credentialKinds.filter { !GuestCredentialKindText.isOffered($0) }.sorted()
    }

    private var extraProjectKeys: [String] {
        let listed = Set((projects ?? []).map(\.key))
        return draft.projectKeys.subtracting(listed).sorted()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                Text("What this guest can do").font(.subheadline.weight(.semibold))
                ForEach(listedRights, id: \.rawValue) { right in
                    rightRow(right)
                }
            }
            if draft.needsProjects {
                Divider()
                projectPicker
            }
            if draft.needsCredentialKinds {
                Divider()
                credentialKindPicker
            }
            if let issue = draft.issue {
                Label(issue.message, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func binding(for right: DeviceGrant) -> Binding<Bool> {
        Binding(
            get: { draft.rights.contains(right) },
            set: { on in
                if on { draft.rights.insert(right) } else { draft.rights.remove(right) }
            })
    }

    private func rightRow(_ right: DeviceGrant) -> some View {
        let inUse = GuestRightText.isInUse(right)
        let asked = requested.contains(right)
        return Toggle(isOn: binding(for: right)) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(GuestRightText.title(right))
                    if asked {
                        Text("Asked for")
                            .font(.caption2)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.15), in: Capsule())
                    }
                }
                Text(GuestRightText.summary(right))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !inUse {
                    Text(GuestRightText.notInUse)
                        .font(.caption2).foregroundStyle(.orange)
                        .help(GuestRightText.notInUseHelp)
                }
            }
        }
        .toggleStyle(.checkbox)
        .accessibilityLabel(
            "\(GuestRightText.title(right)). \(GuestRightText.summary(right))"
                + (asked ? " The device asked for this." : "")
                + (inUse ? "" : " \(GuestRightText.notInUse)."))
    }

    // MARK: Projects

    @ViewBuilder
    private var projectPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Projects it can reach").font(.subheadline.weight(.semibold))
            Toggle(isOn: $draft.allProjects) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("All projects")
                    Text("Includes projects you add later.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.checkbox)
            if !draft.allProjects {
                if let projects {
                    if projects.isEmpty && extraProjectKeys.isEmpty {
                        Text("This Mac has no project a guest can be given. A project needs a Git history or a remote to be named.")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        projectList(projects)
                    }
                } else {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Loading projects…").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func projectList(_ projects: [GuestProjectKey]) -> some View {
        let rows = VStack(alignment: .leading, spacing: 4) {
            ForEach(projects, id: \.key) { project in
                Toggle(project.name, isOn: projectBinding(project.key))
                    .toggleStyle(.checkbox)
            }
            // A key the grant names that this Mac has no project for stays listed, ticked, so
            // saving does not quietly narrow the grant.
            ForEach(extraProjectKeys, id: \.self) { key in
                Toggle(isOn: projectBinding(key)) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("A project this Mac doesn't have")
                        Text(key)
                            .font(.caption2.monospaced()).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                .toggleStyle(.checkbox)
            }
        }
        return Group {
            if projects.count + extraProjectKeys.count > 6 {
                ScrollView { rows.frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(maxHeight: 140)
            } else {
                rows
            }
        }
    }

    private func projectBinding(_ key: String) -> Binding<Bool> {
        Binding(
            get: { draft.projectKeys.contains(key) },
            set: { on in
                if on { draft.projectKeys.insert(key) } else { draft.projectKeys.remove(key) }
            })
    }

    // MARK: Credential kinds

    @ViewBuilder
    private var credentialKindPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Credentials it can receive").font(.subheadline.weight(.semibold))
            ForEach(GuestCredentialKindText.grantable, id: \.kind) { entry in
                Toggle(entry.title, isOn: kindBinding(entry.kind))
                    .toggleStyle(.checkbox)
            }
            // Kinds the grant already names that this version does not offer. Saving keeps them
            // in the grant, so they are said, not hidden.
            if !unknownCredentialKinds.isEmpty {
                let many = unknownCredentialKinds.count > 1
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(unknownCredentialKinds, id: \.self) { kind in
                        VStack(alignment: .leading, spacing: 0) {
                            Text("A kind of credential this version of Nucleic does not know")
                            Text(kind)
                                .font(.caption2.monospaced()).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                    }
                    Text("The grant already names \(many ? "these kinds" : "this kind"). \(many ? "They are" : "It is") kept as \(many ? "they are" : "it is") when you save.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
            Text("A credential that has been sent can't be taken back. Revoking the guest stops anything further.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func kindBinding(_ kind: String) -> Binding<Bool> {
        Binding(
            get: { draft.credentialKinds.contains(kind) },
            set: { on in
                if on { draft.credentialKinds.insert(kind) } else { draft.credentialKinds.remove(kind) }
            })
    }
}

// MARK: - Edit and Confirm

/// Edits a guest's rights, or confirms a guest that arrived with none. Either way a Mac signs the
/// next revision (`AppStore.updateGuestGrant`), and the guest is disconnected so it reconnects
/// holding it.
struct GuestGrantEditSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    /// The guest as this sheet last read it: what it opened on, or what it reloaded after finding
    /// the grant changed. `openedRevision` is the revision `draft` was made from.
    @State private var device: PairedDevice
    @State private var draft: GuestGrantDraft
    @State private var projects: [GuestProjectKey]?
    @State private var saving = false
    @State private var error: String?

    init(device: PairedDevice) {
        _device = State(initialValue: device)
        _draft = State(initialValue: device.grant.map { GuestGrantDraft(terms: $0.terms) } ?? GuestGrantDraft())
    }

    private var openedRevision: UInt64? { device.grant?.revision }

    /// A guest that holds no grant at all is waiting for a Mac to confirm it.
    private var confirming: Bool { device.grant == nil }

    private var unchanged: Bool { !confirming && draft.terms == device.grant?.terms }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(confirming ? "Confirm “\(device.label)” as a guest" : "Edit rights for “\(device.label)”")
                    .font(.title3.bold())
                Text(GuestGrantSummary.declaredKindText(device))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if confirming {
                Text("It was introduced by something other than one of your Macs, so it can't do anything yet. Confirming makes it a guest with the rights you choose.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ScrollView {
                GuestGrantEditor(draft: $draft, projects: projects)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 340)
            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))

            Text("The guest is disconnected when you save, and reconnects with the new rights.")
                .font(.caption).foregroundStyle(.secondary)
            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if saving { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(confirming ? "Confirm as guest" : "Save") { Task { await save() } }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(draft.terms == nil || unchanged || saving)
            }
        }
        .padding(20)
        .frame(width: 480)
        .task { projects = await store.guestProjectKeys() }
    }

    private func save() async {
        guard let terms = draft.terms else { return }
        // Saving signs the next revision from this sheet's contents. If another Mac changed the
        // grant since the sheet opened, those contents could put a removed right back, so compare
        // first and, when it moved, show the current grant instead of saving over it.
        let live = store.pairedDevices.first { $0.deviceID == device.deviceID }
        let check = GuestGrantStaleCheck.evaluate(openedRevision: openedRevision, live: live)
        if check != .current {
            if check == .changed, let live {
                device = live
                draft = live.grant.map { GuestGrantDraft(terms: $0.terms) } ?? GuestGrantDraft()
            }
            error = check.message
            return
        }
        saving = true
        error = nil
        defer { saving = false }
        do {
            try await store.updateGuestGrant(deviceID: device.deviceID, terms: terms)
            dismiss()
        } catch let grantError as HydrangeaGuestGrantError {
            error = Self.message(for: grantError)
        } catch let pairError as PeerPairError {
            error = pairError.errorDescription ?? "Couldn't save the new rights."
        } catch {
            self.error = "Couldn't save the new rights: \(error.localizedDescription)"
        }
    }

    private static func message(for error: HydrangeaGuestGrantError) -> String {
        switch error {
        case .serverUnavailable: "Remote access isn't running on this Mac."
        case .notAMemberMac: "Only a Mac can change a guest's rights."
        case .notAPairedGuest: "This device is no longer a guest on this Mac."
        case .signingFailed(let detail): "Couldn't sign the new rights: \(detail)"
        }
    }
}
