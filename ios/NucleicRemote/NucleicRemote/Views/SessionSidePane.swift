import SwiftUI
import HydrangeaProtocol

// MARK: - Chat side pane
//
// On a window with room (an open iPhone Duo, an iPad) the chat's reference panels — the diff, the
// worktree files, the plan, the subagents, the pull request — open BESIDE the transcript instead
// of as a sheet that hides it. Side by side is always chat + pane (the sessions sidebar collapses
// while the pane is up — `NavigationModel.openSidePane`), never three columns, and the pane has
// its own Close button and one toggle between side by side and full screen.
//
// Why our own split rather than `.inspector` or `ArrangementView`: the chat lives inside a
// `NavigationSplitView` detail (Apple's `ArrangementView` may not be nested in one), and an
// inspector can neither be taken full screen nor line its boundary up with the fold. A plain
// two-column layout inside the detail does both, and keeps the chat view alive underneath so its
// scroll position and composer survive opening, expanding and closing the pane.
//
// WHICH panel is up is `NavigationModel.presentedPanels` — one value shared by the sheet and the
// pane presentations — so folding / unfolding only changes how the same panel is drawn.

// MARK: Panel presentation environment

/// How a panel's content is being presented — as a sheet (it brings its own navigation bar and a
/// Done button) or in the side pane (the pane's header carries Close and the expand toggle).
enum PanelPresentation: Equatable {
    case sheet, pane
}

private struct PanelPresentationKey: EnvironmentKey {
    static let defaultValue = PanelPresentation.sheet
}

extension EnvironmentValues {
    var panelPresentation: PanelPresentation {
        get { self[PanelPresentationKey.self] }
        set { self[PanelPresentationKey.self] = newValue }
    }
}

// MARK: Toolbar helpers shared by the chat's sheets

/// The Done button of a sheet: a `Label` (title + symbol — a text-only item can never go into a
/// vertical bar), pinned so it is the last thing a cramped bar folds away. Hidden in the side
/// pane, whose own header has Close.
struct PanelDoneToolbar: ToolbarContent {
    var body: some ToolbarContent {
        ToolbarItem(placement: .primaryPinned) { PanelDoneButton() }
            .primaryActionPriority()
    }
}

struct PanelDoneButton: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Button { dismiss() } label: { Label("Done", systemImage: "checkmark") }
    }
}

extension View {
    /// Apple recommends turning the vertical bar off on a sheet whose toolbar is a single button:
    /// the bar would be a lone Done in a side column. A no-op before iOS 27.1.
    @ViewBuilder
    func singleActionSheetToolbar() -> some View {
        if #available(iOS 27.1, *) {
            toolbarVerticalBehavior(.disabled)
        } else {
            self
        }
    }
}

// MARK: Reserved-region helpers for splits

extension ReservedLayout {
    /// Active crease bands that cross `frame` (global coordinates) top to bottom — the places a
    /// pane boundary or a wide custom control must not straddle. A crease along the top or bottom
    /// edge of the frame, or one that does not span most of its height, is not a column crease.
    func creaseBands(crossing frame: CGRect) -> [CGRect] {
        divisions
            .map(\.paddedFrame)
            .filter {
                $0.minX > frame.minX && $0.maxX < frame.maxX && $0.intersects(frame)
                    && $0.height >= frame.height * 0.5
            }
            .sorted { $0.minX < $1.minX }
    }

    /// The physical left / right gutters that keep a wide custom control (the chat bar) inside the
    /// widest stretch of `frame` an active crease leaves clear. Zero on a window with no crease.
    func clearGutters(for frame: CGRect) -> (left: CGFloat, right: CGFloat) {
        guard frame.width > 0 else { return (0, 0) }
        let segments = clearHorizontalSegments(in: frame)
        guard let best = segments.max(by: { ($0.upperBound - $0.lowerBound) < ($1.upperBound - $1.lowerBound) })
        else { return (0, 0) }
        return (max(0, (best.lowerBound - frame.minX).rounded()),
                max(0, (frame.maxX - best.upperBound).rounded()))
    }
}

// MARK: Split geometry (pure)

/// How a container is divided between the chat and its side pane.
enum PaneSplit {
    struct Result: Equatable {
        var chatWidth: CGFloat
        var gap: CGFloat
        var paneWidth: CGFloat
    }

    /// Divide `container` (global coordinates) between a chat on the leading side and a pane on
    /// the trailing side. Normally an even split (never giving the chat less than
    /// `PaneBudget.minChatWidth` or the pane less than `minSidePaneWidth`). When a column crease
    /// crosses the container and both halves are big enough, the boundary IS the crease: the chat
    /// is one page of the fold and the pane the other, and nothing straddles the fold.
    static func compute(container: CGRect, creases: [CGRect], rtl: Bool) -> Result {
        let width = container.width.rounded()
        let gap = PaneBudget.paneGap
        let minChat = PaneBudget.minChatWidth
        let minPane = PaneBudget.minSidePaneWidth

        for crease in creases {
            let leftWidth = (crease.minX - container.minX).rounded()
            let rightWidth = (container.maxX - crease.maxX).rounded()
            let chatWidth = rtl ? rightWidth : leftWidth
            let paneWidth = rtl ? leftWidth : rightWidth
            if chatWidth >= minChat, paneWidth >= minPane {
                return Result(chatWidth: chatWidth, gap: (width - chatWidth - paneWidth).rounded(),
                              paneWidth: paneWidth)
            }
        }
        let room = max(0, width - gap)
        let pane = max(minPane, min((room / 2).rounded(), room - minChat))
        return Result(chatWidth: max(0, room - pane), gap: gap, paneWidth: pane)
    }
}

