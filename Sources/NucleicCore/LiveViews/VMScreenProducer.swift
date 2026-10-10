import HydrangeaNode
#if canImport(VideoToolbox) && canImport(Virtualization)
import CoreGraphics
import Foundation
import NucleicLiveViews
import HydrangeaProtocol

extension AppStore {
    /// A running per-session VM's framebuffer undecoded, for the remote VM screen
    /// (docs/REMOTE_LIVE_VIEWS.md §6.2). `nil` when unavailable.
    public func captureMacVMScreenImage(name: String) async -> UncheckedSendableBox<CGImage>? {
        guard let macVMManager else { return nil }
        return await macVMManager.captureScreenImage(name: name)
    }
}

/// One session's VM screen, captured once per tick for every view of it
/// (docs/REMOTE_LIVE_VIEWS.md §6.2). The main-actor framebuffer grab is the one expensive step
/// that can't move off-main, so however many viewers watch a guest it happens once; each view
/// then scales and encodes for its own tier and path.
///
/// The hub captures only when some view is ready for a frame — unpaused, not mid-encode, not
/// congested, and due by its own pacing — so a viewer behind a slow link costs no captures, and a
/// guest nobody watches costs nothing.
@MainActor
final class VMScreenCaptureHub {
    struct Capture: Sendable {
        let image: UncheckedSendableBox<CGImage>
        /// Nil when no view asked for change detection.
        let thumbnail: [UInt8]?
        let overlay: VMScreenOverlay
        let guest: String
        let capturedAtMs: Int64
        var width: Int { image.value.width }
        var height: Int { image.value.height }
    }

    /// How often the hub looks for a ready view when none was: the fastest any view can pace.
    static let pollInterval: Duration = .nanoseconds(1_000_000_000 / 15)
    /// With no guest up, how often to look for one.
    static let absentInterval: Duration = .seconds(1)

    let sessionID: SessionID
    private weak var store: AppStore?
    private var producers: [ObjectIdentifier: VMScreenProducer] = [:]
    private var loop: Task<Void, Never>?
    private var hadPicture = false
    private let onEmpty: @MainActor (VMScreenCaptureHub) -> Void

    init(
        sessionID: SessionID, store: AppStore,
        onEmpty: @escaping @MainActor (VMScreenCaptureHub) -> Void
    ) {
        self.sessionID = sessionID
        self.store = store
        self.onEmpty = onEmpty
    }

    func subscribe(_ producer: VMScreenProducer) {
        producers[ObjectIdentifier(producer)] = producer
        demandChanged()
    }

    func unsubscribe(_ producer: VMScreenProducer) {
        producers[ObjectIdentifier(producer)] = nil
        if producers.isEmpty {
            loop?.cancel()
            loop = nil
            onEmpty(self)
        }
    }

    /// A view unpaused or subscribed: make sure the loop runs.
    func demandChanged() {
        guard loop == nil, producers.values.contains(where: \.isActive) else { return }
        loop = Task { [weak self] in await self?.run() }
    }

    private func run() async {
        let macName = MacVMManager.vmName(for: sessionID)
        let linuxName = MacVMManager.linuxVMName(for: sessionID)
        while !Task.isCancelled {
            let active = producers.values.filter(\.isActive)
            guard !active.isEmpty, let store else {
                // Everyone paused: stop until one resumes. `demandChanged` restarts the loop.
                loop = nil
                return
            }
            let now = ContinuousClock.now
            let ready = active.filter { $0.readyForFrame(at: now) }
            guard !ready.isEmpty else {
                try? await Task.sleep(for: Self.pollInterval)
                continue
            }

            let running = await store.runningMacVMs()
            guard let entry = running.first(where: { $0.name == macName || $0.name == linuxName })
            else {
                hadPicture = false
                for producer in ready { producer.deliver(status: .notRunning) }
                try? await Task.sleep(for: Self.absentInterval)
                continue
            }
            let overlay: VMScreenOverlay
            if entry.paused {
                overlay = .paused
            } else if await store.macVMIsWaiting(name: entry.name) {
                overlay = .waiting
            } else if await store.macVMWorkingInBackground(name: entry.name) {
                overlay = .background
            } else {
                overlay = .live
            }
            let guest = entry.name == linuxName ? "linux" : "mac"
            let capturedAt = Int64((Date().timeIntervalSince1970 * 1000).rounded())
            if let image = await store.captureMacVMScreenImage(name: entry.name) {
                hadPicture = true
                // Computed once and shared: every view compares against the same screen.
                let wantsThumbnail = ready.contains(where: \.detectsChanges)
                let thumbnail = wantsThumbnail
                    ? await Task.detached(priority: .userInitiated) {
                        VMScreenRaster.thumbnail(image.value)
                    }.value
                    : nil
                let capture = Capture(
                    image: image, thumbnail: thumbnail, overlay: overlay, guest: guest,
                    capturedAtMs: capturedAt)
                // A view that went away during the capture is simply not in the map anymore.
                for producer in ready where producers[ObjectIdentifier(producer)] != nil {
                    producer.deliver(capture)
                }
            } else if !hadPicture {
                let status: VMScreenStatus = entry.booting ? .booting : .noSignal
                for producer in ready { producer.deliver(status: status) }
            }
            // Views pace themselves; the hub only needs to not spin.
            let remaining = Self.pollInterval - (ContinuousClock.now - now)
            if remaining > .zero { try? await Task.sleep(for: remaining) }
        }
    }
}

