import SwiftUI
import AppKit
import NucleicCore
import NucleicProjection
import OSLog

/// Transcript + approval bar + integrate/discard controls for the open session
/// (UX_MACOS "Session detail").
struct SessionDetailView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    /// Whether this window is key. The composer's glass drops to a flat, bright material when it
    /// isn't, which `inactiveGlassScrim` compensates for.
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.openURL) private var openURL
    /// Panel layout for the session's side panels.
    @Environment(PanelLayoutStore.self) private var panels
    @State private var integrating = false
    /// Presents `OpenPullRequestSheet` for the open session — the Git menu's "Open Pull
    /// Request…" alternative to a direct merge (UX_MACOS Integration flow).
    @State private var openingPullRequest = false
    /// The peer owner's Autoship card the open sheet came from, so the owner retires it once the
    /// pull request exists. (A local card retires itself when the chat carries the PR.)
    @State private var pullRequestSuggestionID: String?
    /// The composer card whose action is on its way to a peer chat's owner.
    @State private var routingCard: String?
    /// The immutable export behind the explicit transcript-report consent sheet. Kept separate
    /// from ordinary file export: this action sends content off-device to Nucleic's private R2.
    @State private var sessionReport: SessionReportAttachment?
    @State private var preparingSessionReport = false
    /// In-flight flag for the nvrsion trunk promotion ("Integrate") action, mirroring
    /// `integrating` for the per-session merge — disables the button while it runs.
    @State private var promoting = false
    @State private var draft = ""
    /// Mesh composer streaming bookkeeping for `draft`: the text this composer last took from
    /// the mesh (so a draft consumed elsewhere clears only what came from there, never what the
    /// user has typed since), the same text held for one update as the echo to swallow (adopting
    /// the shared draft must not stream it straight back out and lock every other device), and
    /// which chat those refer to (this view serves them all in turn).
    @State private var meshDraft: String?
    @State private var meshDraftEcho: String?
    @State private var meshDraftSession: SessionID?
    /// Avoid repeating the full-draft override regex across the composer's many derived
    /// properties on every keystroke. Reference-backed and deliberately unobserved.
    @State private var modelOverrideCache = ComposerModelOverrideCache()
    /// Files/images staged in the composer (attach button, paste, or drag) to send with the
    /// next message; materialized into the worktree on send (see `send()`).
    @State private var attachments: [ComposerAttachment] = []
    /// True while a file/image drag hovers the composer, to light up the drop zone.
    @State private var composerDropTargeted = false
    @State private var composerHeight = ChatInputField.restingHeight
    /// Measured height of the send/stash action column. Below this height the field's own frame
    /// (with its padding) would be shorter than the column, so the row switches to top alignment —
    /// otherwise bottom alignment would push the column's top above the field's, overflowing the
    /// send button above the text entry (see the `HStack` this feeds below).
    @State private var composerActionColumnHeight: CGFloat = 0
    /// Measured height of the floating bottom cluster — the pending approval card, when there is
    /// one, plus the composer — which hovers over the transcript on Liquid Glass rather than
    /// sitting in the layout beneath it. The transcript reserves this much scroll content below
    /// its last message (see `transcriptTailInset`) and anchors its bottom fade to it, so both
    /// track the cluster as it grows with a taller draft, queued messages, or an approval.
    @State private var floatingComposerHeight: CGFloat = 0
    /// Height of the always-visible composer controls below the reveal slot. Keeping this separate
    /// lets the slot use only the remainder of the cluster's ceiling, so a giant popup scrolls
    /// while the message field and its controls remain pinned on-screen.
    @State private var composerChromeHeight: CGFloat = 128
    @State private var renaming = false
    /// Orchestra workers are hidden sessions, so their persisted lock lifecycle is polled into the
    /// parent composer. This survives the lock reconciler folding the queue entry onto the
    /// supervisor (the holder of record), which otherwise makes a worker's waiting popup vanish.
    @State private var workerLockWaits: [WorkerLockWaitPresentation] = []
    /// Drives the composer's orchestra glow, which announces the mode when you switch a chat into
    /// orchestra and then retires once you've actually run a turn under it — a permanent halo
    /// would just be noise. `orchestraGlowSession` ties the flags to the open chat so switching
    /// chats re-arms the announcement; `orchestraTurnStarted`/`orchestraTurnElapsed` track a turn
    /// beginning and then finishing under orchestra (enabling it mid-turn doesn't count — orchestra
    /// only affects the *next* turn).
    @State private var orchestraGlowSession: SessionID?
    @State private var orchestraTurnStarted = false
    @State private var orchestraTurnElapsed = false
    /// Branch names for the open session's project, populated for the autoship
    /// destination picker inside `shipControl`.
    @State private var shipBranches: [String] = []
    /// The user message awaiting a "revert to here" confirmation (its canonical `seq`).
    @State private var revertSeq: UInt64?
    /// Round 6h (H3-D171): "Open in Terminal" is waiting for the user's answer to the warning that the chat's agent can
    /// change the folder's git settings (shown only for a chat whose worktree lies inside an agent-writable root).
    /// Round 6i (T6h-17): the folder the menu was used on, captured when it was chosen: the dialog opens exactly that
    /// folder, whichever chat is selected by the time it is answered. Nil: no question is pending.
    @State private var terminalPath: String?
    /// Live scroll-position tracking for the transcript, updated by
    /// `onScrollGeometryChange`. True while the user is parked at (within a hair of) the
    /// bottom, so live output keeps following; once they scroll up it flips false,
    /// following stops, and the jump-to-bottom chevron appears. Starts true — a freshly
    /// opened chat is anchored at the bottom.
    @State private var isScrolledToBottom = true
    /// The live phase of the transcript scroll. Content growth and bottom-anchor re-pins also
    /// change scroll geometry, so distance alone cannot tell a real user scroll from layout.
    /// Only an interactive/decelerating phase is allowed to disengage following (see
    /// `scrollableTranscript`), which prevents streaming text from flipping the gate itself.
    @State private var transcriptScrollPhase: ScrollPhase = .idle
    /// The scroll geometry reduced to the only thresholds that affect bottom following. Keeping
    /// the region (instead of the continuously-changing point distance) makes a long swipe update
    /// SwiftUI state only as it crosses a boundary, and lets a newly-started drag apply the latest
    /// geometry even when content growth crossed that boundary before the gesture began.
    @State private var transcriptBottomRegion: TranscriptScrollFollowPolicy.Region = .atBottom
    /// True from an explicit jump (chevron / send) until geometry confirms arrival at the
    /// bottom. Scroll-phase and geometry callbacks are independently scheduled; without this
    /// latch, a stale deceleration reading can land after the jump and immediately disengage
    /// following again.
    @State private var jumpingToTranscriptBottom = false
    /// Memoizes the last transcript projection across body re-evaluations (see
    /// `projectedTranscript`); a reference box so it survives the value-type view's re-inits.
    @State private var projectionCache = ProjectionCache()
    /// The exact store revision most recently projected by the off-main worker. This observable
    /// edge wakes the Markdown/first-layout tasks after the cache's unobserved value is installed.
    @State private var transcriptProjectionReadyToken: ProjectionToken?
    /// Bumped to force a scroll to the bottom (e.g. when the user sends a message),
    /// overriding the at-bottom gate.
    @State private var scrollToBottomRequest = 0
    /// True for a short window right after a chat opens, while its transcript runs its
    /// first layout passes. Scroll-follow and prose-reflow animations are suppressed
    /// during this window so a freshly opened chat *snaps* to the bottom in one pass
    /// instead of easing/oscillating into place as the initial measurements settle —
    /// the tiny up-and-down jitter on open. Cleared a few frames after the open.
    @State private var transcriptSettling = true
    /// Live width of the chat column, captured from `body`'s outer VStack. The transcript
    /// eases its width changes across a horizontal window resize (see the `.animation` in
    /// `scrollableTranscript`), keyed to its own GeometryReader width. The composer, dividers,
    /// and approval bars sit outside that reader, so they need the same live width to ease in
    /// lockstep — otherwise they snap straight to the window edge while the transcript trails
    /// behind, and the two look horizontally disconnected mid-drag. This mirrors that width so
    /// `chatColumn` can key an identical animation off it.
    @State private var columnWidth: CGFloat = 0
    /// Gates the transcript's visibility on open: false from the moment a chat opens until its
    /// transcript has loaded and its initial layout has pinned to the bottom, then flipped true to
    /// reveal it in one shot. The bottom anchor settles over a few layout passes; holding the
    /// view invisible across them means a freshly opened chat *appears* already at the tail with
    /// no on-screen scroll/jitter, instead of visibly snapping into place over those first frames.
    @State private var transcriptRevealed = false
    /// The session whose long-history list has been explicitly pinned to the final sentinel after
    /// its first real tail chunk mounted. This is separate from the passive bottom-follow state:
    /// the first native-list layout can otherwise stop at the last message while later log/status
    /// rows are still resolving below it.
    @State private var transcriptInitialBottomPinnedSessionID: SessionID?
    /// Total scroll-content height of the open transcript, tracked live from the scroll
    /// view's geometry. The reveal above waits for this to stop changing (the initial layout
    /// and async tool-summary lines grow it for a beat after open), so the chat is shown only
    /// once it has truly come to rest at the bottom — never mid-settle.
    @State private var transcriptContentHeight: CGFloat = 0
    /// The session whose first-paint Markdown has been loaded into `MarkdownText`'s in-memory
    /// caches. First layout is gated on this edge as well as AppStore's history-ready edge. Long
    /// histories need only their visible tail here; their top-level persisted snapshot follows.
    @State private var markdownReadySessionID: SessionID?
    /// Projection version whose immediately visible Markdown was actually warmed. A later streamed
    /// revision can introduce a cold tail even though the session-level first-paint gate remains
    /// satisfied, so render-cost attribution must not treat the whole session as warm forever.
    @State private var markdownReadyProjectionVersion: Int?
    /// One observable edge for the opportunistic length-sidecar load. The actual lookup table lives
    /// in the unobserved projection cache so recording each row does not invalidate the whole List.
    @State private var transcriptLengthCacheReadySessionID: SessionID?
    /// The most recent hydration token whose top-level Markdown completed the continuous
    /// off-main warm pass. Consulted through `covers(_:)`, not equality: completed warmth
    /// keeps rows on the synchronous-mount fast path across streaming appends and segment
    /// boundary shifts, and is invalidated only by a session switch, a revert, or paged-in
    /// older history. Individual visible rows still become ready in local row state, avoiding
    /// a full transcript invalidation for every two-row chunk.
    @State private var transcriptMarkdownReadyHydrationToken: TranscriptSegmentHydrationToken?
    @AppStorage(TranscriptDisplay.showDebugKey) private var showDebugLines = false
    @AppStorage(TranscriptDisplay.showLockEventsKey) private var showLockEvents = true
    @AppStorage(SubmitKeyMode.storageKey) private var submitKeyRaw = SubmitKeyMode.modifierSends.rawValue
    /// Whether the service-status pill shows here (it always shows on home); "Only on home
    /// view" hides it from the chat composer.
    @AppStorage(StatusIndicatorVisibility.storageKey) private var statusVisibilityRaw = StatusIndicatorVisibility.everywhere.rawValue
    /// Override: under "Only on home view", still surface the pill here when this chat's model's
    /// provider has an active incident (see `showsStatusIndicator`).
    @AppStorage(StatusIndicatorVisibility.chatIncidentOverrideKey) private var showStatusInChatOnIncident = true
    /// Intelligence routing: on by default; the Settings toggle restores the manual
    /// Model + Effort menus. A routed chat snapshots its recorded purpose when opened —
    /// typing later turns never reclassifies it — while this local level mirrors the
    /// in-session slider and re-resolves the next turn on release.
    @AppStorage(ModelCatalog.intelligenceSliderEnabledKey) private var intelligenceSliderEnabled = true
    @State private var sliderIntelligenceLevel = IntelligenceLevel.fallback
    @State private var sliderIntelligenceLevelPreview: IntelligenceLevel?
    @State private var sliderOrchestraSelected = false
    @State private var sliderOrchestraPreview: Bool?
    @State private var lockedRoutedPurpose = PromptPurpose.general
    /// Local-only purpose watcher for the live composer. It reuses the new-chat service's
    /// debounce/cache machinery but is constrained to heuristic + bundled Core ML: Context Switch
    /// never wakes AFM, a CLI, or the network merely because the user is typing.
    @State private var contextSwitchPurposeService: PromptPurposeService?
    /// Optimistic pair chosen from the labels. It keeps both words instant while the session
    /// mutation crosses an actor or the mesh; the persisted session remains authoritative.
    @State private var sliderManualModel: String?
    @State private var sliderManualEffort: String?
    /// Rail state displaced temporarily by typed `/override:` syntax. Deleting the token restores
    /// it; sending consumes the saved state because the concrete pair becomes the chat's choice.
    @State private var preComposerOverrideIntelligenceLevel: IntelligenceLevel?
    @State private var preComposerOverrideOrchestraSelected: Bool?
    /// The corresponding optimistic pair for a rail-driven route. Kept distinct so quota,
    /// stashing, and the “automatic routing” menu state do not mistake latency for a manual pin.
    @State private var sliderRoutedModel: String?
    @State private var sliderRoutedEffort: String?
    /// The chat the composer last set itself up for — distinct from the *seed*, which reruns
    /// whenever this chat's record arrives (see `railSeedIdentity`). The once-per-chat work
    /// (orchestra glow, Context Switch's watcher) keys off this so a late-arriving record
    /// re-derives the rail without also restarting them.
    @State private var railSetupSession: SessionID?

    private var submitMode: SubmitKeyMode { SubmitKeyMode(rawValue: submitKeyRaw) ?? .modifierSends }

    /// Include every eligibility edge in the debounce identity. That makes an already-typed draft
    /// classify as soon as a turn becomes idle or an approval clears, and retracts a draft offer
    /// immediately when provenance, status, or the kill switch moves the other way.
    private var contextSwitchDraftClassificationTaskID: String {
        let prompt = composerModelOverride?.promptText(in: draft) ?? draft
        let approval = store.openApprovals.first?.id.rawValue ?? "none"
        let parts = [
            session?.id.rawValue ?? "none",
            String(PromptPurposeService.normalizedHash(prompt)),
            session?.status.rawValue ?? "none",
            session?.routedPurpose ?? "none",
            session?.routedLevel.map(String.init) ?? "none",
            String(session?.contextSwitchMuted ?? false),
            String(store.contextSwitchEnabled),
            approval,
            store.openHostID ?? "local",
            store.openTranscriptReadySessionID?.rawValue ?? "loading",
            String(composerModelOverride != nil),
            String(contextSwitchPurposeService != nil),
        ]
        return parts.joined(separator: ":")
    }

    /// Width reserved for the send button, so the bottom controls row can be
    /// inset to line up with the text field's trailing edge.
    private let sendButtonWidth: CGFloat = 28

    /// Horizontal breathing room between transcript text and the column edges, and
    /// the base prose size — chat is for reading, so it gets generous margins and a
    /// larger default than the macOS 13pt body.
    private let transcriptInset: CGFloat = 28
    private let transcriptFontSize: CGFloat = 15
    /// Room beneath the last response, before the composer / approval bar. Rendered
    /// as a trailing spacer (see `transcript`) so it's part of the scrollable content.
    private let transcriptBottomPadding: CGFloat = 36
    /// Depth of the gradient that dissolves the transcript as it slides under the floating
    /// composer, and how far past the card's top edge the prose is fully gone. Together they
    /// place the fade: fully drawn just above the card, dissolving well into it.
    ///
    /// The overlap carries most of the weight. Taking the prose to nothing right at the card's
    /// top edge left a blank band under the glass — with nothing behind it to refract, the card
    /// read as an opaque slab rather than a window. Letting the dissolve run deep into the card
    /// keeps something there to see through, so the glass looks like glass.
    private let transcriptFadeDepth: CGFloat = 64
    private let transcriptFadeOverlap: CGFloat = 52

    /// Scroll-content room beneath the last response: the base breathing room plus the measured
    /// height of the glass cluster the transcript now scrolls under, so the tail of a conversation
    /// comes to rest clear above the composer instead of behind it.
    private var transcriptTailInset: CGFloat {
        transcriptBottomPadding + floatingComposerHeight
    }

    /// Caps the transcript to a word-processor-style measure, centered in the
    /// viewport, so prose lines stay a comfortable length on wide windows instead of
    /// running edge to edge.
    private let contentMaxWidth: CGFloat = 720

    private var session: Session? { store.openSession }

    /// Whether the open session's project is governed by nvrsion (shared trunk). When it is,
    /// every session edits and lands into the one `nucleic/trunk` and the real branch only moves
    /// by project-level promotion — so a per-session branch indicator and a redirectable merge
    /// destination are meaningless, and both are hidden in the composer.
    private var nvrsionActive: Bool {
        session.flatMap { store.project($0.projectID) }?.nvrsionActive == true
    }

    /// Auto state for the composer: the session's own toggle. Nucleic Control chats start with
    /// Auto on, but the user can turn it off like anywhere else.
    private var autoOn: Bool { session?.auto ?? false }

    /// An archived chat is read-only: the composer is dimmed and inert, its messages
    /// can't be reverted, and the send button is replaced by Unarchive (see `composer`).
    private var isArchived: Bool { session?.archived ?? false }

    /// Orchestra workers are owned by their supervising chat. Their transcript is useful to
    /// inspect, but sending into it or changing its per-chat controls would bypass the supervisor
    /// that created and coordinates it. Worker detail therefore gets a read-only notice in place
    /// of the ordinary composer (see `workerReadOnlyBottomCluster`).
    private var isWorkerChat: Bool { session?.spawnedBySessionID != nil }

    /// This chat's shared composer draft as another device left it (mesh composer streaming) —
    /// being edited there right now, or settled and waiting to be picked up here.
    private var sharedComposerDraft: ComposerTypingState? {
        guard let id = session?.id else { return nil }
        return store.composerTypingBySession[id]
    }

    /// Another device is editing this chat's composer right now. While present, this composer is
    /// locked, the incoming draft streams into the field itself, and a small "is typing" bar
    /// names the typer; it unlocks when that device stops (`sharedComposerDraftChanged`).
    private var remoteTyping: ComposerTypingState? {
        sharedComposerDraft.flatMap { $0.editing ? $0 : nil }
    }

    // Effective concrete values (never shows "Default"): the session's override, or
    // the app default. Selecting a value sets a concrete override.
    private var effectiveModel: String { session?.model ?? store.defaultModel ?? ModelCatalog.fallbackModel }
    private var effectiveEffort: String {
        let raw = ModelCatalog.clampedEffort(
            session?.effort ?? store.defaultEffort ?? ModelCatalog.fallbackEffort,
            for: effectiveModel, codexPro: store.isCodexPro)
        // Orchestra requires Nucleic Control; if the session's project isn't under control, fall
        // back to its underlying level so the menu never shows it active where it can't run.
        if ModelCatalog.isOrchestra(raw), !isControlProject {
            return OrchestrationMode.resolvedEffort(raw) ?? ModelCatalog.fallbackEffort
        }
        return raw
    }

    /// Session context-window occupancy: the most recent turn's *final-call* input
    /// (`contextInputTokens`) against the model's window. Not the summed token fields —
    /// those accumulate across an agentic turn's many calls and overflow the window.
    /// Nil until a turn reports per-call usage.
    private var contextUsage: ContextWindowUsage? {
        let used = projectionCache.value.metadata.contextInputTokens
        guard let used, used > 0 else { return nil }
        // Orchestra (an active supervisor or a spawned worker) always runs Claude at 1M, so the
        // meter measures against the same window the run compacts at.
        let orchestra = isWorkerChat || ModelCatalog.isOrchestra(effectiveEffort)
        return ContextWindowUsage(
            usedTokens: used,
            windowTokens: ModelCatalog.contextWindow(for: effectiveModel, orchestra: orchestra))
    }

    /// The composer's Compact button action. Nil for a chat another device owns: its controller,
    /// and so its context, lives there.
    private var compactAction: (() -> Void)? {
        guard store.openHostID == nil, let id = session?.id else { return nil }
        return { Task { await store.compactSession(id) } }
    }

    /// Whose subscription quota the composer pill reports. Inferred from the effective model —
    /// the model picker doubles as the backend selector, so switching a chat to a GPT SKU should
    /// switch the pill to Codex usage even before the session's recorded backend catches up —
    /// falling back to that recorded backend for SKUs the catalog doesn't map.
    private var quotaBackend: BackendID? { BackendID.forModel(effectiveModel) ?? session?.backend }

    var body: some View {
        let _ = UIUpdateCounters.hit(.sessionDetailBody)
        VStack(spacing: 0) {
            header
            Divider()
            // The transcript owns the whole pane below the header; the approval card and the
            // composer float over its bottom edge on Liquid Glass, so the conversation reads
            // *through* them instead of stopping at an opaque strip ruled off by a divider.
            // Nothing is hidden by the arrangement: the scroll content reserves the cluster's
            // measured height (`transcriptTailInset`), so the tail still rests above the glass,
            // and everything that scrolls under it dissolves into the pane (`transcriptBottomFade`)
            // rather than sliding under the card's edge as a sharp half-legible line.
            GeometryReader { geometry in
                ZStack(alignment: .bottom) {
                    transcript
                    if isWorkerChat {
                        workerReadOnlyBottomCluster
                    } else {
                        floatingBottomCluster(
                            maxHeight: min(
                                Self.floatingComposerMaxHeight,
                                max(0, geometry.size.height - Self.floatingComposerBottomInset)))
                    }
                }
            }
        }
        // Mirror the column's live width so the composer/divider/approval column (which live
        // outside the transcript's GeometryReader) can ease their width in lockstep with the
        // transcript during a horizontal window resize — keeping them horizontally locked
        // instead of snapping ahead while the transcript's eased reflow trails behind.
        // ui-s2 item 2 (redundant geometry writes): assign only when the width differs, so a
        // re-delivered identical width writes no @State and re-evaluates nothing.
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            if UIUpdateCounters.changed(columnWidth, width) { columnWidth = width }
        }
        .onChange(of: store.openSessionID) { _, id in
            transcriptSettling = true
            transcriptRevealed = false
            transcriptInitialBottomPinnedSessionID = nil
            transcriptContentHeight = 0
            isScrolledToBottom = true
            transcriptScrollPhase = .idle
            transcriptBottomRegion = .atBottom
            jumpingToTranscriptBottom = false
            markdownReadySessionID = nil
            markdownReadyProjectionVersion = nil
            transcriptProjectionReadyToken = nil
            transcriptLengthCacheReadySessionID = nil
            projectionCache.resetProjection()
            projectionCache.resetChunkHydration()
            transcriptMarkdownReadyHydrationToken = nil
        }
        // Point the composer at whichever chat is on screen: seed the Intelligence rail from that
        // chat's own routing facts, re-arm the orchestra glow (a fresh chat — or a switch back to
        // one that already ran an orchestra turn — starts the announcement over), and give Context
        // Switch a watcher scoped to it. Keyed on `railSeedIdentity` rather than the open id alone
        // so the seed also runs when the chat's record lands after the open; the glow and the
        // watcher belong to the chat itself, so they stay behind the `railSetupSession` gate.
        .onChange(of: railSeedIdentity, initial: true) { _, _ in
            // Once per chat: re-arm the orchestra glow and hand Context Switch a fresh watcher.
            if railSetupSession != store.openSessionID {
                railSetupSession = store.openSessionID
                orchestraGlowSession = store.openSessionID
                orchestraTurnStarted = false
                orchestraTurnElapsed = false
                contextSwitchPurposeService = PromptPurposeService(
                    intelligence: store.intelligence,
                    modelClassifier: store.purposeModelClassifier,
                    escalation: nil,
                    classificationScope: .localOnly)
            }
            seedIntelligenceRail()
        }
        // Context Switch classifies only after the session/controller eligibility gate passes.
        // The id-keyed task is cancelled and restarted across edits, chat changes, status changes,
        // approvals, routing provenance changes, and the rollout toggle. The service separately
        // filters cosmetic edits, so punctuation fixes refresh the captured draft without paying
        // for another classifier pass.
        .task(id: contextSwitchDraftClassificationTaskID) {
            guard let sessionID = session?.id,
                  let service = contextSwitchPurposeService
            else { return }
            let prompt = composerModelOverride?.promptText(in: draft) ?? draft
            guard composerModelOverride == nil else {
                await store.contextSwitchDraftChanged("", verdict: nil, for: sessionID)
                return
            }
            guard await store.contextSwitchDraftIsEligible(sessionID) else { return }

            guard service.prepareDraftChange(prompt) else {
                await store.contextSwitchDraftChanged(
                    prompt, verdict: service.verdict, for: sessionID)
                return
            }
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            let verdict = await service.draftChanged(prompt)
            guard !Task.isCancelled else { return }
            await store.contextSwitchDraftChanged(prompt, verdict: verdict, for: sessionID)
        }
        .onChange(of: composerModelOverride?.selection) { old, selection in
            sliderIntelligenceLevelPreview = nil
            sliderOrchestraPreview = nil
            if let selection {
                if old == nil {
                    preComposerOverrideIntelligenceLevel = sliderIntelligenceLevel
                    preComposerOverrideOrchestraSelected = sliderOrchestraSelected
                }
                sliderOrchestraSelected = false
                sliderIntelligenceLevel = closestSessionIntelligenceLevel(
                    toModel: selection.model,
                    effort: selection.effort,
                    purpose: routedPurpose)
            } else if old != nil {
                if let previous = preComposerOverrideIntelligenceLevel {
                    sliderIntelligenceLevel = previous
                }
                if let previousOrchestra = preComposerOverrideOrchestraSelected {
                    sliderOrchestraSelected = previousOrchestra
                }
                preComposerOverrideIntelligenceLevel = nil
                preComposerOverrideOrchestraSelected = nil
            }
        }
        // A non-nil routing purpose can arrive after a mirrored session's first paint. Adopt it
        // once, but deliberately ignore nil when a manual pick clears routing provenance so the
        // session's original purpose remains locked for any later rail movement.
        .onChange(of: session?.routedPurpose, initial: true) { _, raw in
            guard let raw, let purpose = PromptPurpose(rawValue: raw) else { return }
            lockedRoutedPurpose = purpose
            reconcileSessionSelections()
        }
        // The rail can be moved from ANOTHER device — a phone's `setSessionIntelligence` re-routes
        // here and rewrites this session's `routedLevel`. Without this the bar only ever seeded
        // itself on `openSessionID` change, so a level set from the phone updated the chat's model
        // while this rail stayed visibly parked on the old stop.
        //
        // Deliberately skipped while a pointer is on the rail (`…LevelPreview != nil`): the user's
        // own gesture outranks a concurrent remote edit, and the release commits over it anyway. A
        // local move needs no special case — it writes the level first and the host echoes the same
        // value back, so this re-seed is a no-op for it.
        .onChange(of: session?.routedLevel) { _, raw in
            guard sliderIntelligenceLevelPreview == nil,
                  let raw, let recorded = IntelligenceLevel(rawValue: raw),
                  recorded != sliderIntelligenceLevel
            else { return }
            sliderIntelligenceLevel = recorded
            clearSessionManualSelection()
            clearSessionRoutedSelection()
        }
        .onChange(of: session?.model) { _, _ in reconcileSessionSelections() }
        .onChange(of: session?.effort) { _, _ in reconcileSessionSelections() }
        .onChange(of: isOrchestra) { _, selected in
            sliderOrchestraSelected = selected
            if selected {
                clearSessionManualSelection()
                clearSessionRoutedSelection()
                sliderIntelligenceLevelPreview = nil
                sliderIntelligenceLevel = .max
            }
        }
        // Retire that glow once a turn has run start-to-finish under orchestra: arm on an orchestra
        // turn beginning, extinguish when it ends. Guarded to the open chat so a trailing status
        // change from a chat we just left can't touch the new one's glow.
        .onChange(of: isBusy) { _, busy in
            guard orchestraGlowSession == store.openSessionID else { return }
            if busy {
                if isOrchestra { orchestraTurnStarted = true }
            } else if orchestraTurnStarted {
                orchestraTurnElapsed = true
            }
        }
        // While a turn is in flight, keep the shared-container download indicator fresh so the
        // working row can attribute a slow first response to the sandbox still downloading. Cheap
        // (one actor hop, no I/O); polls only while busy and refreshes once on the way out to clear
        // a stale value. Restarts whenever `isBusy` flips.
        .task(id: isBusy) {
            await store.refreshContainerDownload()
            while isBusy && !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                await store.refreshContainerDownload()
            }
        }
        // The workers of a run that finished before this launch never get a controller, so their
        // spend never streams through the store. Fold their transcripts once when the chat opens
        // so the header's token count covers the whole run, not just the turns taken since.
        // Asked of every chat the same way: the worker set comes from the projection, so a peer's
        // supervisor is folded by the same call. Nothing of a peer's is read off this disk — those
        // transcripts aren't here — so the fold simply finds nothing and the readout stays own-only.
        .task(id: store.openSessionID) {
            guard let id = store.openSessionID else { return }
            await store.refreshWorkerTokenTallies(for: id)
        }
        // A worker's lock notes are persisted on its own hidden transcript. Poll only while this
        // local chat has an active Orchestra wave; one second is prompt enough for an informational
        // blocker and avoids turning every streamed event into parent-view bookkeeping.
        .task(id: store.openSessionID) {
            while !Task.isCancelled {
                await refreshWorkerLockWaits()
                try? await Task.sleep(for: .seconds(1))
            }
        }
        // Projection/coalescing is the last whole-history operation between canonical events and
        // render chunks. Keep it entirely off the main actor; a full authoritative replacement can
        // then take as long as it needs without freezing the already-visible startup tail.
        .task(id: transcriptProjectionWorkToken, priority: .userInitiated) {
            await refreshTranscriptProjection()
        }
        // Warm the exact top-level Markdown installed by the store without making a long history's
        // entire parse snapshot part of first paint. A virtualized transcript warms only its tail,
        // reveals immediately, then continues backward through the rest off-main; the native list
        // won't construct those older rows until they approach the viewport. Short transcripts
        // retain the all-before-layout path because their eager stack needs every row. A turn
        // transition refreshes the top-level durable snapshot without hiding an open chat.
        .task(id: MarkdownPrewarmToken(
            session: store.openSessionID,
            historyReady: store.openTranscriptAvailableSessionID,
            transcriptVersion: store.openTranscriptVersion,
            projectionReadyVersion: transcriptProjectionReadyToken?.version,
            busy: isBusy))
        {
            guard let sessionID = store.openSessionID,
                  store.openTranscriptAvailableSessionID == sessionID,
                  let projectionReady = transcriptProjectionReadyToken,
                  projectionReady == currentProjectionToken
            else { return }
            let projection = projectedTranscript()
            let usesVirtualizedLayout = projection.usesVirtualizedLayout

            if markdownReadySessionID != sessionID {
                if usesVirtualizedLayout {
                    // Warm only Markdown directly rendered by the newest bounded segment. A
                    // collapsed subagent/tool row can own thousands of descendants; traversing
                    // those here made one nominally tiny chunk take seconds. Older top-level
                    // segments follow at background priority after visible chunks are ready.
                    let tailSegment = projection.segments.last
                    let tailItems = tailSegment.map {
                        Array(projection.items[$0.range])
                    } ?? []
                    let tail = Self.markdownForMount(
                        in: tailItems,
                        cardPresentations: projection.cardPresentations)
                    _ = await MarkdownText.prewarm(
                        tail, sessionID: sessionID, diskAccess: .memoryOnly)
                    guard !Task.isCancelled, store.openSessionID == sessionID else { return }
                    // The tail row seeds its own local readiness from this completed warm-up.
                    // No root-level mounted set is mutated: one dictionary write per chunk forced
                    // SwiftUI to rebuild the complete long-history List during rapid scrolling.
                    markdownReadySessionID = sessionID
                    markdownReadyProjectionVersion = projectionReady.version
                    // The top-level snapshot is a separate, reveal-keyed task below. Returning is
                    // important: even collecting all body strings is an O(history) main-actor walk
                    // and must not sneak back into the first-paint critical path.
                    return
                } else {
                    // Eager top-level layout is small, but any one collapsed tool/subagent row may
                    // own a massive nested stream. Only its header mounts now; descendants remain
                    // cold until their independently paginated disclosure is opened.
                    let bodies = Self.markdownForMount(
                        in: projection.items,
                        cardPresentations: projection.cardPresentations)
                    _ = await MarkdownText.prewarm(
                        bodies, sessionID: sessionID, diskAccess: .memoryOnly)
                    guard !Task.isCancelled, store.openSessionID == sessionID else { return }
                    markdownReadySessionID = sessionID
                    markdownReadyProjectionVersion = projectionReady.version
                    return
                }
            }
            // Once visible, both layout modes use the background-priority snapshot task below.
            // Keeping whole-history collection out of this user-initiated task is essential for a
            // transcript whose apparent single tool row contains a very large nested stream.
            return
        }
        // Finish the durable Markdown snapshot only after text is on screen and a live turn is not
        // producing revisions. Long histories also wait for the continuous top-level pass. This
        // keeps disk snapshot reconstruction out of both first paint and rapid streaming/scrolling;
        // the `busy` edge starts one exact refresh when the turn settles.
        .task(id: MarkdownSnapshotRefreshToken(
            session: store.openSessionID,
            historyReady: store.openTranscriptReadySessionID,
            projectionReadyVersion: transcriptProjectionReadyToken?.version,
            busy: isBusy,
            revealed: transcriptRevealed,
            segmentsHydrated: transcriptMarkdownReadyHydrationToken), priority: .background)
        {
            guard transcriptRevealed,
                  !isBusy,
                  let sessionID = store.openSessionID,
                  store.openTranscriptReadySessionID == sessionID,
                  markdownReadySessionID == sessionID,
                  transcriptProjectionReadyToken == currentProjectionToken
            else { return }
            let projection = projectedTranscript()
            let virtualized = projection.usesVirtualizedLayout
            guard !virtualized
                    || transcriptMarkdownReadyHydrationToken
                        == transcriptSegmentHydrationToken(for: projection)
            else { return }
            let items = projection.items
            let cardPresentations = projection.cardPresentations
            let bodies = await Task.detached(priority: .background) {
                Self.markdownForMount(
                    in: items, cardPresentations: cardPresentations)
            }.value
            guard !Task.isCancelled, store.openSessionID == sessionID else { return }
            _ = await MarkdownText.prewarm(bodies, sessionID: sessionID)
        }
        .toolbar {
            // Every item in this group sits on the trailing end of the unified toolbar, directly
            // over the channel banner's tint on a non-release build — `.channelBannerHeader()`
            // turns each white so it stays legible there, and is a no-op on a shipping release
            // (where the header carries no banner color). It replaces the Git menu's old
            // unconditional `.tint(.white)`, which was wrong on exactly that release build.
            ToolbarItemGroup {
                // No Stop item here: the composer's own stop-circle already interrupts the
                // running turn, and status refreshes itself, so the toolbar stays uncluttered.
                if let session, let project = store.project(session.projectID) {
                    BuildRunControls(
                        project: project,
                        workingDirectory: session.worktreePath,
                        compact: true)
                    .channelBannerHeader()
                }
                Menu {
                    if nvrsionActive {
                        // Whole-trunk promote blocks while any chat in this project is mid-turn —
                        // squashing a half-written trunk out from under a running agent would land
                        // partial work. The per-chat promote below only waits on *this* chat.
                        let chatsRunning = session.map { store.isAnySessionRunning(in: $0.projectID) } ?? false
                        let thisChatRunning = session?.status.hasTurnInFlight ?? true
                        Section("nvrsion") {
                            // Ship just this chat's landed work — no need to wait for a long-running
                            // sibling to finish (NVRSION §6, per-session promotion).
                            Button("Integrate this chat → \(nvrsionPromoteTarget)") {
                                Task { await promoteSession() }
                            }
                            .disabled(promoting || thisChatRunning)
                            Button("Integrate trunk → \(nvrsionPromoteTarget)") {
                                Task { await promoteTrunk() }
                            }
                            .disabled(promoting || chatsRunning)
                        }
                    }
                    Section("Merge into \(targetBranch)") {
                        Button("Squash & merge") { Task { await integrate(.squash) } }
                        Button("Merge commit") { Task { await integrate(.merge) } }
                        Button("Rebase & fast-forward") { Task { await integrate(.rebase) } }
                    }
                    Section {
                        Button("Open Pull Request…", systemImage: "arrow.up.right.square") {
                            beginPullRequest(suggestionID: nil)
                        }
                        .disabled(session == nil || (session?.status.hasTurnInFlight ?? true)
                            || !canAnswerOpenCards)
                        .help((session?.status.hasTurnInFlight ?? false)
                            ? "This chat's turn is still running — open a pull request once it finishes."
                            : "Open a pull request on GitHub for this chat's branch instead of merging directly.")
                    }
                    Section {
                        // Round 6h (H3-D171): a chat whose worktree lies inside an agent-writable root asks first (a terminal
                        // whose prompt shows git information runs git there with settings the agent can write); an exempt
                        // repository opens at once, as before. No answer (no worktree folder): asks.
                        // Round 6i (T6h-17): no worktree folder, no dialog and no Terminal; the folder is read once, here, and
                        // that path is what the dialog and `openInTerminal(_:)` use.
                        Button("Open in Terminal", systemImage: "terminal") {
                            guard let path = session?.worktreePath else { return }
                            if OpenInTerminalCaution.needsConfirmation(
                                insideAgentWritableRoot: store.hostGitIgnoresRepositoryRoutes(root: path)
                            ) {
                                terminalPath = path
                            } else {
                                openInTerminal(path)
                            }
                        }
                        Button("Reveal in Finder", systemImage: "folder") { revealInFinder() }
                    }
                    Section {
                        Button("Copy Branch Name", systemImage: "arrow.triangle.branch") {
                            copyToClipboard(session?.branch, note: "Copied branch name: \(session?.branch ?? "")")
                        }
                        Button("Copy Worktree Path", systemImage: "doc.on.doc") {
                            copyToClipboard(session?.worktreePath, note: "Copied worktree path")
                        }
                    }
                    // The owner holds the chat's locks, so a peer-owned chat offers Release when
                    // its owner takes the verb — the same button, routed to whichever Mac owns it.
                    if store.ownerRouter.ownerSupports(store.openHostID, { $0.canReleaseLocks }) {
                        Section {
                            Button("Release File Locks", systemImage: "lock.open") {
                                Task {
                                    // The transcript note is the owner's to write; a routed
                                    // release lands on the owner's lock table only.
                                    guard await store.releaseOpenSessionLocks() == .local else { return }
                                    await store.noteToOpenSession(
                                        "Released file locks — agents waiting on these files can proceed.",
                                        icon: "lock.open")
                                }
                            }
                            .help("Clear this chat's hold on its changed files so other agents waiting on them can proceed. "
                                + "Use if a lock persists after the work stalls; the lock re-arms once this chat merges or edits again.")
                        }
                    }
                } label: {
                    Label("Git", systemImage: "arrow.triangle.branch")
                }
                .disabled(integrating)
                .help(AppStore.gitMenuHelp)
                .channelBannerHeader()
                Button { Task { await prepareSessionReport() } } label: {
                    Label("Report a Problem", systemImage: "exclamationmark.bubble")
                }
                .disabled(preparingSessionReport)
                .help("Send this chat to Blakeslee Research to investigate a problem")
                .channelBannerHeader()
                Button { Task { await exportSession() } } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .help("Export the full chat (with backend/debug info) to a file")
                .channelBannerHeader()
                Button(role: .destructive) { Task { await store.discardOpenSession() } } label: {
                    Label("Discard", systemImage: "trash")
                }
                .channelBannerHeader()
            }
        }
        .sheet(isPresented: $openingPullRequest, onDismiss: { pullRequestSuggestionID = nil }) {
            pullRequestSheet
        }
        .sheet(item: $sessionReport) { attachment in
            SessionReportSheet(diagnostics: attachment.diagnostics)
        }
        .sheet(isPresented: $renaming) {
            RenameChatSheet(
                initialTitle: session?.title ?? "",
                onRename: { title in
                    Task { await store.renameOpenSession(to: title) }
                    renaming = false
                },
                onCancel: { renaming = false })
        }
        .confirmationDialog(
            "Revert to this message?",
            isPresented: Binding(get: { revertSeq != nil }, set: { if !$0 { revertSeq = nil } }),
            presenting: revertSeq
        ) { seq in
            Button("Revert & Edit", role: .destructive) { Task { await performRevert(seq) } }
            Button("Cancel", role: .cancel) { revertSeq = nil }
        } message: { _ in
            Text("This deletes this message and everything after it and rewinds the agent's "
                + "memory to before it. Your files are left unchanged. The message goes back "
                + "into the composer so you can edit and resend it.")
        }
        // Round 6h (H3-D171): the warning before "Open in Terminal" for a chat whose worktree lies inside an agent-writable
        // root. The texts are the store's (W0's); proceeding is exactly what the button did before.
        // Round 6i (T6h-17): Cancel is the Return default, not the button that opens the terminal; the dialog presents the
        // folder captured when the menu was used.
        .confirmationDialog(
            AppStore.hostGitOpenTerminalWarningTitle,
            isPresented: Binding(get: { terminalPath != nil }, set: { if !$0 { terminalPath = nil } }),
            titleVisibility: .visible,
            presenting: terminalPath
        ) { path in
            Button("Open Terminal") { openInTerminal(path) }
            Button("Cancel", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
        } message: { _ in
            Text(AppStore.hostGitOpenTerminalWarningText)
        }
    }

    /// Perform the revert and seed the composer with the reverted message for editing.
    private func performRevert(_ seq: UInt64) async {
        revertSeq = nil
        if let text = await store.revertOpenSession(toSeq: seq) {
            draft = text
        }
    }

    private var defaultModel: String { store.defaultModel ?? ModelCatalog.fallbackModel }
    private var defaultEffort: String { store.defaultEffort ?? ModelCatalog.fallbackEffort }

    /// Menu item: checkmark on the selected value, a "house" on the app default.
    @ViewBuilder
    private func choiceLabel(_ display: String, badge: String? = nil, isSelected: Bool, isDefault: Bool) -> some View {
        let title = Text(display)
            + (badge.map { Text(" \($0)").foregroundColor(.secondary) } ?? Text(""))
            + (isDefault ? Text("  (default)") : Text(""))
        if isSelected {
            Label { title } icon: { Image(systemName: "checkmark") }
        } else if isDefault {
            Label { title } icon: { Image(systemName: "house") }
        } else {
            title
        }
    }

    private var modelMenu: some View {
        Menu {
            // A chat that leaves routed mode uses this same-backend picker. The Intelligence
            // slider remains available only while routing provenance is present.
            // A session's backend is fixed at creation, so only offer same-backend models.
            ForEach(ModelCatalog.models(for: session?.backend ?? .claudeCode), id: \.self) { sku in
                Button { Task { await store.setOpenSessionModel(sku) } } label: {
                    choiceLabel(ModelCatalog.displayName(sku),
                                badge: ModelCatalog.contextBadge(for: sku),
                                isSelected: sku == effectiveModel, isDefault: sku == defaultModel)
                }
            }
        } label: {
            (Text("Model: \(ModelCatalog.displayName(effectiveModel))")
                + (ModelCatalog.contextBadge(for: effectiveModel).map { Text(" \($0)").foregroundColor(.secondary) } ?? Text("")))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .background(AppTheme.composerFill, in: .rect(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(AppTheme.composerStroke, lineWidth: 1))
        .fixedSize()
        .disabled(isOrchestra)
        .help(isOrchestra ? orchestraLockReason : "Model for the next turn")
    }

    /// Whether the next turn runs in orchestra (orchestration) mode.
    private var isOrchestra: Bool { ModelCatalog.isOrchestra(effectiveEffort) }

    /// Why the composer's Intelligence rail — and the fallback model/effort menus it replaces —
    /// are inert during an Orchestra chat. A supervisor's model is a mode-wide setting rather than
    /// a per-chat pick, and the chat's workers, worktree and write scopes were all granted for the
    /// fan-out, so the controls lock instead of silently re-pointing the supervisor mid-chat.
    /// Also spoken as the rail's unavailable reason, so dimming isn't the only thing carrying it.
    private var orchestraLockReason: String {
        "This chat runs Orchestra — its supervisor model is set in Settings › Agents and stays "
            + "fixed for the life of the chat."
    }

    /// The accent for the composer's controls: the project-type accent normally (teal, or the
    /// Nucleic Control lavender), swapped to the orchestra gold while orchestra is the active
    /// effort — so the Auto/Merge toggles and the mode badge read as "orchestra is on" together
    /// with the composer's glow and effort pill. An archived chat is inert (no glow), so it
    /// keeps the plain project accent.
    private var composerAccent: Color {
        isOrchestra && !isArchived ? AppTheme.orchestra : palette.accent
    }

    /// Whether the composer wears the orchestra glow: orchestra is the active effort, the chat
    /// isn't archived (inert), and a full turn hasn't yet elapsed under orchestra — the glow is an
    /// announcement that fades once you've run a turn with it (see the glow state above).
    private var showsOrchestraGlow: Bool {
        (sliderOrchestraPreview ?? sliderOrchestraSelected)
            && !isArchived && !orchestraTurnElapsed
    }

    /// Whether the open session's project is under Nucleic Control — the gate for Orchestra.
    /// Resolved through `projectSummary` so a Control chat on a peer Mac themes and gates
    /// identically to a local one (mesh session sync; the owner applies the real control gate).
    private var isControlProject: Bool {
        // From the store's lookups (derived beside the sidebar snapshot, same resolution as
        // `projectSummary`), so this view is invalidated by the set of Control projects
        // changing — not by every fold of the whole projection.
        session.map { store.isNucleicControlledProject($0.projectID) } ?? false
    }

    private var effortMenu: some View {
        Menu {
            ForEach(
                ModelCatalog.efforts(for: effectiveModel, codexPro: store.isCodexPro),
                id: \.self
            ) { level in
                Button { Task { await store.setOpenSessionEffort(level) } } label: {
                    choiceLabel(ModelCatalog.effortDisplayName(level),
                                isSelected: level == effectiveEffort, isDefault: level == defaultEffort)
                }
            }
            // Orchestra is an orchestration mode, not an API level — set it apart below the
            // canonical efforts (xhigh + standing consent to fan out to parallel workers).
            // Switching it affects the next turn and remains gated to Control projects. It goes
            // through the store's Orchestra verb rather than setting an effort, so entering the
            // mode here applies the supervisor model from Settings — the same pair a chat created
            // in Orchestra gets.
            Divider()
            Button { Task { await store.setOpenSessionOrchestra() } } label: {
                orchestraMenuItem(available: isControlProject)
            }
            .disabled(!isControlProject)
            .help(!isControlProject
                ? ModelCatalog.orchestraRequiresControlHelp
                : ModelCatalog.orchestraBlurb)
        } label: {
            Group {
                if isOrchestra {
                    OrchestraEffortLabel()
                } else {
                    Text("\(ModelCatalog.effortNoun(for: effectiveModel)): \(ModelCatalog.effortDisplayName(effectiveEffort))")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .background(AppTheme.composerFill, in: .rect(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(
            isOrchestra ? AnyShapeStyle(AppTheme.orchestra.opacity(0.6)) : AnyShapeStyle(AppTheme.composerStroke),
            lineWidth: 1))
        .fixedSize()
        // Locked once Orchestra is on: the mode holds for the chat's life, and its effort is the
        // supervisor's, chosen in Settings alongside the supervisor model.
        .disabled(isOrchestra)
        .help(isOrchestra ? orchestraLockReason : "Reasoning effort for the next turn")
    }

    /// The Orchestra row in the effort menu: a sparkles glyph (checkmark when selected),
    /// "Orchestra", and either "(default)", or — when unavailable because the project isn't
    /// under Nucleic Control — a grayed "Requires Nucleic Control" note.
    @ViewBuilder
    private func orchestraMenuItem(available: Bool) -> some View {
        let isDefault = ModelCatalog.isOrchestra(defaultEffort)
        Label {
            Text("Orchestra")
                + (available
                    ? (isDefault ? Text("  (default)") : Text(""))
                    : Text("  — \(ModelCatalog.orchestraRequiresControlNote)").foregroundColor(.secondary))
        } icon: {
            Image(systemName: isOrchestra ? "checkmark" : OrchestraStyle.symbol)
        }
    }

    // MARK: - Intelligence routing (in-session)

    /// Whether this chat's backend has a lane in the routing matrix. Ask the router rather than
    /// inferring from reasoning capability: Grok's backend also hosts the auto-only `grok-build`
    /// wrapper, but Grok 4.7 is a full Intelligence lane and must retain the rail in-session.
    private var backendSupportsRouting: Bool {
        guard let backend = session?.backend else { return false }
        return IntelligenceRouter.supportsInSessionRouting(on: backend)
    }

    /// The Intelligence slider replaces the classic model/reasoning pair in every in-session
    /// composer whose backend has a real routing matrix. Existing pre-routing chats place the
    /// rail at the closest match for their already-fixed pair and acquire provenance only when
    /// the user deliberately moves it.
    private var intelligenceRoutingActive: Bool {
        intelligenceSliderEnabled && backendSupportsRouting
    }

    private var recordedIntelligenceLevel: IntelligenceLevel {
        if isOrchestra { return .max }
        guard let raw = session?.routedLevel,
              let level = IntelligenceLevel(rawValue: raw)
        else {
            return closestSessionIntelligenceLevel(
                toModel: effectiveModel,
                effort: effectiveEffort,
                purpose: lockedRoutedPurpose)
        }
        return level
    }

    private var routedPurpose: PromptPurpose {
        lockedRoutedPurpose
    }

    private var degradedRoutingProviders: Set<BackendID> {
        store.degradedRoutingProviders
    }

    private func routedResolution(
        for level: IntelligenceLevel,
        purpose: PromptPurpose? = nil
    ) -> IntelligenceRouter.Resolution? {
        guard let backend = session?.backend else { return nil }
        return IntelligenceRouter.route(
            purpose: purpose ?? routedPurpose,
            level: level,
            connected: store.connectedProviders,
            backendLock: backend,
            degraded: degradedRoutingProviders,
            limits: store.intelligenceRoutingLimits,
            codexPro: store.isCodexPro,
            fallback: (
                effectiveModel,
                OrchestrationMode.resolvedEffort(effectiveEffort)
                    ?? ModelCatalog.fallbackEffort))
    }

    private var sessionIntelligenceLevelBinding: Binding<IntelligenceLevel> {
        Binding(
            get: {
                guard let selection = composerModelOverride?.selection else {
                    return sliderIntelligenceLevel
                }
                return closestSessionIntelligenceLevel(
                    toModel: selection.model,
                    effort: selection.effort,
                    purpose: routedPurpose)
            },
            set: { next in
                // An Orchestra chat's rail is locked (`orchestraLockReason`): the supervisor runs
                // the model in Settings, not a rail stop. The slider is already disabled there;
                // this keeps the binding honest for any other writer.
                guard composerModelOverride == nil, !isOrchestra else { return }
                clearSessionManualSelection()
                setOptimisticSessionRoute(for: next)
                sliderIntelligenceLevel = next
                Task { await applySessionIntelligenceLevel(next) }
            })
    }

    private var sessionOrchestraTierBinding: Binding<IntelligenceOrchestraTier?> {
        Binding(
            get: {
                composerModelOverride == nil && sliderOrchestraSelected ? .orchestra : nil
            },
            set: { tier in
                // Inert once the chat is in Orchestra — the mode holds for its life, so there is
                // no move off the node and no re-entry to make.
                guard composerModelOverride == nil, !isOrchestra else { return }
                clearSessionManualSelection()
                clearSessionRoutedSelection()
                sliderOrchestraSelected = tier != nil
                guard tier != nil else { return }
                sliderIntelligenceLevel = .max
                Task { await activateSessionOrchestra() }
            })
    }

    /// ⌘⌥↑/⌘⌥→ and ⌘⌥↓/⌘⌥← from the message field, moving the rail exactly as its own arrows do
    /// (`IntelligenceRailStep` is shared, so the Max ⇄ Orchestra half-step behaves identically).
    /// Inert in an archived chat — and in an Orchestra one — matching the rail, which is disabled
    /// in both.
    private func stepSessionIntelligence(_ delta: Int) {
        guard session != nil, !isArchived, !isOrchestra, composerModelOverride == nil else {
            return
        }
        guard let next = IntelligenceRailStep.stepped(
            from: sliderIntelligenceLevel,
            orchestraTier: sliderOrchestraSelected ? .orchestra : nil,
            delta: delta,
            orchestraAvailable: isControlProject)
        else { return }
        if let tier = next.orchestraTier {
            sessionOrchestraTierBinding.wrappedValue = tier
        } else {
            // Clearing the tier alone leaves the level untouched (its setter returns early on
            // nil), so the step off Orchestra has to state the level it lands on.
            sessionOrchestraTierBinding.wrappedValue = nil
            sessionIntelligenceLevelBinding.wrappedValue = next.level
        }
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
    }

    private func applySessionIntelligenceLevel(_ level: IntelligenceLevel) async {
        guard let resolution = routedResolution(for: level) else { return }
        guard resolution.isAvailable else {
            store.lastError = resolution.reason
            clearSessionRoutedSelection()
            sliderIntelligenceLevel = recordedIntelligenceLevel
            sliderOrchestraSelected = isOrchestra
            return
        }
        // A peer-owned chat: the owner routes the stop and records it, so the phone and every
        // other viewer see the stop this rail shows.
        if await store.setOpenSessionIntelligence(level) {
            reconcileSessionSelections()
            return
        }
        await store.setOpenSessionModel(resolution.model)
        await store.setOpenSessionEffort(resolution.effort)
        await store.setOpenSessionRoutingNote(RoutingNote(resolution))
        reconcileSessionSelections()
    }

    /// Switch this chat into Orchestra from the rail's resisted overrun.
    ///
    /// The supervisor is the one configured in Settings › Agents — *not* whatever the rail's Max
    /// stop happens to resolve to. Both facts the mode needs (model and effort) come from the
    /// store's single supervisor resolver, so a chat switched into Orchestra here runs exactly
    /// what a chat created in Orchestra runs; the rail then locks, since the model is no longer
    /// a rail stop to move.
    private func activateSessionOrchestra() async {
        guard isControlProject else { return }
        clearSessionManualSelection()
        clearSessionRoutedSelection()
        await store.setOpenSessionOrchestra()
        await store.setOpenSessionRoutingNote(RoutingNote(
            purpose: routedPurpose,
            level: .max,
            reason: "\(routedPurpose.displayName) · Orchestra — the supervisor from Settings, "
                + "with managed subagents"))
    }

    /// Whether the chat's own lane is inside a reached quota window right now — the
    /// provider as a whole, or this model's family. Used to hold a send until the user
    /// changes the Intelligence level or the window resets.
    private var sessionQuotaBlocked: Bool {
        let limits = store.intelligenceRoutingLimits
        let lane = session?.backend == .codexExec ? BackendID.codex : session?.backend
        if let lane, limits.providers.contains(lane) { return true }
        return limits.contains(model: sessionPreviewModel)
    }

    private var hasOptimisticSessionManualSelection: Bool {
        sliderManualModel != nil && sliderManualEffort != nil
    }

    private var hasOptimisticSessionRoutedSelection: Bool {
        sliderRoutedModel != nil && sliderRoutedEffort != nil
    }

    /// Existing chats cannot switch provider/backend, so only directives naming a model from the
    /// chat's current backend are recognized — including the unlisted SKUs that run on it, which
    /// the picker above deliberately omits. Invalid syntax remains ordinary prompt text.
    ///
    /// An Orchestra chat recognizes none of them: its supervisor model is fixed to the Settings
    /// choice for the chat's life, so a directive here has nothing it could do — it stays ordinary
    /// prompt text rather than silently taking over a rail that is locked for everyone else.
    private var composerModelOverride: ComposerModelOverride? {
        guard let backend = session?.backend, !isOrchestra else { return nil }
        return modelOverrideCache.value(
            in: draft,
            codexPro: store.isCodexPro,
            allowedModels: ModelCatalog.overrideModels(for: backend))
    }

    private var composerOverrideLockReason: String? {
        guard let selection = composerModelOverride?.selection else { return nil }
        return "Locked by /override: \(ModelCatalog.displayName(selection.model)) · "
            + ModelCatalog.effortDisplayName(selection.effort)
    }

    /// A missing routing note means this existing chat's concrete pair is intentionally pinned.
    /// The optimistic state covers the short interval before that persisted change arrives.
    private var sessionManualSelectionActive: Bool {
        !hasOptimisticSessionRoutedSelection
            && (composerModelOverride != nil
                || hasOptimisticSessionManualSelection
                || session?.routedPurpose == nil)
    }

    private var sessionPreviewResolution: IntelligenceRouter.Resolution? {
        routedResolution(for: sliderIntelligenceLevelPreview ?? sliderIntelligenceLevel)
    }

    private var awaitingInitialModelSelection: Bool {
        store.isAwaitingModelSelection(store.openSessionID)
    }

    private var sessionPreviewOrchestraActive: Bool {
        sliderOrchestraPreview ?? sliderOrchestraSelected
    }

    private var sessionPreviewModel: String {
        if sliderIntelligenceLevelPreview == nil,
           let model = composerModelOverride?.selection.model
        {
            return model
        }
        if sessionPreviewOrchestraActive {
            // Orchestra's supervisor is the choice in Settings, never the rail's Max stop —
            // showing the routed Max model here is what made the composer disagree with both
            // Settings and the model the chat actually ran. Once the chat is really in the mode
            // its stored model *is* that supervisor; while a drag is only previewing entry, show
            // the model it would switch to (the same thing `NewChatComposer` previews).
            if isOrchestra { return effectiveModel }
            return store.defaultSupervisorModel ?? ModelCatalog.fallbackSupervisorModel
        }
        if sliderIntelligenceLevelPreview != nil {
            return sessionPreviewResolution?.model ?? effectiveModel
        }
        if hasOptimisticSessionManualSelection, let sliderManualModel {
            return sliderManualModel
        }
        if hasOptimisticSessionRoutedSelection, let sliderRoutedModel {
            return sliderRoutedModel
        }
        return effectiveModel
    }

    /// Whether this chat gets the fast-mode control: a Claude chat, or an Orchestra whose workers may
    /// be, on an owner that takes the command.
    private var fastModeOffered: Bool {
        guard let session, session.backend == .claudeCode || isOrchestra else { return false }
        return store.ownerRouter.ownerAccepts(store.openHostID, \.fastMode)
    }

    private var fastModePresentation: FastModePresentation {
        FastModePresentation(
            enabled: session?.fastMode == true,
            model: awaitingInitialModelSelection ? nil : sessionPreviewModel,
            orchestra: sessionPreviewOrchestraActive)
    }

    /// The model the next turn actually runs, which fast mode may serve through a sibling of the pick.
    private var sessionServingModel: String {
        FastMode.runModel(
            for: sessionPreviewModel, fastMode: fastModeOffered && session?.fastMode == true)
            ?? sessionPreviewModel
    }

    private var sessionPreviewEffort: String {
        if sliderIntelligenceLevelPreview == nil,
           let effort = composerModelOverride?.selection.effort
        {
            return effort
        }
        // A chat already in the mode carries the supervisor's qualified sentinel ("orchestra:max");
        // a preview of entering it has only the bare one to show.
        if sessionPreviewOrchestraActive {
            return isOrchestra ? effectiveEffort : ModelCatalog.orchestraEffort
        }
        if sliderIntelligenceLevelPreview != nil {
            return sessionPreviewResolution?.effort ?? effectiveEffort
        }
        if hasOptimisticSessionManualSelection, let sliderManualEffort {
            return sliderManualEffort
        }
        if hasOptimisticSessionRoutedSelection, let sliderRoutedEffort {
            return sliderRoutedEffort
        }
        return effectiveEffort
    }

    /// The resolved route spoken as part of the rail's accessibility value — the same fact the
    /// subtext below it renders, carried on the control so assistive tech needn't go find it.
    private var sessionRouteAccessibilityDescription: String {
        if awaitingInitialModelSelection { return "Selecting model" }
        return "\(ModelCatalog.displayName(sessionServingModel)), "
            + "\(ModelCatalog.effortNoun(for: sessionPreviewModel)) "
            + ModelCatalog.effortDisplayName(sessionPreviewEffort)
    }

    /// The same fixed-footprint subtext as the new-chat composer, with a transparent Menu over
    /// the resolved words so becoming interactive adds no chrome, indicator, or spacing change.
    private var sessionRouteSelectionPreview: some View {
        let model = sessionPreviewModel
        let effort = sessionPreviewEffort
        return IntelligenceRoutePreview(
            model: awaitingInitialModelSelection ? nil : sessionServingModel,
            effort: awaitingInitialModelSelection ? nil : effort,
            isPending: awaitingInitialModelSelection)
            .overlay {
                if !awaitingInitialModelSelection,
                   !sessionPreviewOrchestraActive, composerModelOverride == nil {
                    Menu {
                        sessionRouteSelectionMenu(currentModel: model, currentEffort: effort)
                    } label: {
                        Rectangle()
                            .fill(.clear)
                            .contentShape(Rectangle())
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .buttonStyle(.plain)
                    .accessibilityLabel("Choose model and effort")
                    .help(sessionRouteSelectionHelp(model: model, effort: effort))
                }
            }
    }

    @ViewBuilder
    private func sessionRouteSelectionMenu(
        currentModel: String,
        currentEffort: String
    ) -> some View {
        Menu("Model: \(ModelCatalog.displayName(currentModel))") {
            ForEach(ModelCatalog.models(for: session?.backend ?? .claudeCode), id: \.self) { sku in
                Button {
                    applySessionManualSelection(model: sku, effort: currentEffort)
                } label: {
                    choiceLabel(
                        ModelCatalog.displayName(sku),
                        badge: ModelCatalog.contextBadge(for: sku),
                        isSelected: sku == currentModel,
                        isDefault: sku == defaultModel)
                }
            }
        }

        Menu(
            "\(ModelCatalog.effortNoun(for: currentModel)): "
                + ModelCatalog.effortDisplayName(currentEffort).localizedCapitalized
        ) {
            ForEach(
                ModelCatalog.efforts(for: currentModel, codexPro: store.isCodexPro),
                id: \.self
            ) { level in
                Button {
                    applySessionManualSelection(model: currentModel, effort: level)
                } label: {
                    choiceLabel(
                        ModelCatalog.effortDisplayName(level),
                        isSelected: level == currentEffort,
                        isDefault: level == defaultEffort)
                }
            }
        }

        if sessionManualSelectionActive {
            Divider()
            Button("Use Automatic Routing", systemImage: OrchestraStyle.symbol) {
                clearSessionManualSelection()
                setOptimisticSessionRoute(for: sliderIntelligenceLevel)
                Task { await applySessionIntelligenceLevel(sliderIntelligenceLevel) }
            }
        }
    }

    private func sessionRouteSelectionHelp(model: String, effort: String) -> String {
        let choice = "Next turn: \(ModelCatalog.displayName(model)) · "
            + "\(ModelCatalog.effortDisplayName(effort)). "
        if sessionManualSelectionActive {
            return choice
                + "Manually selected. Click to choose a model or effort; move the Intelligence "
                + "bar to resume routing with this chat's locked purpose."
        }
        let reason = session?.routedReason.map { "\($0). " } ?? ""
        return choice + reason
            + "This chat keeps its original purpose and does not reclassify later messages. "
            + "Click to choose a model or effort."
    }

    private func applySessionManualSelection(model: String, effort: String) {
        // The route-selection menu this comes from is already hidden while Orchestra is on, and
        // the store refuses the write; the guard keeps the optimistic slider state from showing a
        // pick that never lands.
        guard !isOrchestra else { return }
        let supportedEffort = closestSessionSupportedEffort(to: effort, for: model)
        sliderIntelligenceLevelPreview = nil
        sliderOrchestraPreview = nil
        sliderOrchestraSelected = false
        clearSessionRoutedSelection()
        sliderManualModel = model
        sliderManualEffort = supportedEffort
        sliderIntelligenceLevel = closestSessionIntelligenceLevel(
            toModel: model,
            effort: supportedEffort,
            purpose: routedPurpose)
        Task {
            await store.setOpenSessionRoutingNote(nil)
            await store.setOpenSessionModel(model)
            await store.setOpenSessionEffort(supportedEffort)
        }
    }

    private func clearSessionManualSelection() {
        sliderManualModel = nil
        sliderManualEffort = nil
    }

    private func setOptimisticSessionRoute(for level: IntelligenceLevel) {
        guard let resolution = routedResolution(for: level), resolution.isAvailable else {
            clearSessionRoutedSelection()
            return
        }
        sliderRoutedModel = resolution.model
        sliderRoutedEffort = resolution.effort
    }

    private func clearSessionRoutedSelection() {
        sliderRoutedModel = nil
        sliderRoutedEffort = nil
    }

    private func reconcileSessionSelections() {
        if sliderManualModel == effectiveModel,
           sliderManualEffort == effectiveEffort,
           session?.routedPurpose == nil
        {
            clearSessionManualSelection()
        }
        if sliderRoutedModel == effectiveModel,
           sliderRoutedEffort == effectiveEffort,
           session?.routedPurpose != nil
        {
            clearSessionRoutedSelection()
        }
    }

    /// The two halves the Intelligence rail seeds from: the chat that's open, and the record we
    /// actually hold for it. Keyed as a pair because the record can land a beat *after* the open —
    /// a mesh chat projected from a peer's summary, a chat opened before it's persisted, a cold
    /// open. Until it does there is nothing to route against (`routedResolution` resolves nothing
    /// for every level), so a seed that ran only on the open edge left the rail parked wherever the
    /// *previous* chat had it, naming a model this chat doesn't run. Watching both makes the seed
    /// re-run the moment the record arrives — and only then, since a reload that replaces the
    /// record with the same id leaves the pair unchanged.
    private var railSeedIdentity: String {
        (store.openSessionID?.rawValue ?? "none") + "|" + (session?.id.rawValue ?? "pending")
    }

    /// Point the rail — and the model · effort caption under it — at the chat that is actually on
    /// screen. Everything it touches is per-chat state, so it is safe to repeat: re-running it
    /// re-derives the same stop from the same facts.
    private func seedIntelligenceRail() {
        let purpose = session?.routedPurpose.flatMap(PromptPurpose.init(rawValue:)) ?? .general
        lockedRoutedPurpose = purpose
        if let raw = session?.routedLevel, let recorded = IntelligenceLevel(rawValue: raw) {
            sliderIntelligenceLevel = recorded
        } else {
            // No recorded stop (a chat started before routing, or with a model pinned by hand), so
            // the position is inferred from the pair. Anchor that inference on the app-wide default
            // rather than the rail's current value: the rail is still showing the chat we are
            // leaving, and letting it break ties made a chat's stop depend on what was open before
            // it — the same chat landing on different stops on different visits.
            sliderIntelligenceLevel = closestSessionIntelligenceLevel(
                toModel: effectiveModel,
                effort: effectiveEffort,
                purpose: purpose,
                anchoredAt: ModelCatalog.storedDefaultIntelligenceLevel)
        }
        sliderIntelligenceLevelPreview = nil
        sliderOrchestraSelected = isOrchestra
        sliderOrchestraPreview = nil
        clearSessionManualSelection()
        clearSessionRoutedSelection()
        preComposerOverrideIntelligenceLevel = nil
        preComposerOverrideOrchestraSelected = nil
    }

    private func closestSessionSupportedEffort(to effort: String, for model: String) -> String {
        let supported = ModelCatalog.efforts(for: model, codexPro: store.isCodexPro)
        if supported.contains(effort) { return effort }
        return supported.min {
            let lhsDistance = abs(sessionEffortRank($0) - sessionEffortRank(effort))
            let rhsDistance = abs(sessionEffortRank($1) - sessionEffortRank(effort))
            return lhsDistance == rhsDistance
                ? sessionEffortRank($0) < sessionEffortRank($1)
                : lhsDistance < rhsDistance
        } ?? ModelCatalog.clampedEffort(effort, for: model, codexPro: store.isCodexPro)
    }

    /// The rail stop whose route best reproduces a concrete `model`/`effort` pair.
    ///
    /// `anchor` breaks ties between stops that score identically on the pair itself (several stops
    /// legitimately resolve to the same model), and is also what's returned when nothing resolves
    /// at all — before the chat's record has arrived, there is no backend to route against and
    /// every candidate is skipped. It defaults to the rail's current position, which is right when
    /// the user is nudging the chat they're already looking at (a manual pick, a typed
    /// `/override:`). It is *wrong* when seeding a chat that just opened: the rail still holds the
    /// outgoing chat's stop, so anchoring there leaks the previous chat's position into this one.
    /// `seedIntelligenceRail` therefore passes a session-independent anchor.
    ///
    /// The scoring lives in the store (`AppStore.closestIntelligenceLevel`), which is also what a
    /// host uses to publish the stop of a chat with no recorded one. The phone then shows the same
    /// position this rail does.
    private func closestSessionIntelligenceLevel(
        toModel model: String,
        effort: String,
        purpose: PromptPurpose,
        anchoredAt anchor: IntelligenceLevel? = nil
    ) -> IntelligenceLevel {
        let anchor = anchor ?? sliderIntelligenceLevel
        guard let backend = session?.backend else { return anchor }
        return store.closestIntelligenceLevel(
            toModel: model, effort: effort, purpose: purpose,
            backendLock: backend, anchoredAt: anchor)
    }

    private func sessionEffortRank(_ effort: String) -> Int {
        AppStore.effortRank(effort)
    }

    /// Optical trim on the Intelligence stack. The rail's 28pt frame carries dead space above the
    /// track as well as below it; a negative top inset pulls the rail *and* its route caption up as
    /// one aggregate so the pair sits vertically centered under the text field (the eye reads the
    /// track top and caption bottom as the bounds — not the empty frame chrome). Taking the full
    /// ~10pt of upper dead space crowds the field, so this only closes enough of it to equalize
    /// the air above the track with the caption's room beneath. The caption still gets a little
    /// dedicated inset under it, where it would otherwise sit nearly on the card's bottom edge.
    /// Both values are applied to the reserved footprint as well, so its invariant height stays exact.
    private static let intelligenceStackLift: CGFloat = 7
    private static let intelligenceCaptionBottomInset: CGFloat = 3

    /// Gap between the Intelligence rail and the model·effort caption it resolves to. Negative on
    /// purpose: the rail is drawn centered in a 28pt frame sized for its 20pt nub, so it carries
    /// ~10pt of its own empty space below the track. Pulling the caption up through that dead
    /// space sets the two a few points apart optically, which is what the eye reads as spacing —
    /// a positive gap here left the pair looking detached. Shared with the reserved footprint
    /// below so the invariant height stays exact.
    private static let intelligenceCaptionSpacing: CGFloat = -5

    /// Type size for the composer's flat mode controls (Auto, Ship, its branch menu). A step down
    /// from the row's `.callout`: with the borders and fills gone these read as quiet labels
    /// rather than buttons, and the smaller size is what lets the row lose height without the
    /// words crowding each other.
    private static let composerControlFont: Font = .subheadline

    private var autoToggle: some View {
        let on = autoOn
        return Button {
            Task { await store.setOpenSessionAuto(!on) }
        } label: {
            Label("Auto", systemImage: on ? "bolt.fill" : "bolt.slash")
                .foregroundStyle(on ? composerAccent : Color.secondary)
                // Flat and tight (see `composerControlFont`): no fill, no border, and barely any
                // vertical padding — the glyph and the accent carry the state, and the hit area
                // still clears the pointer target with the horizontal inset alone.
                .font(Self.composerControlFont)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(on
            ? "Auto on: every action is approved without asking. Only questions and plan reviews still wait for you."
            : "Manual approvals: every gated tool asks first.")
    }

    /// Combined Merge toggle + destination picker, rendered as one bordered unit so the
    /// "Merge" action and where it ships read as a single control. The left half
    /// toggles autoship; once autoship is on, a divider and the destination menu slide out
    /// within the same border. The destination defaults to the project's autoship setting
    /// (the project root repo) and can be redirected to any branch — or to **Push**, which
    /// publishes this chat's own branch instead of merging; "Project default" clears the override.
    private var shipControl: some View {
        let on = session?.autoShip ?? false
        let project = session.flatMap { store.project($0.projectID) }
        // Autoship is a Nucleic Control capability. Enabling it is blocked off-control; a
        // stale "on" (persisted before this gate, or a project that left control) can still
        // be turned off, so only disable the toggle when off-control AND currently off.
        // Resolved through the projection, not `project` (this Mac's list only): on a peer-owned
        // chat `project` is nil, which would leave Ship stuck off on a remote device.
        let controlled = isControlProject
        let inheritedDestination = project?.resolvedAutoShipDestination ?? .merge(GitRef("main"))
        let inherited = Self.shipDestinationLabel(inheritedDestination)
        let override = session?.shipBranch
        let destination = (override?.isEmpty == false)
            ? ShipDestination(stored: override!) : inheritedDestination
        let current = Self.shipDestinationLabel(destination)
        return HStack(spacing: 0) {
            Button {
                Task { await store.setOpenSessionAutoShip(!on) }
            } label: {
                Label("Ship", systemImage: on ? "shippingbox.fill" : "shippingbox")
                    .foregroundStyle(on ? composerAccent : Color.secondary)
                    .font(Self.composerControlFont)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!controlled && !on)
            .help(!controlled
                ? "Autoship requires Nucleic Control — clone or move this project under Nucleic Control to enable it."
                : (on
                    ? (destination.isPush
                        ? "Autoship on: when the agent finishes, commit and push this chat's branch to its upstream — nothing is merged (keeps Auto on)."
                        : "Autoship on: when the agent finishes, squash-merge this branch into \(current) via the merge queue (keeps Auto on).")
                    : "Autoship off: finished work waits for a manual merge."))
            // macOS suppresses .help tooltips on disabled controls, so overlay an enabled,
            // transparent hit area to carry the explanation when Merge is grayed out off-control.
            .overlay {
                if !controlled && !on {
                    Color.clear
                        .contentShape(Rectangle())
                        .help("Autoship/automerge is only available for Nucleic Control projects — clone or move this project under Nucleic Control to enable it.")
                }
            }

            // The destination is redirectable only on the classic per-session-branch path. Under
            // nvrsion there is a single shared trunk promoted at the project level, so there's no
            // per-session destination to choose — show just the Merge toggle, no branch picker.
            if on && !nvrsionActive {
                // With the shared border gone, this hairline is the only thing binding Ship to
                // the branch it ships into — so it stays, trimmed to the shorter row.
                Divider().frame(height: 11)
                shipDestinationMenu(
                    inherited: inherited, override: override, destination: destination)
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }
        }
        .fixedSize()
    }

    /// How a ship destination reads in the picker: a branch name, or "Push" for the publish
    /// destination (which names no branch — see `ShipDestination`).
    static func shipDestinationLabel(_ destination: ShipDestination) -> String {
        destination.branch?.value ?? "Push"
    }

    /// Ship-destination menu nested inside `shipControl`'s shared border: the project default,
    /// **Push** (publish this chat's own branch instead of merging), then the branch list.
    private func shipDestinationMenu(
        inherited: String, override: String?, destination: ShipDestination
    ) -> some View {
        Menu {
            Button {
                Task { await store.setOpenSessionShipBranch(nil) }
            } label: {
                if override?.isEmpty != false {
                    Label("Project default (\(inherited))", systemImage: "checkmark")
                } else {
                    Text("Project default (\(inherited))")
                }
            }
            Divider()
            // Not a branch, so it sits in its own section above the branch list: this ships by
            // publishing the chat's branch rather than merging it anywhere.
            Button {
                Task { await store.setOpenSessionShipBranch(ShipDestination.pushToken) }
            } label: {
                if override == ShipDestination.pushToken {
                    Label("Push (publish this branch)", systemImage: "checkmark")
                } else {
                    Text("Push (publish this branch)")
                }
            }
            if !shipBranches.isEmpty { Divider() }
            ForEach(shipBranches, id: \.self) { name in
                Button {
                    Task { await store.setOpenSessionShipBranch(name) }
                } label: {
                    if name == override {
                        Label(name, systemImage: "checkmark")
                    } else {
                        Text(name)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: destination.isPush ? "arrow.up.circle" : "arrow.triangle.merge")
                Text(Self.shipDestinationLabel(destination))
                Image(systemName: "chevron.down").font(.caption2)
            }
            .font(Self.composerControlFont)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .help("Where autoship sends this chat: a branch it squash-merges into, or Push to publish "
            + "this chat's own branch to its upstream without merging. Defaults to the project's "
            + "autoship setting (the project root repo).")
    }

    /// Live autoship status for the open session (from the merge queue), as a header pill.
    @ViewBuilder private var shipStatusPill: some View {
        if let id = session?.id, let status = store.shipStatuses[id],
           let (text, icon) = shipStatusLabel(status, waitingFor: store.shipWaitReasons[id]) {
            // A conflict/failure is shown in the attention color so it reads as "needs
            // attention" — a conflict no longer turns autoship off, so the Merge toggle stays
            // on and this pill is the prominent in-header flag. Other statuses stay muted.
            let needsAttention: Bool = {
                switch status {
                case .conflicted, .failed: return true
                default: return false
                }
            }()
            Label(text, systemImage: icon)
                .font(.caption)
                .foregroundStyle(needsAttention ? palette.attention : .secondary)
                .help("Autoship status")
        }
    }

    /// Shown when this session chose "Wait for Access" and is queued behind another
    /// agent's lock; it clears automatically once the agent is granted and resumes.
    @ViewBuilder private var waitingForAccessPill: some View {
        if let id = session?.id, store.sessionsWaitingForAccess.contains(id) {
            Label("Waiting for access", systemImage: "hourglass")
                .font(.caption)
                .foregroundStyle(.secondary)
                .help("Queued until the conflicting work merges, then resumes automatically.")
        }
    }

    /// Compact "#N" pull-request chip in the header, once this chat has an open PR — see
    /// `SessionPullRequestChip`.
    @ViewBuilder private var pullRequestChip: some View {
        if let session, let project = store.project(session.projectID) {
            SessionPullRequestChip(session: session, project: project)
        }
    }

    /// Cumulative tokens (input + output) across every completed turn in the open
    /// session — a rough running tally of total token spend. `nil` until a turn
    /// reports usage. Summed from `turnCompleted` only (not `runFinished`, which would
    /// double-count the same turns).
    private var sessionTokens: Int? {
        projectionCache.value.metadata.sessionTokens
    }

    /// Start instant of the current/most-recent turn — the last user message in the
    /// transcript, falling back to the session's last-message timestamp. Anchors the
    /// live elapsed timer while the agent works.
    private var currentTurnStart: Date? {
        projectionCache.value.metadata.currentTurnStart ?? session?.lastUserMessageAt
    }

    /// Wall-clock duration of the most recent finished run, in milliseconds. Shown as a
    /// static elapsed time once the agent is idle.
    private var lastRunDurationMs: Int? {
        projectionCache.value.metadata.lastRunDurationMs
    }

    /// What this chat's Orchestra workers have spent, or `nil` when it has spawned none.
    ///
    /// *How many* workers there are comes from the open chat's projected tree, so a peer-owned
    /// supervisor rolls up its fan-out exactly as a local one does. What they *spent* is still this
    /// Mac's read: the wire carries no usage, so a peer's workers contribute 0 tokens until the
    /// owner publishes spend (§10, "keep the existing local source where the projection can't
    /// supply an input").
    private var workerTokens: WorkerTokenRollup? {
        if let rollup = store.openSessionPresentation.workerTokenRollup {
            return WorkerTokenRollup(workers: rollup.workers, tokens: rollup.tokens)
        }
        guard let id = session?.id else { return nil }
        return store.workerTokenRollup(for: id)
    }

    /// The header's token readout: this chat's own spend plus its workers'.
    private var tokenReadout: SessionTokenReadout? {
        SessionTokenReadout.make(own: sessionTokens, workers: workerTokens)
    }

    /// `m:ss` (or `h:mm:ss` past an hour) for an elapsed-seconds value.
    private func formatDuration(_ seconds: Int) -> String {
        let s = max(0, seconds)
        if s >= 3600 {
            return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
        }
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    /// Running token tally next to the status word — this chat's own spend plus, in an Orchestra
    /// chat, everything its workers have spent (see `SessionTokenReadout`).
    @ViewBuilder private var tokenCounter: some View {
        if let readout = tokenReadout {
            Text(readout.label)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .help(readout.help)
        }
    }

    /// Elapsed-time readout next to the status word: ticks live while the agent works,
    /// then settles on the last run's total duration once it's idle.
    @ViewBuilder private var turnTimer: some View {
        if isBusy, let start = currentTurnStart {
            TimelineView(.periodic(from: Date(), by: 1)) { context in
                Label(
                    formatDuration(Int(context.date.timeIntervalSince(start))),
                    systemImage: "clock")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .help("Elapsed time for the running turn")
            }
        } else if let ms = lastRunDurationMs {
            Label(formatDuration(ms / 1000), systemImage: "clock")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .help("Duration of the last completed run")
        }
    }

    private func shipStatusLabel(_ status: ShipStatus, waitingFor: String?) -> (String, String)? {
        switch status {
        case .queued(let position):
            return (position == 0 ? "Queued to ship" : "Queued to ship · \(position) ahead", "clock")
        case .merging:
            if let waitingFor { return ("Waiting for \(waitingFor)", "hourglass") }
            return ("Shipping…", "shippingbox")
        case .merged: return ("Shipped", "checkmark.seal")
        case .pushed(let remote, _): return ("Pushed to \(remote)", "arrow.up.circle.fill")
        case .conflicted: return ("Ship conflict", "exclamationmark.triangle")
        case .failed: return ("Ship failed", "exclamationmark.triangle")
        case .skipped: return nil
        }
    }

    /// The branch the *manual* Integrate commands merge into — `Session.shipBaseBranch`, matching
    /// `SessionController.integrate`. A "Push" ship destination doesn't redirect these: an explicit
    /// "Squash & merge" is still a merge, into the next real branch in the precedence.
    private var targetBranch: String {
        guard let session, let project = store.project(session.projectID) else { return "main" }
        return session.shipBaseBranch(in: project).value
    }

    /// Refresh the branch list backing the autoship destination picker for the open
    /// session's project.
    private func loadShipBranches() async {
        guard let session, let project = store.project(session.projectID) else {
            shipBranches = []
            return
        }
        shipBranches = await store.branches(in: project)
    }

    private var header: some View {
        HStack {
            // A worker chat is reached by clicking into it from its parent's Workers panel, and
            // it's hidden from the sidebar — so without this there is no way back out except
            // finding the parent by hand. Sits where a navigation back button would.
            if let parent = spawningParent {
                Button { store.openSession(parent) } label: {
                    Image(systemName: "chevron.backward")
                        .font(.body.weight(.medium))
                        .foregroundStyle(AppTheme.orchestra)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut("[", modifiers: .command)
                .help("Back to “\(parent.title)”")
                .accessibilityLabel("Back to parent chat")
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(session?.title ?? "Session").font(.headline)
                    if spawningParent != nil { workerBadge }
                }
                if let s = session {
                    HStack(spacing: 6) {
                        Circle().fill(palette.status(s.status, disposition: s.lastTurnDisposition))
                            .frame(width: 7, height: 7)
                        Text(s.status.label(disposition: s.lastTurnDisposition))
                            .font(.caption).foregroundStyle(.secondary)
                        tokenCounter
                        turnTimer
                        if let diff = s.diffStat, diff.filesChanged > 0 {
                            Text("· \(diff.filesChanged) files +\(diff.added) −\(diff.removed)")
                                .font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                        shipStatusPill
                        waitingForAccessPill
                        pullRequestChip
                    }
                    hydrangeaRebuildBanner(sessionID: s.id.rawValue)
                }
            }
            Spacer()
            if !isWorkerChat {
                Button {
                    renaming = true
                } label: {
                    Image(systemName: "pencil")
                }
                .buttonStyle(.plain).help("Rename chat")
            }
        }
        .padding(12)
        .background(DetailSurface(layer: .inner))
    }

    @ViewBuilder
    private func hydrangeaRebuildBanner(sessionID: String) -> some View {
        if case .rebuilding? = store.hydrangeaRebuildState[sessionID] {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(store.hydrangeaRebuildProgress[sessionID]
                    .map(HydrangeaViewerView.rebuildProgressLabel) ?? "Rebuilding from Copies…")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Cancel") { store.cancelHydrangeaRebuild(sessionID: sessionID) }
                    .buttonStyle(.borderless)
                    .font(.caption)
            }
        } else if case .needsDirectLink? = store.hydrangeaRebuildState[sessionID] {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "link.badge.plus")
                    .foregroundStyle(.orange)
                Text("Needs a direct link — this session’s Copies are only reachable over relay. Connect to a holder over LAN or tailnet to rebuild here.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// The chat that spawned this one, when the open session is an Orchestra worker
    /// (`spawnedBySessionID`). Nil for a user-started chat — which is what hides the back button
    /// and the badge everywhere else. A worker always runs on its supervisor's Mac, so the parent
    /// is looked up on the open chat's own host — the same path for a local or a peer's worker.
    private var spawningParent: SessionSummary? {
        guard let parent = session?.spawnedBySessionID else { return nil }
        // The parent comes from the open chat's snapshot (derived with it, on the chat's own
        // host): this view observes that value, which changes when the parent appears or is
        // renamed — not the whole projection, which changes on every streamed event.
        if let link = store.openSessionPresentation.workerParent, link.summary.id == parent {
            return link.summary
        }
        return store.openHostID == nil ? store.summaries.first { $0.id == parent } : nil
    }

    /// Names what this chat is, since a worker session otherwise looks like any other chat while
    /// being invisible in the sidebar and owned by a parent turn.
    private var workerBadge: some View {
        Text("Subagent")
            .font(.caption2.weight(.medium))
            .foregroundStyle(AppTheme.orchestra)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(AppTheme.orchestra.opacity(0.14), in: Capsule())
    }

    /// The immutable projection most recently delivered by `TranscriptProjectionWorker`.
    ///
    /// Returning this cache is intentionally O(1). In particular, a body evaluation must never
    /// discover a complete startup transcript and synchronously fold it on the main actor: that was
    /// the multi-second barrier after the first tail chunk. The worker task below owns all mutable
    /// projection state and advances this snapshot only after its off-main pass completes.
    private func projectedTranscript() -> TranscriptViewProjection {
        projectionCache.value
    }

    /// Inputs that define one projection result. The store version is monotonic across previews,
    /// authoritative replacement, reverts, and live tail updates; root/filter changes also require
    /// a new immutable render snapshot.
    private var currentProjectionToken: ProjectionToken {
        ProjectionToken(
            session: store.openSessionID,
            version: store.openTranscriptVersion,
            worktree: store.openTranscriptWorktreeRoot,
            projectRoot: store.openSession.flatMap { store.project($0.projectID)?.rootPath },
            showDebug: showDebugLines,
            showLock: showLockEvents)
    }

    private var transcriptProjectionWorkToken: ProjectionWorkToken {
        ProjectionWorkToken(
            projection: currentProjectionToken,
            historyAvailable: store.openTranscriptAvailableSessionID)
    }

    /// Project one canonical revision at foreground priority without occupying the main actor.
    /// Loading never parks for a scroll gesture: native-list rows are stable and off-main projection
    /// can keep advancing while AppKit handles momentum. Results from a superseded preview, filter,
    /// or session are discarded. The worker drops canceled calls before they enter the fold, so
    /// rapid preview publications do not leave a queue of obsolete whole-history passes behind.
    private func refreshTranscriptProjection() async {
        let token = currentProjectionToken
        guard let sessionID = token.session,
              store.openTranscriptAvailableSessionID == sessionID
        else { return }
        let events = store.openTranscript
        // Advanced detail is an exact canonical consumer. Ordinary rendering may seed from P5's
        // bounded settled prefix; while canonical hydration is still racing, retaining the seed
        // is preferable to blanking the already-visible transcript.
        let settledHistory = token.showDebug
            && store.openTranscriptReadySessionID == sessionID
            ? nil : store.openTranscriptSettledHistory
        let worker = projectionCache.worker
        guard let result = await worker.update(
            events: events,
            settledHistory: settledHistory,
            worktreeRoot: token.worktree,
            projectRoot: token.projectRoot,
            showDebug: token.showDebug,
            showLock: token.showLock,
            markdownCacheWarm: markdownReadySessionID == sessionID
                && markdownReadyProjectionVersion == token.version)
        else { return }
        guard !Task.isCancelled,
              store.openTranscriptAvailableSessionID == sessionID,
              currentProjectionToken == token
        else { return }
        let viewResult = TranscriptViewProjection(
            items: result.items,
            segments: result.segments,
            segmentContentRevisions: result.segmentContentRevisions,
            segmentEstimates: result.segmentEstimates,
            lockLines: result.lockLines,
            cardPresentations: result.cardPresentations,
            renderCost: result.renderCost,
            usesVirtualizedLayout: result.usesVirtualizedLayout,
            metadata: result.metadata,
            benchmarkStatistics: result.benchmarkStatistics,
            revision: TranscriptRenderRevision(
                session: token.session,
                transcriptVersion: token.version,
                firstEventSeq: events.first?.seq,
                renderedItems: result.items))
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            projectionCache.token = token
            projectionCache.value = viewResult
            transcriptProjectionReadyToken = token
        }
    }

    /// A token that changes iff `projectedTranscript`'s inputs change.
    private struct ProjectionToken: Hashable {
        let session: SessionID?
        let version: Int
        let worktree: String?
        let projectRoot: String?
        let showDebug: Bool
        let showLock: Bool
    }

    private struct ProjectionWorkToken: Hashable {
        let projection: ProjectionToken
        let historyAvailable: SessionID?
    }

    private struct TranscriptViewProjection {
        var items: [TranscriptItem]
        var segments: [TranscriptRenderSegment]
        var segmentContentRevisions: [Int: UInt64]
        var segmentEstimates: [Int: TranscriptRenderSegmentEstimate]
        var lockLines: [String: [NoteLock]]
        var cardPresentations: TranscriptCardPresentations
        var renderCost: TranscriptRenderCost
        var usesVirtualizedLayout: Bool
        var metadata: TranscriptProjectionMetadata
        var benchmarkStatistics: TranscriptRenderBenchmarkStatistics?
        /// Changes only when the projection actually rendered by this view changes.
        var revision: TranscriptRenderRevision
    }

    /// Reference box for the memoized projection. A plain (unobserved) class, so mutating it
    /// inside `body` neither triggers a re-render nor trips "modifying state during update";
    /// `@State` just keeps the same instance alive across this view's body re-evaluations.
    @MainActor
    private final class ProjectionCache {
        var token: ProjectionToken?
        var value = TranscriptViewProjection(
            items: [], segments: [], segmentContentRevisions: [:], segmentEstimates: [:],
            lockLines: [:],
            cardPresentations: .empty, renderCost: .empty, usesVirtualizedLayout: false,
            metadata: .empty,
            benchmarkStatistics: nil,
            revision: TranscriptRenderRevision(
                session: nil, transcriptVersion: 0, renderedItems: []))
        /// Single-owner mutable projection state lives on its own actor. Replacing the worker on a
        /// chat switch lets the new foreground request run immediately even if a canceled giant
        /// projection from the previous chat is still unwinding on another executor thread.
        var worker = TranscriptProjectionWorker()

        private let signposter = OSSignposter(
            subsystem: "com.nucleic", category: "transcript-performance")
        private let logger = Logger(
            subsystem: "com.nucleic", category: "transcript-performance")
        private var firstPaintSession: SessionID?
        private var firstPaintInterval: OSSignpostIntervalState?
        /// Runtime length lookup is intentionally unobserved and dictionary-backed. The former
        /// array scan plus `@State` write for every measured chunk rebuilt the entire List and
        /// approached quadratic work while scrolling through a long transcript.
        private var segmentHeights:
            [TranscriptRenderLengthContext: [TranscriptRenderSegmentIdentity: Double]] = [:]
        /// Segments whose Markdown finished a warm pass and mounted real content at least once.
        /// Row readiness used to live only in each recycled row's `@State`; when the table
        /// released a scrolled-away row, that state vanished and scrolling back re-showed the
        /// placeholder, replaying the placeholder→content height change as a visible jump.
        /// Unobserved on purpose — rows consult it while they mount, never through the List body.
        private var readySegments: Set<TranscriptRenderSegmentIdentity> = []
        private var lengthUpdatedAt: [TranscriptRenderLengthContext: Date] = [:]
        /// Per-session debounce: a streaming tail can report several intermediate heights per
        /// second. Persist only the last settled measurement, and never perform sidecar I/O on the
        /// main actor.
        private var lengthSaveTasks: [SessionID: Task<Void, Never>] = [:]

        func beginFirstPaint(session: SessionID?) {
            if let interval = firstPaintInterval {
                signposter.endInterval("TranscriptFirstPaint", interval)
            }
            firstPaintSession = session
            firstPaintInterval = session == nil
                ? nil
                : signposter.beginInterval("TranscriptFirstPaint")
        }

        func endFirstPaint(session: SessionID?) {
            guard session == firstPaintSession,
                  let interval = firstPaintInterval
            else { return }
            firstPaintInterval = nil
            firstPaintSession = nil
            signposter.endInterval("TranscriptFirstPaint", interval)
            let rows = value.items.count
            let virtualized = value.usesVirtualizedLayout
            let benchmark = TranscriptRenderBenchmarkConfiguration.current
            if benchmark.isEnabled, let stats = value.benchmarkStatistics {
                logger.info(
                    "benchmark_first_paint variant=\(benchmark.variant.rawValue, privacy: .public) projected_rows=\(stats.topLevelRowCount) rendered_rows=\(rows) virtualized=\(virtualized) render_weight=\(self.value.renderCost.totalWeight) max_row_weight=\(self.value.renderCost.maximumRowWeight) markdown_cache=\(self.value.renderCost.markdownCacheState.rawValue, privacy: .public) presentation_misses=\(self.value.renderCost.coldPresentationCount) nested_children=\(stats.nestedChildCount) max_depth=\(stats.maximumNestedDepth) tool_calls=\(stats.toolCallCount) max_group=\(stats.maximumGroupSize) visible_markdown_bytes=\(stats.visibleMarkdownBytes) card_kinds=\(stats.cardKindSummary, privacy: .public)")
            } else {
                logger.info(
                    "first_paint rows=\(rows) virtualized=\(virtualized) render_weight=\(self.value.renderCost.totalWeight) max_row_weight=\(self.value.renderCost.maximumRowWeight)")
            }
        }

        func resetProjection() {
            token = nil
            value = TranscriptViewProjection(
                items: [], segments: [], segmentContentRevisions: [:], segmentEstimates: [:],
                lockLines: [:],
                cardPresentations: .empty, renderCost: .empty,
                usesVirtualizedLayout: false, metadata: .empty,
                benchmarkStatistics: nil,
                revision: TranscriptRenderRevision(
                    session: nil, transcriptVersion: 0, renderedItems: []))
            worker = TranscriptProjectionWorker()
        }

        func resetChunkHydration() {
            for task in lengthSaveTasks.values { task.cancel() }
            lengthSaveTasks = [:]
            segmentHeights = [:]
            lengthUpdatedAt = [:]
            readySegments = []
        }

        func isSegmentReady(_ segment: TranscriptRenderSegmentIdentity) -> Bool {
            readySegments.contains(segment)
        }

        func markSegmentReady(_ segment: TranscriptRenderSegmentIdentity) {
            readySegments.insert(segment)
        }

        func installLengthLookup(_ lookup: TranscriptRenderLengthLookup) {
            segmentHeights = lookup.heights
            lengthUpdatedAt = lookup.updatedAt
        }

        func segmentHeight(
            for segment: TranscriptRenderSegmentIdentity,
            context: TranscriptRenderLengthContext
        ) -> Double? {
            if let exact = segmentHeights[context]?[segment] { return exact }
            let compatible = segmentHeights.keys
                .filter { $0.isCompatible(with: context) }
                .min { abs($0.contentWidth - context.contentWidth)
                    < abs($1.contentWidth - context.contentWidth) }
            return compatible.flatMap { segmentHeights[$0]?[segment] }
        }

        func recordSegmentHeight(
            _ height: Double,
            for segment: TranscriptRenderSegmentIdentity,
            context: TranscriptRenderLengthContext,
            sessionID: SessionID
        ) {
            if let previous = segmentHeights[context]?[segment], abs(previous - height) < 0.5 {
                return
            }
            segmentHeights[context, default: [:]][segment] = height
            lengthUpdatedAt[context] = Date()

            // Keep width-resize churn bounded without touching observable view state.
            while segmentHeights.count > TranscriptRenderLengthCache.maxLayoutsPerSession,
                  let oldest = lengthUpdatedAt.min(by: { $0.value < $1.value })?.key
            {
                segmentHeights[oldest] = nil
                lengthUpdatedAt[oldest] = nil
            }

            lengthSaveTasks[sessionID]?.cancel()
            lengthSaveTasks[sessionID] = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(450))
                guard !Task.isCancelled,
                      let self,
                      let heights = self.segmentHeights[context]
                else { return }
                let layout = TranscriptRenderLengthLayout(
                    context: context,
                    segments: heights.map {
                        TranscriptRenderSegmentLength(segment: $0.key, height: $0.value)
                    }.sorted { $0.segment.lowerBound < $1.segment.lowerBound },
                    updatedAt: self.lengthUpdatedAt[context] ?? Date())
                await TranscriptRenderLengthCache.shared.save(layout, sessionID: sessionID)
            }
        }
    }

    /// True once the selected session has displayable canonical history, that exact revision has
    /// completed off-main projection, and its first Markdown batch is warm. The startup value may
    /// be a bounded tail preview; authoritative replacement follows without hiding it again.
    private var transcriptLoaded: Bool {
        guard let sessionID = store.openSessionID else { return false }
        return store.openTranscriptAvailableSessionID == sessionID
            && transcriptProjectionReadyToken?.session == sessionID
            && markdownReadySessionID == sessionID
    }

    private struct MarkdownPrewarmToken: Hashable {
        let session: SessionID?
        let historyReady: SessionID?
        let transcriptVersion: Int
        let projectionReadyVersion: Int?
        let busy: Bool
    }

    private struct MarkdownSnapshotRefreshToken: Hashable {
        let session: SessionID?
        let historyReady: SessionID?
        let projectionReadyVersion: Int?
        let busy: Bool
        let revealed: Bool
        let segmentsHydrated: TranscriptSegmentHydrationToken?
    }

    private struct TranscriptFirstLayoutToken: Hashable {
        let session: SessionID?
        let loaded: Bool
    }

    private struct TranscriptSegmentHydrationToken: Hashable {
        let session: SessionID?
        let revertEpoch: UInt64
        let segmentCount: Int
        let firstEventSeq: UInt64?

        /// Whether a warm pass completed for this token still covers `other`'s history. The
        /// segment count is deliberately ignored: streaming appends and boundary re-splits
        /// change it many times per turn, but they never un-warm Markdown that has already
        /// been parsed — only a different session, a revert, or paged-in older history
        /// (a changed `firstEventSeq`) invalidates completed warmth.
        func covers(_ other: TranscriptSegmentHydrationToken) -> Bool {
            session == other.session
                && revertEpoch == other.revertEpoch
                && firstEventSeq == other.firstEventSeq
        }
    }


    private struct TranscriptInitialBottomPinToken: Hashable {
        let session: SessionID?
        let tailSegmentID: Int?
    }

    private func transcriptSegmentHydrationToken(
        for projection: TranscriptViewProjection
    ) -> TranscriptSegmentHydrationToken {
        TranscriptSegmentHydrationToken(
            session: projection.revision.session,
            revertEpoch: session?.revertEpoch ?? 0,
            segmentCount: projection.segments.count,
            firstEventSeq: projection.revision.firstEventSeq)
    }

    /// Markdown that is part of the segment being mounted now. Descendants belong to collapsed
    /// cards and are deliberately excluded from the mount's latency budget.
    nonisolated private static func assistantMarkdownForMount(
        in items: [TranscriptItem]
    ) -> [String] {
        items.compactMap { item in
            guard case .assistant(_, let text, _) = item else { return nil }
            return text
        }
    }

    /// Top-level Markdown that is immediately visible when a segment mounts. Card sources are
    /// already identified by the off-main presentation pass, so this does not parse tool input or
    /// result payloads on the main actor. Collapsed descendants remain excluded.
    nonisolated private static func markdownForMount(
        in items: [TranscriptItem],
        cardPresentations: TranscriptCardPresentations
    ) -> [String] {
        var bodies = assistantMarkdownForMount(in: items)
        for item in items {
            switch item {
            case .tool(_, let call, _, _, _):
                bodies.append(contentsOf:
                    cardPresentations.tools[call.toolCallID]?.alwaysVisibleMarkdown ?? [])
            case .toolGroup(_, _, let calls):
                for entry in calls {
                    bodies.append(contentsOf:
                        cardPresentations.tools[entry.call.toolCallID]?.alwaysVisibleMarkdown ?? [])
                }
            default:
                break
            }
        }
        return bodies
    }

    /// Two utility-QoS lanes keep a huge completed transcript from being serialized through one
    /// CPU core, while remaining bounded so background parsing cannot swamp input/layout work.
    /// Each lane preserves chronological input; `MarkdownText.prewarm` reverses it internally, so
    /// both advance from newer prose toward older prose.
    nonisolated private static func prewarmTopLevelMarkdown(
        _ bodies: [String], sessionID: SessionID
    ) async {
        guard bodies.count >= 24 else {
            _ = await MarkdownText.prewarm(
                bodies, sessionID: sessionID, diskAccess: .memoryOnly)
            return
        }
        var lanes = [[String](), [String]()]
        lanes[0].reserveCapacity((bodies.count + 1) / 2)
        lanes[1].reserveCapacity(bodies.count / 2)
        for (index, body) in bodies.enumerated() {
            lanes[index & 1].append(body)
        }
        await withTaskGroup(of: Void.self) { group in
            for lane in lanes where !lane.isEmpty {
                group.addTask(priority: .utility) {
                    _ = await MarkdownText.prewarm(
                        lane, sessionID: sessionID, diskAccess: .memoryOnly)
                }
            }
        }
    }

    private var transcript: some View {
        // Gate the ScrollView's creation on loaded content, keyed by session id.
        //
        // `.defaultScrollAnchor(.bottom)` only takes effect at the scroll view's *first
        // appearance*. The transcript loads asynchronously — it's empty when a session
        // first opens — so a scroll view created up front first appears empty, anchors
        // to nothing, and then content arrives scrolled to the TOP (which the live-follow
        // handler then visibly scrolls down, landing partway as the layout settles).
        //
        // Keying by `openSessionID` and only building the scroll view once the store marks its
        // authoritative initial history ready means it first appears with the initial transcript
        // present, so the bottom anchor initializes at the true end rather than an empty canvas.
        GeometryReader { geo in
            let progressivelyHydrates = transcriptLoaded
                && projectionCache.value.usesVirtualizedLayout
            let transcriptVisible = transcriptRevealed || progressivelyHydrates
            ZStack {
                Group {
                    if transcriptLoaded {
                        scrollableTranscript(containerWidth: geo.size.width)
                            .id(store.openSessionID)
                    } else {
                        Color.clear
                    }
                }
                // Short eager histories still settle their complete, exact-height stack
                // off-screen. Long histories expose their pre-mounted tail immediately.
                .opacity(transcriptVisible ? 1 : 0)
                .transaction { txn in
                    if !transcriptRevealed, !progressivelyHydrates { txn.animation = nil }
                }

                // Keep a constant-cost stand-in at the bottom until the first real text is ready.
                // This is a structural branch—not an opacity crossfade—so placeholder and focused
                // transcript layers can never be composited in the same frame.
                if !transcriptVisible {
                    TranscriptChunkPlaceholder(
                        seed: TranscriptChunkPlaceholder.seed(
                            for: store.openSessionID?.rawValue),
                        rowCount: TranscriptRenderSegmenter.rowsPerSegment,
                        fontSize: transcriptFontSize)
                        .frame(maxWidth: contentMaxWidth, alignment: .leading)
                        .padding(.horizontal, transcriptInset)
                        // Rest above the floating composer, exactly like the real tail it stands in
                        // for — otherwise the placeholder's last rows load behind the glass and the
                        // transcript appears to jump up as they're replaced.
                        .padding(.bottom, transcriptTailInset)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                }
            }
            // End the first-paint interval only after both independent gates have crossed. This
            // records through the first visible, bottom-pinned text rather than merely through the
            // store's history load or the scroll surface's hidden settling passes.
            .onChange(of: transcriptRevealed) { _, revealed in
                if revealed, transcriptLoaded {
                    projectionCache.endFirstPaint(session: store.openSessionID)
                }
            }
            .onChange(of: transcriptLoaded) { _, loaded in
                if loaded, transcriptRevealed {
                    projectionCache.endFirstPaint(session: store.openSessionID)
                }
            }
        }
        // The selection handler above synchronously resets scroll/reveal state before any async
        // history can arrive. Start the first-paint interval and optional geometry-cache read here;
        // neither operation is allowed to withhold the transcript itself.
        .task(id: store.openSessionID) {
            projectionCache.beginFirstPaint(session: store.openSessionID)

            // This file is intentionally tiny and lives on a private serial executor, but it is
            // only a refinement. Never let derived cache I/O withhold the canonical live tail. If
            // the list has already started mounting by the time it arrives, keep the established
            // geometry instead of applying late estimates underneath visible text.
            guard let sessionID = store.openSessionID else { return }
            let layouts = await TranscriptRenderLengthCache.shared.load(sessionID: sessionID)
            let lookup = await Task.detached(priority: .utility) {
                TranscriptRenderLengthLookup(layouts: layouts)
            }.value
            guard !Task.isCancelled, store.openSessionID == sessionID else { return }
            guard !transcriptRevealed else { return }
            projectionCache.installLengthLookup(lookup)
            // One early invalidation installs every cached height at once. Later measurements stay
            // entirely inside ProjectionCache and never redraw the whole transcript.
            transcriptLengthCacheReadySessionID = sessionID
        }
        // Start the settle budget when this session's rows actually exist, not when selection
        // begins. The old selection-keyed timer could expire during slow I/O and reveal the newly
        // created scroll surface before it had performed even one layout pass.
        .task(id: TranscriptFirstLayoutToken(
            session: store.openSessionID, loaded: transcriptLoaded))
        {
            guard transcriptLoaded else { return }
            if projectedTranscript().usesVirtualizedLayout {
                // The newest chunk was mounted before this list's first appearance. There is no
                // complete-stack settle to wait for, so make the long-history path interactive on
                // its first frame and let older chunks hydrate independently.
                transcriptSettling = false
                transcriptRevealed = true
                return
            }
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, transcriptLoaded else { return }
            transcriptSettling = false
            // Fallback reveal: a chat whose height never comes to rest (it opened mid-stream)
            // would otherwise stay hidden. The height-stable reveal in `scrollableTranscript`
            // wins first for any chat that settles; this just caps how long the wait can run.
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, transcriptLoaded else { return }
            transcriptRevealed = true
        }
    }

    /// A phase-reported scroll gesture or its momentum. `.tracking` deliberately does not
    /// count: merely touching a trackpad/mouse can stop deceleration and emit one last stale
    /// geometry sample. This is NOT a complete user-scrolling signal — wheel ticks and
    /// scrollbar-knob drags never report `.interacting` — so follow-state decisions combine
    /// it with `transcriptUserScrollActive`, the AppKit-level ground truth from
    /// `TranscriptScrollActivityMonitor`.
    private var isUserScrollingTranscript: Bool {
        transcriptScrollPhase == .interacting || transcriptScrollPhase == .decelerating
    }

    private func scrollableTranscript(containerWidth: CGFloat) -> some View {
        let projection = projectedTranscript()
        let usesVirtualizedLayout = projection.usesVirtualizedLayout
        let tailSegmentID = projection.segments.last?.id
        return ScrollViewReader { proxy in
            Group {
                if usesVirtualizedLayout {
                    virtualizedTranscript(
                        projection: projection,
                        containerWidth: containerWidth)
                } else {
                    ScrollView {
                        // The short-history path keeps exact eager geometry. Its hierarchy is
                        // small enough that realizing every row is cheaper than native row reuse.
                        eagerTranscriptContent(
                            projection: projection,
                            containerWidth: containerWidth)
                    }
                }
            }
            // The single-argument `defaultScrollAnchor(.bottom)` governs BOTH the initial
            // offset AND how the scroll view re-pins on content size changes — it sticks
            // the bottom edge in view as the transcript grows. That native stickiness is
            // what we want while the user is parked at the bottom (the chat opens at the
            // end and follows live output), but it's also what yanked them back down
            // whenever anything changed while they'd scrolled up to read history — it
            // overrides any gating we do in `onChange`.
            //
            // So gate the anchor itself: drop it to `nil` the moment the user scrolls
            // away from the bottom, which lets new content land off-screen below instead
            // of dragging the viewport. It returns to `.bottom` (following resumes) once
            // they're back at the end. `isScrolledToBottom` defaults true, so an opened
            // chat still lands on the true bottom in one pass.
            //
            // This anchor now only governs the eager (short-transcript) path: the
            // virtualized path is an AppKit table (`TranscriptTableView`) that owns its own
            // scrolling and follow behavior, so none of these SwiftUI scroll modifiers
            // reach it.
            .defaultScrollAnchor(isScrolledToBottom ? .bottom : nil)
            .scrollContentBackground(.hidden)
            .onScrollPhaseChange { oldPhase, newPhase in
                if transcriptScrollPhase != newPhase { transcriptScrollPhase = newPhase }
                // A genuine new drag takes control from an in-flight programmatic jump.
                if newPhase == .interacting, jumpingToTranscriptBottom {
                    jumpingToTranscriptBottom = false
                }
                // Geometry can enter `.away` because content grew while no gesture was active;
                // its Equatable region then stays unchanged as a later drag begins. Apply the
                // held region on the phase edge too, so that drag can still disengage following.
                // The phase being *left* counts as well: a drag or its momentum can end on the
                // very sample in which streamed growth changed the content height — the
                // geometry handler discounts that sample as layout motion — so the gesture's
                // final position is applied here, at its `.idle` edge, instead of being lost.
                let phaseIsUserScrolling = newPhase == .interacting || newPhase == .decelerating
                    || oldPhase == .interacting || oldPhase == .decelerating
                let next = TranscriptScrollFollowPolicy.following(
                    current: isScrolledToBottom,
                    region: transcriptBottomRegion,
                    isSettling: transcriptSettling,
                    isUserScrolling: phaseIsUserScrolling,
                    isJumpingToBottom: jumpingToTranscriptBottom)
                if next != isScrolledToBottom { isScrolledToBottom = next }
            }
            // Track the live scroll position straight from the scroll view's geometry
            // (eager path only): how much content still sits below the viewport bottom.
            // Reduce the continuously changing distance to the three policy regions in the
            // transform: SwiftUI invokes the main-actor action only at a threshold crossing,
            // not once per pixel.
            .onScrollGeometryChange(for: TranscriptScrollFollowPolicy.Region.self) { geo in
                TranscriptScrollFollowPolicy.region(distanceToBottom:
                    geo.contentSize.height - geo.containerSize.height - geo.contentOffset.y)
            } action: { _, region in
                if transcriptBottomRegion != region { transcriptBottomRegion = region }
                let next = TranscriptScrollFollowPolicy.following(
                    current: isScrolledToBottom,
                    region: region,
                    isSettling: transcriptSettling,
                    isUserScrolling: isUserScrollingTranscript,
                    isJumpingToBottom: jumpingToTranscriptBottom)
                // A same-value @State write still dirties the surrounding view graph on some
                // SwiftUI releases. Only meaningful threshold crossings may invalidate it.
                if next != isScrolledToBottom { isScrolledToBottom = next }
                if jumpingToTranscriptBottom, region == .atBottom {
                    jumpingToTranscriptBottom = false
                }
            }
            // Reveal the freshly opened transcript only once its content height has come to
            // rest. On open the initial layout — and the async tool-group summary lines seeded
            // for history — grow the content for a beat, and `.defaultScrollAnchor(.bottom)`
            // re-pins on each growth: that re-pin is the visible on-open scroll/jitter. Track
            // the height, and let `.task(id:)` debounce it — the task restarts on every change
            // and only reaches its body once the height has held steady. Then pin to the true
            // bottom explicitly (un-animated, the way sending a message does — the passive
            // anchor alone lands a hair off on partial layout) and flip the view visible, so a
            // freshly opened chat appears already parked at the tail with no motion at all.
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height.rounded() } action: { _, height in
                // Only matters until the reveal; freezing it afterward keeps live streaming
                // (which changes the height every frame) from re-arming the debounce task.
                // Rounded so sub-pixel layout noise can't keep it from ever settling.
                if !transcriptRevealed, transcriptContentHeight != height {
                    transcriptContentHeight = height
                }
            }
            .task(id: transcriptContentHeight) {
                guard !transcriptRevealed, transcriptContentHeight > 0 else { return }
                try? await Task.sleep(for: .milliseconds(80))
                // A long virtualized transcript reveals immediately. Its first geometry sample
                // can race this debounce onto the task queue; do not perform a stale delayed
                // scroll after the tail is already visible.
                guard !Task.isCancelled, !transcriptRevealed else { return }
                scrollToEnd(proxy, animated: false)
                // The user can take control as soon as the text becomes visible. Leaving the
                // settling guard raised for the rest of its fallback timer made an immediate
                // trackpad gesture look ignored even though the document had already landed.
                transcriptSettling = false
                transcriptRevealed = true
            }
            // Follow the revision of the *rendered tail*, after SwiftUI has installed that
            // revision's rows. This is intentionally not keyed to a message count: autoship
            // notes and every other standalone transcript/log entry advance `tailItemID` too.
            // The fixed anchor sits after trailing status rows and padding, so "end" always
            // means the bottom of the final entry of any kind. Scrolling up fails only the follow
            // gate, so history reading is never yanked downward while projection and hydration
            // continue independently.
            // Passive follow is deliberately unanimated. The native bottom anchor supplies
            // visual continuity as the last row grows; this call only closes any rounding gap.
            // Animating every ~90 ms display batch started overlapping scroll animations faster
            // than they could finish, competing with trackpad input and keeping text composited.
            .task(id: projection.revision) {
                // Yield once so the anchor has the exact position produced by this revision,
                // rather than resolving against the previous layout in the update transaction.
                await Task.yield()
                guard !Task.isCancelled, isScrolledToBottom, !isUserScrollingTranscript else {
                    return
                }
                scrollToEnd(proxy, animated: false)
            }
            // Follow the floating cluster's measured height the same way. A growing composer — a
            // draft wrapping onto more lines, queued-message pills, an attachment row — raises the
            // glass over the transcript's tail. The tail spacer grows in the same update, but no
            // projection revision accompanies it, and the passive bottom anchor alone does not
            // reliably re-pin once the user has ever scrolled — so a reader parked at the bottom
            // watched the composer climb over the last messages instead of pushing them up. Re-pin
            // explicitly, gated exactly like the revision follow so history reading is never
            // yanked down — and with the composer's own spring, since the spacer growth this
            // closes up is itself animated (see the cluster's measurement) and an instant pin
            // would jump the conversation ahead of the gliding glass. The virtualized table
            // needs no counterpart: its coordinator applies the tail spacer's declared height
            // synchronously in `apply` and glides to the bottom itself.
            .task(id: transcriptTailInset) {
                await Task.yield()
                guard !Task.isCancelled, isScrolledToBottom, !isUserScrollingTranscript else {
                    return
                }
                withAnimation(ComposerMotion.layout(reduceMotion)) {
                    proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                }
            }
            // The tail Markdown is warm before the List exists, so its local row state begins with
            // real content. Yield one native layout turn, then pin to the sentinel below every
            // trailing row and the bottom padding.
            .task(id: TranscriptInitialBottomPinToken(
                session: store.openSessionID,
                tailSegmentID: tailSegmentID))
            {
                guard usesVirtualizedLayout,
                      let sessionID = store.openSessionID,
                      transcriptInitialBottomPinnedSessionID != sessionID,
                      tailSegmentID != nil
                else { return }
                await Task.yield()
                guard !Task.isCancelled, store.openSessionID == sessionID else { return }
                isScrolledToBottom = true
                jumpingToTranscriptBottom = true
                scrollToEnd(proxy, animated: false)
                transcriptInitialBottomPinnedSessionID = sessionID
            }
            .onChange(of: isBusy) { _, busy in
                if busy, isScrolledToBottom, !isUserScrollingTranscript {
                    scrollToEnd(proxy, animated: false)
                }
            }
            // An approval / question pane appearing (or swapping) shrinks the transcript
            // viewport from the bottom; without this the last messages stay scrolled up
            // behind the pane. Re-follow the bottom so the content that prompted the gate
            // is visible above it — but only when the user is already parked there, so
            // scrolling up to read history isn't yanked back down. The motion clock extends
            // that courtesy to scrolls the phases never report (wheel, scrollbar).
            .onChange(of: store.openApprovals.first?.id) { _, id in
                if id != nil, isScrolledToBottom, !isUserScrollingTranscript {
                    scrollToEnd(proxy, animated: false)
                }
            }
            // An explicit jump — sending a message — always wins and immediately hands follow
            // authority back to the bottom anchor. The latch prevents a stale deceleration
            // callback from undoing that decision before the animated jump arrives.
            .onChange(of: scrollToBottomRequest) { _, _ in
                isScrolledToBottom = true
                jumpingToTranscriptBottom = true
                scrollToEnd(proxy)
            }
            // Dissolve the scrolling content into the pane where it passes under the floating
            // composer. Masking the scroll surface itself — not the whole transcript layer —
            // keeps the chevron out of the gradient, and a
            // mask is the only treatment that works on both pane backgrounds: a solid-color
            // scrim would be a visible slab over the Ultra Glass window material.
            .mask(alignment: .bottom) { transcriptBottomFade }
            // Floating chevron above the chat bar, shown only while scrolled up; tap
            // to jump back to the latest output. The fade in/out is animated on
            // `isScrolledToBottom`, but the animation is scoped to *this overlay* only.
            //
            // A blanket `.animation(value: isScrolledToBottom)` on the whole ScrollView (as
            // this once was) also animates the `.defaultScrollAnchor` re-pin and any layout
            // shift that lands in the same transaction. While a freshly opened chat settles,
            // its first layout passes can flip `isScrolledToBottom` a couple of times before
            // it rests true; the blanket animation smoothed each of those flips into a 150ms
            // eased scroll nudge — the tiny up-and-down jitter before the chat settled at the
            // bottom. Scoping the animation to the button keeps its transition while letting
            // anchor corrections snap instantly, so the chat lands at the bottom in one motion.
            .overlay(alignment: .bottom) {
                ZStack {
                    if !isScrolledToBottom {
                        JumpToBottomButton {
                            // One jump channel for both transcript paths: the request
                            // counter's onChange drives the eager ScrollView's proxy jump,
                            // and the AppKit table observes the counter directly.
                            scrollToBottomRequest += 1
                        }
                            // Ride above the floating cluster rather than the pane's bottom edge,
                            // which the composer now occupies.
                            .padding(.bottom, floatingComposerHeight + 12)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .animation(.easeInOut(duration: 0.15), value: isScrolledToBottom)
            }
        }
    }

    /// Exact eager content for ordinary-sized chats. Keeping this path preserves the zero-estimate
    /// bottom anchor and the already-smooth scrolling behavior of short transcripts.
    private func eagerTranscriptContent(
        projection: TranscriptViewProjection,
        containerWidth: CGFloat
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(projection.segments) { segment in
                transcriptRows(
                    projection.items[segment.range],
                    cardPresentations: projection.cardPresentations)
            }
            transcriptTrailingRows
            transcriptBottomAnchor
        }
        .font(.system(size: transcriptFontSize))
        // Hand each tool card the lock lines folded onto it (keyed by tool-call id), so the lock
        // renders as part of the edit rather than as a row that sorts after the call.
        .environment(\.lockLinesByToolCall, projection.lockLines)
        .environment(\.transcriptCardPresentations, projection.cardPresentations)
        .frame(maxWidth: contentMaxWidth, alignment: .leading)
        .padding(.horizontal, transcriptInset)
        .padding(.top, 14)
        .frame(maxWidth: .infinity)
        // Width-only animation: live transcript growth remains immediate. Suppressed during the
        // initial settle so opening a chat never eases through intermediate wrapping widths.
        .animation(transcriptSettling ? nil : .easeOut(duration: 0.2), value: containerWidth)
    }

    /// AppKit-backed row virtualization for long histories. `List` recycles off-screen batches
    /// through its native table implementation and retains resolved variable row heights; unlike
    /// `LazyVStack`, it does not keep revising one coarse SwiftUI height estimate while momentum is
    /// in flight. Each list row is a bounded segment, limiting mount/diff work without
    /// turning every tiny note into a separate native row.
    private func virtualizedTranscript(
        projection: TranscriptViewProjection,
        containerWidth: CGFloat
    ) -> some View {
        let lengthContext = transcriptLengthContext(containerWidth: containerWidth)
        let renderedSessionID = projection.revision.session
        let hydrationToken = transcriptSegmentHydrationToken(for: projection)
        let tailSegmentID = projection.segments.last?.id
        let globalContentRevision = UInt64(
            bitPattern: Int64(projection.revision.transcriptVersion))
        func cellRevision(_ content: UInt64) -> AnyHashable {
            AnyHashable(TranscriptTableCellRevisionToken(
                session: renderedSessionID,
                content: content,
                fontSize: transcriptFontSize,
                width: Int(containerWidth.rounded()),
                showDebugLines: showDebugLines,
                showLockEvents: showLockEvents,
                busy: isBusy,
                colorSchemeIsDark: colorScheme == .dark))
        }
        // Once the continuous warm pass has parsed the whole history, every row can mount its
        // real content synchronously: the row then realizes at its final height and there is no
        // later placeholder→content swap to shift the document under an in-flight scroll.
        // Coverage is monotonic (`covers`, not equality): a streaming turn appends segments and
        // re-splits boundaries constantly, and requiring an exact token match made this flag
        // flicker off on every one of those revisions. Each flicker demoted rows whose segment
        // identity had shifted back to placeholders at cold estimated heights, then swapped
        // them to content again when the pass caught up milliseconds later — the transcript
        // visibly breathing/jumping under a reader parked in history while the agent worked.
        _ = tailSegmentID
        var rows: [TranscriptTableRow] = []
        for segment in projection.segments {
            let isFirst = segment.id == projection.segments.first?.id
            let identity = transcriptSegmentIdentity(segment, in: projection.items)
            let reservedHeight = transcriptSegmentReservedHeight(
                segment, identity: identity,
                estimate: projection.segmentEstimates[segment.id],
                context: lengthContext)
            let top: CGFloat = isFirst ? 14 : 3
            rows.append(TranscriptTableRow(
                id: "seg-\(identity.lowerBound)-\(identity.rowCount)-"
                    + "\(identity.firstItemID)-\(identity.lastItemID)",
                contentRevision: cellRevision(
                    projection.segmentContentRevisions[segment.id] ?? globalContentRevision),
                reservedHeight: reservedHeight + top + 3,
                onMeasured: { [self] height in
                    // Store the content's own height (minus the row chrome), matching what
                    // reservation lookups expect on the next open.
                    recordTranscriptSegmentHeight(
                        max(1, height - top - 3), identity: identity,
                        context: lengthContext, sessionID: renderedSessionID)
                }
            ) { [self] in
                tableRowContent(top: top, projection: projection) {
                    transcriptRows(
                        projection.items[segment.range],
                        cardPresentations: projection.cardPresentations)
                }
            })
        }
        if hasTranscriptTrailingRows {
            let top: CGFloat = projection.segments.isEmpty ? 14 : 3
            rows.append(TranscriptTableRow(
                id: "trailing",
                contentRevision: cellRevision(globalContentRevision),
                reservedHeight: 44
            ) { [self] in
                tableRowContent(top: top, projection: projection) {
                    VStack(alignment: .leading, spacing: 6) {
                        transcriptTrailingRows
                    }
                }
            })
        }
        let anchorNeedsTopInset = projection.segments.isEmpty
            && !hasTranscriptTrailingRows
        let tailTop: CGFloat = anchorNeedsTopInset ? 14 : 3
        var tailRevisionHasher = Hasher()
        tailRevisionHasher.combine(globalContentRevision)
        tailRevisionHasher.combine(transcriptTailInset)
        tailRevisionHasher.combine(tailTop)
        rows.append(TranscriptTableRow(
            id: "tail-inset",
            contentRevision: cellRevision(UInt64(
                bitPattern: Int64(tailRevisionHasher.finalize()))),
            reservedHeight: transcriptTailInset + tailTop,
            // The spacer's height IS the declared inset — the coordinator applies changes to it
            // synchronously (and re-pins the bottom while following), so a growing composer
            // pushes the conversation up in the same pass instead of covering its tail.
            isFixedHeight: true
        ) { [self] in
            tableRowContent(top: tailTop, bottom: 0, projection: projection) {
                Color.clear.frame(height: transcriptTailInset)
            }
        })

        return TranscriptTableView(
            rows: rows,
            contentRevision: AnyHashable(TranscriptTableRevisionToken(
                session: renderedSessionID,
                transcriptVersion: projection.revision.transcriptVersion,
                fontSize: transcriptFontSize,
                width: Int(containerWidth.rounded()),
                showDebugLines: showDebugLines,
                showLockEvents: showLockEvents,
                busy: isBusy,
                tailInset: Int((transcriptTailInset * 2).rounded()),
                colorSchemeIsDark: colorScheme == .dark)),
            scrollToBottomRequest: scrollToBottomRequest,
            isScrolledToBottom: $isScrolledToBottom)
        .task(id: hydrationToken, priority: .utility)
        {
            await hydrateTranscriptSegments(
                projection.segments, items: projection.items,
                cardPresentations: projection.cardPresentations,
                token: hydrationToken)
        }
    }

    /// Continuously warm all top-level Markdown newest-to-oldest on two bounded utility lanes. The
    /// shared pass avoids thousands of detached tasks, actor hops, signposts, and main-actor sets.
    /// A visible row may warm the same tiny cache entry concurrently at user-initiated priority;
    /// the background pass is never canceled or restarted merely because the user scrolls.
    private func hydrateTranscriptSegments(
        _ segments: [TranscriptRenderSegment],
        items: [TranscriptItem],
        cardPresentations: TranscriptCardPresentations,
        token: TranscriptSegmentHydrationToken
    ) async {
        guard let sessionID = store.openSessionID, !segments.isEmpty else { return }
        // Drop completed warmth only when it no longer covers this history (session switch,
        // revert, paged-in older events). A mere segment-count change must not reset it: the
        // already-parsed Markdown is still warm, and clearing the token here would flicker
        // every row's synchronous-mount fast path off for the duration of each catch-up pass.
        if transcriptMarkdownReadyHydrationToken?.covers(token) != true {
            transcriptMarkdownReadyHydrationToken = nil
        }
        let collection = Task.detached(priority: .utility) {
            Self.markdownForMount(in: items, cardPresentations: cardPresentations)
        }
        let bodies = await withTaskCancellationHandler {
            await collection.value
        } onCancel: {
            collection.cancel()
        }
        guard !Task.isCancelled, store.openSessionID == sessionID else { return }
        await Self.prewarmTopLevelMarkdown(bodies, sessionID: sessionID)
        guard !Task.isCancelled,
              store.openSessionID == sessionID,
              transcriptSegmentHydrationToken(for: projectedTranscript()) == token
        else { return }
        transcriptMarkdownReadyHydrationToken = token
    }

    /// Foreground cache fill for one native row. Readiness is returned to that row, which stores it
    /// locally; completing this must never dirty the root transcript view.
    private func prepareVisibleTranscriptSegment(
        _ segment: TranscriptRenderSegment,
        items: [TranscriptItem],
        cardPresentations: TranscriptCardPresentations
    ) async -> Bool {
        guard let sessionID = store.openSessionID else { return false }
        let segmentItems = Array(items[segment.range])
        let bodies = Self.markdownForMount(
            in: segmentItems, cardPresentations: cardPresentations)
        guard !bodies.isEmpty else { return true }
        let preparation = Task.detached(priority: .userInitiated) {
            await MarkdownText.prewarm(
                bodies, sessionID: sessionID, diskAccess: .memoryOnly)
        }
        _ = await withTaskCancellationHandler {
            await preparation.value
        } onCancel: {
            preparation.cancel()
        }
        return !Task.isCancelled
            && !preparation.isCancelled
            && store.openSessionID == sessionID
    }

    /// Composite refresh token for the AppKit transcript table. Visible row content can only
    /// change when one of these inputs changes, so equal tokens let the table skip all cell
    /// refresh work on unrelated body re-evaluations.
    private struct TranscriptTableRevisionToken: Hashable {
        let session: SessionID?
        let transcriptVersion: Int
        let fontSize: CGFloat
        let width: Int
        let showDebugLines: Bool
        let showLockEvents: Bool
        let busy: Bool
        let tailInset: Int
        let colorSchemeIsDark: Bool
    }

    /// Row-local counterpart to ``TranscriptTableRevisionToken``. The context fields affect every
    /// row; `content` comes from the projection worker's per-segment revision so an unrelated live
    /// tail does not replace a settled visible hosting tree.
    private struct TranscriptTableCellRevisionToken: Hashable {
        let session: SessionID?
        let content: UInt64
        let fontSize: CGFloat
        let width: Int
        let showDebugLines: Bool
        let showLockEvents: Bool
        let busy: Bool
        let colorSchemeIsDark: Bool
    }

    /// One AppKit table row's SwiftUI content, carrying the reading-column layout and the
    /// environment the rows relied on the `List` container to provide. An `NSHostingView`
    /// does not inherit this view's environment, so everything the transcript rows read —
    /// palette, panel layout, lock lines, card presentations, the base font — is injected
    /// explicitly here.
    private func tableRowContent<Content: View>(
        top: CGFloat,
        bottom: CGFloat = 3,
        projection: TranscriptViewProjection,
        @ViewBuilder content: () -> Content
    ) -> AnyView {
        AnyView(
            content()
                .frame(maxWidth: contentMaxWidth, alignment: .leading)
                .padding(.horizontal, transcriptInset)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.top, top)
                .padding(.bottom, bottom)
                .font(.system(size: transcriptFontSize))
                .environment(\.appPalette, palette)
                .environment(panels)
                .environment(\.lockLinesByToolCall, projection.lockLines)
                .environment(\.transcriptCardPresentations, projection.cardPresentations))
    }

    private func transcriptLengthContext(containerWidth: CGFloat) -> TranscriptRenderLengthContext {
        let available = max(1, containerWidth - transcriptInset * 2)
        return TranscriptRenderLengthContext(
            contentWidth: Int(min(contentMaxWidth, available).rounded()),
            rowsPerSegment: TranscriptRenderSegmenter.rowsPerSegment,
            showDebugLines: showDebugLines,
            showLockEvents: showLockEvents,
            revertEpoch: session?.revertEpoch ?? 0)
    }

    private func transcriptSegmentIdentity(
        _ segment: TranscriptRenderSegment, in items: [TranscriptItem]
    ) -> TranscriptRenderSegmentIdentity {
        let slice = items[segment.range]
        return TranscriptRenderSegmentIdentity(
            lowerBound: segment.range.lowerBound,
            rowCount: segment.length,
            firstItemID: slice.first?.id ?? "",
            lastItemID: slice.last?.id ?? "")
    }

    /// Every segment gets a vertical reservation before its row body mounts. A same-width stored
    /// measurement is exact for settled history; a nearby-width one is the next-best estimate.
    /// The cold-cache fallback is deliberately based only on the segment's `length` metadata, so
    /// constructing the complete canvas never has to visit a transcript row or parse its text.
    private func transcriptSegmentReservedHeight(
        _ segment: TranscriptRenderSegment,
        identity: TranscriptRenderSegmentIdentity,
        estimate: TranscriptRenderSegmentEstimate?,
        context: TranscriptRenderLengthContext
    ) -> CGFloat {
        // Establish the one observable dependency for an asynchronously installed sidecar. The
        // heights themselves stay in ProjectionCache, where both lookup and recording are O(1).
        _ = transcriptLengthCacheReadySessionID
        if let height = projectionCache.segmentHeight(for: identity, context: context),
           height.isFinite, height > 0 {
            return CGFloat(height)
        }
        let internalSpacing = CGFloat(max(0, segment.length - 1)) * 6
        let coldEstimate = estimate?.height(contentWidth: context.contentWidth)
            ?? Double(segment.length * 48)
        return CGFloat(coldEstimate) + internalSpacing
    }

    private func recordTranscriptSegmentHeight(
        _ measuredHeight: CGFloat,
        identity: TranscriptRenderSegmentIdentity,
        context: TranscriptRenderLengthContext,
        sessionID: SessionID?
    ) {
        guard let sessionID,
              store.openSessionID == sessionID,
              measuredHeight.isFinite, measuredHeight > 0
        else { return }
        // Half-point precision ignores harmless subpixel churn while retaining exact-enough native
        // row geometry across reopens.
        let height = Double((measuredHeight * 2).rounded() / 2)
        projectionCache.recordSegmentHeight(
            height, for: identity, context: context, sessionID: sessionID)
    }

    /// Removes every default table inset/background so a virtualized row occupies the exact same
    /// centered reading column as the eager stack. Half the 6pt transcript spacing lives on each
    /// adjoining native row; internal rows retain their normal 6pt `VStack` spacing.
    private func virtualizedTranscriptRow<Content: View>(
        top: CGFloat = 3,
        bottom: CGFloat = 3,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .frame(maxWidth: contentMaxWidth, alignment: .leading)
            .padding(.horizontal, transcriptInset)
            .frame(maxWidth: .infinity, alignment: .center)
            .listRowInsets(EdgeInsets(top: top, leading: 0, bottom: bottom, trailing: 0))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }

    private var hasTranscriptTrailingRows: Bool { isBusy }

    private func transcriptRows(
        _ items: ArraySlice<TranscriptItem>,
        cardPresentations: TranscriptCardPresentations
    ) -> some View {
        // Spell these optional callbacks out before constructing the large row view. Keeping the
        // worker gates inside nested closure ternaries pushes the SwiftUI expression past the type
        // checker's diagnostic limit (and obscures that a worker receives no mutating callbacks).
        let onRevert: ((UInt64) -> Void)? =
            (isBusy || isArchived || isWorkerChat) ? nil : { revertSeq = $0 }
        let onLogin: (() -> Void)? = isWorkerChat ? nil : { startAgentLogin() }
        let onSkip: ((ToolCall) -> Void)? =
            (isArchived || isWorkerChat
                || !store.ownerRouter.ownerSupports(store.openHostID, { $0.canSkipToolCall }))
            ? nil
            : { call in Task { await store.skipOpenSessionToolCall(call) } }
        return TranscriptRenderSegmentView(
            items: items,
            cardPresentations: cardPresentations,
            // Revert is a transcript rewrite, so it's only offered while idle — never mid-turn
            // (the controller also refuses then) and never in an archived chat.
            onRevert: onRevert,
            onLogin: onLogin,
            onOpenVMMonitor: { panels.revealVMMonitor() },
            // Peer-owned execs run on the owner; Skip routes there when the owner takes the verb.
            onSkip: onSkip,
            // A plan can dispatch more workers than its card lists inline.
            onOpenWorkers: { panels.revealWorkers() })
            .equatable()
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var transcriptTrailingRows: some View {
        if isBusy {
            WorkingIndicator(text: progressText).id(Self.workingID)
        }
    }

    /// The contention card's "Take over now": release an unreachable holder's locks here, where
    /// this Mac is the lock authority for the open (local) chat.
    private func takeOverLocks(_ holderID: String) {
        Task { await store.takeOverLocks(from: SessionID(rawValue: holderID)) }
    }

    /// Only a local chat offers the take-over; a peer-owned one's locks live with its owner.
    private var lockTakeOver: ((String) -> Void)? {
        guard store.openHostID == nil else { return nil }
        return { holderID in takeOverLocks(holderID) }
    }

    /// What the open chat is blocked on in the file-lock queue, when it is — drives the
    /// contention card in the composer's glass. A peer chat reads the owner's published wait; an
    /// owner that predates the detailed facet still sets `waitingForAccess`, which gets the
    /// card's generic copy rather than no card at all.
    private var openLockWait: NucleicLockWaitFacet? {
        guard let id = session?.id else { return nil }
        guard store.openHostID != nil else { return store.lockWaitFacet(for: id) }
        return store.openSessionPresentation.publishedLockWait
    }

    /// The live platform-command hang alert the open chat should answer, when there is one. A
    /// peer-owned chat shows the same card: the store derives its alerts from the mirrored
    /// transcript, and answering travels to the owner as `resolveProcessStall`. Archived chats have
    /// nothing in flight to answer.
    private var openStall: ProcessStallNote? {
        guard !isArchived else { return nil }
        return store.openStalls.first
    }

    /// Whether this chat's hang alert can actually be answered from here. Always true for a local
    /// chat; for a peer-owned one it needs an owner that advertised the verb, so an older Mac shows
    /// the alert as a read-only note rather than a Kill button that would throw.
    private var canAnswerOpenStall: Bool {
        store.ownerRouter.ownerSupports(store.openHostID, { $0.canResolveProcessStall })
    }

    /// The Mac a peer-owned chat's commands are running on, named for the alert's copy.
    private var openStallOwnerLabel: String? {
        guard let hostID = store.openHostID else { return nil }
        return store.meshPeers.first(where: { $0.deviceID == hostID })?.label
    }

    // The owner's composer cards. A local chat and a peer-owned one render the same cards from the
    // same published shapes (`AppStore.contextSwitchOfferFacet(_:)` and its siblings): here they
    // come straight from the store, for a peer from the facets its owner publishes. Only the
    // action path differs — a peer's buttons route to its owner (`answer…` below).

    /// Whether the open chat's cards can be answered from here: always for a local chat; for a
    /// peer-owned one, an owner that takes app commands. An older owner's chat shows no cards.
    private var canAnswerOpenCards: Bool {
        store.ownerRouter.ownerSupports(store.openHostID, { $0.canRouteAppMessages })
    }

    /// An approval, lock wait or hung command is an active blocker: the informational cards yield
    /// the reveal slot to it, and the store keeps them for when it retires.
    private var openCardsBlocked: Bool {
        store.openApprovals.first != nil || openLockWait != nil
            || visibleWorkerLockWait != nil || openStall != nil
    }

    /// Context Switch is the lowest-priority composer reveal.
    private var visibleContextSwitchOffer: NucleicContextSwitchOfferFacet? {
        guard !isArchived, canAnswerOpenCards, !openCardsBlocked else { return nil }
        guard store.openHostID == nil else {
            return store.openSessionPresentation.contextSwitchOffer
        }
        guard let sessionID = session?.id,
              let offer = store.openContextSwitchOffer, offer.sessionID == sessionID
        else { return nil }
        return store.contextSwitchOfferFacet(offer)
    }

    /// Like Context Switch, an informational follow-up that yields to active blockers.
    private var visibleAutoshipPRSuggestion: NucleicAutoshipPRSuggestionFacet? {
        guard !isArchived, canAnswerOpenCards, !openCardsBlocked else { return nil }
        guard store.openHostID == nil else {
            return store.openSessionPresentation.autoshipPRSuggestion
        }
        return store.openAutoshipPRSuggestion.map(AppStore.autoshipPRSuggestionFacet)
    }

    /// The wrong-project card for this chat (docs/PROJECT_MISROUTE.md). Unlike the Context Switch
    /// offer this isn't yielded to a permission request: the run is parked on this card's answer,
    /// so there is no competing blocker to defer to — the only thing that hides it is the host pane.
    private var visibleProjectMisroute: NucleicProjectMisrouteFacet? {
        guard !isArchived, canAnswerOpenCards else { return nil }
        guard store.openHostID == nil else { return store.openSessionPresentation.projectMisroute }
        guard let sessionID = session?.id,
              let alert = store.openProjectMisroute, alert.sessionID == sessionID
        else { return nil }
        return AppStore.projectMisrouteFacet(alert)
    }

    /// Hand one card's button to a peer chat's owner, which validates the card id against its
    /// current card and reports a stale or failed action through `lastError`. The card's buttons
    /// go inert until the owner answers.
    private func routeCard(
        _ cardID: String, _ command: NucleicAppCommand,
        then: @escaping @MainActor (NucleicOwnerRouteOutcome) -> Void = { _ in }
    ) {
        routingCard = cardID
        Task {
            let outcome = await store.ownerRouter.route(command)
            if routingCard == cardID { routingCard = nil }
            then(outcome)
        }
    }

    private func answerContextSwitch(
        _ facet: NucleicContextSwitchOfferFacet, _ action: NucleicContextSwitchAction
    ) {
        guard let hostID = store.openHostID else {
            guard let offer = store.openContextSwitchOffer,
                  offer.id.uuidString == facet.offerID
            else { return }
            switch action {
            case .accept: acceptContextSwitch(offer)
            case .useDigest: useDigestForContextSwitch(offer)
            case .cancel: cancelContextSwitch(offer)
            case .doNotSuggestAgain: muteContextSwitch(offer)
            case .dismiss:
                if offer.phase == .offered {
                    Task { await store.declineContextSwitch(offer.id, for: offer.sessionID) }
                } else {
                    cancelContextSwitch(offer)
                }
            }
            return
        }
        guard let key = store.openSessionPresentation.key else { return }
        // A handover takes the unsent draft with it, as the local Switch does — but only to an
        // owner that reads `pendingDraft`; an older one would drop it, so it stays here instead.
        let takesDraft = (action == .accept || action == .useDigest)
            && store.ownerRouter.ownerAccepts(hostID, \.contextSwitchControls)
        let captured = takesDraft ? draft : ""
        if takesDraft { draft = "" }
        routeCard(
            "switch:\(facet.offerID)",
            .contextSwitch(
                session: key, offerID: facet.offerID, action: action,
                pendingDraft: takesDraft ? captured : nil)
        ) { outcome in
            switch outcome {
            case .app(_, .completed(let message, _)):
                // Cancel, dismiss-while-preparing and mute hand back the sends the owner had
                // captured; this composer is where they go.
                if action != .accept, action != .useDigest, let message {
                    appendPulledPrompt(message, to: &draft)
                }
            case .app(_, .failed):
                // A failed handover the owner took the draft into keeps it on its card (the
                // stashed draft Cancel returns); any other refusal never took it.
                let kept = store.openSessionPresentation.contextSwitchOffer?.stashedDraft ?? ""
                if takesDraft, !kept.contains(captured.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    appendPulledPrompt(captured, to: &draft)
                }
            default:
                if takesDraft, !outcome.delivered { appendPulledPrompt(captured, to: &draft) }
            }
        }
    }

    private func answerProjectMisroute(
        _ facet: NucleicProjectMisrouteFacet, _ action: NucleicProjectMisrouteAction,
        carryChanges: Bool = true
    ) {
        guard let hostID = store.openHostID else {
            guard let alert = store.openProjectMisroute, alert.id.uuidString == facet.alertID
            else { return }
            switch action {
            case .restartInSuggestedProject:
                Task { await store.restartInCorrectProject(alert, carryChanges: carryChanges) }
            case .dismiss: store.dismissProjectMisroute(alert.sessionID)
            case .doNotSuggestAgain: store.muteProjectMisroute(alert.sessionID)
            }
            return
        }
        guard let key = store.openSessionPresentation.key else { return }
        let sendsCarry = action == .restartInSuggestedProject
            && store.ownerRouter.ownerAccepts(hostID, \.misrouteCarryChoice)
        routeCard(
            "misroute:\(facet.alertID)",
            .projectMisroute(
                session: key, alertID: facet.alertID, action: action,
                carryChanges: sendsCarry ? carryChanges : nil))
    }

    private func answerAutoship(
        _ facet: NucleicAutoshipPRSuggestionFacet, _ action: NucleicAutoshipPRSuggestionAction
    ) {
        guard store.openHostID != nil else {
            guard let suggestion = store.openAutoshipPRSuggestion,
                  AppStore.autoshipPRSuggestionFacet(suggestion).suggestionID == facet.suggestionID
            else { return }
            switch action {
            case .openPullRequest:
                // Deliberately *not* accepted here: retiring the suggestion at click time loses it
                // for this push if the sheet is cancelled. `openAutoshipPRSuggestion` already stops
                // projecting the card once the session carries a PR url/number or GitHub reports
                // one for the branch, so a successful open retires it by itself.
                beginPullRequest(suggestionID: nil)
            case .dismiss: store.dismissAutoshipPRSuggestion(suggestion)
            case .doNotSuggestAgain:
                Task { await store.muteAutoshipPRSuggestions(projectID: suggestion.projectID) }
            }
            return
        }
        if action == .openPullRequest {
            beginPullRequest(suggestionID: facet.suggestionID)
            return
        }
        guard let key = store.openSessionPresentation.key else { return }
        routeCard(
            "pr:\(facet.suggestionID)",
            .autoshipPRSuggestion(session: key, suggestionID: facet.suggestionID, action: action))
    }

    /// Open the pull-request sheet for the open chat. A peer owner that predates the sheet's
    /// fields gets the one-click form instead, opening with its own defaults.
    private func beginPullRequest(suggestionID: String?) {
        guard let hostID = store.openHostID,
              !store.ownerRouter.ownerAccepts(hostID, \.pullRequestDraft)
        else {
            pullRequestSuggestionID = suggestionID
            openingPullRequest = true
            return
        }
        guard let key = store.openSessionPresentation.key else { return }
        let command: NucleicAppCommand = suggestionID.map {
            .autoshipPRSuggestion(session: key, suggestionID: $0, action: .openPullRequest)
        } ?? .openPullRequest(session: key)
        routeCard("pr:\(suggestionID ?? "menu")", command) { outcome in
            guard case .app(_, .completed(let message, _)) = outcome,
                  let url = NucleicPullRequestOpened.url(from: message)
            else { return }
            openURL(url)
        }
    }

    /// The Open Pull Request sheet's content for the open chat, local or peer-owned.
    @ViewBuilder
    private var pullRequestSheet: some View {
        if let session {
            if store.openHostID == nil {
                if let project = store.project(session.projectID) {
                    OpenPullRequestSheet(session: session, project: project)
                }
            } else if let peer = store.openSessionPresentation.key {
                let open = store.openSessionPresentation
                let suggestion = open.autoshipPRSuggestion.flatMap {
                    $0.suggestionID == pullRequestSuggestionID ? $0 : nil
                }
                OpenPullRequestSheet(
                    session: session, peer: peer, ownerLabel: openStallOwnerLabel,
                    suggestionID: suggestion?.suggestionID,
                    nvrsionActive: open.projectNvrsionActive == true,
                    base: suggestion?.proposedBase ?? open.pullRequestBase
                        ?? open.projectShipBase ?? "",
                    detailRoot: open.projectID.flatMap { store.project($0)?.rootPath })
            }
        }
    }

    /// Whether the composer's reveal slot has anything to show — a permission/question request,
    /// a hang alert, a lock-contention card, an Autoship PR suggestion, a context-switch offer,
    /// a wrong-project alert, a worker fan-out in flight, a background watch being kept, or any
    /// combination.
    private var hasComposerRevealContent: Bool {
        store.openApprovals.first != nil || openStall != nil || openLockWait != nil
            || visibleWorkerLockWait != nil || visibleAutoshipPRSuggestion != nil
            || visibleContextSwitchOffer != nil || visibleProjectMisroute != nil
            || visibleWorkerProgress != nil || isMonitoring
    }

    /// Whether this chat's last turn ended parked on an armed background watch (`nucleic_monitor`)
    /// rather than finished — the state the composer's `MonitoringBar` announces.
    ///
    /// Read from exactly the signal the sidebar's "Monitoring…" label reads (`RootView`), so the
    /// two can't disagree: a chat labelled Monitoring in the list always shows the card when opened,
    /// and both retire together. It clears on its own the moment the watch fires and re-invokes the
    /// agent (the status leaves `.awaitingInput`), when the user sends anything (`sendInput` nils
    /// the disposition), or when they press Stop (`stopBackgroundWatches` re-stamps it `.completed`).
    ///
    /// An archived chat is excluded: nothing is armed for a chat that has been put away, and its
    /// composer is a read-only shell.
    private var isMonitoring: Bool {
        guard !isArchived else { return false }
        // The projected row carries the same status/disposition pair the sidebar label reads, for
        // either origin — so a peer's chat announces its watch here too. Before the first fold the
        // local session object answers the identical question.
        let open = store.openSessionPresentation
        guard open.isProjected else {
            return session?.status == .awaitingInput
                && session?.lastTurnDisposition == .waitingBackground
        }
        return open.isMonitoring
    }

    /// This chat's in-flight Orchestra workers, or nil when none are running.
    ///
    /// Scoped to the *current wave* (see `NucleicWorkerProgress.currentWave`) so a long-lived chat
    /// that has spawned workers all afternoon reports on the fan-out happening now. The wave is
    /// chained in the projection from the open chat's worker tree, so a peer-owned supervisor
    /// reports its fan-out exactly as a local one does — and "hasn't begun yet" needs no queue map
    /// from this side, since the owner stamps `.queued` into the workers it publishes (§10.3).
    private var workingWorkers: WorkerProgress? {
        guard !isArchived, let progress = store.openSessionPresentation.currentWaveProgress
        else { return nil }
        return progress.isActive ? progress : nil
    }

    /// The in-flight worker progress to keep visible until the current wave settles.
    private var visibleWorkerProgress: WorkerProgress? { workingWorkers }

    /// The oldest worker lock wait is the one shown in the single composer reveal card. A count on
    /// that card represents any additional waiting workers without letting a wide fan-out grow an
    /// unbounded stack of popups.
    private var visibleWorkerLockWait: WorkerLockWaitPresentation? {
        workerLockWaits.first
    }

    /// The workers come from the projection, so this asks the same question of a peer's supervisor.
    /// The lock *events* stay a local read: lock lifecycle isn't published on the mesh, so a peer's
    /// worker has none and the banner stays empty rather than needing an origin test here.
    private func refreshWorkerLockWaits() async {
        guard !isArchived, isOrchestra, let sessionID = store.openSessionID,
            let tree = store.openSessionWorkers.tree
        else {
            if !workerLockWaits.isEmpty { workerLockWaits = [] }
            return
        }
        // Only workers mid-turn can be holding a lock wait open; a queued one hasn't started (and
        // a re-bound one may still carry its previous turn's lock trail).
        let workers = tree.workers.filter { WorkerRunState($0.runState).isRunning }
        var waits: [WorkerLockWaitPresentation] = []
        for worker in workers {
            let events = await store.workerLockEvents(for: worker.row.sessionID)
            if let wait = WorkerLockWaitPresentation(row: worker.row, lockEvents: events) {
                waits.append(wait)
            }
        }
        guard !Task.isCancelled, store.openSessionID == sessionID else { return }
        if waits != workerLockWaits { workerLockWaits = waits }
    }

    /// A real trailing element and fixed scroll target. Kept as its own final stack child so the
    /// target is unambiguously below messages, notes/log lines, status rows, and bottom padding.
    private var transcriptBottomAnchor: some View {
        Color.clear
            .frame(height: transcriptTailInset)
            .id(Self.bottomAnchorID)
    }

    private static let workingID = "nucleic.working-indicator"
    private static let bottomAnchorID = "nucleic.transcript-bottom"

    private func scrollToEnd(_ proxy: ScrollViewProxy, animated: Bool = true) {
        // Always scroll to the trailing spacer, so the resting position shows the
        // final transcript entry of any kind with the full bottom padding beneath it.
        if animated {
            withAnimation {
                proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
            }
        } else {
            proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
        }
    }

    /// A live, human label for what the agent is doing right now, derived from the
    /// most recent transcript event.
    private var progressText: String {
        // Blocked on a human, not the agent: the spinner is a "waiting on you" cue.
        // AskUserQuestion collects answers; ExitPlanMode is a three-way plan review.
        if let approval = store.openApprovals.first {
            switch approval.toolName {
            case AskUserQuestion.toolName: return "Waiting for answers…"
            case ExitPlanMode.toolName, PlanReview.toolName: return "Waiting for plan review…"
            default: return "Waiting for approval…"
            }
        }
        for event in store.openTranscript.reversed() {
            // Extended-thinking progress pings (`system/thinking_tokens`) arrive as raw events
            // during the model's reasoning pause — often the long gap right after an
            // AskUserQuestion answer or a tool result, before any visible output. They mean the
            // model is actively thinking, so surface that. Without this the walk skips every raw
            // ping (and the tool result) and lands back on the last tool call, freezing the
            // indicator on e.g. "Running AskUserQuestion…" for the whole (often many-second)
            // thinking pause — which reads as a stall even though the model is working.
            if TranscriptProjection.parseThinkingTokens(event) != nil { return "Thinking…" }
            switch event.kind {
            case .toolCallStarted(let call), .toolCallCompleted(let call):
                return Self.gerund(for: call.name)
            case .thinking:
                return "Thinking…"
            case .assistantText(let chunk) where chunk.isPartial:
                return "Writing…"
            case .toolResult:
                // The tool has finished (its result landed); the model is now working on what
                // comes next. Stop here rather than walking back to the call behind it and
                // reporting a completed tool as still "Running <tool>…".
                return "Working…"
            case .userText:
                // The agent hasn't produced anything since the user's message. If the shared sandbox
                // container is still downloading, that — not a stuck agent — is the delay; name it.
                if let download = store.containerDownload { return Self.downloadText(download) }
                return "Working…"
            default:
                continue
            }
        }
        if let download = store.containerDownload { return Self.downloadText(download) }
        return "Working…"
    }

    /// The working-row label for an in-flight container download (e.g. "Downloading sandbox image
    /// 42%…"), so a first turn waiting on the sandbox reads as "downloading", not a hung agent.
    private static func downloadText(_ download: ContainerDownloadProgress) -> String {
        if let fraction = download.fraction {
            return "\(download.label) \(Int((fraction * 100).rounded()))%…"
        }
        return "\(download.label)…"
    }

    /// Turns a tool name into a present-progressive status line — "Read" → "Reading…",
    /// mirroring the past-tense families in `ConversationIntelligence`. The table lives in
    /// `SessionActivity` because the Workers panel's per-worker line needs the same words: the
    /// chat you're looking at and the workers listed beside it should describe a `Bash` call
    /// identically.
    private static func gerund(for name: String) -> String {
        SessionActivity.verb(forTool: name) + "…"
    }

    private var isBusy: Bool {
        guard let status = session?.status else { return false }
        return status == .running || status == .awaitingApproval || status == .provisioning
    }

    /// Read-only branch/worktree label, pinned to the upper-right of the composer —
    /// mirroring where the project/git controls sit on the home chat bar.
    private var branchLabel: some View {
        HStack(spacing: 4) {
            Image(systemName: "arrow.triangle.branch")
            Text(session?.branch ?? "—")
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .help(session?.worktreePath.map { "Worktree: \($0)" } ?? "Branch for this chat")
    }

    /// Replaces `branchLabel` for nvrsion sessions: a small "nvrsion" badge in the same spot,
    /// in the project accent so it reads as an active mode — without surfacing the underlying
    /// shared-workspace branch the way a raw branch name would.
    private var nvrsionLabel: some View {
        HStack(spacing: 4) {
            Image(systemName: "infinity").font(.caption)
            Text("nvrsion")
        }
        .font(.callout)
        .foregroundStyle(composerAccent)
        .help("nvrsion is on for this project — edits version continuously in a shared workspace.")
    }

    /// The branch an nvrsion promote ships into — the project's real default branch (the
    /// promote target), distinct from `targetBranch`, which is the per-session autoship
    /// destination and meaningless under nvrsion's shared trunk.
    private var nvrsionPromoteTarget: String {
        session.flatMap { store.project($0.projectID) }?.defaultBranch.value ?? "main"
    }

    /// Whether the service-status pill shows beside this chat's composer. Always when the
    /// visibility setting is "Everywhere"; under "Only on home view" it still surfaces here when
    /// the chat-incident override is on and this chat's model's provider has an active incident —
    /// so an outage on the model you're actually using never stays hidden in chat.
    private var showsStatusIndicator: Bool {
        if StatusIndicatorVisibility(rawValue: statusVisibilityRaw) == .everywhere { return true }
        guard showStatusInChatOnIncident,
              let provider = StatusProvider.forModel(effectiveModel) else { return false }
        return store.providerHasActiveIncident(provider)
    }

    private var hasSendableContent: Bool {
        let prompt = composerModelOverride?.promptText(in: draft) ?? draft
        return !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !attachments.isEmpty
    }

    /// Hold a fully automatic routed send when its current lane is quota-blocked. Orchestra
    /// and a concrete manual pair own their choices, matching the new-chat composer.
    private var routedRouteAvailable: Bool {
        !intelligenceRoutingActive
            || composerModelOverride != nil
            || sessionManualSelectionActive
            || isOrchestra
            || !sessionQuotaBlocked
    }

    /// The send button's tooltip while quota-held (mirrors the send guard's message).
    private var quotaHoldNote: String {
        "\(ModelCatalog.displayName(sessionPreviewModel))'s provider has reached its usage "
            + "limit — send again after the window resets, or move the Intelligence bar "
            + "to another level."
    }

    /// Whether there is content and a usable routed destination.
    private var canSend: Bool {
        hasSendableContent && routedRouteAvailable
            && !awaitingInitialModelSelection
    }

    /// A little ink in the composer's glass — see `ComposerGlass`, shared with the floating
    /// new-chat composer so the two cards read as the same surface.
    private var composerGlassTint: Color { ComposerGlass.tint(colorScheme) }

    /// Compensation for the glass's *inactive* appearance. When the window isn't key the system
    /// stops sampling and refracting and substitutes a flat, light material — brighter than the
    /// pane it sits on in dark mode, so a background window's composer glares as an opaque gray
    /// bar. The material itself isn't ours to restyle, but a scrim slipped between it and the
    /// card's contents is: `.background` sits above the glass and below the controls, so this
    /// darkens the slab without washing out the text on it. Clear while the window is key —
    /// the real glass needs no help — and clear in light mode, where the fallback is already
    /// close to the surrounding pane.
    private var inactiveGlassScrim: Color {
        guard controlActiveState != .key, colorScheme == .dark else { return .clear }
        return .black.opacity(0.42)
    }

    /// The pane's floating bottom furniture. A pending permission/question — and a chat parked in
    /// the file-lock queue — is rendered inside the composer's glass shell, so it reads as the
    /// composer growing an input section rather than a separate card appearing above it. The whole
    /// shell is measured as one block — the height the transcript reserves beneath its last message
    /// and anchors its fade to — so the transcript stays in step throughout the grow/collapse
    /// animation.
    private static let floatingComposerMaxHeight: CGFloat = 720
    private static let floatingComposerBottomInset: CGFloat = 12

    /// Worker transcripts keep the same floating glass and transcript spacing as the primary
    /// chat, but the notice is their entire bottom surface: the interactive composer and every
    /// request/settings pane it owns stay unmounted.
    private var workerReadOnlyBottomCluster: some View {
        WorkerChatReadOnlyBar()
            .padding(8)
            .fixedSize(horizontal: false, vertical: true)
            .background(inactiveGlassScrim, in: .rect(cornerRadius: 16))
            .glassEffect(.regular.tint(composerGlassTint), in: .rect(cornerRadius: 16))
            .animation(.easeInOut(duration: 0.15), value: controlActiveState)
            .contentShape(.rect(cornerRadius: 16))
            .shadow(color: .black.opacity(0.18), radius: 12, x: 0, y: 4)
            .chatColumn(
                maxWidth: contentMaxWidth, inset: transcriptInset,
                resizeWidth: columnWidth, settling: transcriptSettling)
            .padding(.bottom, 12)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                // ui-s2 item 2: both clusters write this height; skip a re-delivery of the value
                // already stored (no @State write, no animation transaction opened for nothing).
                guard UIUpdateCounters.changed(floatingComposerHeight, height) else { return }
                if transcriptSettling {
                    floatingComposerHeight = height
                } else {
                    withAnimation(ComposerMotion.layout(reduceMotion)) {
                        floatingComposerHeight = height
                    }
                }
            }
    }

    private func floatingBottomCluster(maxHeight: CGFloat) -> some View {
        VStack(spacing: 0) {
            // This slot remains mounted while its child transitions, so the clipping viewport
            // stays fixed at the composer's top edge instead of travelling with the contents.
            ZStack(alignment: .bottom) {
                // Both cards share one reveal slot, stacked, so a lock wait that coincides with a
                // permission request grows the same glass instead of opening a second surface.
                VStack(spacing: 8) {
                    // Also informational, and the calmest thing in this stack: nothing is blocked,
                    // the chat is simply still on the job. Furthest from the composer for the same
                    // reason as the workers bar — everything below it wants an answer.
                    if isMonitoring {
                        MonitoringBar()
                            .transition(ComposerMotion.inputTransition(reduceMotion))
                    }
                    // Informational, so it sits furthest from the composer: anything below it in
                    // this stack is something the turn is actually blocked on.
                    if let progress = visibleWorkerProgress {
                        WorkersWorkingBar(
                            progress: progress,
                            onView: { panels.revealWorkers() })
                            .transition(ComposerMotion.inputTransition(reduceMotion))
                    }
                    // The same cards for a chat another Mac owns, rebuilt from its facets and
                    // answered on that Mac; `ownerLabel` says so in their copy.
                    if let suggestion = visibleAutoshipPRSuggestion {
                        AutoshipPRSuggestionBar(
                            suggestion: suggestion,
                            ownerLabel: openStallOwnerLabel,
                            routing: routingCard == "pr:\(suggestion.suggestionID)",
                            onCreate: { answerAutoship(suggestion, .openPullRequest) },
                            onDismiss: { answerAutoship(suggestion, .dismiss) },
                            onMute: { answerAutoship(suggestion, .doNotSuggestAgain) })
                            .id(suggestion.suggestionID)
                            .transition(ComposerMotion.inputTransition(reduceMotion))
                    }
                    if let offer = visibleContextSwitchOffer {
                        ContextSwitchBar(
                            offer: offer,
                            currentModel: effectiveModel,
                            currentEffort: effectiveEffort,
                            ownerLabel: openStallOwnerLabel,
                            routing: routingCard == "switch:\(offer.offerID)",
                            canControlPreparation: store.ownerRouter.ownerAccepts(
                                store.openHostID, \.contextSwitchControls),
                            onSwitch: { answerContextSwitch(offer, .accept) },
                            onDecline: { answerContextSwitch(offer, .dismiss) },
                            onCancel: { answerContextSwitch(offer, .cancel) },
                            onUseDigest: { answerContextSwitch(offer, .useDigest) },
                            onDismiss: { answerContextSwitch(offer, .dismiss) },
                            onMute: { answerContextSwitch(offer, .doNotSuggestAgain) })
                            .id(offer.offerID)
                            .transition(ComposerMotion.inputTransition(reduceMotion))
                    }
                    // A prompt that landed in the wrong project (docs/PROJECT_MISROUTE.md). The run
                    // is already halted, so this is the ask the user has to answer before the chat
                    // means anything — it sits below the informational cards for that reason.
                    if let misroute = visibleProjectMisroute {
                        ProjectMisrouteBar(
                            alert: misroute,
                            ownerLabel: openStallOwnerLabel,
                            routing: routingCard == "misroute:\(misroute.alertID)",
                            canChooseCarry: store.ownerRouter.ownerAccepts(
                                store.openHostID, \.misrouteCarryChoice),
                            onRestart: { carry in
                                answerProjectMisroute(
                                    misroute, .restartInSuggestedProject, carryChanges: carry)
                            },
                            onStay: { answerProjectMisroute(misroute, .dismiss) },
                            onMute: { answerProjectMisroute(misroute, .doNotSuggestAgain) })
                            .id(misroute.alertID)
                            .transition(ComposerMotion.inputTransition(reduceMotion))
                    }
                    // A chat parked in the file-lock queue (or caught in a lock deadlock) must
                    // explain itself where the user is about to type into what looks like a
                    // frozen chat — beside the send button, not buried at the transcript's tail.
                    if let wait = visibleWorkerLockWait {
                        WorkerLockWaitBanner(
                            wait: wait,
                            additionalWaiterCount: max(0, workerLockWaits.count - 1),
                            onView: { panels.revealWorkers() })
                            .transition(ComposerMotion.inputTransition(reduceMotion))
                    }
                    if let wait = openLockWait {
                        LockContentionBanner(
                            wait: wait,
                            onTakeOver: lockTakeOver,
                            // Only the owning Mac's loop can act on the answer, so a peer-owned
                            // chat shows the wait without the buttons.
                            onAuthorityDecision: store.openHostID != nil ? nil : { decision in
                                guard let id = session?.id else { return }
                                store.resolveLockAuthorityWait(sessionID: id, decision)
                            })
                            .transition(ComposerMotion.inputTransition(reduceMotion))
                    }
                    // A host command that looks wedged is the same shape of ask as a permission
                    // request — the user has to answer it before the turn can move on — so it
                    // surfaces the same way, in the composer's glass rather than as a button in
                    // scrollback that scrolls away from the person who needs to press it.
                    if let stall = openStall {
                        ProcessStallBar(
                            stall: stall,
                            onKill: { Task { await store.resolveOpenSessionStall(stall.id, kill: true) } },
                            onDismiss: { Task { await store.resolveOpenSessionStall(stall.id, kill: false) } },
                            answerable: canAnswerOpenStall,
                            ownerLabel: openStallOwnerLabel)
                            .id(stall.id)
                            .transition(ComposerMotion.inputTransition(reduceMotion))
                    }
                    if let approval = store.openApprovals.first {
                        Group {
                            if approval.toolName == AskUserQuestion.toolName,
                                let questions = AskUserQuestion.questions(from: approval.input)
                            {
                                AskUserQuestionBar(request: approval, questions: questions)
                            } else {
                                ApprovalBar(request: approval)
                            }
                        }
                        .id(approval.id)
                        .transition(ComposerMotion.inputTransition(reduceMotion))
                    }
                }
                // The bottom inset is both breathing room and a clear reveal runway. In motion,
                // the card passes through that runway before the viewport clips it.
                // Dropped to zero when the slot is empty, so an idle composer's glass is exactly
                // the composer — the insets belong to the cards, not to the slot.
                .padding(.horizontal, hasComposerRevealContent ? 8 : 0)
                .padding(.vertical, hasComposerRevealContent ? 8 : 0)
            }
            .modifier(BoundedComposerReveal(
                maxHeight: max(0, maxHeight - composerChromeHeight),
                animation: transcriptSettling ? nil : ComposerMotion.layout(reduceMotion)))
            // Keep the reveal slot at the composer's full width even when it has no child. Only
            // its height can now change, so the outer glass grows straight upward instead of the
            // request resolving from an intrinsic point into its final horizontal footprint.
            //
            // This slot MUST keep contributing its height to this VStack. Everything that makes a
            // popup read as part of the composer is measured from this stack's height: the glass
            // background and `glassEffect` shape drawn behind it, the card's shadow, the hit
            // region the popup's own buttons live inside, and `floatingComposerHeight` — which is
            // what reserves the transcript's tail inset and places its bottom fade. A zero-height
            // slot (`frame(height: 0)`) leaves the popup painting over bare transcript, outside
            // the glass and outside every hit-testable rectangle, so its buttons cannot be
            // clicked. Keep composer chrome still by isolating the chrome's geometry (see
            // `geometryGroup` on `composer` below), never by taking the popup out of the layout.
            .frame(maxWidth: .infinity, alignment: .bottom)
            // `BoundedComposerReveal` is a ScrollView, so it already clips cards moving through
            // this reveal viewport. An alpha mask here used to add an 8pt dissolve, but it also
            // forced the entire popup (including text and controls) through an offscreen texture.
            // On Retina displays that texture was occasionally sampled between pixels, making
            // Workers and the other composer popups visibly softer than the composer below.
            .clipped()
            composer
                .layoutPriority(1)
                // The reveal slot above grows and collapses this stack on a spring, and an
                // in-flight ancestor animation is resolved by every descendant that reads
                // ancestor geometry — which is how the branch/status row came to launch up from
                // below whenever a request opened the card. `geometryGroup` makes the chrome
                // resolve its layout as one unit against its own frame, so the row stays put
                // while the popup above it runs its reveal.
                .geometryGroup()
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    // ui-s2 item 2: it feeds the reveal's max height, so an equal value must not
                    // re-publish.
                    if UIUpdateCounters.changed(composerChromeHeight, height) { composerChromeHeight = height }
                }
        }
        // The reveal viewport above already caps itself at `maxHeight - composerChromeHeight`.
        // Keep the combined stack at that intrinsic total instead of wrapping it in another
        // finite `frame(maxHeight:)`: that outer frame is vertically flexible and the ZStack's
        // full-height proposal turns its ceiling into the idle height.
        .fixedSize(horizontal: false, vertical: true)
        .background(inactiveGlassScrim, in: .rect(cornerRadius: 16))
        .glassEffect(.regular.tint(composerGlassTint), in: .rect(cornerRadius: 16))
        .animation(.easeInOut(duration: 0.15), value: controlActiveState)
        // The glass itself does not claim pointer events. The solid shape prevents clicks in the
        // request/composer breathing room from landing on the transcript behind the floating card.
        .contentShape(.rect(cornerRadius: 16))
        .shadow(color: .black.opacity(0.18), radius: 12, x: 0, y: 4)
        .chatColumn(
            maxWidth: contentMaxWidth, inset: transcriptInset,
            resizeWidth: columnWidth, settling: transcriptSettling)
        // Do not animate the inherited approval of a chat that is merely being opened; live
        // requests animate once the transcript has completed its first stable layout.
        .animation(
            transcriptSettling ? nil : ComposerMotion.layout(reduceMotion),
            value: store.openApprovals.first?.id)
        // The lock card grows and collapses the same glass, so it rides the same spring.
        .animation(
            transcriptSettling ? nil : ComposerMotion.layout(reduceMotion),
            value: openLockWait != nil)
        .animation(
            transcriptSettling ? nil : ComposerMotion.layout(reduceMotion),
            value: visibleWorkerLockWait?.id)
        // As does the hang alert, which can arrive and retire mid-turn on its own.
        .animation(
            transcriptSettling ? nil : ComposerMotion.layout(reduceMotion),
            value: openStall?.id)
        // The Autoship follow-up is retained by the store, but its identity changes for a later
        // push so the same glass expands and collapses with the normal composer spring.
        .animation(
            transcriptSettling ? nil : ComposerMotion.layout(reduceMotion),
            value: visibleAutoshipPRSuggestion.map { "\($0.suggestionID):\($0.commit ?? "")" })
        // Context Switch is another app-originated reveal card; its identity changes when the
        // detected situation changes, while its phase morphs in place during preparation.
        .animation(
            transcriptSettling ? nil : ComposerMotion.layout(reduceMotion),
            value: visibleContextSwitchOffer?.offerID)
        .animation(
            transcriptSettling ? nil : ComposerMotion.layout(reduceMotion),
            value: visibleContextSwitchOffer?.phase)
        // Same shape for the wrong-project card: identity when the detection changes, phase while
        // the restart runs in place.
        .animation(
            transcriptSettling ? nil : ComposerMotion.layout(reduceMotion),
            value: visibleProjectMisroute?.alertID)
        .animation(
            transcriptSettling ? nil : ComposerMotion.layout(reduceMotion),
            value: visibleProjectMisroute?.phase)
        .animation(
            transcriptSettling ? nil : ComposerMotion.layout(reduceMotion),
            value: composerHeight)
        // The workers bar grows and retires the same glass as a wave starts and finishes; its
        // counts change constantly while it's up, so the animation keys on presence, not content.
        .animation(
            transcriptSettling ? nil : ComposerMotion.layout(reduceMotion),
            value: visibleWorkerProgress != nil)
        // The monitoring card arrives as a turn ends and retires when the watch fires or is
        // stopped — both moments the user is looking at the composer, so both get the spring.
        .animation(
            transcriptSettling ? nil : ComposerMotion.layout(reduceMotion),
            value: isMonitoring)
        .padding(.bottom, 12)
        // The one measurement both the transcript's tail spacer and its fade are placed from.
        // The cluster's own growth is a spring (`ComposerMotion.layout`), but this measurement
        // lands as one final value — geometry reports the layout endpoint, not the animation's
        // frames — so an un-animated write would snap everything placed from it (the tail
        // spacer, the fade, the chevron) while the glass is still gliding. Re-animating the
        // write with the same spring keeps them all in step with the composer. While a freshly
        // opened chat settles, the write stays instant: its first measurement must place the
        // transcript, not slide it.
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            // ui-s2 item 2: compare before assigning (see the worker cluster's twin above).
            guard UIUpdateCounters.changed(floatingComposerHeight, height) else { return }
            if transcriptSettling {
                floatingComposerHeight = height
            } else {
                withAnimation(ComposerMotion.layout(reduceMotion)) {
                    floatingComposerHeight = height
                }
            }
        }
    }

    /// The transcript's bottom dissolve. Fully drawn until just above the floating cluster, then a
    /// gradient that takes the prose to nothing a short way inside the glass, and nothing at all
    /// below that — so a line scrolling under the composer fades away instead of being sliced by
    /// the card's edge or showing through it half-legibly. Anchored to the measured cluster height,
    /// so it rides up and down with the card. The cutout uses the composer's chat column rather
    /// than the scroll surface's full width: the fade must not wash over the vertical scroller.
    private var transcriptBottomFade: some View {
        VStack(spacing: 0) {
            Color.black
            transcriptColumnCutout(
                LinearGradient(
                    colors: [.clear, .black], startPoint: .top, endPoint: .bottom))
                .frame(height: transcriptFadeDepth)
            transcriptColumnCutout(Color.black)
                .frame(height: max(0, floatingComposerHeight - transcriptFadeOverlap))
        }
    }

    /// Keeps the fade mask solid outside the floating composer's footprint. The destination-out
    /// column is transparent at the bottom (or increasingly transparent through the gradient),
    /// while the scrollbar and outer transcript surface retain the opaque mask they need.
    private func transcriptColumnCutout<Mask: View>(_ mask: Mask) -> some View {
        ZStack {
            Color.black
            mask
                .blendMode(.destinationOut)
                .chatColumn(
                    maxWidth: contentMaxWidth, inset: transcriptInset,
                    resizeWidth: columnWidth, settling: transcriptSettling)
        }
        .compositingGroup()
    }

    private var composer: some View {
        // Tighter than the 8pt used between controls *within* a row: the things stacked here are
        // small pills, a rail and its caption, and a full 8pt gap around each left the card's
        // lower half reading much taller than the field it belongs to.
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                // A per-session branch name only makes sense on the classic worktree path. nvrsion
                // sessions share one workspace, so instead of leaking that internal name we show a
                // simple "nvrsion is on" badge in the same spot.
                //
                // This label sits in the same glass as the reveal slot above it, so switching into a
                // chat that already has a request open swaps the label in the very update that grows
                // the card. Inheriting that spring made the label resolve the card's in-flight
                // geometry on its own — it launched up from below, in its own compositing layer, over
                // the pills it shares the row with. `geometryGroup` stops it reading the growing
                // card's interpolated geometry, and the local transaction replaces whatever spring
                // the slot is running with a short crossfade in place: the label settles on its own
                // while the request runs its reveal.
                Group {
                    if nvrsionActive {
                        nvrsionLabel
                    } else {
                        branchLabel
                    }
                }
                .transition(.opacity)
                .geometryGroup()
                .transaction { txn in
                    txn.animation = transcriptSettling
                        ? nil
                        : .easeInOut(duration: reduceMotion ? 0.1 : 0.15)
                }
                Spacer()
                // Provider status + context window + subscription quota, sitting just above
                // the chat box's upper-right corner. Trailing-inset to line the text up with
                // the text field's trailing edge (matching the controls row below the field).
                if showsStatusIndicator {
                    StatusFeedIndicator(palette: palette, monochrome: true)
                }
                QuotaIndicator(
                    palette: palette, contextUsage: contextUsage, backend: quotaBackend,
                    monochrome: true,
                    onCompact: compactAction,
                    isCompacting: session.map { store.compactingSessionIDs.contains($0.id) } ?? false,
                    compactDisabled: isBusy || remoteTyping != nil,
                    compactIssue: session.flatMap { store.compactionFailures[$0.id] })
            }
            .padding(.trailing, sendButtonWidth + 8)
            // Follow-ups the user submitted while the agent is still working, held to send the
            // instant the current turn finishes. Each is shown as its own pill (with its
            // attachments) and can be cancelled individually; they still send as one combined turn.
            if let queued = session?.queuedMessages, !queued.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    // Earlier messages move up as follow-ups arrive; keep their pills on ordinary
                    // queue rows and anchor Interject to the stable bottom row beside the newest
                    // message. With one queued message, that message is both oldest and newest.
                    ForEach(queued.dropLast()) { message in
                        queuedMessageBar(message)
                            .padding(.trailing, sendButtonWidth + 8)
                    }
                    HStack(alignment: .center, spacing: 8) {
                        queuedMessageBar(queued[queued.index(before: queued.endIndex)])
                            .frame(maxWidth: .infinity, alignment: .leading)
                        // Offered for either origin: a peer-owned chat's queue lives on its owner,
                        // and the interrupt it routes there drains that queue the same way.
                        Button("Interject") {
                            Task { await store.interruptOpenSessionAndSendQueue() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        // Softer than system red so the label doesn't glare in the composer.
                        .tint(Color(hue: 0.0, saturation: 0.52, brightness: 0.72))
                        .help("Interject: interrupt the current run and send the queued messages now")
                    }
                }
            }
            // Staged attachments (attach button / paste / drag), shown above the field. Hidden in
            // an archived chat, where the composer is inert.
            if !attachments.isEmpty && !isArchived {
                ComposerAttachmentBar(attachments: $attachments)
                    .padding(.trailing, sendButtonWidth + 8)
            }
            // Someone is typing in this chat on another device: name them here while their
            // draft streams into the locked field below (one typer per session at a time).
            if let typing = remoteTyping {
                remoteTypingBar(typing)
                    .padding(.trailing, sendButtonWidth + 8)
            }
            HStack(
                // Archived chats only ever show the shorter Unarchive button, not the
                // full action column, so the top/bottom heuristic below (which exists to
                // keep a live Send/Stop pinned to the top of a tall growing field) doesn't
                // apply — always pin Unarchive to the field's bottom instead.
                alignment: isArchived
                    ? .bottom
                    : composerHeight + 16 < composerActionColumnHeight ? .top : .bottom,
                spacing: 8
            ) {
                // Conversational sessions can always be resumed by sending — even
                // after an interrupt or an errored turn — so the composer stays
                // usable whenever a session is open. While a turn runs, sending
                // *queues* the message (see `send()`); the trailing button shows Stop
                // when the box is empty and a send/queue arrow once the user types.
                ChatInputField(
                    text: $draft,
                    placeholder: isArchived ? "Unarchive to send messages…"
                        : remoteTyping.map { "\(typerName($0)) is typing…" } ?? "Message the agent…",
                    submitMode: submitMode,
                    isEnabled: session != nil && !isArchived && remoteTyping == nil
                        && store.dataRootReadOnlyNotice == nil,
                    height: $composerHeight, onSend: { _ in send() },
                    onAttach: { attachments.append(contentsOf: $0) },
                    onDropTargetedChanged: { composerDropTargeted = $0 },
                    // ⌘⌥-arrow moves the Intelligence rail from inside the field. Only offered
                    // while the rail is actually on screen; otherwise the model/effort menus
                    // are the control and the chord is left alone.
                    onIntelligenceStep: intelligenceRoutingActive
                            && composerModelOverride == nil
                        ? { stepSessionIntelligence($0) } : nil,
                    modelOverride: composerModelOverride)
                    .frame(height: composerHeight)
                    .help(store.dataRootReadOnlyNotice ?? "")
                    .padding(8)
                    .background(AppTheme.composerFill, in: .rect(cornerRadius: 8))
                    // Light up the field's border while a file/image drag hovers it.
                    .overlay {
                        if composerDropTargeted {
                            RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(composerAccent, lineWidth: 2)
                                .allowsHitTesting(false)
                        }
                    }
                    // An archived chat is inert, so don't glow even if its effort was orchestra; the
                    // glow also retires once orchestra has run for a full turn (see
                    // `showsOrchestraGlow`). Cap the pulse below the home screen's full swell so the
                    // glow stays a calm presence while you're reading a conversation.
                    .orchestraGlow(active: showsOrchestraGlow, peakBrightness: 0.6)
                // The largest action stack (Stop + stash) is always present as a hidden layout
                // footprint. Session selection briefly used to render the smaller Send stack —
                // or only Unarchive — before metadata loaded, changing this row's height and
                // pulling the entire bottom-anchored composer upward a frame later.
                ZStack(alignment: .bottom) {
                    composerActionColumnFootprint
                    if isArchived {
                        // Read-only chat: the send/cmd-return control is replaced by Unarchive,
                        // the only way to make the composer and messages interactive again. No
                        // stash button either — there's nothing to type, so nothing to set aside.
                        Button(action: unarchive) {
                            Text("Unarchive")
                                .font(.callout.weight(.medium))
                                .fixedSize()
                        }
                        .buttonStyle(.borderedProminent)
                        .help("Unarchive this chat to send messages and interact with it")
                    } else {
                        composerActionColumn
                    }
                }
            }
            // ui-s2 item 2: preference re-delivery of the stored height writes nothing.
            .onPreferenceChange(ComposerActionColumnHeightKey.self) { height in
                if UIUpdateCounters.changed(composerActionColumnHeight, height) { composerActionColumnHeight = height }
            }
            HStack(alignment: .composerControlRow, spacing: 8) {
                autoToggle
                // Shipping implies Auto, so the Merge control is only meaningful when Auto
                // is on. It slides out from behind the Auto button when Auto is enabled
                // and tucks back under it when Auto is turned off. Under nvrsion the trunk is
                // promoted at the project level, so a per-chat Merge toggle is meaningless and
                // hidden entirely.
                if autoOn && !nvrsionActive {
                    shipControl
                        .transition(.move(edge: .leading).combined(with: .opacity))
                }
                // Attach files/images. Sits with the left-hand controls (not beside the field) so
                // it never indents the composer. The row's `.disabled(isArchived)` keeps it inert
                // in an archived chat.
                ComposerAttachButton(isEnabled: session != nil) { picked in
                    attachments.append(contentsOf: picked)
                }
                Spacer()
                // Speed belongs with the model it applies to, so it sits against the rail rather than
                // among the automation toggles. The Spacer absorbs its width when it names itself.
                if fastModeOffered {
                    FastModeControl(
                        presentation: fastModePresentation, hasHistory: true,
                        isEnabled: !awaitingInitialModelSelection, accent: composerAccent
                    ) { enabled in
                        Task { await store.setOpenSessionFastMode(enabled) }
                    }
                }
                // Reserve the rail + route-preview stack even while the selected session's
                // backend metadata is unavailable. The fallback Model/Effort menus are shorter;
                // without this invariant footprint the composer begins one caption-line lower
                // and pops up as soon as a routable session finishes loading.
                // Center the rail and route-preview caption as one aggregate against the buttons
                // across from it. Aligning on the rail alone leaves the caption hanging below the
                // row's midpoint and makes the whole stack read too low.
                ZStack(alignment: Alignment(horizontal: .trailing, vertical: .center)) {
                    composerIntelligenceControlsFootprint
                    if intelligenceRoutingActive {
                        VStack(alignment: .leading, spacing: Self.intelligenceCaptionSpacing) {
                            IntelligenceSlider(
                                level: sessionIntelligenceLevelBinding,
                                orchestraTier: sessionOrchestraTierBinding,
                                // Locked once the chat runs Orchestra: from there the model is the
                                // supervisor in Settings rather than a stop on this rail, and the
                                // mode holds for the chat's life — so the rail has nothing left to
                                // move. It stays visible (parked on the Orchestra node) so the
                                // chat still reads as orchestrated.
                                enabled: !awaitingInitialModelSelection
                                    && !isArchived && !isOrchestra && composerModelOverride == nil,
                                orchestraAvailable: isControlProject,
                                animationsSettled: !transcriptSettling,
                                composerText: draft,
                                routeDescription: sessionRouteAccessibilityDescription,
                                unavailableReason: composerOverrideLockReason
                                    ?? (isArchived
                                        ? "This chat is archived — its Intelligence level can't be changed."
                                        : isOrchestra ? orchestraLockReason : nil),
                                onLevelPreviewChanged: { preview in
                                    if sliderIntelligenceLevelPreview != preview {
                                        sliderIntelligenceLevelPreview = preview
                                    }
                                },
                                onOrchestraPreviewChanged: { sliderOrchestraPreview = $0 })
                            sessionRouteSelectionPreview
                        }
                        .padding(.top, -Self.intelligenceStackLift)
                        .padding(.bottom, Self.intelligenceCaptionBottomInset)
                    } else {
                        HStack(spacing: 8) {
                            modelMenu
                            effortMenu
                        }
                        .disabled(awaitingInitialModelSelection)
                    }
                }
                // Keep the rail/caption aggregate in place while the single-line controls use
                // the row alignment's small optical lift (see `.composerControlRow`).
                .alignmentGuide(.composerControlRow) { $0[VerticalAlignment.center] }
                // The stash box, in the send button's column so the ⬇︎ above drops straight
                // into it. It takes the place of this row's trailing inset rather than adding
                // height beside the text field. Archived chats disable the whole row, the box
                // with it — there's no live composer to pull a prompt into.
                // `appliesSettings: false`: an existing chat keeps its own project, branch and
                // intelligence — a pull here restores the words, not the setup they were
                // written under (see `pull`).
                PromptStashBox(accent: composerAccent, appliesSettings: false, onPull: pull)
                    .frame(width: sendButtonWidth)
            }
            // Pulls this row up closer to the field above it — the outer VStack's 5pt spacing
            // (tuned for the pill/typing rows higher up) otherwise reads as extra air under a
            // composer that's already snug against its field.
            .padding(.top, -3)
            .animation(.easeInOut(duration: 0.25), value: autoOn)
            .animation(.easeInOut(duration: 0.25), value: session?.autoShip)
            .task(id: session?.projectID) { await loadShipBranches() }
            .font(.callout)
            // The mode/model controls go inert (and dim) alongside the field in an
            // archived chat — only Unarchive stays live.
            .disabled(isArchived)
        }
        // Card padding — the chrome inside the glass, in place of the bare top/bottom insets the
        // divider-ruled strip used to carry. The bottom is trimmed below the top: the controls
        // row ends in a caption line ("GPT-6.1 Sol · Extra") whose descender space already reads
        // as padding, so matching the top's inset there left the card bottom-heavy.
        .padding(.horizontal, 14)
        // An attached request already contributes the card's top inset; close the space between
        // the two sections so they read as one surface. The same layout spring eases this value.
        .padding(.top, store.openApprovals.first == nil ? 10 : 5)
        .padding(.bottom, 4)
        // Stream this composer's draft to the mesh (throttled in the store) so every other
        // device viewing this chat sees it live and locks its own composer; an emptied field —
        // including the clear in `send()` — consumes the shared draft and empties theirs too.
        .onChange(of: draft) { _, text in
            guard let id = session?.id, !isArchived else { return }
            // Text this composer just took from the mesh is already the shared draft — echoing
            // it back out would claim the editing lock on every other device for a change the
            // user never made.
            guard meshDraftEcho != text else { meshDraftEcho = nil; return }
            meshDraftEcho = nil
            store.composerDraftChanged(id, text: text)
        }
        // The other device's draft changed (typed, settled, or consumed): mirror its text in
        // this field, or clear it — the composer's text is one draft shared across the mesh.
        .onChange(of: sharedComposerDraft) { old, new in
            sharedComposerDraftChanged(from: old, to: new)
        }
        // Switching chats (or closing to none) releases the editing lock on the one we left,
        // leaving its text as that chat's shared draft for whoever picks it up next.
        .onChange(of: session?.id) { old, _ in
            if let old { store.composerDraftEnded(old) }
        }
        .onDisappear {
            if let id = session?.id { store.composerDraftEnded(id) }
        }
    }

    /// Fixed trailing-column contents for the message row. The hidden title-sized Stop symbol
    /// makes Send and Stop occupy the same vertical slot; the stash arrow therefore stays on the
    /// same baseline through both live status changes and the first frame of a session switch.
    private var composerActionColumn: some View {
        VStack(spacing: 6) {
            ZStack {
                Image(systemName: "stop.circle.fill")
                    .font(.title2)
                    .hidden()
                    .accessibilityHidden(true)
                if isBusy && !canSend {
                    Button { Task { await store.interruptOpenSession() } } label: {
                        Image(systemName: "stop.circle.fill").font(.title2)
                    }
                    .buttonStyle(.plain)
                    .help("Interrupt the running turn")
                } else if isMonitoring && !canSend
                            && store.ownerRouter.ownerSupports(
                                store.openHostID, { $0.canStopBackgroundWatches }) {
                    // Nothing is running, but the chat isn't finished either — it's holding a watch
                    // open, and until that fires (or the user types) it will sit here. Stop is the
                    // deliberate way out, and it belongs in the slot the user already reaches for to
                    // make a chat stop. Only with an empty draft: the moment there's something to
                    // send, sending it is the more useful button — and it ends the wait anyway.
                    // The watches are processes on the host that armed them, so a peer-owned chat
                    // routes Stop there — offered only when that owner takes the verb.
                    Button { Task { await store.stopOpenSessionMonitors() } } label: {
                        Image(systemName: "stop.circle.fill").font(.title2)
                    }
                    .buttonStyle(.plain)
                    .help("Stop watching — end the background watches this chat is waiting on")
                } else {
                    Button(action: send) {
                        SubmitKeyIcon(mode: submitMode)
                    }
                    .buttonStyle(.plain)
                    .help(store.dataRootReadOnlyNotice ?? (routedRouteAvailable
                        ? (isBusy
                            ? "Queue this message — it sends when the agent finishes its turn"
                            : isMonitoring
                                ? "Send now — this chat is still watching in the background"
                                : submitMode.detail)
                        : quotaHoldNote))
                    // Locked while another device is typing here — the mesh-wide "one typer
                    // per session" contract, matching the disabled field beside it. Also locked
                    // in a data root a newer build advanced (the help text carries the notice).
                    .disabled(!canSend || remoteTyping != nil
                        || store.dataRootReadOnlyNotice != nil)
                }
            }
            Divider()
            PromptStashDropButton(canStash: hasStashableDraft, onStash: stashDraft)
        }
        .frame(width: sendButtonWidth)
    }

    /// The action column's maximum natural height, retained even when an archived session swaps
    /// the column for its shorter Unarchive button.
    private var composerActionColumnFootprint: some View {
        VStack(spacing: 6) {
            Image(systemName: "stop.circle.fill").font(.title2)
            // Mirrors PromptStashDropButton's glyph metrics exactly (13pt / 15pt tall) so this
            // invariant footprint keeps the real column's height.
            Image(systemName: "arrow.down")
                .font(.system(size: 13, weight: .semibold))
                .frame(height: 15)
        }
        .frame(width: sendButtonWidth)
        .background {
            GeometryReader { proxy in
                Color.clear.preference(key: ComposerActionColumnHeightKey.self, value: proxy.size.height)
            }
        }
        .hidden()
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    /// Dynamic-Type-aware maximum footprint of the lower control row. Reusing the real route
    /// preview keeps this exactly in step with its scaled caption height without a magic constant.
    private var composerIntelligenceControlsFootprint: some View {
        VStack(alignment: .leading, spacing: Self.intelligenceCaptionSpacing) {
            Color.clear.frame(
                width: IntelligenceSlider.preferredWidth,
                height: IntelligenceSlider.preferredHeight)
            IntelligenceRoutePreview(model: nil, effort: nil, isPending: false)
        }
        .padding(.top, -Self.intelligenceStackLift)
        .padding(.bottom, Self.intelligenceCaptionBottomInset)
        .hidden()
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    /// The friendly label for a remote typer, never blank.
    private func typerName(_ typing: ComposerTypingState) -> String {
        typing.deviceName.isEmpty ? "Another device" : typing.deviceName
    }

    /// This chat's shared draft changed on another device — apply it to the field.
    ///
    /// An `editing` entry streams live into the (locked) field, so the text being typed elsewhere
    /// appears exactly where it will be picked up. A *settled* entry (the other device stopped
    /// typing) stays there once the lock lifts: the text carries on where they left off, on
    /// every device. A tombstone means the draft was consumed there (sent) or emptied, so this
    /// field empties too — but only the part that came from the mesh; anything typed here since
    /// stands, and is itself the newer shared draft.
    private func sharedComposerDraftChanged(
        from old: ComposerTypingState?, to new: ComposerTypingState?
    ) {
        guard let id = session?.id, !isArchived else { meshDraftSession = nil; return }
        // This value is keyed off the open chat, so switching chats changes it too — that's a
        // different chat's draft arriving, not a change to the one that was on screen.
        let switched = meshDraftSession != id
        meshDraftSession = id
        guard let new else {
            guard !switched, old != nil, draft == meshDraft else { return }
            meshDraft = nil
            applyMeshDraft("")
            return
        }
        // On a chat switch, adopt a settled draft only into an empty field: the text sitting
        // there was carried in from the chat we just left, and is not this chat's draft to
        // overwrite. A live one always lands — the field is locked to mirror its typer.
        guard new.editing || !switched || draft.isEmpty else { return }
        meshDraft = new.text
        applyMeshDraft(new.text)
    }

    /// Put mesh-sourced text in the composer without streaming it back out (see the `draft`
    /// `onChange` — `meshDraftEcho` is the one update it swallows).
    private func applyMeshDraft(_ text: String) {
        guard draft != text else { return }
        meshDraftEcho = text
        draft = text
    }

    /// Names the device editing this chat's draft, shown where the queued pills sit while the
    /// field below is locked. The draft itself streams into that field, not into this bar.
    private func remoteTypingBar(_ typing: ComposerTypingState) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "ellipsis.bubble")
            Text("\(typerName(typing)) is typing…")
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .font(.callout)
        .foregroundStyle(composerAccent)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(AppTheme.composerFill, in: .rect(cornerRadius: 12))
        .help("Someone is composing a message for this chat on another device. Their text "
            + "appears in this composer as they type, and unlocks for you when they stop.")
    }

    /// A "message queued" pill shown above the composer while a follow-up waits for the current
    /// turn to finish. Shows the message text and its attachment chips; tapping ✕ cancels just
    /// this message and drops its text (and attachments) back in the composer.
    private func queuedMessageBar(_ message: QueuedMessage) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "clock")
                    .foregroundStyle(.secondary)
                Text(queuedDisplayText(message))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button {
                    Task { await cancelQueued(message) }
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Cancel this queued message")
            }
            // The queued message's attachments, shown as display-only chips (the whole message is
            // cancelled as a unit via ✕ above, so the chips carry no per-attachment remove).
            if !message.attachments.isEmpty, let worktree = session?.worktreePath {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(message.attachments) { attachment in
                            ComposerAttachmentChip(
                                attachment: .fromQueued(attachment, worktreeRoot: worktree),
                                onRemove: nil)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(AppTheme.composerFill, in: .rect(cornerRadius: 12))
        .help("This message will send automatically when the agent finishes its current turn.")
    }

    /// The one-line label for a queued pill: the message text, or — for an attachment-only
    /// message — the attachment names (the chips below already show them), so it's never blank.
    private func queuedDisplayText(_ message: QueuedMessage) -> String {
        if !message.text.isEmpty { return message.text }
        return message.attachments.map(\.filename).joined(separator: ", ")
    }

    /// Cancel a single queued message and, unless the user has already started a new message,
    /// refill the composer with its text and restore its attachments as real chips.
    private func cancelQueued(_ message: QueuedMessage) async {
        guard let removed = await store.cancelOpenQueuedMessage(id: message.id) else { return }
        let composerEmpty = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && attachments.isEmpty
        guard composerEmpty else { return }
        draft = removed.text
        if let worktree = session?.worktreePath {
            attachments = removed.attachments.map { .fromQueued($0, worktreeRoot: worktree) }
        }
    }

    /// Whether the ⬇︎ button has anything to drop into the stash — typed text, or staged
    /// attachments on their own (which the stash carries along with the prompt).
    private var hasStashableDraft: Bool {
        !isArchived && hasSendableContent
    }

    /// Set the typed prompt (and anything staged with it) aside and clear the composer, tagged
    /// with this chat's name so the stash still reads sensibly once it holds prompts from
    /// several chats. Clearing the draft also ends the mesh typing indicator, exactly as
    /// sending does.
    private func stashDraft() {
        guard PromptStash.shared.stash(
            draft, attachments: attachments, origin: session?.title, settings: stashedSettings)
        else { return }
        draft = ""
        attachments = []
    }

    /// This chat's setup, captured alongside the prompt. Automatic routing records its level;
    /// a concrete choice from the clickable labels records the pair while the rail remains at
    /// its nearest matching detent.
    private var stashedSettings: StashedComposerSettings {
        StashedComposerSettings(
            projectID: session?.projectID.rawValue,
            projectName: session.flatMap { store.project($0.projectID) }?.name,
            branch: nvrsionActive ? nil : session?.branch,
            intelligence: intelligenceRoutingActive
                && !sessionManualSelectionActive
                && composerModelOverride == nil
                && !isOrchestra ? sliderIntelligenceLevel : nil,
            orchestra: composerModelOverride == nil && isOrchestra ? true : nil,
            model: composerModelOverride?.selection.model ?? (sessionManualSelectionActive
                ? sessionPreviewModel : (intelligenceRoutingActive ? nil : effectiveModel)),
            effort: composerModelOverride?.selection.effort ?? (sessionManualSelectionActive
                ? sessionPreviewEffort
                : (intelligenceRoutingActive || isOrchestra ? nil : effectiveEffort)),
            auto: autoOn,
            ship: session?.autoShip,
            fastMode: session?.fastMode == true ? true : nil)
    }

    /// Load a prompt pulled out of the stash back into this composer, media and all — and
    /// nothing else. A stashed prompt's recorded setup (project, branch, worktree, intelligence,
    /// model/effort, Auto/Ship, Hydrangea) belongs to the composer it was written in; an
    /// existing chat already has its own, and quietly re-pointing a live chat's branch or model
    /// because of where a sentence was typed is not what pulling text back should mean. Those
    /// settings still travel with the entry and are still shown in the viewer — they're restored
    /// when the prompt is pulled into a new-chat composer, which has no setup of its own yet.
    private func pull(_ prompt: StashedPrompt) {
        appendPulledPrompt(prompt.text, to: &draft)
        attachments.append(contentsOf: prompt.attachments.map(\.composerAttachment))
    }

    private func send() {
        // Quota hold: refuse the send with its draft untouched until the user moves the
        // Intelligence bar to an available lane or the current window resets.
        guard routedRouteAvailable else {
            store.lastError = quotaHoldNote
            return
        }
        // Locked while another device is typing here (mirrors the disabled field/button —
        // this guards the keyboard path against a lock landing mid-keystroke).
        guard remoteTyping == nil else { return }
        let typedOverride = composerModelOverride
        let trimmed = (typedOverride?.promptText(in: draft) ?? draft)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Allow an attachment-only message (no typed text), but never an empty send.
        guard !trimmed.isEmpty || !attachments.isEmpty else { return }
        // Hand the staged attachments to the send Task and clear the composer immediately.
        let staged = attachments
        if let selection = typedOverride?.selection {
            // Consume the temporary restore point: after send this concrete pair intentionally
            // becomes the chat's manual lane, just like choosing it from the routed subtext.
            preComposerOverrideIntelligenceLevel = nil
            preComposerOverrideOrchestraSelected = nil
            sliderOrchestraSelected = false
            clearSessionRoutedSelection()
            sliderManualModel = selection.model
            sliderManualEffort = selection.effort
            sliderIntelligenceLevel = closestSessionIntelligenceLevel(
                toModel: selection.model,
                effort: selection.effort,
                purpose: routedPurpose)
        }
        // Kept so a message to a chat on another Mac that was not sent comes back whole.
        let unsentDraft = draft
        // The chat this message belongs to. `draft` is not keyed by chat and the store sends to
        // whichever chat is open when it is called, so everything after the clear below checks
        // that this chat is still the open one before it touches the composer or the store.
        let originSessionID = store.openSessionID
        let originHostID = store.openHostID
        let originTitle = session?.title
        let originStillOpen = {
            store.openSessionID == originSessionID && store.openHostID == originHostID
        }
        // A message that was not sent and whose chat is no longer open cannot go back into the
        // composer (it is another chat's now, and the mesh would share it as that chat's draft):
        // set it aside in the prompt stash, tagged with its chat, where any composer can pull it.
        let setAside = { (why: String) in
            PromptStash.shared.stash(unsentDraft, attachments: staged, origin: originTitle)
            store.lastError = why + " Your message is saved in the prompt stash."
        }
        draft = ""
        attachments = []
        // While the agent is busy this queues the message (the controller holds it and sends
        // it the moment the current turn finishes); otherwise it sends immediately.
        // Sending is a deliberate "show me what happens next" — jump to the bottom even
        // if the user had scrolled up to read history.
        scrollToBottomRequest += 1
        let text = SingularityPreparation.prepare(trimmed)
        Task {
            // Read each attachment's bytes off the main thread — media can be large.
            let pending = await Task.detached { staged.compactMap { try? $0.pending() } }.value
            // The user switched chats during the read: the store would send this to the chat
            // now open, and the setters below would change that chat's model. Send nothing.
            guard originStillOpen() else {
                setAside("Message not sent: you switched to another chat.")
                return
            }
            if let selection = typedOverride?.selection {
                await store.setOpenSessionRoutingNote(nil)
                await store.setOpenSessionModel(selection.model)
                await store.setOpenSessionEffort(selection.effort)
                // Same check again: the awaits above are further chances to switch, and the
                // store reads the open chat as it is entered, with no suspension in between.
                guard originStillOpen() else {
                    setAside("Message not sent: you switched to another chat.")
                    return
                }
            }
            // The slider resolves on release, not on send. The quota hold at the top of
            // `send()` already refused a limited lane before the draft was cleared.
            if !(await store.sendToOpenSession(text, attachments: pending)) {
                // Not sent (the reason is in `store.lastError`). Same chat still open: put the
                // text back, below anything typed since, and the attachments in front of any
                // added since. Another chat is open now (or none): stash it instead.
                if originStillOpen() {
                    appendPulledPrompt(unsentDraft, to: &draft)
                    attachments.insert(contentsOf: staged, at: 0)
                } else {
                    setAside(store.lastError ?? "Message not sent.")
                }
            }
        }
    }

    /// Accept clears the text field immediately, but the store captures the same text before any
    /// accept-time route check and owns it until the new engine starts. Attachments remain staged:
    /// the v1 handover contract is text-only, so silently consuming media would be surprising.
    private func acceptContextSwitch(_ offer: ContextSwitchOffer) {
        let captured = draft
        draft = ""
        Task {
            await store.acceptContextSwitch(
                offer.id, for: offer.sessionID, pendingDraft: captured)
        }
    }

    private func cancelContextSwitch(_ offer: ContextSwitchOffer) {
        Task {
            let restored = await store.cancelContextSwitchPreparation(
                offer.id, for: offer.sessionID)
            if let restored { appendPulledPrompt(restored, to: &draft) }
        }
    }

    private func useDigestForContextSwitch(_ offer: ContextSwitchOffer) {
        let captured = draft
        draft = ""
        Task {
            await store.useDigestForContextSwitch(
                offer.id, for: offer.sessionID, pendingDraft: captured)
        }
    }

    private func muteContextSwitch(_ offer: ContextSwitchOffer) {
        Task {
            let restored = await store.muteContextSwitch(offer.id, for: offer.sessionID)
            if let restored { appendPulledPrompt(restored, to: &draft) }
        }
    }

    /// Flip the open chat out of the archive, restoring an interactive composer and
    /// transcript. Wired to the Unarchive button that replaces send while archived.
    /// Routed through the open-session verb so it reaches a peer Mac's chat too — the
    /// id-addressed setter silently no-ops without a local controller.
    private func unarchive() {
        Task { await store.setOpenSessionArchived(false) }
    }

    /// Menu label for an integration strategy, reused in the chat log line.
    private func integrationLabel(_ strategy: IntegrationStrategy) -> String {
        switch strategy {
        case .squash: return "Squash & merge"
        case .merge: return "Merge commit"
        case .rebase: return "Rebase & fast-forward"
        }
    }

    private func integrate(_ strategy: IntegrationStrategy) async {
        integrating = true
        defer { integrating = false }
        let label = integrationLabel(strategy)
        switch await store.integrateOpenSession(strategy: strategy) {
        case .clean(let into, let commit):
            await store.noteToOpenSession(
                "\(label) → \(into.value) · \(commit.prefix(7))", icon: "checkmark.seal")
        case .conflicted(let paths):
            await store.noteToOpenSession(
                "\(label) → \(targetBranch): conflicts in \(paths.count) file\(paths.count == 1 ? "" : "s")",
                icon: "exclamationmark.triangle")
        case .none:
            await store.noteToOpenSession("\(label) → \(targetBranch): failed", icon: "exclamationmark.triangle")
        }
    }

    /// Promote the project's nvrsion trunk into its real default branch and note the
    /// outcome in the chat — the chat-surface equivalent of the settings "Promote trunk"
    /// button, mirroring `integrate()`'s success/failure note pattern.
    private func promoteTrunk() async {
        guard let session, let project = store.project(session.projectID) else { return }
        promoting = true
        defer { promoting = false }
        let base = project.defaultBranch.value
        if await store.promoteNvrsionTrunk(project.id) {
            await store.noteToOpenSession("Integrated trunk → \(base)", icon: "checkmark.seal")
        } else {
            await store.noteToOpenSession(
                store.lastError ?? "Integrate → \(base): failed", icon: "exclamationmark.triangle")
        }
    }

    /// Promote just this chat's landed work into the real default branch (NVRSION §6, per-session
    /// promotion) and note the outcome — the per-chat counterpart of `promoteTrunk()`, so a finished
    /// chat can ship without waiting on a long-running sibling to complete its turn.
    private func promoteSession() async {
        guard let session, let project = store.project(session.projectID) else { return }
        promoting = true
        defer { promoting = false }
        let base = project.defaultBranch.value
        if await store.promoteNvrsionSession(session.id) {
            await store.noteToOpenSession("Integrated this chat → \(base)", icon: "checkmark.seal")
        } else {
            await store.noteToOpenSession(
                store.lastError ?? "Integrate this chat → \(base): failed", icon: "exclamationmark.triangle")
        }
    }

    /// Opens exactly `path` (round 6i, T6h-17): the folder the menu captured, never a path read again here.
    private func openInTerminal(_ path: String) {
        let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        NSWorkspace.shared.open(
            [URL(fileURLWithPath: path)], withApplicationAt: terminal,
            configuration: NSWorkspace.OpenConfiguration())
        Task { await store.noteToOpenSession("Opened worktree in Terminal", icon: "terminal") }
    }

    private func revealInFinder() {
        guard let path = session?.worktreePath else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        Task { await store.noteToOpenSession("Revealed worktree in Finder", icon: "folder") }
    }

    /// Start the browser sign-in for this chat's provider through Nucleic's credential broker.
    /// The provider's browser page is theirs; no terminal or manual CLI command is exposed.
    /// `store.login(forBackend:)` owns the provider mapping, so a backend Nucleic can't broker is
    /// a no-op here rather than silently starting the *wrong* provider's flow.
    private func startAgentLogin() {
        guard let backend = session?.backend else { return }
        Task { await store.login(forBackend: backend) }
    }

    private func copyToClipboard(_ string: String?, note: String) {
        guard let string, !string.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
        Task { await store.noteToOpenSession(note, icon: "doc.on.doc") }
    }

    private func exportSession() async {
        guard let export = await store.exportOpenSession() else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = export.filename
        panel.canCreateDirectories = true
        panel.title = "Export Chat"
        // `begin()`, not `runModal()`: no nested modal run loop on the main thread.
        guard await panel.begin() == .OK, let url = panel.url else { return }
        do {
            try export.contents.write(to: url, atomically: true, encoding: .utf8)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
            store.lastError = "Export failed: \(error)"
        }
    }

    private func prepareSessionReport() async {
        guard !preparingSessionReport else { return }
        preparingSessionReport = true
        defer { preparingSessionReport = false }
        guard let diagnostics = await store.diagnosticReportForOpenSession() else {
            store.lastError = "Could not prepare this chat for reporting."
            return
        }
        sessionReport = SessionReportAttachment(diagnostics: diagnostics)
    }
}

struct TranscriptProjectionMetadata: Sendable {
    let hasResponse: Bool
    let sessionTokens: Int?
    let contextInputTokens: Int?
    let currentTurnStart: Date?
    let lastRunDurationMs: Int?

    static let empty = Self(
        hasResponse: false,
        sessionTokens: nil,
        contextInputTokens: nil,
        currentTurnStart: nil,
        lastRunDurationMs: nil)
}

/// Single-owner projection pipeline for the open transcript. `IncrementalTranscriptProjection`
/// intentionally is not thread-safe; actor ownership preserves its stable-prefix state while all
/// full-fold fallbacks, filters, auth cleanup, and range construction stay off the main actor.
actor TranscriptProjectionWorker {
    struct Output: Sendable {
        let items: [TranscriptItem]
        let segments: [TranscriptRenderSegment]
        let segmentContentRevisions: [Int: UInt64]
        let segmentEstimates: [Int: TranscriptRenderSegmentEstimate]
        let lockLines: [String: [NoteLock]]
        let cardPresentations: TranscriptCardPresentations
        let renderCost: TranscriptRenderCost
        let usesVirtualizedLayout: Bool
        let metadata: TranscriptProjectionMetadata
        let benchmarkStatistics: TranscriptRenderBenchmarkStatistics?
    }

    private let projector = IncrementalTranscriptProjection()
    private var segmenter = TranscriptRenderSegmenter()
    /// A segment's cached result is only reusable while its row range is unchanged.
    private struct SegmentCacheEntry<Value> {
        let range: Range<Int>
        let value: Value
    }

    /// What the post-passes derived for the projector's sealed rows. Sealed rows are append-only
    /// within a `TranscriptSealBoundary.epoch`, so each pass folds only the rows that sealed since
    /// the last commit plus the live tail; everything here is dropped (`resetSealedPostPass`)
    /// whenever one of its inputs changes (`PostPassKey`, a lock line of a cached group) or the
    /// projector refolds. Every collection is bounded by the committed display rows: `items` is
    /// them, the presentation maps hold their nodes, and the segment caches hold segments that
    /// end inside them (a segment's id is its first row).
    private struct SealedPostPass {
        /// Display rows (debug/lock/auth filtered) of projected rows `[0..<rows)`.
        var items: [TranscriptItem] = []
        /// Projected (unfiltered) rows behind `items`: the cursor's row space, not the display's.
        var rows = 0
        /// `projectionEvents[0..<events]` are folded into `metadata` and `orchestra`.
        var events = 0
        /// Latest sign-in completion among the prefix's rows, before the auth filter ran.
        var authResolvedSeq: UInt64?
        /// The sign-in completion `items` was auth-filtered against.
        var appliedResolvedSeq: UInt64?
        var tools: [String: ToolCardPresentation] = [:]
        var groups: [String: ToolGroupPresentation] = [:]
        var nodeRevisions: [String: UInt64] = [:]
        /// Tool-call ids of every group entry in `items`, nested ones included: the only cached
        /// presentations a lock line reaches.
        var groupCallIDs: Set<String> = []
        /// `items`' render cost with every presentation warm, per Markdown cache state measured
        /// since the prefix was built. The state is an input of the cost alone, so a flip
        /// re-measures the prefix's cost once instead of dropping the prefix; a row committed
        /// while its presentation was cold is stored at the weight it has once warm.
        var costs: [TranscriptRenderCost.MarkdownCacheState: TranscriptRenderCost] = [:]
        /// `orchestraReplyQuestions`'s state after the prefix's events, so a reply in the tail is
        /// paired with a question an earlier, sealed supervise result surfaced.
        var orchestra = TranscriptCardPresentationBuilder.OrchestraPairing.empty
        var metadata: TranscriptProjectionMetadata = .empty
        /// The lock token every cached segment revision folds in.
        var segmentRevisionsLockToken: UInt64 = 0
        var segmentRevisions: [Int: SegmentCacheEntry<UInt64>] = [:]
        var segmentEstimates: [Int: SegmentCacheEntry<TranscriptRenderSegmentEstimate>] = [:]
    }

    /// Inputs that change what a sealed row's derived results are, beyond the projector's epoch.
    /// Lock lines are not here: they reach only group presentations and segment revisions, so a
    /// change drops the prefix only when it touches a cached group (`lockLinesChanged`) and
    /// otherwise just the segment revisions. The Markdown cache state is not here either: it is
    /// an input of the render cost only (`SealedPostPass.costs`), and it flips at every streamed
    /// revision after first paint (`markdownReadyProjectionVersion == token.version`).
    private struct PostPassKey: Equatable {
        let showDebug: Bool
        let showLock: Bool
        let worktreeRoot: String?
        let projectRoot: String?
        let textOnly: Bool

        /// The first field that differs from `other`, for the `post_pass_reset` log field.
        func changedField(from other: Self) -> String {
            if showDebug != other.showDebug { return "showDebug" }
            if showLock != other.showLock { return "showLock" }
            if worktreeRoot != other.worktreeRoot { return "worktreeRoot" }
            if projectRoot != other.projectRoot { return "projectRoot" }
            return "textOnly"
        }
    }

    private var sealedPostPass = SealedPostPass()
    private var sealedPostPassKey: PostPassKey?
    private var sealedCursor = TranscriptSealedPrefixCursor()
    /// The previous pass's lock lines and their token, so an unchanged map is neither re-hashed
    /// nor diffed.
    private var lastLockLines: [String: [NoteLock]] = [:]
    private var lastLockToken: UInt64 = 0
    /// The previous pass's presentations and the roots they were built under, so a card the card
    /// builder rebuilt only because its cache entry was pruned is not reported as cold.
    private var lastCardPresentations: TranscriptCardPresentations?
    private var lastCardRoots: (worktree: String?, project: String?)?
    private var loggedSeedOutcome: TranscriptRenderIndex.SettledSeedOutcome?
    /// When a fast pass last logged its `projection` line at notice level (one per window, so a
    /// soak log shows the steady state's work fields without the per-tick volume).
    private var lastProjectionLogAt: ContinuousClock.Instant?
    /// Once a session takes the native-list path, keep that hierarchy stable as Markdown and
    /// presentation caches warm or a tail revision becomes temporarily cheaper.
    private var hasVirtualized = false
    /// Specialized-card parsing is memoized here, on the same off-main actor as projection.
    private var cardPresentationBuilder = TranscriptCardPresentationBuilder()
    private var renderCostBuilder = TranscriptRenderCostBuilder()
    private var settledMetadataWatermark: UInt64?
    private var settledMetadata: TranscriptProjectionMetadata = .empty
    private let signposter = OSSignposter(
        subsystem: "com.nucleic", category: "transcript-performance")
    private let logger = Logger(
        subsystem: "com.nucleic", category: "transcript-performance")

    func update(
        events: [AgentEvent],
        settledHistory: TranscriptRenderIndex.SettledHistory? = nil,
        worktreeRoot: String?,
        projectRoot: String?,
        showDebug: Bool,
        showLock: Bool,
        markdownCacheWarm: Bool = false
    ) -> Output? {
        // SwiftUI cancels the prior `.task(id:)` as soon as a newer preview/full-history revision
        // arrives. Actor calls already queued before that cancellation still enter this method;
        // rejecting them here prevents obsolete O(history) folds from serializing the newest one.
        guard !Task.isCancelled else { return nil }
        let started = ContinuousClock.now
        let interval = signposter.beginInterval("TranscriptProjection")
        defer { signposter.endInterval("TranscriptProjection", interval) }
        projector.setSettledPrefix(settledHistory)
        let projectionEvents: [AgentEvent]
        if let settledHistory {
            let boundary = Self.firstEvent(after: settledHistory.watermarkSequence, in: events)
            projectionEvents = Array(events[boundary...])
            if settledMetadataWatermark != settledHistory.watermarkSequence {
                settledMetadata = Self.metadata(in: settledHistory.events)
                settledMetadataWatermark = settledHistory.watermarkSequence
            }
        } else {
            projectionEvents = events
            settledMetadata = .empty
            settledMetadataWatermark = nil
        }
        let projected = projector.project(events: projectionEvents, worktreeRoot: worktreeRoot)
        guard !Task.isCancelled else { return nil }
        let postPassStarted = ContinuousClock.now
        let seal = projected.boundary
        let lockLines = projected.lockLines
        let benchmark = TranscriptRenderBenchmarkConfiguration.current
        let textOnly = benchmark.variant == .textOnly
        noteSeedOutcome(
            settledHistory: settledHistory, showDebug: showDebug,
            session: events.first?.sessionID.rawValue ?? "unknown")

        // Every post-pass below is the old whole-list pass restricted to the rows that sealed
        // since the last commit plus the live tail; the sealed prefix's results are cached in
        // `sealedPostPass` and only dropped when `key` changes, a lock line of a cached group
        // changes, or the projector refolds. `resetReason` is the first of those this pass hit
        // (`post_pass_reset`), so a soak log says which input keeps a prefix from being reused.
        var resetReason: String?
        func reset(_ reason: String) {
            if resetReason == nil { resetReason = reason }
            resetSealedPostPass()
        }
        let key = PostPassKey(
            showDebug: showDebug, showLock: showLock, worktreeRoot: worktreeRoot,
            projectRoot: projectRoot, textOnly: textOnly)
        if sealedPostPassKey != key {
            reset(sealedPostPassKey.map { "key:\($0.changedField(from: key))" } ?? "first")
            sealedPostPassKey = key
        }
        let lockToken: UInt64
        if lockLines == lastLockLines {
            lockToken = lastLockToken
        } else {
            if Self.lockLinesChanged(
                from: lastLockLines, to: lockLines, touching: sealedPostPass.groupCallIDs)
            {
                reset("lock")
            }
            lockToken = Self.lockToken(lockLines)
            lastLockLines = lockLines
            lastLockToken = lockToken
        }
        // Every segment revision folds in the lock token, so a lock change outdates them all.
        if sealedPostPass.segmentRevisionsLockToken != lockToken {
            sealedPostPass.segmentRevisions = [:]
            sealedPostPass.segmentRevisionsLockToken = lockToken
        }
        var plan = sealedCursor.plan(seal, items: projected.items)
        if sealedPostPass.rows != plan.reusedRows || sealedPostPass.events != plan.reusedEvents {
            reset(plan.rebuildReason.map { "rebuilt:\($0.rawValue)" } ?? "mismatch")
            plan = sealedCursor.plan(seal, items: projected.items)
        }

        // Debug/lock filtering is per row. Auth cleanup depends on the newest sign-in completion
        // anywhere in the list, so the prefix is only reusable while that stays what it was
        // filtered against.
        func visibleRows(_ rows: ArraySlice<TranscriptItem>) -> [TranscriptItem] {
            var visible = Array(rows)
            if !showDebug { visible = TranscriptProjection.hidingAdvancedDetail(in: visible) }
            if !showLock { visible = visible.filter { !$0.isLockEvent } }
            return visible
        }
        var newlySealedVisible = visibleRows(projected.items[plan.reusedRows..<seal.sealedRows])
        let tailVisible = visibleRows(projected.items[seal.sealedRows...])
        var prefixAuthSeq = Self.latestAuthResolution(
            sealedPostPass.authResolvedSeq, in: newlySealedVisible)
        var resolvedSeq = Self.latestAuthResolution(prefixAuthSeq, in: tailVisible)
        if plan.reusedRows > 0, sealedPostPass.appliedResolvedSeq != resolvedSeq {
            reset("auth")
            plan = sealedCursor.plan(seal, items: projected.items)
            newlySealedVisible = visibleRows(projected.items[plan.reusedRows..<seal.sealedRows])
            prefixAuthSeq = Self.latestAuthResolution(
                sealedPostPass.authResolvedSeq, in: newlySealedVisible)
            resolvedSeq = Self.latestAuthResolution(prefixAuthSeq, in: tailVisible)
        }
        let newlySealedFinal = Self.withoutResolvedAuthArtifacts(
            newlySealedVisible, resolvedSeq: resolvedSeq)
        let tailFinal = Self.withoutResolvedAuthArtifacts(tailVisible, resolvedSeq: resolvedSeq)
        let workItems = newlySealedFinal + tailFinal
        guard !Task.isCancelled else { return nil }

        // Presentations for the work rows only, from the work rows' own events; the reply-question
        // pairing starts from the prefix's state rather than re-reading its supervise results.
        let builtCards = cardPresentationBuilder.update(
            items: workItems,
            events: Array(projectionEvents[plan.reusedEvents...]),
            worktreeRoot: worktreeRoot,
            projectRoot: projectRoot,
            lockLines: lockLines,
            orchestraSeed: sealedPostPass.orchestra)
        guard !Task.isCancelled else { return nil }
        let cardRootsChanged = lastCardRoots.map {
            $0.worktree != worktreeRoot || $0.project != projectRoot
        } ?? true
        let coldToolIDs: Set<String>
        let coldGroupIDs: Set<String>
        if !cardRootsChanged, let previous = lastCardPresentations,
           !builtCards.coldToolIDs.isEmpty || !builtCards.coldGroupIDs.isEmpty
        {
            // The builder prunes its cache to the rows it was handed, so a sealed row handed back
            // after a reset is rebuilt although nothing about it changed. Cold means "built because
            // it changed": keep only the ids whose presentation revision differs from last pass.
            coldToolIDs = builtCards.coldToolIDs.filter { id in
                guard let before = previous.tools[id], let now = builtCards.tools[id] else {
                    return true
                }
                return before.revision != now.revision
            }
            coldGroupIDs = builtCards.coldGroupIDs.filter { id in
                guard let before = previous.groups[id], let now = builtCards.groups[id] else {
                    return true
                }
                return before.revision != now.revision
            }
        } else {
            coldToolIDs = builtCards.coldToolIDs
            coldGroupIDs = builtCards.coldGroupIDs
        }
        var allTools = sealedPostPass.tools
        allTools.merge(builtCards.tools) { _, new in new }
        var allGroups = sealedPostPass.groups
        allGroups.merge(builtCards.groups) { _, new in new }
        var allNodeRevisions = sealedPostPass.nodeRevisions
        allNodeRevisions.merge(builtCards.nodeRevisions) { _, new in new }
        let cardPresentations = TranscriptCardPresentations(
            tools: allTools,
            groups: allGroups,
            nodeRevisions: allNodeRevisions,
            coldToolIDs: coldToolIDs,
            coldGroupIDs: coldGroupIDs)

        // The newly sealed rows always join the cached prefix (the text baseline excepted). A row
        // that is cold in this pass has a weight that changes once it is warm, but that weight is
        // the cost's alone: the prefix stores the warm cost (`SealedPostPass.costs`), so a cold
        // row no longer holds the commit back. Holding it back made the first pass after opening
        // a chat, where every card is cold, commit nothing, and the next pass walk everything.
        let commits = !textOnly
        let newlySealedCold = Self.containsColdPresentation(
            newlySealedFinal, toolIDs: coldToolIDs, groupIDs: coldGroupIDs)
        let reusedRows = sealedPostPass.items.count
        let committedRows = reusedRows + (commits ? newlySealedFinal.count : 0)

        // All variants consume this exact projection. Only the text baseline derives a smaller
        // presentation list; production/skeleton/generic retain identical row identities. (The
        // text baseline never commits, so its prefix is empty and its rows are all work rows.)
        let projectedItems = sealedPostPass.items + workItems
        let items = textOnly
            ? projectedItems.filter(TranscriptRow.isTextOnlyBenchmarkItem) : projectedItems
        let markdownState: TranscriptRenderCost.MarkdownCacheState = markdownCacheWarm ? .warm : .cold
        let costNewlySealed = textOnly
            ? newlySealedFinal.filter(TranscriptRow.isTextOnlyBenchmarkItem) : newlySealedFinal
        let costTail = textOnly
            ? tailFinal.filter(TranscriptRow.isTextOnlyBenchmarkItem) : tailFinal
        let newlySealedCost = costNewlySealed.isEmpty
            ? TranscriptRenderCost.empty
            : renderCostBuilder.update(
                items: costNewlySealed, cardPresentations: cardPresentations,
                markdownCacheState: markdownState)
        let tailCost = renderCostBuilder.update(
            items: costTail, cardPresentations: cardPresentations,
            markdownCacheState: markdownState)
        // The cached rows' cost under this pass's Markdown state; the first pass under a state the
        // prefix has not been measured in re-measures the cost of its rows (nothing else of them).
        // Cached rows are never cold: the builder was not handed them.
        let warmCards = TranscriptCardPresentations(
            tools: allTools, groups: allGroups, nodeRevisions: allNodeRevisions,
            coldToolIDs: [], coldGroupIDs: [])
        let sealedCost: TranscriptRenderCost
        if sealedPostPass.items.isEmpty {
            sealedCost = .empty
        } else if let cached = sealedPostPass.costs[markdownState] {
            sealedCost = cached
        } else {
            sealedCost = TranscriptRenderCost.measure(
                sealedPostPass.items, cardPresentations: warmCards,
                markdownCacheState: markdownState)
            sealedPostPass.costs[markdownState] = sealedCost
        }
        let prefixCost = costNewlySealed.isEmpty
            ? sealedCost
            : Self.merged(sealedCost, newlySealedCost, markdownCacheState: markdownState)
        let renderCost = Self.merged(prefixCost, tailCost, markdownCacheState: markdownState)
        if renderCost.shouldVirtualize { hasVirtualized = true }
        let usesVirtualizedLayout = hasVirtualized
        let segments = segmenter.update(rowWeights: renderCost.rowWeights)

        // A segment wholly inside the committed prefix keeps its revision and estimate as long as
        // its row range is the same: its rows, their presentations and the lock token are fixed.
        var segmentContentRevisions: [Int: UInt64] = [:]
        segmentContentRevisions.reserveCapacity(segments.count)
        var uncachedRevisionSegments: [TranscriptRenderSegment] = []
        for segment in segments {
            if segment.range.upperBound <= committedRows,
               let cached = sealedPostPass.segmentRevisions[segment.id],
               cached.range == segment.range
            {
                segmentContentRevisions[segment.id] = cached.value
            } else {
                uncachedRevisionSegments.append(segment)
            }
        }
        if !uncachedRevisionSegments.isEmpty {
            let computed = TranscriptRenderSegmentContentRevision.make(
                segments: uncachedRevisionSegments,
                items: items,
                cardPresentations: cardPresentations,
                lockLines: lockLines)
            for (id, revision) in computed { segmentContentRevisions[id] = revision }
        }
        var segmentEstimates: [Int: TranscriptRenderSegmentEstimate] = [:]
        segmentEstimates.reserveCapacity(segments.count)
        var measuredEstimates: [Int: SegmentCacheEntry<TranscriptRenderSegmentEstimate>] = [:]
        for (ordinal, segment) in segments.enumerated() {
            if ordinal.isMultiple(of: 64), Task.isCancelled { return nil }
            let isPrefixSegment = segment.range.upperBound <= committedRows
            if isPrefixSegment,
               let cached = sealedPostPass.segmentEstimates[segment.id],
               cached.range == segment.range
            {
                segmentEstimates[segment.id] = cached.value
                continue
            }
            let estimate = TranscriptRenderSegmentEstimate.measure(items[segment.range])
            segmentEstimates[segment.id] = estimate
            if isPrefixSegment {
                measuredEstimates[segment.id] = SegmentCacheEntry(
                    range: segment.range, value: estimate)
            }
        }
        guard !Task.isCancelled else { return nil }

        // Header facts fold left, so the sealed events' result is the seed for the tail's.
        let newlySealedMetadata = seal.sealedEvents > plan.reusedEvents
            ? Self.metadata(
                in: projectionEvents[plan.reusedEvents..<seal.sealedEvents],
                seededBy: sealedPostPass.metadata)
            : sealedPostPass.metadata
        let metadata = Self.metadata(
            in: projectionEvents[seal.sealedEvents...], seededBy: newlySealedMetadata)
        guard !Task.isCancelled else { return nil }

        // Nothing past this point can abandon the pass, so the cached prefix is only ever
        // advanced by a pass that completed.
        if commits {
            sealedPostPass.orchestra.absorb(projectionEvents[plan.reusedEvents..<seal.sealedEvents])
            Self.absorbPresentations(
                of: newlySealedFinal, from: builtCards, into: &sealedPostPass)
            sealedPostPass.items.append(contentsOf: newlySealedFinal)
            sealedPostPass.rows = seal.sealedRows
            sealedPostPass.events = seal.sealedEvents
            sealedPostPass.authResolvedSeq = prefixAuthSeq
            sealedPostPass.appliedResolvedSeq = resolvedSeq
            // Every state the prefix carries a cost for is extended by the newly sealed rows at
            // their warm weight; this pass's own measurement is that weight unless a row was cold.
            var costs = sealedPostPass.costs
            costs[markdownState] = sealedCost
            for (state, cost) in costs {
                if state == markdownState && !newlySealedCold {
                    costs[state] = prefixCost
                } else if !newlySealedFinal.isEmpty {
                    costs[state] = Self.merged(
                        cost,
                        TranscriptRenderCost.measure(
                            newlySealedFinal, cardPresentations: warmCards,
                            markdownCacheState: state),
                        markdownCacheState: state)
                }
            }
            sealedPostPass.costs = costs
            sealedPostPass.metadata = newlySealedMetadata
            for segment in uncachedRevisionSegments where segment.range.upperBound <= committedRows {
                if let revision = segmentContentRevisions[segment.id] {
                    sealedPostPass.segmentRevisions[segment.id] = SegmentCacheEntry(
                        range: segment.range, value: revision)
                }
            }
            sealedPostPass.segmentEstimates.merge(measuredEstimates) { _, new in new }
            sealedCursor.commit(seal)
        } else if textOnly {
            resetSealedPostPass()
        }
        lastCardPresentations = cardPresentations
        lastCardRoots = (worktreeRoot, projectRoot)

        #if DEBUG
        if Self.verifiesIncrementalPostPass {
            verifyAgainstFullPass(
                projected: projected.items, lockLines: lockLines, events: projectionEvents,
                showDebug: showDebug, showLock: showLock, worktreeRoot: worktreeRoot,
                projectRoot: projectRoot, markdownCacheWarm: markdownCacheWarm,
                textOnly: textOnly, items: items, cardPresentations: cardPresentations,
                renderCost: renderCost, segments: segments,
                segmentContentRevisions: segmentContentRevisions,
                segmentEstimates: segmentEstimates, metadata: metadata)
        }
        #endif

        let postPassMilliseconds = Self.milliseconds(ContinuousClock.now - postPassStarted)
        let milliseconds = Self.milliseconds(ContinuousClock.now - started)
        // `rows`/`sealed_rows` are display rows (the cached prefix is a prefix of `items`);
        // `projected_*` is the projector's unfiltered row space the seal boundary counts in, and
        // `work_*` is what this pass's post-passes walked.
        let sealedRows = sealedPostPass.items.count
        let workEvents = projectionEvents.count - plan.reusedEvents
        // `reused_rows` is the cached display prefix this pass started from (`sealed_rows` is
        // after its commit); `post_pass_reset` is why that prefix was dropped (`none` when it was
        // not), `markdown` the cost's Markdown state. Numbers and fixed vocabulary only.
        let fields = "events=\(projectionEvents.count) settled_events=\(settledHistory?.events.count ?? 0) settled_watermark=\(settledHistory?.watermarkSequence ?? 0) rows=\(items.count) render_weight=\(renderCost.totalWeight) max_row_weight=\(renderCost.maximumRowWeight) virtualized=\(usesVirtualizedLayout) tail_events=\(seal.tailEvents) sealed_rows=\(sealedRows) reused_rows=\(reusedRows) projected_rows=\(projected.items.count) projected_sealed_rows=\(seal.sealedRows) work_rows=\(workItems.count) work_events=\(workEvents) post_pass_reset=\(resetReason ?? "none") markdown=\(markdownState.rawValue) refolds=\(seal.refolds) post_pass_ms=\(String(format: "%.1f", postPassMilliseconds)) elapsed_ms=\(String(format: "%.1f", milliseconds))"
        let now = ContinuousClock.now
        if milliseconds >= 50 {
            logger.notice("slow_projection \(fields, privacy: .public)")
        } else if lastProjectionLogAt.map({ now - $0 >= .seconds(5) }) ?? true {
            // A soak log keeps notice-level lines only: one fast pass per window shows whether the
            // steady state reuses the prefix.
            lastProjectionLogAt = now
            logger.notice("projection \(fields, privacy: .public)")
        } else {
            logger.debug("projection \(fields, privacy: .public)")
        }
        let shapeStarted = ContinuousClock.now
        let benchmarkStatistics = benchmark.isEnabled
            ? TranscriptRenderBenchmarkStatistics.measure(projectedItems)
            : nil
        guard !Task.isCancelled else { return nil }
        if let stats = benchmarkStatistics {
            let shapeMilliseconds = Self.milliseconds(ContinuousClock.now - shapeStarted)
            logger.info(
                "benchmark_shape variant=\(benchmark.variant.rawValue, privacy: .public) events=\(projectionEvents.count) settled_events=\(settledHistory?.events.count ?? 0) settled_watermark=\(settledHistory?.watermarkSequence ?? 0) projected_rows=\(stats.topLevelRowCount) rendered_rows=\(items.count) virtualized=\(usesVirtualizedLayout) render_weight=\(renderCost.totalWeight) max_row_weight=\(renderCost.maximumRowWeight) markdown_cache=\(renderCost.markdownCacheState.rawValue, privacy: .public) presentation_misses=\(renderCost.coldPresentationCount) nested_children=\(stats.nestedChildCount) max_depth=\(stats.maximumNestedDepth) tool_calls=\(stats.toolCallCount) max_group=\(stats.maximumGroupSize) visible_markdown_bytes=\(stats.visibleMarkdownBytes) shape_elapsed_ms=\(shapeMilliseconds, format: .fixed(precision: 1)) card_kinds=\(stats.cardKindSummary, privacy: .public)")
        }
        return Output(
            items: items,
            segments: segments,
            segmentContentRevisions: segmentContentRevisions,
            segmentEstimates: segmentEstimates,
            lockLines: lockLines,
            cardPresentations: cardPresentations,
            renderCost: renderCost,
            usesVirtualizedLayout: usesVirtualizedLayout,
            metadata: metadata,
            benchmarkStatistics: benchmarkStatistics)
    }

    private func resetSealedPostPass() {
        sealedCursor.invalidate()
        sealedPostPass = SealedPostPass()
        // A fresh prefix folds the events from the start, from the settled seed's totals.
        sealedPostPass.metadata = settledMetadata
        sealedPostPass.segmentRevisionsLockToken = lastLockToken
    }

    /// Logs, once per outcome change (so about once per chat), whether this chat's projection was
    /// seeded. The store logs why a seed was *not* loaded (`settled_seed ... source=live`); this is
    /// the projection's side: the seed it was handed, or that advanced detail withheld it.
    private func noteSeedOutcome(
        settledHistory: TranscriptRenderIndex.SettledHistory?, showDebug: Bool, session: String
    ) {
        let outcome: TranscriptRenderIndex.SettledSeedOutcome
        if let settledHistory {
            outcome = .used(settledEvents: settledHistory.events.count)
        } else if showDebug {
            outcome = .debugSuppressed
        } else {
            return
        }
        guard outcome != loggedSeedOutcome else { return }
        loggedSeedOutcome = outcome
        TranscriptRenderIndex.logSeedOutcome(outcome, session: session, source: "projection")
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) * 1_000
            + Double(parts.attoseconds) / 1_000_000_000_000_000
    }

    /// Stands in for the lock lines in the cached segment revisions: the hash
    /// `TranscriptRenderSegmentContentRevision` folds into every segment, taken from a segment with
    /// no rows.
    private static func lockToken(_ lockLines: [String: [NoteLock]]) -> UInt64 {
        guard !lockLines.isEmpty else { return 0 }
        return TranscriptRenderSegmentContentRevision.make(
            segments: [TranscriptRenderSegment(range: 0..<0)],
            items: [],
            cardPresentations: .empty,
            lockLines: lockLines)[0] ?? 0
    }

    /// The newest sign-in completion among `rows`, no older than `seed`
    /// (`TranscriptRow.hidingResolvedAuthArtifacts`'s first loop).
    private static func latestAuthResolution(
        _ seed: UInt64?, in rows: [TranscriptItem]
    ) -> UInt64? {
        var resolved = seed
        for item in rows {
            guard case .event(let event) = item, case .note(let note) = event.kind,
                  TranscriptRow.isAuthResolvedNote(note.text)
            else { continue }
            resolved = max(resolved ?? UInt64.min, event.seq)
        }
        return resolved
    }

    /// `TranscriptRow.hidingResolvedAuthArtifacts`'s filter against an externally known newest
    /// sign-in completion. Must stay in step with it; `verifyAgainstFullPass` checks that it does.
    private static func withoutResolvedAuthArtifacts(
        _ rows: [TranscriptItem], resolvedSeq: UInt64?
    ) -> [TranscriptItem] {
        guard let resolvedSeq else { return rows }
        return rows.filter { item in
            guard case .event(let event) = item, event.seq < resolvedSeq else { return true }
            if case .note(let note) = event.kind,
               note.text.range(of: "sign-in in your browser", options: .caseInsensitive) != nil {
                return false
            }
            return !TranscriptRow.isAuthPromptEvent(event.kind)
        }
    }

    private static func containsColdPresentation(
        _ rows: [TranscriptItem], toolIDs: Set<String>, groupIDs: Set<String>
    ) -> Bool {
        guard !toolIDs.isEmpty || !groupIDs.isEmpty else { return false }
        func isCold(_ item: TranscriptItem) -> Bool {
            switch item {
            case .tool(_, let call, _, _, let children):
                return toolIDs.contains(call.toolCallID) || children.contains(where: isCold)
            case .toolGroup(let id, _, let entries):
                if groupIDs.contains(id) { return true }
                return entries.contains { entry in
                    toolIDs.contains(entry.call.toolCallID) || entry.children.contains(where: isCold)
                }
            case .event, .assistant, .thinking, .thinkingTokens:
                return false
            }
        }
        return rows.contains(where: isCold)
    }

    /// Copies the presentations `rows` own (their nodes, tool cards and groups, descendants
    /// included) from one build into the cached prefix.
    private static func absorbPresentations(
        of rows: [TranscriptItem],
        from cards: TranscriptCardPresentations,
        into prefix: inout SealedPostPass
    ) {
        func absorb(_ item: TranscriptItem) {
            prefix.nodeRevisions[item.id] = cards.nodeRevisions[item.id]
            switch item {
            case .tool(_, let call, _, _, let children):
                prefix.tools[call.toolCallID] = cards.tools[call.toolCallID]
                children.forEach(absorb)
            case .toolGroup(let id, _, let entries):
                prefix.groups[id] = cards.groups[id]
                for entry in entries {
                    prefix.tools[entry.call.toolCallID] = cards.tools[entry.call.toolCallID]
                    prefix.groupCallIDs.insert(entry.call.toolCallID)
                    entry.children.forEach(absorb)
                }
            case .event, .assistant, .thinking, .thinkingTokens:
                break
            }
        }
        rows.forEach(absorb)
    }

    /// Whether any of `ids` has different lock lines in `new` than in `old`. Lock lines reach a
    /// cached row only through a group entry's lines (`TranscriptCardPresentationBuilder`'s group
    /// revision and `makeGroup`), so this is whether the cached prefix is stale.
    private static func lockLinesChanged(
        from old: [String: [NoteLock]], to new: [String: [NoteLock]], touching ids: Set<String>
    ) -> Bool {
        guard !ids.isEmpty else { return false }
        for (id, locks) in new where ids.contains(id) && old[id] != locks { return true }
        for id in old.keys where ids.contains(id) && new[id] == nil { return true }
        return false
    }

    /// Row-wise sums and maxima: exactly what `TranscriptRenderCostBuilder` accumulates, so a
    /// prefix's cost plus the work rows' cost is the whole list's.
    private static func merged(
        _ lhs: TranscriptRenderCost, _ rhs: TranscriptRenderCost,
        markdownCacheState: TranscriptRenderCost.MarkdownCacheState
    ) -> TranscriptRenderCost {
        TranscriptRenderCost(
            topLevelRowCount: lhs.topLevelRowCount + rhs.topLevelRowCount,
            totalWeight: lhs.totalWeight + rhs.totalWeight,
            maximumRowWeight: max(lhs.maximumRowWeight, rhs.maximumRowWeight),
            rowWeights: lhs.rowWeights + rhs.rowWeights,
            markdownBytes: lhs.markdownBytes + rhs.markdownBytes,
            markdownBlockCount: lhs.markdownBlockCount + rhs.markdownBlockCount,
            toolGroupCallCount: lhs.toolGroupCallCount + rhs.toolGroupCallCount,
            orchestrationWorkerCount: lhs.orchestrationWorkerCount + rhs.orchestrationWorkerCount,
            nestedDescendantCount: lhs.nestedDescendantCount + rhs.nestedDescendantCount,
            maximumNestedDepth: max(lhs.maximumNestedDepth, rhs.maximumNestedDepth),
            specialCardWeight: lhs.specialCardWeight + rhs.specialCardWeight,
            coldPresentationCount: lhs.coldPresentationCount + rhs.coldPresentationCount,
            markdownCacheState: markdownCacheState)
    }

    #if DEBUG
    /// Opt-in (`NUCLEIC_VERIFY_INCREMENTAL_POST_PASS=1`, Debug builds only) check that the
    /// incremental post-passes equal the original whole-list passes: a reference pipeline with its
    /// own builders re-runs every pass over the full list each update and the two are compared.
    private static let verifiesIncrementalPostPass =
        ProcessInfo.processInfo.environment["NUCLEIC_VERIFY_INCREMENTAL_POST_PASS"] == "1"
    private var referenceCards = TranscriptCardPresentationBuilder()
    private var referenceCost = TranscriptRenderCostBuilder()
    private var referenceSegmenter = TranscriptRenderSegmenter()
    private var referenceHasVirtualized = false

    private func verifyAgainstFullPass(
        projected: [TranscriptItem],
        lockLines: [String: [NoteLock]],
        events: [AgentEvent],
        showDebug: Bool,
        showLock: Bool,
        worktreeRoot: String?,
        projectRoot: String?,
        markdownCacheWarm: Bool,
        textOnly: Bool,
        items: [TranscriptItem],
        cardPresentations: TranscriptCardPresentations,
        renderCost: TranscriptRenderCost,
        segments: [TranscriptRenderSegment],
        segmentContentRevisions: [Int: UInt64],
        segmentEstimates: [Int: TranscriptRenderSegmentEstimate],
        metadata: TranscriptProjectionMetadata
    ) {
        var rows = projected
        if !showDebug { rows = TranscriptProjection.hidingAdvancedDetail(in: rows) }
        if !showLock { rows = rows.filter { !$0.isLockEvent } }
        rows = TranscriptRow.hidingResolvedAuthArtifacts(rows)
        let cards = referenceCards.update(
            items: rows, events: events, worktreeRoot: worktreeRoot,
            projectRoot: projectRoot, lockLines: lockLines)
        let costRows = textOnly ? rows.filter(TranscriptRow.isTextOnlyBenchmarkItem) : rows
        let cost = referenceCost.update(
            items: costRows, cardPresentations: cards,
            markdownCacheState: markdownCacheWarm ? .warm : .cold)
        if cost.shouldVirtualize { referenceHasVirtualized = true }
        let referenceSegments = referenceSegmenter.update(rowWeights: cost.rowWeights)
        let referenceRevisions = TranscriptRenderSegmentContentRevision.make(
            segments: referenceSegments, items: costRows, cardPresentations: cards,
            lockLines: lockLines)
        var referenceEstimates: [Int: TranscriptRenderSegmentEstimate] = [:]
        for segment in referenceSegments {
            referenceEstimates[segment.id] = TranscriptRenderSegmentEstimate.measure(
                costRows[segment.range])
        }
        let referenceMetadata = Self.metadata(in: events, seededBy: settledMetadata)

        var mismatches: [String] = []
        if items.map(\.id) != costRows.map(\.id) { mismatches.append("items") }
        if cardPresentations.nodeRevisions != cards.nodeRevisions { mismatches.append("nodeRevisions") }
        if cardPresentations.tools.mapValues(\.revision) != cards.tools.mapValues(\.revision) {
            mismatches.append("tools")
        }
        if cardPresentations.groups.mapValues(\.revision) != cards.groups.mapValues(\.revision) {
            mismatches.append("groups")
        }
        if cardPresentations.coldToolIDs != cards.coldToolIDs { mismatches.append("coldTools") }
        if cardPresentations.coldGroupIDs != cards.coldGroupIDs { mismatches.append("coldGroups") }
        if renderCost != cost { mismatches.append("renderCost") }
        if hasVirtualized != referenceHasVirtualized { mismatches.append("virtualized") }
        if segments != referenceSegments { mismatches.append("segments") }
        if segmentContentRevisions != referenceRevisions { mismatches.append("segmentRevisions") }
        if segmentEstimates != referenceEstimates { mismatches.append("segmentEstimates") }
        if metadata.hasResponse != referenceMetadata.hasResponse
            || metadata.sessionTokens != referenceMetadata.sessionTokens
            || metadata.contextInputTokens != referenceMetadata.contextInputTokens
            || metadata.currentTurnStart != referenceMetadata.currentTurnStart
            || metadata.lastRunDurationMs != referenceMetadata.lastRunDurationMs
        {
            mismatches.append("metadata")
        }
        guard mismatches.isEmpty else {
            let fields = mismatches.joined(separator: ",")
            logger.fault(
                "post_pass_mismatch fields=\(fields, privacy: .public) rows=\(items.count) events=\(events.count)")
            assertionFailure("incremental post-pass diverged from the full pass: \(fields)")
            return
        }
    }
    #endif

    /// Header/summary facts formerly rediscovered by several whole-event-array scans on every
    /// SwiftUI body evaluation. Fold them once beside projection so long histories never leak an
    /// O(events) main-actor cost back in through otherwise unrelated header rendering.
    private static func firstEvent(after sequence: UInt64, in events: [AgentEvent]) -> Int {
        var lower = 0
        var upper = events.count
        // Snapshot events may have non-monotone representative sequences, but every one is at or
        // below the watermark and every canonical tail event is above it. The predicate therefore
        // remains partitioned and binary search avoids rescanning a large canonical prefix.
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if events[middle].seq <= sequence { lower = middle + 1 } else { upper = middle }
        }
        return lower
    }

    private static func metadata<Events: Sequence>(
        in events: Events, seededBy seed: TranscriptProjectionMetadata = .empty
    ) -> TranscriptProjectionMetadata where Events.Element == AgentEvent {
        var hasResponse = seed.hasResponse
        var tokenTotal = seed.sessionTokens ?? 0
        var sawTokens = seed.sessionTokens != nil
        var contextInputTokens = seed.contextInputTokens
        var currentTurnStart = seed.currentTurnStart
        var lastRunDurationMs = seed.lastRunDurationMs

        for event in events {
            switch event.kind {
            case .turnCompleted(let turn):
                hasResponse = true
                if let usage = turn.usage {
                    // Same rule the store folds worker transcripts by, so the header can add the
                    // two together (`SessionTokenReadout`).
                    tokenTotal += usage.headerTokens
                    sawTokens = true
                    if let context = usage.contextInputTokens { contextInputTokens = context }
                }
            case .runFinished(let run):
                hasResponse = true
                if let duration = run.durationMs { lastRunDurationMs = duration }
            case .usage(let usage):
                if let context = usage.contextInputTokens { contextInputTokens = context }
            case .userText:
                currentTurnStart = event.at
            case .note where SessionController.isContextSwitchDivider(event):
                // An engine switch or compaction detached the native conversation: the old
                // context reading no longer describes anything, so show none until the next call
                // reports (which also hides Compact until the window fills up again).
                contextInputTokens = nil
            default:
                break
            }
        }
        return TranscriptProjectionMetadata(
            hasResponse: hasResponse,
            sessionTokens: sawTokens ? tokenTotal : nil,
            contextInputTokens: contextInputTokens,
            currentTurnStart: currentTurnStart,
            lastRunDurationMs: lastRunDurationMs)
    }
}

/// Constant-cost reserved canvas for one unloaded native row. It deliberately does not typeset
/// fake prose, mask a gradient, blur layers, or run an infinite animation: all four happened for
/// every transient row during a fling and could cost more than rendering the real transcript.
private struct TranscriptChunkPlaceholder: View {
    let seed: Int
    let rowCount: Int
    let fontSize: CGFloat

    static func seed(for value: String?) -> Int {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in (value ?? "transcript").utf8 {
            hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211
        }
        return Int(truncatingIfNeeded: hash)
    }

    private func trailingInset(row: Int, line: Int) -> CGFloat {
        let mixed = UInt(truncatingIfNeeded: seed &+ row &* 7_919 &+ line &* 1_009)
        return CGFloat(44 + mixed % 164)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(0..<max(1, min(rowCount, 3)), id: \.self) { row in
                VStack(alignment: .leading, spacing: 7) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color.secondary.opacity(0.16))
                        .frame(height: max(5, fontSize * 0.48))
                        .padding(.trailing, trailingInset(row: row, line: 0))
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color.secondary.opacity(0.10))
                        .frame(height: max(5, fontSize * 0.42))
                        .padding(.trailing, trailingInset(row: row, line: 1) + 70)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

/// A stable native-list slot whose readiness belongs to the recycled row, not the transcript root.
/// The placeholder and real content are mutually exclusive branches and swap without animation.
///
/// `mountsReady` is the caller's synchronous verdict (tail segment, completed warm pass, or a
/// segment that already mounted once, remembered in the unobserved `ProjectionCache`). A ready
/// mount realizes the row at its final height in one pass; the async placeholder→content swap —
/// each one a height correction that shifts the document under an in-flight scroll — remains only
/// for genuinely cold segments. Local `@State` still carries readiness earned by this row's own
/// prewarm across re-renders, because `mountsReady` was captured before that prewarm finished.
private struct TranscriptRenderSegmentSlot<Content: View>: View {
    let seed: Int
    let identity: TranscriptRenderSegmentIdentity
    let length: Int
    let fontSize: CGFloat
    let reservedHeight: CGFloat
    let mountsReady: Bool
    let onMeasured: (CGFloat) -> Void
    let onReady: () -> Void
    let onPriorityMount: () async -> Bool
    let content: Content

    @State private var readyIdentity: TranscriptRenderSegmentIdentity?

    init(
        seed: Int,
        identity: TranscriptRenderSegmentIdentity,
        length: Int,
        fontSize: CGFloat,
        reservedHeight: CGFloat,
        mountsReady: Bool,
        onMeasured: @escaping (CGFloat) -> Void,
        onReady: @escaping () -> Void,
        onPriorityMount: @escaping () async -> Bool,
        @ViewBuilder content: () -> Content
    ) {
        self.seed = seed
        self.identity = identity
        self.length = length
        self.fontSize = fontSize
        self.reservedHeight = reservedHeight
        self.mountsReady = mountsReady
        self.onMeasured = onMeasured
        self.onReady = onReady
        self.onPriorityMount = onPriorityMount
        self.content = content()
        _readyIdentity = State(initialValue: mountsReady ? identity : nil)
    }

    private var isReady: Bool { mountsReady || readyIdentity == identity }

    var body: some View {
        Group {
            if isReady {
                content
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        onMeasured(height)
                    }
            } else {
                TranscriptChunkPlaceholder(seed: seed, rowCount: length, fontSize: fontSize)
                    .frame(height: max(reservedHeight, CGFloat(length)))
            }
        }
        .task(id: identity) {
            if isReady {
                onReady()
                return
            }
            guard await onPriorityMount(), !Task.isCancelled else { return }
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) { readyIdentity = identity }
            onReady()
        }
    }
}

/// One bounded batch inside the transcript's render container.
///
/// A short history lays every batch out eagerly; a long history uses each batch as one recyclable
/// native list row. SwiftUI compares at most two items before deciding that a settled segment's
/// row subtree and cached size can be reused. Closure identity is deliberately ignored; only
/// whether each optional control exists affects rendering, matching `TranscriptRow`'s Equatable
/// contract.
private struct TranscriptRenderSegmentView: View, Equatable {
    let items: ArraySlice<TranscriptItem>
    let cardPresentations: TranscriptCardPresentations
    var benchmarkVariant = TranscriptRenderBenchmarkConfiguration.current.variant
    var onRevert: ((UInt64) -> Void)?
    var onLogin: (() -> Void)?
    var onOpenVMMonitor: (() -> Void)?
    var onSkip: ((ToolCall) -> Void)?
    var onOpenWorkers: (() -> Void)?

    nonisolated static func == (
        lhs: TranscriptRenderSegmentView, rhs: TranscriptRenderSegmentView
    ) -> Bool {
        MainActor.assumeIsolated {
            lhs.items.count == rhs.items.count
                && zip(lhs.items, rhs.items).allSatisfy { left, right in
                    left.hasSameViewIdentityAndText(as: right)
                        && lhs.cardPresentations.revision(for: left)
                            == rhs.cardPresentations.revision(for: right)
                }
                && lhs.benchmarkVariant == rhs.benchmarkVariant
                && (lhs.onRevert == nil) == (rhs.onRevert == nil)
                && (lhs.onLogin == nil) == (rhs.onLogin == nil)
                && (lhs.onOpenVMMonitor == nil) == (rhs.onOpenVMMonitor == nil)
                && (lhs.onSkip == nil) == (rhs.onSkip == nil)
                && (lhs.onOpenWorkers == nil) == (rhs.onOpenWorkers == nil)
        }
    }

    var body: some View {
        let _ = UIUpdateCounters.hit(.transcriptSegmentBody)
        VStack(alignment: .leading, spacing: 6) {
            ForEach(items) { item in
                transcriptRow(item)
            }
        }
    }

    private func transcriptRow(_ item: TranscriptItem) -> some View {
        TranscriptRow(
            item: item,
            presentationRevision: cardPresentations.revision(for: item),
            benchmarkVariant: benchmarkVariant,
            onRevert: onRevert,
            onLogin: onLogin,
            onOpenVMMonitor: onOpenVMMonitor,
            onSkip: onSkip,
            onOpenWorkers: onOpenWorkers)
            .equatable()
            .id(item.id)
    }
}

/// The floating "jump to the latest" chevron shown above the chat bar while the user
/// has scrolled up away from the bottom of the transcript.
private struct JumpToBottomButton: View {
    @Environment(\.appPalette) private var palette
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.down")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.accent)
                .frame(width: 30, height: 30)
                .background(.regularMaterial, in: .circle)
                .overlay(Circle().strokeBorder(.separator, lineWidth: 0.5))
                .shadow(color: .black.opacity(0.18), radius: 4, y: 1)
        }
        .buttonStyle(.plain)
        .help("Jump to the latest transcript entry")
    }
}

/// Composer-side offer to move an Intelligence-routed chat onto the lane that now fits its work.
/// The card owns presentation only: detection, cooldowns, handover preparation, and the in-place
/// engine swap remain AppStore/Core concerns. Its identity stays stable as it morphs through
/// offered → preparing → failed, preventing a stack of transient banners in the reveal slot.
///
/// It renders the offer's published shape (`AppStore.contextSwitchOfferFacet`), so a chat another
/// Mac owns shows the same card from that Mac's session facet. An older owner publishes less; the
/// card then falls back to the classifier's rationale and hides the controls the owner can't take.
struct ContextSwitchBar: View {
    @Environment(\.appPalette) private var palette

    let offer: NucleicContextSwitchOfferFacet
    let currentModel: String
    let currentEffort: String
    /// The owning Mac's name when this is a peer chat's card, so the copy says where it runs.
    var ownerLabel: String? = nil
    /// True while an action is on its way to a peer owner; the buttons go inert until it settles.
    var routing = false
    /// Whether the owner takes Cancel and Use digest instead (every local chat does).
    var canControlPreparation = true
    let onSwitch: () -> Void
    let onDecline: () -> Void
    let onCancel: () -> Void
    let onUseDigest: () -> Void
    let onDismiss: () -> Void
    let onMute: () -> Void

    private enum Phase { case offered, preparing, failed(String) }

    private var phase: Phase {
        switch offer.phase {
        case "preparing": .preparing
        case "failed": .failed(offer.failureMessage ?? "The handover couldn't be prepared.")
        default: .offered
        }
    }

    private var targetName: String? { offer.targetModel.map(ModelCatalog.displayName) }
    private var sourceDescription: String {
        offer.trigger == "turnEnd" ? "The last turn" : "The draft"
    }
    private var ownerSuffix: String { ownerLabel.map { " on \($0)" } ?? "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Context switch?", systemImage: "arrow.triangle.2.circlepath")
                .font(.callout.weight(.semibold))
                .foregroundStyle(palette.accent)

            switch phase {
            case .offered:
                offeredContent
            case .preparing:
                preparingContent
            case .failed(let message):
                failedContent(message)
            }
        }
        .disabled(routing)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.accent.opacity(0.10), in: .rect(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(palette.accent.opacity(0.38), lineWidth: 1))
    }

    private var explanation: String {
        guard let from = offer.fromPurpose, let to = offer.toPurpose else {
            let reason = offer.rationale.map { "\($0) " } ?? ""
            return "\(reason)Hand this chat to a better-suited model\(ownerSuffix)?"
        }
        return "This chat was routed for \(from) "
            + "(\(ModelCatalog.displayName(currentModel)) · "
            + "\(ModelCatalog.effortDisplayName(currentEffort))). "
            + "\(sourceDescription) reads like \(to)."
    }

    private var targetLine: String? {
        guard let targetName else { return nil }
        let effort = offer.targetEffort.map { " · \(ModelCatalog.effortDisplayName($0)) effort" } ?? ""
        let level = offer.level.map { "\($0) level → " } ?? ""
        return "\(level)\(targetName)\(effort)"
    }

    private var offeredContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(explanation)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let targetLine {
                Text(targetLine)
                    .font(.caption.weight(.medium))
            }

            HStack(spacing: 8) {
                Menu {
                    Button("Don't offer again for this chat", action: onMute)
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 20, height: 16)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("More context switch options")
                Spacer()
                if routing {
                    ProgressView().controlSize(.small)
                }
                Button("Not now", action: onDecline)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button(targetName.map { "Switch to \($0)" } ?? "Switch", action: onSwitch)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .tint(palette.accent)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private var preparingContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                ProgressView().controlSize(.small)
                Text(
                    "Preparing handover — the current agent is writing a brief for "
                        + "\(targetName ?? "the new model")\(ownerSuffix)…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let queued = offer.stashedDraft?.trimmingCharacters(
                in: .whitespacesAndNewlines), !queued.isEmpty
            {
                Label {
                    Text(queued).lineLimit(2)
                } icon: {
                    Text("Queued").font(.caption2.weight(.semibold))
                }
                .font(.caption)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(AppTheme.composerFill, in: .rect(cornerRadius: 8))
            }
            if canControlPreparation {
                HStack {
                    Spacer()
                    if routing {
                        ProgressView().controlSize(.small)
                    }
                    Button("Cancel", action: onCancel)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
        }
    }

    private func failedContent(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(message)
                .font(.caption)
                .foregroundStyle(palette.attention)
                .fixedSize(horizontal: false, vertical: true)
            if let queued = offer.stashedDraft?.trimmingCharacters(
                in: .whitespacesAndNewlines), !queued.isEmpty
            {
                Text("Your pending draft is saved and will be restored if you dismiss.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Spacer()
                if routing {
                    ProgressView().controlSize(.small)
                }
                Button("Dismiss", action: onDismiss)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                if canControlPreparation {
                    Button("Use digest instead", action: onUseDigest)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .tint(palette.accent)
                }
            }
        }
    }
}

/// Composer card for a prompt that was almost certainly typed in the wrong project
/// (docs/PROJECT_MISROUTE.md): the agent reached for a file belonging to another registered
/// Nucleic project, so the call was refused and the run halted before anything was edited.
///
/// The offer is one click — restart this work in the project the prompt was meant for, carrying
/// the user's own messages verbatim — and it is always dismissible, because a deliberate
/// cross-project read is a legitimate (if rare) thing to do.
///
/// Rendered from the alert's published shape (`AppStore.projectMisrouteFacet`), so a peer-owned
/// chat shows the same card from its owner's session facet.
struct ProjectMisrouteBar: View {
    @Environment(\.appPalette) private var palette

    let alert: NucleicProjectMisrouteFacet
    /// The owning Mac's name when this is a peer chat's card.
    var ownerLabel: String? = nil
    /// True while an action is on its way to a peer owner.
    var routing = false
    /// Whether the owner takes the carry-changes choice (every local chat does). An owner that
    /// doesn't still carries them — its own default — so the checkbox is hidden, not faked.
    var canChooseCarry = true
    let onRestart: (Bool) -> Void
    let onStay: () -> Void
    let onMute: () -> Void

    /// Defaults on: if there are changes to carry, losing them to the discard that follows is the
    /// worse outcome, and the patch is kept on disk when it can't be applied.
    @State private var carryChanges = true

    private enum Phase { case offered, restarting, failed(String) }

    private var phase: Phase {
        switch alert.phase {
        case "restarting": .restarting
        case "failed": .failed(alert.failureMessage ?? "The chat couldn't be restarted there.")
        default: .offered
        }
    }

    private var targetName: String { alert.suggestedProjectName ?? "the suggested project" }
    private var showsCarryChoice: Bool { canChooseCarry && alert.canCarryChanges == true }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Wrong project?", systemImage: "exclamationmark.arrow.triangle.2.circlepath")
                .font(.callout.weight(.semibold))
                .foregroundStyle(palette.accent)

            switch phase {
            case .offered:
                offeredContent
            case .restarting:
                restartingContent
            case .failed(let message):
                failedContent(message)
            }
        }
        .disabled(routing)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.accent.opacity(0.10), in: .rect(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(palette.accent.opacity(0.38), lineWidth: 1))
    }

    private var offeredContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(explanation)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let evidencePath = alert.evidencePath {
                Text(evidencePath)
                    .font(.caption.monospaced())
                    .lineLimit(1)
                    .truncationMode(.head)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(AppTheme.composerFill, in: .rect(cornerRadius: 8))
            }

            if showsCarryChoice {
                Toggle("Bring my uncommitted changes over", isOn: $carryChanges)
                    .toggleStyle(.checkbox)
                    .font(.caption)
            }

            HStack(spacing: 8) {
                Menu {
                    Button("Don't ask again for this chat", action: onMute)
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 20, height: 16)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("More wrong-project options")
                Spacer()
                if routing {
                    ProgressView().controlSize(.small)
                }
                Button("Stay here", action: onStay)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("Restart in \(targetName)") {
                    // Without the choice on screen, the owner's own default (carry) applies.
                    onRestart(showsCarryChoice ? carryChanges : alert.canCarryChanges ?? true)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(palette.accent)
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private var explanation: String {
        guard let from = alert.fromProjectName else {
            let reason = alert.rationale.map { "\($0) " } ?? ""
            return "\(reason)Restart this chat in “\(targetName)”"
                + "\(ownerLabel.map { " on \($0)" } ?? "")?"
        }
        switch alert.evidence {
        case "promptKnowledge":
            return "This chat is running in \(from), but the prompt names a file "
                + "known only to \(targetName). The agent is paused until you choose."
        default:
            return "This chat is running in \(from), but the agent went looking "
                + "in \(targetName). The agent is paused until you choose."
        }
    }

    private var restartingContent: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Starting this over in \(targetName)…")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func failedContent(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(message)
                .font(.caption)
                .foregroundStyle(palette.attention)
                .fixedSize(horizontal: false, vertical: true)
            Text("This chat is untouched — nothing was discarded.")
                .font(.caption2)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                // Same answer as the offered card's: the chat is picked back up where it stopped.
                Button("Stay here", action: onStay)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
    }
}

/// Composer card for a chat parked on an armed background watch (`nucleic_monitor`): the agent
/// ended its turn not because it was finished but so it can be re-invoked when the watch fires — a
/// log line matches, a WebSocket frame lands, a poll loop finds what it was waiting for.
///
/// Without it that state is invisible from the chat itself. The turn ends, the transcript goes
/// quiet, and the composer looks exactly like a finished conversation — while a watch is still out
/// there and the agent will speak again on its own. (The "Run completed" row that used to close
/// such a turn claimed the opposite of what was true, so it's dropped —
/// `TranscriptItem.isBackgroundWaitEnd`.) This card is where that wait becomes legible, in the
/// composer's glass beside the permission prompts, because that's where someone is looking when
/// they're deciding whether the chat is still alive.
///
/// It asks for nothing and carries no controls of its own. The wait ends when the watch fires, when
/// the user sends the next message, or via the Stop button in the composer's action column beside
/// it (`AppStore.stopOpenSessionMonitors`) — the same slot that interrupts a running turn, since
/// this is the same shape of "make it stop".
struct MonitoringBar: View {
    @Environment(\.appPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Monitoring…", systemImage: "binoculars")
                .font(.callout.weight(.semibold))
                .foregroundStyle(palette.active)
            Text(
                "This chat is watching something in the background and will pick up on its own "
                    + "when there's news. You can keep typing — messages send right away.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.composerFill, in: .rect(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(AppTheme.composerStroke, lineWidth: 1))
    }
}

/// The worker-detail replacement for the session composer. Orchestra workers are coordinated by
/// their primary chat, so their transcript is an observation surface rather than another place to
/// send messages or tune the run. It deliberately uses the same inset-card treatment as the
/// primary chat's in-composer status panes, making the missing composer read as an intentional
/// state instead of a disabled or unfinished control.
struct WorkerChatReadOnlyBar: View {
    private let accent = AppTheme.orchestra

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Subagent chat is read-only", systemImage: "lock.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(accent)
            Text(
                "This subagent is controlled by the primary Orchestra chat. You can follow its "
                    + "progress here, but you can’t interact with it or change its chat settings.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(accent.opacity(0.16), in: .rect(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(accent.opacity(0.5), lineWidth: 1))
        .accessibilityElement(children: .combine)
    }
}

/// Composer card for an Orchestra worker whose persisted lock lifecycle is still waiting. The
/// worker is hidden from the sidebar, so its parent composer must carry this otherwise-invisible
/// blocker; the Workers button leads to the detailed worker row and transcript.
struct WorkerLockWaitBanner: View {
    let wait: WorkerLockWaitPresentation
    let additionalWaiterCount: Int
    let onView: () -> Void

    private var fileList: String {
        let shown = wait.paths.prefix(3).joined(separator: ", ")
        return wait.paths.count > 3 ? "\(shown), +\(wait.paths.count - 3) more" : shown
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Subagent “\(wait.title)” is waiting for file access", systemImage: "hourglass")
                .font(.callout.weight(.semibold))
                .foregroundStyle(AppTheme.orchestra)
            Text(
                "Waiting for \(fileList). It resumes automatically when the lock becomes available."
                    + (additionalWaiterCount > 0
                        ? " \(additionalWaiterCount) other "
                            + (additionalWaiterCount == 1 ? "subagent is" : "subagents are")
                            + " also waiting."
                        : ""))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(action: onView) {
                    Label("View subagents", systemImage: "sidebar.right")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(AppTheme.orchestra)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.orchestra.opacity(0.16), in: .rect(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(AppTheme.orchestra.opacity(0.5), lineWidth: 1))
    }
}

/// Composer card for a chat parked in the file-lock queue (LOCKING §4): names the contended files
/// and the chat(s) holding them, escalates to the attention style for a genuine deadlock, and
/// offers the manual escape hatch — releasing the holders' locks. It rides in the composer's glass
/// shell alongside permission prompts rather than at the transcript's tail, so the explanation sits
/// where the user is about to type into what otherwise looks like a frozen chat — and stays put
/// instead of scrolling away. The queued wait resolves itself when the holder's work lands; this
/// exists so that wait is never mistaken for a frozen app.
///
/// Everything here is derived from `wait`, which the store re-derives from the live lock table on
/// every reconcile pass — so when the current holder releases and the next chat in the queue is
/// granted the files, the named holder below follows it rather than freezing on whoever was
/// holding them at the moment this chat parked.
///
/// It renders the wait's published shape (`AppStore.lockWaitFacet(for:)`), so a peer-owned chat
/// shows its owner's queue the same way. An owner that only reports the `waitingForAccess` bit
/// yields a wait with no files, which the copy words generically.
struct LockContentionBanner: View {
    @Environment(\.appPalette) private var palette
    let wait: NucleicLockWaitFacet
    /// Release an unreachable holder's locks now. Nil hides the button (a peer-owned chat: only
    /// the lock authority's Mac can take a holder's files).
    var onTakeOver: ((String) -> Void)? = nil
    /// Answer a wait on an unreachable lock authority (Keep waiting / Cancel). Nil hides the
    /// buttons (a peer-owned chat: only the owning Mac's wait loop can act on the answer).
    var onAuthorityDecision: ((AppStore.LockAuthorityDecision) -> Void)? = nil

    private var deadlocked: Bool { wait.deadlocked == true }
    private var unreachable: [NucleicLockWaitFacet.UnreachableHolder] {
        wait.unreachableHolders ?? []
    }

    private static func clock(_ ms: Int64) -> String {
        Date(timeIntervalSince1970: Double(ms) / 1000)
            .formatted(date: .omitted, time: .shortened)
    }

    /// "“Fix login” is on atlas, which hasn't been reachable since 3:12 PM. Its locks release on
    /// their own at 3:27 PM."
    private func unreachableLine(_ holder: NucleicLockWaitFacet.UnreachableHolder) -> String {
        "“\(holder.title)” is on \(holder.host), which hasn't been reachable since "
            + "\(Self.clock(holder.sinceMs)). Its locks release on their own at "
            + "\(Self.clock(holder.releasesAtMs))."
    }

    private var fileList: String {
        let shown = wait.files.prefix(3).joined(separator: ", ")
        return wait.files.count > 3 ? "\(shown), +\(wait.files.count - 3) more" : shown
    }

    private var holderList: String {
        wait.holders.isEmpty
            ? "another active chat"
            : wait.holders.map { "“\($0)”" }.joined(separator: ", ")
    }

    private var explanation: String {
        if wait.files.isEmpty {
            return deadlocked
                ? "This chat and \(holderList) each hold a file the other needs — neither can "
                    + "proceed until one releases."
                : "Files this chat needs are held by \(holderList). This chat resumes "
                    + "automatically when that work lands."
        }
        return deadlocked
            ? "This chat and \(holderList) each hold a file the other needs "
                + "(\(fileList)) — neither can proceed until one releases."
            : "\(fileList) is held by \(holderList). This chat resumes automatically "
                + "when that work lands."
    }

    var body: some View {
        if let authority = wait.authorityWait {
            authorityBody(authority)
        } else {
            contentionBody
        }
    }

    /// The wait is on the project's lock authority, not on a holder: who it is, how long, how many
    /// tries, why the last one failed. After the bound the user may keep waiting or cancel; with no
    /// choice the wait continues, and cancelling never takes the lock locally.
    private func authorityBody(_ authority: NucleicLockWaitFacet.AuthorityWait) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(
                "Waiting for lock authority \(authority.hostLabel) (\(authority.hostID.prefix(8)))",
                systemImage: "wifi.slash")
                .font(.callout.weight(.semibold))
                .foregroundStyle(palette.attention)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let waited = max(0, Int(context.date.timeIntervalSince1970 - Double(authority.sinceMs) / 1000))
                Text(authorityDetail(authority, waitedSeconds: waited))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if authority.decisionDue, let onAuthorityDecision {
                HStack(spacing: 8) {
                    Button("Keep waiting") { onAuthorityDecision(.keepWaiting) }
                        .controlSize(.small)
                        .help("Keep retrying. You will be asked again in a minute.")
                    Button("Cancel") { onAuthorityDecision(.cancel) }
                        .controlSize(.small)
                        .help("Give up on this edit. The agent is told the lock authority was "
                            + "unreachable; no lock is taken on this Mac.")
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.composerFill, in: .rect(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(AppTheme.composerStroke, lineWidth: 1))
    }

    /// "Edits to src/a.swift resume when it reconnects. Waited 1m 12s · 24 attempts · last error:
    /// dial refused (192.168.1.4:43763)."
    private func authorityDetail(
        _ authority: NucleicLockWaitFacet.AuthorityWait, waitedSeconds: Int
    ) -> String {
        let waited = waitedSeconds < 60
            ? "\(waitedSeconds)s" : "\(waitedSeconds / 60)m \(waitedSeconds % 60)s"
        var parts = [
            "Waited \(waited)",
            "\(authority.attempts) attempt\(authority.attempts == 1 ? "" : "s")",
        ]
        if let error = authority.lastError { parts.append("last error: \(error)") }
        let files = wait.files.isEmpty ? "" : "\(fileList) can't be locked until it answers. "
        return files + "This chat resumes automatically when it reconnects. "
            + parts.joined(separator: " · ") + "."
    }

    private var contentionBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(
                deadlocked ? "Deadlocked on file locks" : "Waiting for file access",
                systemImage: deadlocked ? "exclamationmark.triangle.fill" : "hourglass")
                .font(.callout.weight(.semibold))
                .foregroundStyle(deadlocked ? palette.attention : .secondary)
            Text(explanation)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(unreachable, id: \.sessionID) { holder in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Label(unreachableLine(holder), systemImage: "wifi.slash")
                        .font(.caption)
                        .foregroundStyle(palette.attention)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if let onTakeOver {
                        Button("Take over now") { onTakeOver(holder.sessionID) }
                            .controlSize(.small)
                            .help("Release this chat's locks now. If it comes back with unmerged "
                                + "edits to the same files, its merge may conflict — its branch "
                                + "is kept either way.")
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        // The deadlock wash runs higher than it would over the flat transcript background:
        // sitting in the composer's frosted, black-tinted glass (`ComposerGlass`) dilutes a tint
        // tuned for a plain background into a near-gray smudge, so it needs more ink to read as
        // amber. The non-deadlocked `composerFill`/`composerStroke` case is already tuned for the
        // composer's own chrome and needs no adjustment.
        .background(
            deadlocked ? palette.attention.opacity(0.16) : AppTheme.composerFill,
            in: .rect(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(
                    deadlocked ? palette.attention.opacity(0.5) : AppTheme.composerStroke,
                    lineWidth: 1))
    }
}

/// The composer-side "this command looks hung" alert: the harness watched a platform exec
/// command go output-silent with near-zero CPU and disk I/O for long enough to be worth asking
/// about (``ProcessStallMonitor``), and the user decides whether to reap it.
///
/// It sits in the composer's glass with the permission requests rather than in the transcript
/// because it is the same kind of ask — a turn is parked until someone answers — and a button in
/// scrollback scrolls away from the person who needs to press it. Both notes still land in the
/// transcript as the record; only the decision moved here.
///
/// Nothing here touches the process: Kill routes to the backend's tree-reap, Keep waiting just
/// closes the alert and lets the command run on. The alert also retires itself if the command
/// starts producing output again or exits before the user answers.
/// The composer's "your workers are out there" card: shown while this chat has Orchestra
/// workers in flight, in the same glass slot as a permission request.
///
/// A fan-out is the one kind of work whose progress is invisible from the chat it was launched
/// from — the parent turn sits blocked in `nucleic_supervise` with nothing to say, while the real
/// work happens in sessions hidden from the sidebar. This card is where that shows up: how many
/// are working, how many have reported back, whether any of them is itself blocked on the user,
/// and one button to go look at them.
///
/// Unlike the other reveal cards it asks for nothing, and it retires by itself when the last
/// worker settles.
struct WorkersWorkingBar: View {
    @Environment(\.appPalette) private var palette
    let progress: WorkerProgress
    let onView: () -> Void

    private let accent = AppTheme.orchestra

    /// "2 workers are working in parallel, 4 waiting" — only the workers whose turn has actually
    /// begun are counted as working. A chain is prepared all at once, and its later steps sit
    /// gated on their predecessor (as do spawns parked on the concurrency cap); counting those as
    /// parallel work described a chain of five with one live step as six workers at once.
    private var headline: String {
        let waiting = progress.waiting > 0 ? ", \(progress.waiting) waiting" : ""
        let monitoring = progress.monitoring > 0 ? ", \(progress.monitoring) monitoring" : ""
        switch progress.running {
        case 0:
            // Nothing executing, but the wave is still in flight — say which kind of pause it is
            // rather than calling a worker parked on its own background watch "queued".
            if progress.waiting == 0, progress.monitoring > 0 {
                return progress.monitoring == 1
                    ? "A subagent is watching for events"
                    : "\(progress.monitoring) subagents are watching for events"
            }
            return (progress.waiting == 1
                ? "A subagent is queued" : "\(progress.waiting) subagents are queued") + monitoring
        case 1: return "A subagent is working" + waiting + monitoring
        default:
            return "\(progress.running) subagents are working in parallel" + waiting + monitoring
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "person.2.fill").foregroundStyle(accent)
                Text(headline)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(accent)
                Spacer(minLength: 8)
            }
            Text(
                "This turn is waiting for them to report back. "
                    + (progress.blocked > 0
                        ? "\(progress.blocked) of them \(progress.blocked == 1 ? "is" : "are") "
                            + "blocked on you."
                        : "You can watch their work while they run."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                // Determinate whenever the wave's size is known — "3 of 7" is the metric that
                // actually says how far along a fan-out is, where a spinner says only "still".
                if let fraction = progress.fraction {
                    ProgressView(value: fraction)
                        .progressViewStyle(.linear)
                        .tint(accent)
                        .frame(maxWidth: 140)
                }
                Text(progress.summary)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(AppTheme.softText)
                Spacer(minLength: 8)
                Button(action: onView) {
                    Label("View subagents", systemImage: "sidebar.right")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(accent)
                .help("Open the Subagents panel and watch them work")
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Same reasoning as the alert cards below: a tint tuned for the flat transcript washes
        // out inside the composer's glass, so the gold needs more ink here to read as gold.
        .background(accent.opacity(0.16), in: .rect(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10).strokeBorder(accent.opacity(0.5), lineWidth: 1))
    }
}

struct ProcessStallBar: View {
    @Environment(\.appPalette) private var palette
    let stall: ProcessStallNote
    let onKill: () -> Void
    let onDismiss: () -> Void
    /// False only for a peer-owned chat whose owner predates `resolveProcessStall`: the alert is
    /// still worth showing (it explains why the chat has gone quiet), but its buttons would throw
    /// on the far side, so it reads as a note instead of offering an answer it can't deliver.
    var answerable: Bool = true
    /// The owning Mac's name, for that explanation.
    var ownerLabel: String?

    /// "3 processes" / "1 process" — what a Kill would actually reap (the command plus the tree
    /// its login shell forked), so the button's blast radius is stated before it's pressed.
    private var processCount: String {
        stall.pidCount == 1 ? "1 process" : "\(stall.pidCount) processes"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(
                "\(stall.location ?? "Host") command looks hung",
                systemImage: "exclamationmark.triangle.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(palette.attention)
            Text(
                "“\(stall.label)” has produced no output for \(stall.idleSeconds)s and is using "
                    + "almost no CPU or disk. It may be wedged — kill it, or keep waiting.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if answerable {
                HStack(spacing: 8) {
                    Button(action: onKill) {
                        Label("Kill", systemImage: "xmark.octagon")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .tint(palette.danger)
                    .help("Terminate the command's whole process tree (\(processCount)).")
                    Button("Keep waiting", action: onDismiss)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Dismiss this alert and let the command keep running.")
                }
            } else {
                Text("Answer this on \(ownerLabel ?? "that Mac") — update it to kill hung "
                    + "commands from here.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Same reasoning as `LockContentionBanner`'s deadlock wash: an amber tuned for the flat
        // transcript background dilutes to a gray smudge inside the composer's tinted glass, so
        // it needs more ink here to read as amber at all.
        .background(palette.attention.opacity(0.16), in: .rect(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(palette.attention.opacity(0.5), lineWidth: 1))
    }
}

/// A live "the agent is working" row shown at the foot of the transcript while a
/// turn is in flight, so a sent message visibly has somewhere to land.
struct WorkingIndicator: View {
    let text: String

    /// The label minus a single trailing ellipsis ("Waiting for answers…" → "Waiting
    /// for answers"); the dots are rendered separately so they can animate.
    private var base: String {
        text.hasSuffix("…") ? String(text.dropLast()) : text
    }
    private var hasEllipsis: Bool { text.hasSuffix("…") }

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small).tint(.secondary)
            HStack(spacing: 0) {
                Text(base)
                if hasEllipsis { AnimatedEllipsis() }
            }
            .font(.callout).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .transition(.opacity)
    }
}

/// A three-dot ellipsis that cycles ·, ·· , ··· — a "still waiting" pulse. All three
/// dots are always laid out (only their opacity changes) so the label never reflows.
/// Driven by `TimelineView` (pure SwiftUI) so there's no Combine timer to manage.
private struct AnimatedEllipsis: View {
    private static let step = 0.4

    var body: some View {
        TimelineView(.periodic(from: .now, by: Self.step)) { context in
            let phase = Int(context.date.timeIntervalSinceReferenceDate / Self.step) % 4
            HStack(spacing: 0) {
                ForEach(0..<3, id: \.self) { index in
                    Text(".").opacity(index < phase ? 1 : 0.2)
                }
            }
        }
    }
}

struct ApprovalBar: View {
    @Environment(AppStore.self) private var store
    @Environment(PanelLayoutStore.self) private var panels
    @Environment(\.appPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let request: ApprovalRequest
    /// When set, the request belongs to a specific (off-screen) session — the ephemeral popup
    /// window — so answers route there rather than to the single open session. nil = open session.
    var sessionID: SessionID? = nil

    /// The on-device model's cross-check of a host_exec reason against its command, filled in
    /// asynchronously by the `.task` below. Nil while the check is in flight (the card shows
    /// "Checking…") and for any non-host-exec request.
    @State private var reasonAudit: HostExecReasonAudit?

    /// `ExitPlanMode` is a three-way review rather than a generic permission prompt. Choosing
    /// Revise reveals this feedback field; submitting it denies the transition while returning
    /// the requested changes to Claude so it stays in plan mode.
    @State private var revisingPlan = false
    @State private var planRevision = ""

    /// The full, untruncated content being granted (full command / path / URL / input).
    /// `request.title` is only a one-line summary capped at 80 chars; the user must be
    /// able to read everything before allowing, so the detail body is shown verbatim.
    private var detail: String {
        RiskClassifier.detail(toolName: request.toolName, input: request.input)
    }

    /// The two paths carried by a `copy_artifact` approval. This gate is much easier to audit as
    /// an explicit host -> worktree transfer than as the generic JSON object: the source is the
    /// unrestricted side of the permission, while the relative destination is where it will land.
    /// Only take the pretty path when both required fields are present; a malformed/future payload
    /// falls back to the complete generic detail below so the approval never hides an argument.
    private var copyArtifactPaths: (source: String, destination: String)? {
        guard SandboxToolDisplay.bareName(request.toolName) == MCPApprovalServer.copyArtifactToolName,
              let source = request.input["source"]?.stringValue,
              !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let destination = request.input["destination"]?.stringValue,
              !destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return (source, destination)
    }

    /// A git commit pipeline, when this request is one — rendered as a structured card
    /// (subject + body + steps) instead of a raw command blob. Nil for any other command.
    private var gitBlock: GitCommandSummary.Block? {
        guard request.toolName == "Bash",
              let command = request.input["command"]?.stringValue,
              let block = GitCommandSummary.block(for: command), block.isCommit
        else { return nil }
        return block
    }

    /// A non-commit `rm`/`git` pipeline, when this request is one — rendered as a step list
    /// (with destructive deletes flagged) instead of a raw command blob. Nil when a commit
    /// card already covers it, or when there's nothing worth a card: a single non-destructive
    /// op reads fine in the title, so a card is shown only for a multi-step pipeline or any
    /// destructive delete.
    private var shellBlock: ShellCommandSummary.Block? {
        guard gitBlock == nil,
              request.toolName == "Bash",
              let command = request.input["command"]?.stringValue,
              let block = ShellCommandSummary.block(for: command),
              block.steps.count >= 2 || block.steps.contains(where: { $0.destructive })
        else { return nil }
        return block
    }

    /// The shell command of a `host_exec` request, when this is one — rendered as a structured
    /// card (tool identity + pretty command block) instead of the raw `{"command": …}` JSON the
    /// generic detail box would otherwise show. Nil for any other tool. The command escapes the
    /// sandbox onto the host, so naming the tool and showing the command in full both matter.
    /// Nil for a host-command *conflict* prompt — that has its own card (`hostCommandConflict`).
    private var hostExecCommand: String? {
        guard request.toolName == MCPApprovalServer.qualifiedHostExecToolName,
              hostCommandConflict == nil,
              let command = request.input["command"]?.stringValue,
              !command.isEmpty
        else { return nil }
        // Expand `$PWD`-style substitutions so the card shows what the command actually resolves
        // to on the host, rather than an opaque `$PWD` the user can't verify.
        return HostCommandSummary.expand(command, environment: hostExecEnvironment)
    }

    /// The environment used to expand `$PWD`-style substitutions in a `host_exec` command: the host
    /// process environment with `PWD` pinned to the command's working directory the request carries,
    /// since a host_exec command runs with its cwd set to that workdir (so `$PWD` resolves there).
    private var hostExecEnvironment: [String: String] {
        HostCommandSummary.hostDisplayEnvironment(workingDirectory: request.input["cwd"]?.stringValue)
    }

    /// The agent's stated justification for the `host_exec` call, when one is present. Shown on the
    /// card as an *unverified claim* — the command breakdown beside it is the ground truth, so the
    /// user can weigh what the agent says against what the command actually does.
    private var hostExecReason: String? {
        guard let reason = request.input["reason"]?.stringValue,
              !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return reason
    }

    /// For a `host_exec` card that runs code the agent wrote: what the gate found, and why each is
    /// the agent's (from the files, not from the agent). Nil for an ordinary host command.
    private var hostExecAgentCode: [String]? {
        guard HostExecPolicy.isAgentCodeRequest(toolName: request.toolName, input: request.input),
              case .array(let items) = request.input[HostExecPolicy.agentCodeInputKey]
        else { return nil }
        return items.compactMap(\.stringValue)
    }

    /// The agent's unverified claim of the real-host state its code must read.
    private var hostExecHostState: String? {
        request.input[HostExecPolicy.hostStateInputKey]?.stringValue
    }

    /// The host-command conflict payload of a `host_exec` override prompt, when this request is one
    /// (HOST_EXEC §concurrency): another session is already running a *similar* command. Drives the
    /// dedicated conflict card + "Run anyway" / "Cancel" buttons. Nil for an ordinary host-exec gate.
    private var hostCommandConflict: HostCommandConflictInfo? {
        guard request.toolName == MCPApprovalServer.qualifiedHostExecToolName,
              let entries = request.input["host_command_conflict"]?["with"]?.arrayValue,
              !entries.isEmpty
        else { return nil }
        let others = entries.compactMap { entry -> HostCommandConflictInfo.Other? in
            guard let session = entry["session"]?.stringValue else { return nil }
            return .init(
                session: session,
                command: entry["command"]?.stringValue ?? "",
                reason: entry["reason"]?.stringValue ?? "")
        }
        guard !others.isEmpty else { return nil }
        return .init(command: request.input["command"]?.stringValue ?? "", others: others)
    }

    /// The publish a ``GitHubPublishGate`` request is holding, when this is one: the action label,
    /// the exact `gh` command, and the text that would land on GitHub. Its own card, because the
    /// *body* is the thing the user's colleagues would read and it has to be legible as prose
    /// rather than as an escaped JSON string. Nil for any other tool.
    private var githubPublish: GitHubPublishApprovalCard.Payload? {
        guard request.toolName == GitHubPublishGate.qualifiedToolName else { return nil }
        let bodies = (request.input["bodies"]?.arrayValue ?? [])
            .compactMap(\.stringValue)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return .init(
            label: request.input["label"]?.stringValue ?? request.title,
            command: request.input["command"]?.stringValue ?? detail,
            cwd: request.input["cwd"]?.stringValue,
            bodies: bodies)
    }

    /// The commit or push a ``GitPublishGate`` request is holding, when this is one: what it would
    /// write, the message that would land in history, the repo context the shim gathered, and the
    /// exact `git` command. Its own card for the same reason as the GitHub one — the message is
    /// what a colleague reads later, so it has to be legible as prose, not as escaped JSON.
    private var gitPublish: GitPublishApprovalCard.Payload? {
        guard request.toolName == GitPublishGate.qualifiedToolName else { return nil }
        func text(_ key: String) -> String? {
            guard let value = request.input[key]?.stringValue,
                  !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return nil }
            return value
        }
        return .init(
            label: request.title,
            isPush: request.input["kind"]?.stringValue == "push",
            force: request.input["force"]?.boolValue ?? false,
            command: request.input["command"]?.stringValue ?? detail,
            cwd: request.input["cwd"]?.stringValue,
            message: text("message"),
            context: text("context"))
    }

    /// Whether this is a `mac_vm_request_operator` request — the agent asking the user to operate the
    /// session's macOS VM by hand (CAPTCHA / login). Rendered as its own card with an "Open viewer &
    /// help" action, rather than the raw `{"instructions": …}` JSON the generic detail box would show.
    private var isOperatorAssist: Bool {
        request.toolName == MCPApprovalServer.qualifiedMacVMOperatorToolName
    }

    /// The agent's instructions for an operator-assist request — what the user should do in the VM.
    private var operatorInstructions: String? {
        guard isOperatorAssist,
              let s = request.input["instructions"]?.stringValue,
              !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return s
    }

    /// The agent's stated reason a human is required, for an operator-assist request (a claim).
    private var operatorReason: String? {
        guard isOperatorAssist,
              let s = request.input["reason"]?.stringValue,
              !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return s
    }

    /// The plan of an `ExitPlanMode` request, when this is one — the agent presenting the plan it
    /// wrote and asking to leave plan mode. Rendered as the formatted-Markdown plan card instead of
    /// the escaped-JSON blob the generic detail box would show. Nil for any other tool.
    private var planToApprove: PlanReview.Plan? {
        guard PlanReview.isPlanTool(request.toolName) else { return nil }
        return PlanReview.plan(from: request.input)
    }

    /// Whether a structured card replaces the request's own summary — when one does, the title
    /// row just states the gate and the card supplies the specifics. `copy_artifact` deliberately
    /// stays out of this set: its generated "Copy artifact: filename" title is still useful above
    /// the source/destination card.
    private var showsCard: Bool {
        gitBlock != nil || shellBlock != nil || hostExecCommand != nil || hostCommandConflict != nil
            || isOperatorAssist || planToApprove != nil || githubPublish != nil
            || gitPublish != nil
    }

    /// Kept separate from `planToApprove`: newer Claude builds may omit the Markdown from the
    /// permission payload. The review must still expose only Accept / Deny / Revise and must never
    /// fall back to generic Allow Always behavior just because there is no renderable plan body.
    private var isPlanReview: Bool { PlanReview.isPlanTool(request.toolName) }
    private var isLegacyExitPlanMode: Bool { request.toolName == ExitPlanMode.toolName }

    private var planRejectionReason: String {
        isLegacyExitPlanMode ? ExitPlanMode.rejectionReason : PlanReview.rejectionReason
    }

    private func planRevisionReason(_ feedback: String) -> String? {
        isLegacyExitPlanMode
            ? ExitPlanMode.revisionReason(feedback: feedback)
            : PlanReview.revisionReason(feedback: feedback)
    }

    var body: some View {
        // Title and actions are stacked vertically so the title (often a long file
        // path) can wrap to as many lines as it needs instead of being truncated to
        // share one row with the buttons.
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "pause.circle.fill").foregroundStyle(palette.attention).font(.title)
                VStack(alignment: .leading, spacing: 2) {
                    if let worker = store.presentedWorkerTitle(for: request) {
                        Label("From subagent: \(worker)", systemImage: "person.2.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(AppTheme.orchestra)
                    }
                    // A commit headline / step list lives in the card below, so when one shows
                    // the title row just states the gate; everything else shows its own
                    // one-line summary.
                    // A plan card keeps the request's own "Ready to code?" title (the card below
                    // is the plan, not a separate gate summary); every other card reads as a gate.
                    Text(showsCard && planToApprove == nil ? "Permission requested" : request.title)
                        .font(.title3).bold()
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    // The host-exec and conflict cards name the tool in their own headers, so the
                    // generic `mcp__…__host_exec · hostExec` line would only repeat it less legibly;
                    // the plan card likewise reads on its own without an "ExitPlanMode · readOnly" line.
                    if hostExecCommand == nil, hostCommandConflict == nil, !isOperatorAssist,
                       planToApprove == nil, githubPublish == nil, gitPublish == nil {
                        // The gate reads as what it grants — "macOS VM", "linux_container" —
                        // rather than as the `mcp__nucleic__…` wire name. The fully-qualified
                        // name stays one hover away, since this is the surface where knowing
                        // exactly which tool is being allowed matters most.
                        Text("\(SandboxToolDisplay.gateLabel(for: request.toolName)) · \(request.risk.rawValue)")
                            .font(.subheadline).foregroundStyle(.secondary)
                            .help(request.toolName)
                    }
                }
                Spacer(minLength: 0)
            }
            if let gitBlock {
                // The whole git pipeline as a GUI element; the literal command stays one tap
                // away under "Show command" so the user can still verify exactly what's granted.
                GitBlockCard(block: gitBlock, rawCommand: detail, tint: palette.attention)
            } else if let shellBlock {
                // A mixed `rm`/`git` pipeline as a step list, destructive deletes flagged; the
                // literal command stays one tap away under "Show command".
                CommandStepsCard(block: shellBlock, rawCommand: detail, tint: palette.attention)
            } else if let hostCommandConflict {
                // A host-command conflict: another session is already running a similar command.
                // Name which session(s) and why, so the user can spot a true clash — or override a
                // false positive — at a glance (HOST_EXEC §concurrency).
                HostCommandConflictCard(info: hostCommandConflict, tint: palette.attention)
            } else if let hostExecCommand {
                // A `host_exec` call: name the tool being invoked and show the command it wants
                // to run on the host, pretty-formatted, instead of the raw `{"command": …}` JSON.
                HostExecCard(
                    command: hostExecCommand, toolName: request.toolName,
                    reason: hostExecReason, reasonAudit: reasonAudit,
                    agentCode: hostExecAgentCode, hostState: hostExecHostState, tint: palette.attention,
                    projectRoot: store.openSession.flatMap { store.project($0.projectID)?.rootPath },
                    worktreeRoot: store.openTranscriptWorktreeRoot)
                .task(id: request.id) {
                    // Cross-check the agent's reason against the command on-device, so a reason
                    // that doesn't match what the command does is flagged before approval. Runs
                    // only when a reason was actually given; the verdict comes from a separate
                    // local model, not the agent, so it can't be spoofed.
                    guard let reason = hostExecReason else { return }
                    reasonAudit = await store.intelligence.auditHostExecReason(
                        command: hostExecCommand, reason: reason)
                }
            } else if let githubPublish {
                // A `gh` publish held at the gate: show the action, the exact command, and the body
                // as it will read on GitHub — this card is the last look before coworkers see it.
                GitHubPublishApprovalCard(payload: githubPublish, tint: palette.attention)
            } else if let gitPublish {
                // A commit or push held at the gate: show the message that would land in history and
                // what it covers, so the user reads it before their name is on it.
                GitPublishApprovalCard(payload: gitPublish, tint: palette.attention)
            } else if isOperatorAssist {
                // A `mac_vm_request_operator` call: the agent needs the user to operate the VM by hand.
                // Show what to do + why, instead of the raw `{"instructions": …}` JSON; the buttons
                // below open the interactive viewer.
                MacVMOperatorRequestCard(
                    instructions: operatorInstructions ?? "",
                    reason: operatorReason, tint: palette.attention)
            } else if let planToApprove {
                // An `ExitPlanMode` call: render the plan the agent presents as formatted Markdown
                // (the same card the transcript shows), instead of the raw `{"plan": …}` JSON.
                ExitPlanModeCard(plan: planToApprove, maxContentHeight: 400)
                HStack {
                    Spacer()
                    Button {
                        panels.revealPlan()
                    } label: {
                        Label("View in side panel", systemImage: "sidebar.right")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Keep the rich plan visible beside the chat")
                }
            } else if let copyArtifactPaths {
                CopyArtifactApprovalCard(
                    source: copyArtifactPaths.source,
                    destination: copyArtifactPaths.destination,
                    tint: palette.attention)
            } else if !detail.isEmpty, !request.title.contains(detail) {
                // Full, untruncated content in a monospaced block — the command wraps and
                // the box fits its content, only scrolling vertically once the content is
                // genuinely tall, so the user can always see exactly what they are granting
                // without a giant half-empty box. Shown only when it adds detail beyond the
                // title (a short command the title already shows in full needs no echo).
                ApprovalDetailBox(text: detail)
            }
            if isPlanReview, revisingPlan {
                VStack(alignment: .leading, spacing: 6) {
                    Text("What should the agent change?")
                        .font(.subheadline.weight(.semibold))
                    TextField(
                        "Describe the changes you want in the plan…",
                        text: $planRevision,
                        axis: .vertical)
                        .lineLimit(2...6)
                        .textFieldStyle(.roundedBorder)
                }
            }
            HStack(spacing: 8) {
                if isPlanReview {
                    if revisingPlan {
                        Button("Cancel") {
                            planRevision = ""
                            revisingPlan = false
                        }
                        Spacer()
                        Button("Send Revision") { submitPlanRevision() }
                            .keyboardShortcut(.defaultAction)
                            .buttonStyle(.borderedProminent)
                            .disabled(planRevisionReason(planRevision) == nil)
                    } else {
                        Button("Deny") {
                            respond(.deny(reason: planRejectionReason))
                        }
                        Spacer()
                        Button("Revise") { revisingPlan = true }
                        Button("Accept") { respond(.allow()) }
                            .keyboardShortcut(.defaultAction)
                            .buttonStyle(.borderedProminent)
                    }
                } else if hostCommandConflict != nil {
                    // A conflict override is a one-off judgement call, not a trust grant: "Cancel"
                    // (skip this command, tell the agent to retry), "Wait" (queue behind the running
                    // twin and auto-run once it's clear), or "Run anyway" (it's a false positive).
                    // Never a remembered allow (HOST_EXEC §concurrency).
                    Button("Cancel") { respond(.deny(reason: "Skipped to avoid a concurrent host command")) }
                    Spacer()
                    // "Wait" is a non-deny allow, tagged so the host-exec gate queues it (FIFO) instead
                    // of overriding — see HostCommandConflictSignal.waitInputKey.
                    Button("Wait") {
                        respond(.allow(updatedInput: .object([
                            HostCommandConflictSignal.waitInputKey: .bool(true)
                        ])))
                    }
                    Button("Run anyway") { respond(.allow()) }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                } else if isOperatorAssist {
                    // Operator hand-off: "Decline" tells the agent the user won't help; "Open viewer &
                    // help" hands the user the interactive VM + a walkthrough popup. The popup — NOT
                    // this button — resolves the approval (with {completed, note}) once the user is done,
                    // so opening the viewer leaves the request pending on purpose.
                    Button("Decline") { respond(.deny(reason: "The user declined to help operate the VM.")) }
                    Spacer()
                    Button("Open viewer & help") {
                        MacVMOperatorAssistController.shared.begin(request: request, store: store)
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                } else {
                    Button("Deny") { respond(.deny(reason: "Denied from Nucleic")) }
                    Spacer()
                    if request.risk == .hostExec, !request.forbidsRememberedAllow {
                        // Host execution escapes the sandbox: the only "remember" option is a
                        // deliberate, session-scoped grant — never a blanket tool allow (HOST_EXEC).
                        Button("Allow for Session") { respond(.allowAlways(.session)) }
                    } else if request.risk != .destructive, !request.forbidsRememberedAllow {
                        // A destructive action (rm, force-push, reset --hard, …) offers no
                        // remembered allow: every one must be a deliberate, one-off approval,
                        // never granted in a way that lets the next one through unseen.
                        // `forbidsRememberedAllow` carries the rest of that rule — host-file
                        // imports, GitHub publishes, and commits/pushes, including the ones that
                        // arrive as an ordinary Bash command — and is the same predicate
                        // `ApprovalCoordinator` enforces, so this card can't offer a grant the
                        // runtime would then ignore.
                        Button("Allow Always") { respond(.allowAlways(.toolName)) }
                    }
                    Button("Allow") { respond(.allow()) }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Both opacities run higher than they would over the flat transcript background: sitting
        // in the composer's frosted, black-tinted glass (`ComposerGlass`) dilutes a wash tuned for
        // a plain background into a near-gray smudge, so this card needs more ink to read as amber.
        .background(palette.attention.opacity(0.16), in: .rect(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.attention.opacity(0.45), lineWidth: 1))
        .animation(ComposerMotion.layout(reduceMotion), value: revisingPlan)
        .onChange(of: request.id) { _, _ in
            revisingPlan = false
            planRevision = ""
        }
    }

    private func respond(_ decision: Decision) {
        let id = request.id
        if let sessionID {
            Task { await store.respondToApproval(id, decision, inSession: sessionID) }
        } else {
            Task { await store.respondToOpenApproval(id, decision) }
        }
    }

    private func submitPlanRevision() {
        guard let reason = planRevisionReason(planRevision) else { return }
        respond(.deny(reason: reason))
    }
}

/// Approval-time rendering for a held GitHub publish (``GitHubPublishGate``). The point of the gate
/// is that the user reads what their coworkers would read, so the body is rendered as Markdown —
/// the way GitHub will render it — above the literal `gh` command that is the ground truth for what
/// the agent is actually about to do. A publish with no resolved body (a merge, a close) shows the
/// command alone.
private struct GitHubPublishApprovalCard: View {
    struct Payload: Equatable {
        let label: String
        let command: String
        let cwd: String?
        /// The texts this command would publish, already capped by the in-container shim.
        let bodies: [String]
    }

    let payload: Payload
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "paperplane.fill")
                    .font(.callout)
                    .foregroundStyle(tint)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 2) {
                    Text(payload.label)
                        .font(.callout.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Text("This will be visible to anyone who can see the repository.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }

            ForEach(Array(payload.bodies.enumerated()), id: \.offset) { _, body in
                ScrollView(.vertical) {
                    MarkdownText(markdown: body, bodySize: 13)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(maxHeight: 260)
                .scrollBounceBehavior(.basedOnSize)
                .background(tint.opacity(0.06), in: .rect(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(tint.opacity(0.15), lineWidth: 1))
            }

            if !payload.command.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Command")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(payload.command)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    // Which checkout it runs in — `gh` resolves the repo from the cwd's remote, so
                    // this is what decides *whose* repository the post lands on.
                    if let cwd = payload.cwd, !cwd.isEmpty {
                        Text("in \(cwd)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.06), in: .rect(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(tint.opacity(0.15), lineWidth: 1))
    }
}

/// Approval-time rendering for a held commit or push (``GitPublishGate``), the sibling of
/// ``GitHubPublishApprovalCard``. What matters here is the message — it is authored under the
/// user's name and read by everyone who later runs `git log` or opens the pull request it lands in
/// — so it is shown verbatim, above the repo context the in-container shim gathered (the staged
/// stat for a commit, the outgoing commits for a push) and the literal `git` command that is the
/// ground truth for what will actually run.
private struct GitPublishApprovalCard: View {
    struct Payload: Equatable {
        let label: String
        let isPush: Bool
        /// A push that rewrites or removes what is already on the remote (`--force`, `--delete`) —
        /// the one push that can destroy a colleague's work instead of adding to it.
        let force: Bool
        let command: String
        let cwd: String?
        /// The commit message, when this is a commit and the shim could resolve it.
        let message: String?
        /// What the write covers: the staged file stat for a commit, the outgoing commit list for
        /// a push. Already capped by the shim.
        let context: String?
    }

    @Environment(\.appPalette) private var palette
    let payload: Payload
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: payload.isPush ? "arrow.up.circle.fill" : "checkmark.seal.fill")
                    .font(.callout)
                    .foregroundStyle(payload.force ? palette.danger : tint)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 2) {
                    Text(payload.label)
                        .font(.callout.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(payload.force ? palette.danger : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }

            if let message = payload.message {
                // Verbatim, not Markdown: this is what `git log` prints, wrapping and all.
                labelled("Message") {
                    ScrollView(.vertical) {
                        Text(message)
                            .font(.callout)
                            .textSelection(.enabled)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    .frame(maxHeight: 220)
                    .scrollBounceBehavior(.basedOnSize)
                    .background(tint.opacity(0.06), in: .rect(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(tint.opacity(0.15), lineWidth: 1))
                }
            }

            if let context = payload.context {
                labelled(payload.isPush ? "Commits to push" : "Staged changes") {
                    ScrollView(.vertical) {
                        Text(context)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    .frame(maxHeight: 180)
                    .scrollBounceBehavior(.basedOnSize)
                    .background(tint.opacity(0.06), in: .rect(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(tint.opacity(0.15), lineWidth: 1))
                }
            }

            if !payload.command.isEmpty {
                labelled("Command") {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(payload.command)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        // Which checkout it runs in — the same command means different history in
                        // a different worktree.
                        if let cwd = payload.cwd, !cwd.isEmpty {
                            Text("in \(cwd)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.06), in: .rect(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(tint.opacity(0.15), lineWidth: 1))
    }

    /// Who ends up seeing this, in one line — the reason the gate exists, stated where the decision
    /// is made rather than left for the user to infer from the command.
    private var subtitle: String {
        if payload.force {
            return "Force push — this rewrites what is already on the remote, and can discard "
                + "commits other people pushed."
        }
        return payload.isPush
            ? "This goes to the remote, where anyone with access to the repository can see it."
            : "This is authored under your name and read by anyone who runs git log."
    }

    @ViewBuilder
    private func labelled(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            content()
        }
    }
}

/// Pretty approval-time rendering for `copy_artifact`. The raw payload is just two paths, but
/// dumping it as JSON makes the important trust boundary hard to scan (and JSON escaping adds
/// visual noise). Keep both values verbatim and selectable while naming which side is the host
/// and which is confined to the worktree.
private struct CopyArtifactApprovalCard: View {
    let source: String
    let destination: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            pathRow(
                label: "Source on host",
                systemImage: "desktopcomputer",
                path: source)

            HStack(spacing: 8) {
                Image(systemName: "arrow.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(tint)
                    .frame(width: 16)
                Divider()
            }

            pathRow(
                label: "Destination in worktree",
                systemImage: "folder",
                path: destination)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.06), in: .rect(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(tint.opacity(0.15), lineWidth: 1))
    }

    private func pathRow(label: String, systemImage: String, path: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: systemImage)
                .font(.callout)
                .foregroundStyle(tint)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 3) {
                Text(label)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(path)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// The full content of an approval, wrapped and selectable. The box sizes to its
/// content — a short command sits in a snug box — and only begins scrolling once the
/// content exceeds `maxHeight`, so a large paste stays bounded instead of pushing the
/// Allow/Deny buttons off-screen. The text wraps; it never scrolls horizontally.
private struct ApprovalDetailBox: View {
    @Environment(\.appPalette) private var palette
    let text: String
    private let maxHeight: CGFloat = 220
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        ScrollView(.vertical) {
            Text(text)
                .font(.callout.monospaced())
                .textSelection(.enabled)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(GeometryReader { geo in
                    Color.clear.preference(key: ApprovalDetailHeightKey.self, value: geo.size.height)
                })
        }
        // Until the first measurement lands, show the content at full height so it
        // never flashes as a zero-height sliver.
        .frame(height: contentHeight == 0 ? nil : min(contentHeight, maxHeight))
        // ui-s2 item 2: compare before assigning, as the composer geometry writes do.
        .onPreferenceChange(ApprovalDetailHeightKey.self) { height in
            if UIUpdateCounters.changed(contentHeight, height) { contentHeight = height }
        }
        .background(palette.attention.opacity(0.06), in: .rect(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.attention.opacity(0.15), lineWidth: 1))
    }
}

private struct ApprovalDetailHeightKey: PreferenceKey {
    static var defaultValue: CGFloat { 0 }
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Keeps the composer's reveal area snug for ordinary cards, then makes the whole popup stack
/// scroll once it would crowd the pinned message composer out of the available pane height.
struct BoundedComposerReveal: ViewModifier {
    let maxHeight: CGFloat
    /// The spring this viewport opens and closes on. Nil while the transcript is still settling —
    /// a card inherited from a reopened chat has to simply be there — and in tests, which measure
    /// the resting height rather than the motion.
    var animation: Animation?
    @State private var contentHeight: CGFloat = 0

    func body(content: Content) -> some View {
        ScrollView(.vertical) {
            content
                .frame(maxWidth: .infinity, alignment: .bottom)
                .background(GeometryReader { geometry in
                    Color.clear.preference(
                        key: ComposerRevealContentHeightKey.self,
                        value: geometry.size.height)
                })
        }
        // Zero is a real measurement for the normally empty reveal slot. Leaving the height
        // unspecified in that state lets ScrollView accept all the space proposed by the outer
        // cluster (up to 720pt), which permanently stretches an idle composer. Start collapsed;
        // ScrollView still lays out its content and the preference expands this frame as soon as
        // a popup appears.
        .frame(height: ComposerRevealLayout.height(
            contentHeight: contentHeight, maxHeight: maxHeight))
        // The card's slide is carried by the cluster's `.animation(_:value:)`, but this height is
        // written back from a preference on a later pass, outside that transaction. Left to snap,
        // the viewport would jump to its open size and the card would then slide up through empty
        // glass. Re-animating it with the same spring keeps the opening edge travelling with the
        // top of the card rising through it, which is what makes the card read as coming out from
        // behind the composer instead of being uncovered by it.
        .animation(animation, value: contentHeight)
        // Blockers and their actions are the bottom-most cards in this slot; when several popups
        // overflow together, open at that actionable end while still allowing upward scrolling.
        .defaultScrollAnchor(.bottom)
        .scrollBounceBehavior(.basedOnSize)
        // ui-s2 item 2: an unchanged measurement must not rewrite the height that drives the
        // `.animation(animation, value: contentHeight)` above.
        .onPreferenceChange(ComposerRevealContentHeightKey.self) { height in
            if UIUpdateCounters.changed(contentHeight, height) { contentHeight = height }
        }
        // ScrollView supplies the overflow clipping itself. Keeping the popup out of an alpha
        // mask is important: masking rasterizes the whole subtree and softens glyphs even when
        // the fade has zero depth and the card is sitting still.
    }
}

/// Pure sizing rule for the reveal viewport, kept separate so the important empty-slot behavior
/// is regression tested without depending on a live SwiftUI window.
enum ComposerRevealLayout {
    static func height(contentHeight: CGFloat, maxHeight: CGFloat) -> CGFloat {
        min(max(0, contentHeight), max(0, maxHeight))
    }
}

private struct ComposerRevealContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat { 0 }
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct ComposerActionColumnHeightKey: PreferenceKey {
    static var defaultValue: CGFloat { 0 }
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Optical vertical alignment for the in-session composer's lower control row. The Intelligence
/// rail and model/effort caption expose their aggregate center explicitly; the surrounding
/// single-line buttons sit a few points higher than geometric centering so their visible ink
/// meets that aggregate midpoint instead of reading low beside the rail.
private extension VerticalAlignment {
    private struct ComposerControlRowAlignment: AlignmentID {
        static func defaultValue(in context: ViewDimensions) -> CGFloat {
            context[VerticalAlignment.center] + 4
        }
    }
    static let composerControlRow = VerticalAlignment(ComposerControlRowAlignment.self)
}

extension AppStore {
    /// The worker that raised `request`, when the chat presenting it is that worker's supervisor —
    /// the "From worker: …" attribution above a fanned-out permission gate or question.
    ///
    /// Read from the open chat's snapshot, where the fold already resolved per presented request
    /// which worker in the lineage raised it (`NucleicPresentedApproval.worker`). A peer's fan-out
    /// therefore attributes its cards exactly as this Mac's does; the previous read scanned local
    /// summaries and could only ever name a worker running here.
    fileprivate func presentedWorkerTitle(for request: ApprovalRequest) -> String? {
        openSessionPresentation.workerTitleByApprovalID[request.id]
    }
}

/// Answer UI for the built-in `AskUserQuestion` tool. Unlike a permission gate,
/// this collects the user's choice per question and folds the selections into the
/// approval reply's `updatedInput` (see `AskUserQuestion`); replying with a plain
/// allow makes the CLI report "the user did not answer the questions".
///
/// The questions are presented one at a time as a wizard — Back/Next to move
/// between them and Submit on the final step — so a multi-question ask reads as a
/// focused sequence rather than one long stacked form.
struct AskUserQuestionBar: View {
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let request: ApprovalRequest
    let questions: [AskUserQuestion.Question]
    /// See `ApprovalBar.sessionID` — routes answers to the ephemeral popup's session. nil = open.
    var sessionID: SessionID? = nil

    /// Selected option labels per question text.
    @State private var selected: [String: Set<String>] = [:]
    /// Whether the free-text "Other" answer is active per question text.
    @State private var otherActive: [String: Bool] = [:]
    /// The free-text "Other" answer per question text.
    @State private var otherText: [String: String] = [:]
    /// Index of the question currently shown (the wizard step).
    @State private var step = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let worker = store.presentedWorkerTitle(for: request) {
                Label("From subagent: \(worker)", systemImage: "person.2.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AppTheme.orchestra)
            }
            if let question = currentQuestion {
                VStack(alignment: .leading, spacing: 6) {
                    if questions.count > 1 {
                        Text("Question \(step + 1) of \(questions.count)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let header = question.header, !header.isEmpty {
                        Text(header.uppercased())
                            .font(.caption).bold().foregroundStyle(.secondary)
                    }
                    Text(question.question).font(.title3).bold()
                    ForEach(question.options) { option in
                        optionRow(question, label: option.label, description: option.description)
                    }
                    otherRow(question)
                }
                .id(step)
                .transition(.opacity)
            }
            HStack {
                Button("Deny") { respond(.deny(reason: "Denied from Nucleic")) }
                Spacer()
                if step > 0 {
                    Button("Back") { step -= 1 }
                }
                if isLastStep {
                    Button("Submit") { submit() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                        .disabled(!allAnswered)
                } else {
                    Button("Next") { step += 1 }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                        .disabled(!currentAnswered)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Both opacities run higher than they would over the flat transcript background: sitting
        // in the composer's frosted, black-tinted glass (`ComposerGlass`) dilutes a wash tuned for
        // a plain background into a near-gray smudge, so this card needs more ink to read as amber.
        .background(palette.attention.opacity(0.16), in: .rect(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.attention.opacity(0.45), lineWidth: 1))
        .animation(ComposerMotion.layout(reduceMotion), value: step)
    }

    /// The question for the active step, or `nil` if the index is somehow out of range.
    private var currentQuestion: AskUserQuestion.Question? {
        questions.indices.contains(step) ? questions[step] : nil
    }

    private var isLastStep: Bool { step >= questions.count - 1 }

    /// Whether the question on the current step has at least one answer — gates `Next`.
    private var currentAnswered: Bool {
        guard let currentQuestion else { return false }
        return !answers(for: currentQuestion).isEmpty
    }

    @ViewBuilder
    private func optionRow(_ question: AskUserQuestion.Question, label: String, description: String?)
        -> some View
    {
        let isOn = selected[question.question]?.contains(label) ?? false
        Button { toggle(question, label) } label: {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: symbol(multiSelect: question.multiSelect, on: isOn))
                    .foregroundStyle(isOn ? palette.attention : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(label).font(.body)
                        .fixedSize(horizontal: false, vertical: true)
                    if let description, !description.isEmpty {
                        // Let the subtext wrap to as many lines as it needs — inside a Button
                        // label with a trailing Spacer, an unconstrained Text truncates to one
                        // line, hiding the rest of the answer. Matches AskUserQuestionResultCard.
                        Text(description).font(.subheadline).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func otherRow(_ question: AskUserQuestion.Question) -> some View {
        let isOn = otherActive[question.question] ?? false
        HStack(alignment: .center, spacing: 8) {
            Button { toggleOther(question) } label: {
                Image(systemName: symbol(multiSelect: question.multiSelect, on: isOn))
                    .foregroundStyle(isOn ? palette.attention : .secondary)
            }
            .buttonStyle(.plain)
            TextField(
                "Other…",
                text: Binding(
                    get: { otherText[question.question] ?? "" },
                    set: { newValue in
                        otherText[question.question] = newValue
                        if !newValue.isEmpty { activateOther(question) }
                    })
            )
            .textFieldStyle(.roundedBorder)
        }
    }

    private func symbol(multiSelect: Bool, on: Bool) -> String {
        if multiSelect { return on ? "checkmark.square.fill" : "square" }
        return on ? "largecircle.fill.circle" : "circle"
    }

    private func toggle(_ question: AskUserQuestion.Question, _ label: String) {
        var set = selected[question.question] ?? []
        if question.multiSelect {
            if set.contains(label) { set.remove(label) } else { set.insert(label) }
        } else {
            set = set.contains(label) ? [] : [label]
            otherActive[question.question] = false
        }
        selected[question.question] = set
    }

    private func toggleOther(_ question: AskUserQuestion.Question) {
        let next = !(otherActive[question.question] ?? false)
        otherActive[question.question] = next
        if next, !question.multiSelect { selected[question.question] = [] }
    }

    private func activateOther(_ question: AskUserQuestion.Question) {
        otherActive[question.question] = true
        if !question.multiSelect { selected[question.question] = [] }
    }

    /// Chosen labels for a question: picked options plus any non-empty "Other".
    private func answers(for question: AskUserQuestion.Question) -> [String] {
        var labels = Array(selected[question.question] ?? [])
        if otherActive[question.question] ?? false {
            let custom = (otherText[question.question] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !custom.isEmpty { labels.append(custom) }
        }
        return labels
    }

    private var allAnswered: Bool {
        questions.allSatisfy { !answers(for: $0).isEmpty }
    }

    private func submit() {
        var selections: [String: [String]] = [:]
        for question in questions { selections[question.question] = answers(for: question) }
        let updatedInput = AskUserQuestion.updatedInput(
            original: request.input, selections: selections)
        respond(.allow(updatedInput: updatedInput))
    }

    private func respond(_ decision: Decision) {
        let id = request.id
        if let sessionID {
            Task { await store.respondToApproval(id, decision, inSession: sessionID) }
        } else {
            Task { await store.respondToOpenApproval(id, decision) }
        }
    }
}

private extension View {
    /// Constrains a view to the transcript's centered reading column: capped at
    /// `maxWidth`, padded by `inset`, then centered — so the composer, approval
    /// bars, and their dividers line up with the chat text and never run wider.
    ///
    /// `resizeWidth` is the live column width; keying an animation to it (with the same curve
    /// and timing the transcript uses) eases these elements' width changes in lockstep with the
    /// transcript's prose reflow during a horizontal window resize, so the composer never slides
    /// ahead of the text above it. `settling` suppresses that easing while the chat is opening,
    /// matching the transcript so a freshly opened chat snaps into place in one pass.
    func chatColumn(maxWidth: CGFloat, inset: CGFloat, resizeWidth: CGFloat, settling: Bool) -> some View {
        self
            .frame(maxWidth: maxWidth, alignment: .leading)
            .padding(.horizontal, inset)
            .frame(maxWidth: .infinity)
            .animation(settling ? nil : .easeOut(duration: 0.2), value: resizeWidth)
    }
}