// MARK: The split container

/// Lays the chat column out beside (or, expanded, under) the side pane. `container` is the
/// detail's frame in global coordinates, measured by the caller.
///
/// The chat keeps one width in both side-by-side and expanded modes — expanding only covers it
/// with the pane — so the transcript is never relaid out by the toggle, and its width changes
/// only when the pane opens or closes (without animating the transcript's text through a dozen
/// intermediate widths).
struct ChatPaneLayout<Chat: View, Pane: View>: View {
    let container: CGRect
    let showsPane: Bool
    let expanded: Bool
    /// With the bars vertical, the navigation bar's row (the system's sidebar toggle) holds nothing
    /// over the pane; the card extends up under it by this much (its height). Zero otherwise.
    var barRowHeight: CGFloat = 0
    @ViewBuilder var chat: Chat
    @ViewBuilder var pane: Pane

    // The strip above the pane. With the bars VERTICAL the navigation bar's row holds only the
    // system's sidebar toggle (and the chat's title) over the CHAT column — an ~66 pt strip above the
    // pane with nothing in it. A pane HEADER with buttons must not be moved up INTO that row: the
    // system bar draws above app content, so it is washed out by the bar's edge effect and its Close /
    // expand buttons stop receiving taps (tried on an iOS 27.1 Duo simulator, and reverted).
    // The fix keeps every control out of that zone: Close and Full Screen are real toolbar items
    // (`SessionDetailView.paneToolbar` — the system's own buttons, in the vertical bar), so the pane
    // needs no tappable control up there, and the card simply extends under the empty part of the row
    // (`barRowHeight`), its title centred in it level with the chat's header. With the bars
    // horizontal the row is a real bar carrying the same toolbar items and the card sits under it.
    @Environment(\.reservedLayout) private var layout
    @Environment(\.layoutDirection) private var layoutDirection

    private var split: PaneSplit.Result? {
        guard showsPane, container.width > 0 else { return nil }
        return PaneSplit.compute(
            container: container, creases: layout.creaseBands(crossing: container),
            rtl: layoutDirection == .rightToLeft)
    }

    var body: some View {
        let split = split
        let covered = split != nil && expanded
        ZStack(alignment: .topLeading) {
            chat
                .frame(width: split?.chatWidth)
                .frame(maxWidth: split == nil ? .infinity : nil, maxHeight: .infinity, alignment: .leading)
                // The transcript is never animated through intermediate widths.
                .animation(nil, value: split)
                .allowsHitTesting(!covered)
                .accessibilityHidden(covered)
                // Fully hidden while the pane covers it: the composer's drop shadow otherwise
                // showed as a grey smudge below the pane card's inset.
                .opacity(covered ? 0 : 1)
            if let split {
                // The pane is a rounded card inset from the window's top, bottom and trailing
                // edges (the padding is inside the width, so the split geometry — and the crease
                // alignment — is unchanged); the gap to the chat is the split's own.
                pane
                    .padding(.top, PaneStyle.inset)
                    .padding(.bottom, PaneStyle.inset)
                    .padding(.trailing, PaneStyle.inset)
                    .padding(.leading, expanded ? PaneStyle.inset : 0)
                    .frame(width: expanded ? container.width : split.paneWidth)
                    .frame(maxHeight: .infinity)
                    .ignoresSafeArea(.container, edges: barRowHeight > 0 ? .top : [])
                    // Expanded, the pane stands over the whole chat: the page colour behind the
                    // card's inset keeps the chat from showing through the margin.
                    .background { if expanded { Color(.systemBackground) } }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .transition(.move(edge: .trailing))
                    .zIndex(1)
            }
        }
        .animation(.snappy(duration: 0.28), value: showsPane)
        .animation(.snappy(duration: 0.28), value: expanded)
        .onChange(of: covered) { _, nowCovered in
            // The chat is hidden: put its keyboard away rather than leaving it over the pane.
            if nowCovered {
                UIApplication.shared.sendAction(
                    #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            }
        }
    }
}

/// The pane's chrome: a title over the panel's content, on a rounded card.
///
/// **Close and the side-by-side ⇄ full-screen toggle are NOT drawn here.** They are real toolbar
/// items of the chat (`SessionDetailView.paneToolbar`): in the vertical bar of a Duo, or in the
/// navigation bar when the bars are horizontal. A button drawn by the pane itself inside the
/// navigation bar's row is washed out and loses its taps (see `ChatPaneLayout`); one that is a
/// toolbar item is the system's own, whatever sits beneath it.
struct SidePaneChrome<Content: View>: View {
    let title: String
    let systemImage: String
    /// The height of the navigation bar's row, when the card extends up under it (the bars are
    /// vertical and there is nothing else in that row over the pane): the title is centred in that
    /// strip so it lines up with the chat's own header. Zero where the pane sits below a bar.
    var barRowHeight: CGFloat = 0
    /// Extra room at the title's leading end for the system's sidebar toggle, which floats over the
    /// bar row at the window's leading edge while the sidebar is hidden and the pane covers the whole
    /// detail (full screen); in side-by-side the pane starts to its right and needs none.
    var leadingClearance: CGFloat = 0
    @ViewBuilder var content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PaneStyle.cornerRadius, style: .continuous)
        VStack(spacing: 0) {
            Label(title, systemImage: systemImage)
                .font(.headline)
                .labelStyle(PaneTitleLabelStyle())
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 18 + leadingClearance).padding(.trailing, 14)
                .frame(height: max(48, barRowHeight - PaneStyle.inset), alignment: .center)
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // The pane is a card, not a hard-edged column: the same continuous rounding as the other
        // surfaces, a hairline edge, and an inset from the display (see `ChatPaneLayout`) so its
        // corners follow the screen's. Content is clipped to it, so nothing inside has a square
        // corner against the rounded edge.
        .background(Color(.systemBackground), in: shape)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 1))
        .environment(\.panelPresentation, .pane)
    }
}

