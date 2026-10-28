import AppKit
import SwiftUI

/// One row of the AppKit-backed transcript table.
///
/// `id` is the row's stable identity for diffing and the height store (for a render segment,
/// its `TranscriptRenderSegmentIdentity`). `reservedHeight` is the row's height until its
/// SwiftUI content first reports a measurement — a persisted measurement when one exists, a
/// content estimate otherwise — and `onMeasured` receives settled measurements so the caller
/// can persist them for future opens. `content` is built lazily, only when the row is
/// actually realized on screen.
struct TranscriptTableRow {
    let id: String
    /// Changes only when this row's rendered content/environment changes. The table itself still
    /// receives a global revision so it can apply structural diffs, but settled hosting cells use
    /// this token to avoid needless root-view replacement.
    let contentRevision: AnyHashable
    let reservedHeight: CGFloat
    /// Declares `reservedHeight` as this row's exact height rather than an estimate awaiting
    /// measurement. The coordinator applies changes to it synchronously in `apply` — the tail
    /// spacer rides the composer's measured height, and waiting a hosted-view measurement round
    /// trip to grow it let the composer cover the last messages before the bottom re-pin ran.
    let isFixedHeight: Bool
    let onMeasured: (CGFloat) -> Void
    let content: () -> AnyView

    init(
        id: String,
        contentRevision: AnyHashable = AnyHashable(0),
        reservedHeight: CGFloat,
        isFixedHeight: Bool = false,
        onMeasured: @escaping (CGFloat) -> Void = { _ in },
        content: @escaping () -> AnyView
    ) {
        self.id = id
        self.contentRevision = contentRevision
        self.reservedHeight = reservedHeight
        self.isFixedHeight = isFixedHeight
        self.onMeasured = onMeasured
        self.content = content
    }
}