/// Streams one session's VM screen as `com.nucleic.view.vm-screen` (docs/REMOTE_LIVE_VIEWS.md
/// §6.2).
///
/// Bandwidth, in the order it's saved:
/// - Nothing is captured for a view that isn't ready (paused, congested, or not yet due).
/// - A frame whose luma thumbnail matches the last one sent isn't encoded at all; a heartbeat
///   `event` every few seconds says the picture is still current.
/// - The picture is scaled to the smallest ladder tier that covers the viewer's pane, capped on
///   the relay, and H.264-encoded at a bitrate sized to the tier and path, lowered while the view
///   keeps running out of credit.
///
/// With "Optimize remote streaming" off the viewer asks for JPEG only, and gets every paced frame
/// with no change detection.
@MainActor
final class VMScreenProducer: HydrangeaLiveViewProducer {
    /// A viewer's `needKeyframe` is honored at most this often; it re-asks if it still needs one.
    static let keyframeRequestInterval: Duration = .seconds(1)
    static let available: [VMScreenCodec] = [.h264, .jpeg]

    private let hub: VMScreenCaptureHub
    private let sink: HydrangeaLiveViewSink
    private let encoder = VMScreenEncoder()
    /// Fixed for the producer's life: every picture is self-describing, so a new encoder session
    /// needs no new epoch, only a keyframe.
    let epoch = String(UUID().uuidString.prefix(8))

    private var params: VMScreenParams
    private var path: LiveViewPath
    private var paused: Bool
    private var cancelled = false

    private var encoding = false
    private var forceKeyframe = true
    private var lastOfferAt: ContinuousClock.Instant?
    private var lastEmitAt: ContinuousClock.Instant?
    private var lastKeyframeRequestAt: ContinuousClock.Instant?
    private var sentThumbnail: [UInt8]?
    private var sentOverlay: VMScreenOverlay?
    private var sentGuest: String?
    private var sentSource: (width: Int, height: Int)?
    private var sentStatus: VMScreenStatus?
    private var bitrate = VMScreenBitrateController(target: VMScreenBudget.lan.bitrate)
    private var bitrateTask: Task<Void, Never>?

    init(
        hub: VMScreenCaptureHub, sink: HydrangeaLiveViewSink, params: VMScreenParams,
        path: LiveViewPath, paused: Bool
    ) {
        self.hub = hub
        self.sink = sink
        var params = params
        params.needKeyframe = false
        self.params = params
        self.path = path
        self.paused = paused
    }