/// Pane metrics: one corner radius for the card (concentric with the rounded display corners at the
/// 8 pt inset), shared with `ChatPaneLayout`.
enum PaneStyle {
    static let cornerRadius: CGFloat = 28
    /// The card's distance from the window's top, trailing and bottom edges.
    static let inset: CGFloat = 8
}

/// A pane title: an accent glyph in a fixed-width column, then the title — so every panel's title
/// starts at the same x whatever its symbol.
private struct PaneTitleLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.icon.foregroundStyle(Palette.accent).frame(width: 22, alignment: .leading)
            configuration.title
        }
    }
}

// MARK: - View state hoisted out of the chat view

/// What the chat screen's view-local state would lose when a fold / unfold remounts it, kept in a
/// plain store keyed by session (or approval) so the rebuilt view picks it up again. Deliberately
/// NOT observable — the views copy the values into their own `@State` on mount and write changes
/// back — so storing never invalidates anything. The navigation model discards a chat's entries
/// when the chat is genuinely left (`NavigationModel.sessionDidDisappear`).
@MainActor
final class ChatViewStateStore {
    static let shared = ChatViewStateStore()

    /// Per-session state.
    final class Chat {
        /// Files / photos staged for the next follow-up.
        var attachments: [StagedAttachment] = []
        var attachmentsOverflowed = false
        /// The diff panel's selected file.
        var diffSelectedFile: String?
        /// Where the transcript was parked: the first visible row, and whether it followed the end.
        var scrollAnchorRow: String?
        var scrolledToBottom = true
        /// NUCLEIC_DETAIL_TAB's offline preview opens the diff once, not at every remount.
        var appliedDemoPanel = false
        /// The Files panel's pushed folders / file, so the pane ⇄ sheet move reopens in place.
        var filesPath: [FilesRoute] = []
        /// Unsaved edits in the Files editor, by worktree-relative path.
        var fileEdits: [String: String] = [:]
    }

    /// Answers half-entered on an `AskUserQuestion` card.
    struct QuestionAnswers: Equatable {
        var selected: [String: Set<String>] = [:]
        var otherActive: [String: Bool] = [:]
        var otherText: [String: String] = [:]
        var step = 0
    }

    /// A plan-review card's in-progress revision.
    struct PlanRevision: Equatable {
        var revising = false
        var feedback = ""
    }

    private var chats: [SessionID: Chat] = [:]
    private var questions: [ApprovalID: (session: SessionID, value: QuestionAnswers)] = [:]
    private var revisions: [ApprovalID: (session: SessionID, value: PlanRevision)] = [:]

    func chat(_ id: SessionID) -> Chat {
        if let existing = chats[id] { return existing }
        let created = Chat()
        chats[id] = created
        return created
    }

    func questionAnswers(for approval: ApprovalRequest) -> QuestionAnswers {
        questions[approval.id]?.value ?? QuestionAnswers()
    }

    func setQuestionAnswers(_ value: QuestionAnswers, for approval: ApprovalRequest) {
        questions[approval.id] = (approval.sessionID, value)
    }

    func planRevision(for approval: ApprovalRequest) -> PlanRevision {
        revisions[approval.id]?.value ?? PlanRevision()
    }

    func setPlanRevision(_ value: PlanRevision, for approval: ApprovalRequest) {
        revisions[approval.id] = (approval.sessionID, value)
    }

    func discard(_ id: SessionID) {
        chats[id] = nil
        questions = questions.filter { $0.value.session != id }
        revisions = revisions.filter { $0.value.session != id }
    }
}
