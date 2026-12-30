import SwiftUI
import NucleicCore
import HydrangeaProtocol

/// The detail pane for the second or two between sending a new chat and its session existing.
///
/// Creating a chat cuts a git worktree, and on a large repo `git worktree add` takes seconds — long
/// enough that the window used to sit on whatever was previously on screen, so the send looked like
/// it had gone nowhere. This renders the chat's shell from `PendingNewChat` the instant Send is
/// pressed.
///
/// The shell is a *whole chat*, not a fragment of one: header, transcript column, and the floating
/// glass composer, laid out with `SessionDetailView`'s own metrics (720pt column, 28pt inset, 15pt
/// prose, 36pt tail above the card). That is the entire point — the message has to land where the
/// transcript will actually put it, and the composer has to already be under it, so the swap into
/// the real view is invisible and the worktree simply finishes loading behind a conversation that
/// is already on screen. An earlier version drew only the message with a spacer above it, which
/// bottom-anchored the bubble into the corner of an otherwise empty pane.
///
/// Nothing in the composer card is interactive — there is nothing yet to interact with — but it is
/// made inert with `allowsHitTesting`, never `disabled`, so no control dims and then un-dims on the
/// swap. Its rail, route caption and toggles come from `PendingNewChat`, which captured them from
/// the composer at send.
struct NewChatPreparingView: View {
    let pending: PendingNewChat
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.controlActiveState) private var controlActiveState
    @AppStorage(SubmitKeyMode.storageKey)
    private var submitKeyRaw = SubmitKeyMode.modifierSends.rawValue

    /// Measured height of the floating card, so the transcript reserves the same tail beneath its
    /// last row that the real one does — see `SessionDetailView.transcriptTailInset`.
    @State private var composerCardHeight: CGFloat = 0
    /// Bindings the inert `ChatInputField` needs. Never written: the field can't be reached.
    @State private var draft = ""
    @State private var fieldHeight = ChatInputField.restingHeight

    // Mirrors of `SessionDetailView`'s layout constants. Duplicated rather than shared because
    // they are that view's private geometry; if they move there, they move here.
    private static let transcriptInset: CGFloat = 28
    private static let transcriptFontSize: CGFloat = 15
    private static let transcriptBottomPadding: CGFloat = 36
    private static let contentMaxWidth: CGFloat = 720
    private static let sendButtonWidth: CGFloat = 28
    private static let intelligenceStackLift: CGFloat = 7
    private static let intelligenceCaptionBottomInset: CGFloat = 3
    private static let intelligenceCaptionSpacing: CGFloat = -5
    private static let composerControlFont: Font = .subheadline

    private var projectName: String {
        store.projectSummary(pending.projectID)?.name ?? "Project"
    }
    private var failed: Bool { pending.failure != nil }
    private var nvrsionActive: Bool { store.project(pending.projectID)?.nvrsionActive == true }
    private var submitMode: SubmitKeyMode { SubmitKeyMode(rawValue: submitKeyRaw) ?? .modifierSends }
    /// The composer accent, swapping to the orchestra gold when the send was orchestrated —
    /// exactly the rule `SessionDetailView.composerAccent` follows.
    private var composerAccent: Color {
        pending.orchestra ? AppTheme.orchestra : palette.accent
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ZStack(alignment: .bottom) {
                transcript
                composerCard
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Header

    /// Matches `SessionDetailView.header` — same fonts, same 12pt padding, same inner surface — so
    /// the swap into the real chat doesn't shift the title or the pane's top edge. The status line
    /// reads what the real header will read a moment later: the session is born `.provisioning`.
    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(pending.title).font(.headline)
                HStack(spacing: 6) {
                    Circle()
                        .fill(failed ? palette.attention : palette.status(.provisioning))
                        .frame(width: 7, height: 7)
                    Text(failed ? "Couldn’t start" : SessionStatus.provisioning.displayName)
                        .font(.caption).foregroundStyle(.secondary)
                    Text("· \(projectName)")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            // The rename control's footprint, so the header's trailing edge doesn't change when
            // the real one arrives. Inert: there is no session to rename yet.
            Image(systemName: "pencil")
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .background(DetailSurface(layer: .inner))
    }

    // MARK: - Transcript

    /// The message where the transcript will put it: top of the column, 14pt down from the divider,
    /// in the same centered 720pt measure at the same 15pt size — followed by the same working
    /// indicator the real transcript shows while the opening turn is in flight.
    private var transcript: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                messageBubble
                status
            }
            .font(.system(size: Self.transcriptFontSize))
            .frame(maxWidth: Self.contentMaxWidth, alignment: .leading)
            .padding(.horizontal, Self.transcriptInset)
            .padding(.top, 14)
            .padding(.bottom, Self.transcriptBottomPadding + composerCardHeight)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The user's own words, styled as the transcript's user bubble (`UserMessageBubble`) so the
    /// message doesn't visibly re-render when the real transcript takes over.
    @ViewBuilder
    private var messageBubble: some View {
        if !pending.message.isEmpty {
            HStack {
                Spacer(minLength: 40)
                Text(pending.message)
                    .lineSpacing(4)
                    .foregroundStyle(AppTheme.primaryText)
                    .lineLimit(UserMessageDisplay.collapsedLineLimit)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(palette.accent.opacity(0.22), in: .rect(cornerRadius: 10))
            }
        }
        if pending.attachmentCount > 0 {
            // Only the count: the previews resolve against a worktree that doesn't exist yet.
            HStack {
                Spacer(minLength: 40)
                Text(pending.attachmentCount == 1
                    ? "1 attachment" : "\(pending.attachmentCount) attachments")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.top, 3)
        }
    }

    /// The transcript's trailing row. "Working…" is verbatim what the real transcript shows once
    /// the swap lands on a turn whose last event is the user's own message, so the line doesn't
    /// change words as the views trade places. A failure replaces it in the same spot rather than
    /// snapping the pane back to the dashboard with a transient toast.
    @ViewBuilder
    private var status: some View {
        if let failure = pending.failure {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(palette.attention)
                Text(failure)
                    .font(.callout).foregroundStyle(.secondary)
                Button("Dismiss") { store.clearPendingNewChat() }
                    .buttonStyle(.link)
            }
            .padding(.top, 4)
        } else {
            WorkingIndicator(text: "Working…")
        }
    }

    // MARK: - Composer

    /// A faithful, inert copy of `SessionDetailView`'s floating composer: the same glass shell in
    /// the same column, carrying the settings the send was made with. It exists so the pane has a
    /// bottom while the worktree is cut — without it the transcript has nothing to sit above, which
    /// is what made a single short message read as floating in the corner.
    private var composerCard: some View {
        composerContents
            .fixedSize(horizontal: false, vertical: true)
            .background(inactiveGlassScrim, in: .rect(cornerRadius: 16))
            .glassEffect(.regular.tint(ComposerGlass.tint(colorScheme)), in: .rect(cornerRadius: 16))
            .contentShape(.rect(cornerRadius: 16))
            .shadow(color: .black.opacity(0.18), radius: 12, x: 0, y: 4)
            .frame(maxWidth: Self.contentMaxWidth, alignment: .leading)
            .padding(.horizontal, Self.transcriptInset)
            .frame(maxWidth: .infinity)
            .padding(.bottom, 12)
            // Inert, not disabled: `disabled` would dim every control here and un-dim it on the
            // swap, which is the flicker this whole view exists to avoid.
            .allowsHitTesting(false)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { composerCardHeight = $0 }
    }

    private var composerContents: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                // The branch doesn't exist until the worktree is cut, so this shows the same "—"
                // the real composer shows for a session whose metadata hasn't loaded.
                if nvrsionActive {
                    HStack(spacing: 4) {
                        Image(systemName: "infinity").font(.caption)
                        Text("nvrsion")
                    }
                    .font(.callout)
                    .foregroundStyle(composerAccent)
                } else {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.triangle.branch")
                        Text("—")
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.trailing, Self.sendButtonWidth + 8)
            HStack(alignment: .bottom, spacing: 8) {
                ChatInputField(
                    text: $draft, placeholder: "Message the agent…", submitMode: submitMode,
                    isEnabled: true, height: $fieldHeight, onSend: { _ in },
                    onIntelligenceStep: nil)
                    .frame(height: fieldHeight)
                    .padding(8)
                    .background(AppTheme.composerFill, in: .rect(cornerRadius: 8))
                actionColumn
            }
            controlsRow
                .padding(.top, -3)
                .font(.callout)
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 4)
    }

    /// The Stop glyph, which is exactly what the real column shows on arrival: the chat is busy
    /// with its opening turn and the draft is empty, so there is nothing to send.
    private var actionColumn: some View {
        VStack(spacing: 6) {
            Image(systemName: "stop.circle.fill").font(.title2)
            Divider()
            PromptStashDropButton(canStash: false, onStash: {})
        }
        .frame(width: Self.sendButtonWidth)
    }

    private var controlsRow: some View {
        HStack(alignment: .preparingControlRow, spacing: 8) {
            controlPill("Auto", systemImage: pending.auto ? "bolt.fill" : "bolt.slash", on: pending.auto)
            if pending.auto && pending.autoShip && !nvrsionActive {
                controlPill("Ship", systemImage: "shippingbox.fill", on: true)
            }
            ComposerAttachButton(isEnabled: true) { _ in }
            Spacer()
            if pending.fastMode {
                FastModeControl(
                    presentation: FastModePresentation(
                        enabled: true, model: pending.model, orchestra: pending.orchestra),
                    accent: composerAccent
                ) { _ in }
            }
            VStack(alignment: .leading, spacing: Self.intelligenceCaptionSpacing) {
                IntelligenceSlider(
                    level: .constant(pending.intelligenceLevel ?? .balanced),
                    orchestraTier: .constant(pending.orchestra ? .orchestra : nil),
                    // The rail locks itself once a chat runs Orchestra; everywhere else it is live
                    // in the real composer, so it draws live here too.
                    enabled: !pending.orchestra,
                    orchestraAvailable:
                        store.projectSummary(pending.projectID)?.isNucleicControlled == true,
                    animationsSettled: false)
                // The route the send resolved to — or the same skeleton the real composer shows
                // when the classifier hadn't finished choosing one yet.
                IntelligenceRoutePreview(
                    model: FastMode.runModel(for: pending.model, fastMode: pending.fastMode),
                    effort: pending.effort,
                    isPending: pending.model == nil,
                    idleLevel: pending.intelligenceLevel)
            }
            .padding(.top, -Self.intelligenceStackLift)
            .padding(.bottom, Self.intelligenceCaptionBottomInset)
            .alignmentGuide(.preparingControlRow) { $0[VerticalAlignment.center] }
            PromptStashBox(accent: composerAccent, appliesSettings: false, onPull: { _ in })
                .frame(width: Self.sendButtonWidth)
        }
    }

    /// The flat Auto/Ship pills — no fill, no border, the accent carrying the state (see
    /// `SessionDetailView.autoToggle`).
    private func controlPill(_ title: String, systemImage: String, on: Bool) -> some View {
        Label(title, systemImage: systemImage)
            .foregroundStyle(on ? composerAccent : Color.secondary)
            .font(Self.composerControlFont)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .fixedSize()
    }

    /// The same compensation the real composer makes for the glass's flat, light inactive
    /// appearance in dark mode — see `SessionDetailView.inactiveGlassScrim`.
    private var inactiveGlassScrim: Color {
        guard controlActiveState != .key, colorScheme == .dark else { return .clear }
        return .black.opacity(0.42)
    }
}

/// The stand-in's copy of the composer control row's optical alignment: the rail and its caption
/// publish their aggregate center, and the single-line pills beside them sit a few points above
/// geometric center so their ink meets it. Same values as `SessionDetailView`'s, which is private
/// to that file.
private extension VerticalAlignment {
    private struct PreparingControlRowAlignment: AlignmentID {
        static func defaultValue(in context: ViewDimensions) -> CGFloat {
            context[VerticalAlignment.center] + 4
        }
    }
    static let preparingControlRow = VerticalAlignment(PreparingControlRowAlignment.self)
}