/// The virtualized transcript's scroll container: a plain `NSScrollView`/`NSTableView` this
/// app fully owns, replacing SwiftUI `List` for long histories.
///
/// `List` left every load-bearing behavior to inference: its `NSTableView` estimated
/// unrealized row heights opaquely (the scrollbar detached from reality while hydration
/// churned), `ScrollViewReader.scrollTo` landed against those estimates (programmatic jumps
/// overshot, then corrected), `defaultScrollAnchor(.bottom)` failed to hold through
/// row-height invalidation, and SwiftUI's scroll phases missed wheel and scrollbar input, so
/// "is the user scrolling?" had to be guessed from geometry. Owning the table removes every
/// guess:
///
///  - Row heights are served synchronously from this view's height store (persisted
///    measurements → estimates), so the document height — and the scrollbar — always reflect
///    the same numbers the rows will actually occupy.
///  - When a realized row's content measures differently than reserved, the correction is
///    applied with *scroll anchoring*: if the row sits above the viewport, the scroll origin
///    shifts by exactly the delta, so the visible content never moves.
///  - Bottom-follow is decided by the tested `TranscriptScrollFollowPolicy`, fed by native
///    input truth: `scrollWheel` events (wheel/trackpad, including momentum) and this scroll
///    view's own live-scroll notifications (scroller-knob drags). Programmatic scrolls
///    produce neither.
///  - Jumps to the bottom compute their target from real geometry, so they land exactly.
struct TranscriptTableView: NSViewRepresentable {
    let rows: [TranscriptTableRow]
    /// Changes whenever visible row content may have changed (streaming text, presentation
    /// revisions, font size, width, theme). Equal revisions skip all cell refresh work.
    let contentRevision: AnyHashable
    /// Bumped by callers to request an animated jump to the bottom (chevron, send).
    let scrollToBottomRequest: Int
    /// Follow state, shared with SwiftUI chrome (the jump-to-bottom chevron).
    @Binding var isScrolledToBottom: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(isScrolledToBottom: $isScrolledToBottom)
    }

    func makeNSView(context: Context) -> NSScrollView {
        context.coordinator.makeScrollView()
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        UIUpdateCounters.hit(.tableUpdate)
        let coordinator = context.coordinator
        coordinator.isScrolledToBottom = $isScrolledToBottom
        // Hosted cells do not inherit SwiftUI environment from this view's hierarchy; the
        // representable context carries the full resolved `EnvironmentValues`, which the
        // coordinator installs wholesale into every row it hosts. Without this, any row
        // reading an `@Observable` environment object (`@Environment(AppStore.self)` in
        // `TranscriptRow`) traps at first realization.
        coordinator.environment = context.environment
        coordinator.reduceMotion = context.environment.accessibilityReduceMotion
        coordinator.apply(rows: rows, contentRevision: contentRevision)
        coordinator.handleJumpRequest(scrollToBottomRequest)
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        coordinator.uninstall()
    }

    // MARK: - Pure geometry/diff helpers (unit-tested)

    /// Index ranges to remove from the old row list and insert into the new one, computed as
    /// the longest common prefix and suffix. Any interior change collapses into one
    /// contiguous remove+insert block — coarse but always correct, and exact for the
    /// dominant transcript shapes (append at the tail, re-split near the tail).
    struct RowDiff: Equatable {
        let removals: Range<Int>
        let insertions: Range<Int>
        var isEmpty: Bool { removals.isEmpty && insertions.isEmpty }
    }

    static func rowDiff(from old: [String], to new: [String]) -> RowDiff {
        var prefix = 0
        while prefix < old.count, prefix < new.count, old[prefix] == new[prefix] {
            prefix += 1
        }
        var suffix = 0
        while suffix < old.count - prefix, suffix < new.count - prefix,
              old[old.count - 1 - suffix] == new[new.count - 1 - suffix]
        {
            suffix += 1
        }
        return RowDiff(
            removals: prefix..<(old.count - suffix),
            insertions: prefix..<(new.count - suffix))
    }

    /// Scroll-anchoring compensation for a row-height correction. A height change in a row
    /// wholly above the viewport top shifts the entire visible document by its delta; moving
    /// the origin by the same delta keeps what the user is reading exactly still. Changes in
    /// or below the viewport need no compensation — content below the reading position may
    /// reflow freely.
    static func originCompensation(
        rowTop: CGFloat, oldHeight: CGFloat, newHeight: CGFloat, visibleTop: CGFloat
    ) -> CGFloat {
        guard rowTop + oldHeight <= visibleTop + 0.5 else { return 0 }
        return newHeight - oldHeight
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var isScrolledToBottom: Binding<Bool>
        /// The surrounding hierarchy's resolved environment, installed into every hosted
        /// row (see `updateNSView`).
        var environment = EnvironmentValues()
        /// Mirrors the accessibility setting so the tail glide (see `glideToBottom`) can
        /// shorten to match `ComposerMotion.layout`'s reduced-motion timing.
        var reduceMotion = false

        private var rowIDs: [String] = []
        private var rowsByID: [String: TranscriptTableRow] = [:]
        private var heights: [String: CGFloat] = [:]
        private var appliedRevision: AnyHashable?
        private var appliedJumpRequest: Int?
        private var hasPerformedInitialPin = false

        private var scrollView: NSScrollView!
        private var tableView: NSTableView!
        private var observers: [NSObjectProtocol] = []

        /// Native user-input truth. `scrollerDragActive` spans a scroller-knob grab;
        /// `wheelActiveUntil` extends past the last wheel/trackpad event far enough to
        /// bridge discrete wheel ticks and momentum event gaps.
        private var scrollerDragActive = false
        private var wheelActiveUntil: Date = .distantPast
        private var isUserScrolling: Bool {
            scrollerDragActive || Date() < wheelActiveUntil
        }
        /// True while following the live tail. Mirrors out through `isScrolledToBottom`.
        private var following = true
        /// An animated jump is in flight; geometry confirms arrival at the bottom.
        private var jumping = false

        init(isScrolledToBottom: Binding<Bool>) {
            self.isScrolledToBottom = isScrolledToBottom
        }

        /// Called from `dismantleNSView`; a nonisolated deinit cannot touch the observer
        /// tokens under strict concurrency.
        func uninstall() {
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers = []
        }

        // MARK: View construction

        func makeScrollView() -> NSScrollView {
            let table = NSTableView()
            table.headerView = nil
            table.usesAutomaticRowHeights = false
            table.intercellSpacing = .zero
            table.backgroundColor = .clear
            table.selectionHighlightStyle = .none
            table.allowsEmptySelection = true
            table.style = .plain
            let column = NSTableColumn(identifier: Self.columnID)
            column.resizingMask = .autoresizingMask
            table.addTableColumn(column)
            table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
            table.dataSource = self
            table.delegate = self

            let scroll = WheelSensingScrollView()
            scroll.onUserWheel = { [weak self] in self?.noteUserWheel() }
            scroll.documentView = table
            scroll.hasVerticalScroller = true
            scroll.hasHorizontalScroller = false
            scroll.drawsBackground = false
            scroll.automaticallyAdjustsContentInsets = false
            scroll.contentInsets = NSEdgeInsets()
            scroll.contentView.postsBoundsChangedNotifications = true

            self.scrollView = scroll
            self.tableView = table

            let center = NotificationCenter.default
            observers.append(center.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scroll.contentView, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.boundsChanged() }
            })
            observers.append(center.addObserver(
                forName: NSScrollView.willStartLiveScrollNotification,
                object: scroll, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // Live-scroll tracking also begins for gesture scrolls; either way it
                    // is user input, which takes control from any in-flight jump.
                    self.scrollerDragActive = true
                    self.jumping = false
                }
            })
            observers.append(center.addObserver(
                forName: NSScrollView.didEndLiveScrollNotification,
                object: scroll, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.scrollerDragActive = false
                    // Settle follow on where the scroll actually ended.
                    self.updateFollowing(userScrolling: true)
                }
            })
            return scroll
        }

        private static let columnID = NSUserInterfaceItemIdentifier("transcript")
        private static let cellID = NSUserInterfaceItemIdentifier("transcript-row")

        // MARK: Data application

        func apply(rows: [TranscriptTableRow], contentRevision: AnyHashable) {
            let newIDs = rows.map(\.id)
            let idsChanged = newIDs != rowIDs
            let revisionChanged = appliedRevision != contentRevision
            guard idsChanged || revisionChanged else { return }
            UIUpdateCounters.hit(.tableApply)
            appliedRevision = contentRevision

            var newRowsByID: [String: TranscriptTableRow] = [:]
            newRowsByID.reserveCapacity(rows.count)
            for row in rows { newRowsByID[row.id] = row }
            rowsByID = newRowsByID
            // Prune heights for rows that no longer exist; live rows keep their settled
            // measurements across every revision.
            if idsChanged {
                heights = heights.filter { newRowsByID[$0.key] != nil }
            }

            if idsChanged {
                let diff = TranscriptTableView.rowDiff(from: rowIDs, to: newIDs)
                let anchor = following ? nil : captureAnchor()
                rowIDs = newIDs
                if tableView.numberOfRows == 0 || diff.removals.count > 512
                    || diff.insertions.count > 512
                {
                    tableView.reloadData()
                } else {
                    tableView.beginUpdates()
                    tableView.removeRows(at: IndexSet(integersIn: diff.removals))
                    tableView.insertRows(at: IndexSet(integersIn: diff.insertions))
                    tableView.endUpdates()
                }
                if let anchor { restoreAnchor(anchor) }
            }

            // Fixed-height rows serve their declared height directly: apply changes now, so the
            // document height — and the bottom pin below — reflect them in this same pass. The
            // tail spacer is the live case: it tracks the floating composer, whose growth must
            // push the conversation up in the same frame instead of covering it while a hosted
            // Color.clear gets around to re-measuring. Below-viewport rows need no origin
            // compensation (the tail spacer always is); a fixed row above the viewport keeps the
            // reading position still exactly like a measured correction would.
            var fixedChanges = IndexSet()
            var fixedCompensation: CGFloat = 0
            let visibleTop = scrollView.documentVisibleRect.minY
            for (index, id) in rowIDs.enumerated() {
                guard let row = rowsByID[id], row.isFixedHeight else { continue }
                // What the table was last told: the seeded store, or — on the row's first
                // appearance, when the insert itself queries the delegate — the fresh height.
                let current = height(forID: id)
                heights[id] = row.reservedHeight
                guard abs(current - row.reservedHeight) >= 0.5 else { continue }
                fixedCompensation += TranscriptTableView.originCompensation(
                    rowTop: tableView.rect(ofRow: index).minY,
                    oldHeight: current, newHeight: row.reservedHeight,
                    visibleTop: visibleTop)
                fixedChanges.insert(index)
            }
            if !fixedChanges.isEmpty {
                NSAnimationContext.runAndWait { context in
                    context.duration = 0
                    context.allowsImplicitAnimation = false
                    tableView.noteHeightOfRows(withIndexesChanged: fixedChanges)
                }
                if !following, fixedCompensation != 0 {
                    shiftOrigin(by: fixedCompensation)
                }
            }

            refreshVisibleCells()

            if !hasPerformedInitialPin, !rowIDs.isEmpty {
                // First content: land parked at the true bottom, like opening any chat.
                hasPerformedInitialPin = true
                setFollowing(true)
                scrollToBottom(animated: false)
            } else if following, !isUserScrolling {
                // A tail-spacer change means the composer grew or shrank — an animated spring in
                // the SwiftUI layer whose measured height lands here as one final value. Glide to
                // the new bottom so the conversation is pushed up in step with the glass rather
                // than jumping ahead of it. Everything else (streamed content) keeps the instant
                // pin: those arrive many times a second and overlapping glides would fight.
                // Headless (no window: unit tests, teardown races), animations cannot run a
                // display cycle — pin instantly there too.
                if !fixedChanges.isEmpty, scrollView.window != nil {
                    glideToBottom()
                } else {
                    scrollToBottom(animated: false)
                }
            }
        }

        func handleJumpRequest(_ request: Int) {
            if appliedJumpRequest == nil {
                appliedJumpRequest = request
                return
            }
            guard appliedJumpRequest != request else { return }
            appliedJumpRequest = request
            jumping = true
            setFollowing(true)
            scrollToBottom(animated: true)
        }

        // MARK: Heights + anchoring

        private func height(forID id: String) -> CGFloat {
            heights[id] ?? rowsByID[id]?.reservedHeight ?? 24
        }

        private func noteMeasured(id: String, rawHeight: CGFloat) {
            guard rawHeight.isFinite, rawHeight > 0 else { return }
            // Declared heights are authoritative and reconciled in `apply`; a hosted
            // measurement must not fight them (its padding rounds a hair differently).
            guard rowsByID[id]?.isFixedHeight != true else { return }
            let measured = (rawHeight * 2).rounded() / 2
            let current = height(forID: id)
            guard abs(current - measured) >= 0.5 else { return }
            guard let index = rowIndex(ofID: id) else {
                heights[id] = measured
                return
            }

            let rowTop = tableView.rect(ofRow: index).minY
            let visibleTop = scrollView.documentVisibleRect.minY
            heights[id] = measured
            rowsByID[id]?.onMeasured(measured)

            NSAnimationContext.runAndWait { context in
                context.duration = 0
                context.allowsImplicitAnimation = false
                tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integer: index))
            }

            if following, !isUserScrolling {
                // Parked at the tail: any correction anywhere keeps the bottom pinned.
                scrollToBottom(animated: false)
            } else {
                let delta = TranscriptTableView.originCompensation(
                    rowTop: rowTop, oldHeight: current, newHeight: measured,
                    visibleTop: visibleTop)
                if delta != 0 {
                    shiftOrigin(by: delta)
                }
            }
        }

        /// The reading position, expressed structurally: the first row intersecting the
        /// viewport top and how far into it the viewport starts. Survives arbitrary
        /// insertions/removals above it.
        private struct Anchor {
            let rowID: String
            let offsetIntoRow: CGFloat
        }

        private func captureAnchor() -> Anchor? {
            let visibleTop = scrollView.documentVisibleRect.minY
            let index = tableView.row(at: NSPoint(x: 0, y: visibleTop + 1))
            guard index >= 0, index < rowIDs.count else { return nil }
            let rowTop = tableView.rect(ofRow: index).minY
            return Anchor(rowID: rowIDs[index], offsetIntoRow: visibleTop - rowTop)
        }

        private func restoreAnchor(_ anchor: Anchor) {
            guard let index = rowIndex(ofID: anchor.rowID) else { return }
            let rowTop = tableView.rect(ofRow: index).minY
            setOrigin(rowTop + anchor.offsetIntoRow)
        }

        private func rowIndex(ofID id: String) -> Int? {
            // Row lookups run on measurement callbacks and anchor restores — a linear scan
            // over a few thousand strings is fine there, but keep the common case (tail
            // rows) fast by searching from the end.
            rowIDs.lastIndex(of: id)
        }

        // MARK: Scrolling

        private var distanceToBottom: CGFloat {
            let visible = scrollView.documentVisibleRect
            let documentHeight = tableView.bounds.height
            return documentHeight - visible.maxY
        }

        private func scrollToBottom(animated: Bool) {
            let clipHeight = scrollView.contentView.bounds.height
            let target = max(0, tableView.bounds.height - clipHeight)
            if animated {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.2
                    context.allowsImplicitAnimation = true
                    scrollView.contentView.animator()
                        .setBoundsOrigin(NSPoint(x: 0, y: target))
                    scrollView.reflectScrolledClipView(scrollView.contentView)
                }
            } else {
                setOrigin(target)
            }
        }

        /// Animated counterpart to `scrollToBottom` for tail-spacer changes. The composer's
        /// growth runs `ComposerMotion.layout` — a spring of ~0.36s response — but AppKit
        /// animators cannot run SwiftUI springs, so approximate with an ease-out of similar
        /// period; behind the composer's dissolve gradient the two read as one motion. The
        /// reduced-motion timing mirrors `ComposerMotion.layout`'s shortened ease.
        private func glideToBottom() {
            let clipHeight = scrollView.contentView.bounds.height
            let target = max(0, tableView.bounds.height - clipHeight)
            NSAnimationContext.runAnimationGroup { [self] context in
                context.duration = reduceMotion ? 0.14 : 0.3
                context.timingFunction = CAMediaTimingFunction(
                    name: reduceMotion ? .easeInEaseOut : .easeOut)
                context.allowsImplicitAnimation = true
                scrollView.contentView.animator().setBoundsOrigin(NSPoint(x: 0, y: target))
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
        }

        private func setOrigin(_ y: CGFloat) {
            let clipHeight = scrollView.contentView.bounds.height
            let clamped = min(max(0, y), max(0, tableView.bounds.height - clipHeight))
            scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: clamped))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }

        private func shiftOrigin(by delta: CGFloat) {
            setOrigin(scrollView.contentView.bounds.origin.y + delta)
        }

        // MARK: Follow state

        private func noteUserWheel() {
            wheelActiveUntil = Date().addingTimeInterval(0.2)
            jumping = false
            updateFollowing(userScrolling: true)
        }

        private func boundsChanged() {
            updateFollowing(userScrolling: isUserScrolling)
        }

        private func updateFollowing(userScrolling: Bool) {
            let region = TranscriptScrollFollowPolicy.region(
                distanceToBottom: distanceToBottom)
            if jumping, region == .atBottom { jumping = false }
            let next = TranscriptScrollFollowPolicy.following(
                current: following,
                region: region,
                isSettling: false,
                isUserScrolling: userScrolling,
                isJumpingToBottom: jumping)
            setFollowing(next)
        }

        private func setFollowing(_ value: Bool) {
            if following != value { following = value }
            if isScrolledToBottom.wrappedValue != value {
                isScrolledToBottom.wrappedValue = value
            }
        }

        // MARK: NSTableViewDataSource / Delegate

        func numberOfRows(in tableView: NSTableView) -> Int { rowIDs.count }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            guard row >= 0, row < rowIDs.count else { return 24 }
            return max(1, height(forID: rowIDs[row]))
        }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

        func tableView(
            _ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int
        ) -> NSView? {
            guard row >= 0, row < rowIDs.count else { return nil }
            let id = rowIDs[row]
            let cell = tableView.makeView(withIdentifier: Self.cellID, owner: nil)
                as? HostingCell ?? HostingCell(identifier: Self.cellID)
            guard let model = rowsByID[id] else { return cell }
            cell.present(rowID: id, contentRevision: model.contentRevision) {
                rootView(forID: id)
            }
            return cell
        }

        private func rootView(forID id: String) -> AnyView {
            guard let row = rowsByID[id] else { return AnyView(EmptyView()) }
            let content = row.content()
            let environment = environment
            return AnyView(
                content
                    // Replace the hosting view's default environment with the transcript
                    // hierarchy's resolved one, so rows see every environment object and
                    // key the surrounding SwiftUI tree provides. Row-local `.environment`
                    // modifiers inside `content` still win — they apply further in.
                    .transformEnvironment(\.self) { $0 = environment }
                    // Load-bearing: the hosting view is pinned to the cell, so SwiftUI proposes
                    // the row exactly the height this coordinator last stored. `Text` honours a
                    // too-short height proposal by truncating rather than overflowing (the same
                    // property `UserMessageBubble.probeText` relies on), so without an ideal-size
                    // measurement the content can never report itself *taller* than its own
                    // reservation: it is squeezed back into the old height and measures unchanged.
                    // Every in-place growth then dies silently — a "Show more" disclosure that
                    // reveals nothing, an under-reserved cold estimate stuck at its estimate.
                    // Taking the ideal vertical size makes the measurement a pure function of
                    // (width, content), breaking that feedback loop; width stays flexible so rows
                    // still wrap at the cell's width. The correction lands inside the very layout
                    // pass that produced it (`noteHeightOfRows`, zero-duration), so the taller
                    // content is never presented in the shorter cell — growth costs no
                    // intermediate frame, and the cell therefore must not clip.
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                        [weak self] height in
                        self?.noteMeasured(id: id, rawHeight: height)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top))
        }

        private func refreshVisibleCells() {
            let visible = tableView.rows(in: scrollView.documentVisibleRect)
            guard visible.length > 0 else { return }
            for row in visible.lowerBound..<visible.upperBound {
                guard row >= 0, row < rowIDs.count,
                      let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false)
                        as? HostingCell
                else { continue }
                let id = rowIDs[row]
                guard let model = rowsByID[id] else { continue }
                cell.present(rowID: id, contentRevision: model.contentRevision) {
                    rootView(forID: id)
                }
            }
        }
    }

    // MARK: - AppKit leaf views

    /// Reports wheel/trackpad scroll input (the events SwiftUI's phases miss for wheels,
    /// and the ground truth for everything else) before normal scrolling proceeds.
    private final class WheelSensingScrollView: NSScrollView {
        var onUserWheel: (() -> Void)?
        override func scrollWheel(with event: NSEvent) {
            onUserWheel?()
            super.scrollWheel(with: event)
        }
    }

    /// A reusable table cell hosting one SwiftUI transcript row.
    private final class HostingCell: NSTableCellView {
        private var hosting: NSHostingView<AnyView>?
        private var presentedRowID: String?
        private var presentedContentRevision: AnyHashable?

        convenience init(identifier: NSUserInterfaceItemIdentifier) {
            self.init(frame: .zero)
            self.identifier = identifier
        }

        func present(
            rowID: String,
            contentRevision: AnyHashable,
            makeRootView: () -> AnyView
        ) {
            guard presentedRowID != rowID || presentedContentRevision != contentRevision else {
                UIUpdateCounters.hit(.tableCellSkip)
                return
            }
            UIUpdateCounters.hit(.tableCellReplace)
            let rootView = makeRootView()
            presentedRowID = rowID
            presentedContentRevision = contentRevision
            if let hosting {
                hosting.rootView = rootView
                return
            }
            let view = NSHostingView(rootView: rootView)
            view.translatesAutoresizingMaskIntoConstraints = false
            // The cell's frame is authoritative (heights come from the coordinator's
            // store); the hosting view just fills it and reports its content's real size
            // through the SwiftUI geometry reader wrapped around every row.
            view.sizingOptions = []
            addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: leadingAnchor),
                view.trailingAnchor.constraint(equalTo: trailingAnchor),
                view.topAnchor.constraint(equalTo: topAnchor),
                view.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
            hosting = view
        }
    }
}

extension NSAnimationContext {
    /// `runAnimationGroup` with zero duration, named for what call sites mean by it.
    @MainActor
    static func runAndWait(_ body: (NSAnimationContext) -> Void) {
        NSAnimationContext.runAnimationGroup { context in
            body(context)
        }
    }
}