    func start() {
        hub.subscribe(self)
        bitrateTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self else { return }
                _ = self.bitrate.tick()
            }
        }
    }

    // MARK: Hub-facing

    var isActive: Bool { !cancelled && !paused }

    var detectsChanges: Bool { params.optimize }

    private var codec: VMScreenCodec { params.codec(from: Self.available) ?? .jpeg }

    private var budget: VMScreenBudget { VMScreenBudget.forPath(path) }

    /// The rate this view is served at now: the path's, the viewer's, and the guest state's
    /// ceilings, whichever is lowest.
    private var fps: Double {
        min(
            budget.maxFps, params.maxFps ?? budget.maxFps,
            (sentOverlay ?? .live).captureCeiling)
    }

    /// Whether this view wants the hub's next capture. Congestion observed here drives the
    /// adaptive bitrate: a view that keeps finding its window full is being sent more than its
    /// link carries.
    func readyForFrame(at now: ContinuousClock.Instant) -> Bool {
        guard isActive, !encoding else { return false }
        let congested = sink.isCongested
        if params.optimize { bitrate.observe(congested: congested) }
        guard !congested else { return false }
        guard let lastOfferAt else { return true }
        return now - lastOfferAt >= .seconds(1 / fps)
    }

    func deliver(status: VMScreenStatus) {
        guard isActive else { return }
        lastOfferAt = .now
        guard status != sentStatus else { return }
        sentStatus = status
        // The next picture starts a fresh stream.
        sentThumbnail = nil
        sentGuest = nil
        sentOverlay = nil
        forceKeyframe = true
        sink.emit(epoch: epoch, mode: .event, body: VMScreenHeader(status: status).json)
        lastEmitAt = .now
    }

    func deliver(_ capture: VMScreenCaptureHub.Capture) {
        guard isActive, !encoding else { return }
        let now = ContinuousClock.now
        lastOfferAt = now
        sentStatus = nil
        if capture.guest != sentGuest || sentSource?.width != capture.width
            || sentSource?.height != capture.height
        {
            forceKeyframe = true
        }
        let overlayChanged = capture.overlay != sentOverlay
        if params.optimize, !forceKeyframe,
            !VMScreenChange.changed(sentThumbnail, capture.thumbnail)
        {
            // The picture the viewer holds is still the screen. Say so only when its label
            // changed or it hasn't heard anything for a while.
            if overlayChanged || lastEmitAt.map({ now - $0 >= VMScreenChange.heartbeatInterval }) ?? true {
                sentOverlay = capture.overlay
                lastEmitAt = now
                sink.emit(
                    epoch: epoch, mode: .event,
                    body: VMScreenHeader(
                        capturedAt: capture.capturedAtMs, overlay: capture.overlay,
                        guest: capture.guest, unchanged: true
                    ).json)
            }
            return
        }

        let settings = settings(for: capture)
        let force = forceKeyframe
        encoding = true
        let encoder = encoder
        Task { [weak self] in
            let output = await encoder.encode(
                capture.image, settings: settings, forceKeyframe: force,
                capturedAtMs: capture.capturedAtMs)
            self?.emit(output, capture: capture)
        }
    }

    private func settings(for capture: VMScreenCaptureHub.Capture) -> VMScreenEncoder.Settings {
        let size = VMScreenTier.size(
            source: (capture.width, capture.height), maxWidth: params.maxPixelWidth,
            maxHeight: params.maxPixelHeight, relayed: path.pathClass == .relayed)
        let budget = budget
        let target = budget.bitrate(width: size.width, height: size.height)
        if bitrate.target != target { bitrate = VMScreenBitrateController(target: target) }
        return VMScreenEncoder.Settings(
            codec: codec, width: size.width, height: size.height,
            fps: min(fps, capture.overlay.captureCeiling),
            bitrate: params.optimize ? bitrate.current : target,
            jpegQuality: budget.jpegQuality)
    }

    private func emit(_ output: VMScreenEncoder.Output?, capture: VMScreenCaptureHub.Capture) {
        encoding = false
        guard !cancelled, let output else { return }
        let header = VMScreenHeader(
            codec: output.codec, w: output.width, h: output.height,
            capturedAt: capture.capturedAtMs, overlay: capture.overlay, guest: capture.guest,
            keyframe: output.codec == .h264 ? output.keyframe : nil)
        // A JPEG or an IDR stands alone and supersedes whatever is still queued; a P-frame only
        // means something after its predecessors.
        let mode: LiveViewFrameMode = output.keyframe ? .replace : .append
        let seq = sink.emit(epoch: epoch, mode: mode, body: header.json, blob: output.blob)
        if seq == nil {
            // The node is discarding appends until a replace (it dropped a run behind
            // congestion), or the view is gone. Either way the next picture must stand alone.
            forceKeyframe = true
            return
        }
        if output.keyframe { forceKeyframe = false }
        sentThumbnail = capture.thumbnail
        sentOverlay = capture.overlay
        sentGuest = capture.guest
        sentSource = (capture.width, capture.height)
        lastEmitAt = .now
    }

    // MARK: HydrangeaLiveViewProducer

    func update(params json: JSONValue) async {
        var next = VMScreenParams(json: json)
        if next.needKeyframe {
            let now = ContinuousClock.now
            if lastKeyframeRequestAt.map({ now - $0 >= Self.keyframeRequestInterval }) ?? true {
                lastKeyframeRequestAt = now
                forceKeyframe = true
            }
            next.needKeyframe = false
        }
        if !next.sameStream(as: params) {
            forceKeyframe = true
            sentThumbnail = nil
        }
        params = next
    }

    func setPaused(_ paused: Bool) async {
        guard paused != self.paused else { return }
        self.paused = paused
        if !paused {
            // Whatever the viewer holds is stale; start it on a picture that stands alone.
            forceKeyframe = true
            sentThumbnail = nil
            lastOfferAt = nil
            hub.demandChanged()
        }
    }

    func resync() async { forceKeyframe = true }

    func pathChanged(_ path: LiveViewPath) async {
        let changed = VMScreenBudget.forPath(path) != VMScreenBudget.forPath(self.path)
        self.path = path
        if changed {
            // A new tier or rate: re-baseline the bitrate and start clean.
            forceKeyframe = true
            lastOfferAt = nil
        }
    }

    func cancel() async {
        guard !cancelled else { return }
        cancelled = true
        bitrateTask?.cancel()
        bitrateTask = nil
        hub.unsubscribe(self)
        await encoder.invalidate()
    }
}
#endif
