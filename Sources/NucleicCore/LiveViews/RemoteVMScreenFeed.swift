#if canImport(VideoToolbox)
import Foundation
import Observation
import NucleicLiveViews
import HydrangeaProtocol

/// A peer-owned chat's VM screen, mirrored from the owner's `com.nucleic.view.vm-screen` live view
/// (docs/REMOTE_LIVE_VIEWS.md §6.2, §10) for the VM Monitor.
///
/// One per (host, session), like ``RemoteHydrashellFeed``: open only while a monitor is
/// ``attach()``ed. When the last one leaves, the view is paused at once — a screen nobody sees
/// shouldn't spend a frame — and closed after a short linger, so switching tabs resumes on the
/// next keyframe instead of a fresh open.
@MainActor
@Observable
public final class RemoteVMScreenFeed {
    public typealias Status = RemoteHydrashellFeed.Status

    public let hostID: String
    public let sessionID: SessionID
    public private(set) var status: Status = .connecting
    /// The latest picture. Kept across a heartbeat; cleared when the host says there's no guest.
    public private(set) var picture: VMScreenPicture?
    /// Why the host has no picture, when it has none.
    public private(set) var screenStatus: VMScreenStatus?
    /// The latest overlay, which a heartbeat can change without a new picture.
    public private(set) var overlay: VMScreenOverlay = .live
    /// When the host last vouched for the picture: its capture, or a heartbeat's.
    public private(set) var confirmedAt: Date?

    @ObservationIgnored private let opener: RemoteHydrashellFeed.Opener
    @ObservationIgnored private let optimize: @Sendable () -> Bool
    @ObservationIgnored private let onIdle: @MainActor (RemoteVMScreenFeed) -> Void
    @ObservationIgnored private var attachments = 0
    @ObservationIgnored private var pump: Task<Void, Never>?
    @ObservationIgnored private var linger: Task<Void, Never>?
    @ObservationIgnored private var receiver: VMScreenReceiver?
    @ObservationIgnored private var pixelSize = (width: 1280, height: 800)

    static let lingerDuration: Duration = .seconds(20)

    public init(
        hostID: String, sessionID: SessionID,
        optimize: @escaping @Sendable () -> Bool = { RemoteStreamingSettings.optimize() },
        opener: @escaping RemoteHydrashellFeed.Opener,
        onIdle: @escaping @MainActor (RemoteVMScreenFeed) -> Void = { _ in }
    ) {
        self.hostID = hostID
        self.sessionID = sessionID
        self.optimize = optimize
        self.opener = opener
        self.onIdle = onIdle
    }

    /// Keep the view open and flowing for as long as the calling task runs — a monitor's `.task`.
    public func attach() async {
        retain()
        defer { release() }
        let (idle, continuation) = AsyncStream<Void>.makeStream()
        for await _ in idle {}
        continuation.finish()
    }

    /// The monitor's stage is now this many device pixels.
    public func resize(pixelWidth: Int, pixelHeight: Int) {
        guard pixelWidth > 0, pixelHeight > 0 else { return }
        pixelSize = (pixelWidth, pixelHeight)
        guard let receiver else { return }
        Task { await receiver.resize(pixelWidth: pixelWidth, pixelHeight: pixelHeight) }
    }

    func retain() {
        attachments += 1
        linger?.cancel()
        linger = nil
        if pump == nil {
            startPump()
        } else if attachments == 1, let receiver {
            Task { await receiver.setPaused(false) }
        }
    }

    func release() {
        attachments = max(0, attachments - 1)
        guard attachments == 0, linger == nil else { return }
        if let receiver { Task { await receiver.setPaused(true) } }
        linger = Task { [weak self] in
            try? await Task.sleep(for: Self.lingerDuration)
            guard !Task.isCancelled, let self, self.attachments == 0 else { return }
            self.stop()
            self.onIdle(self)
        }
    }

    func stop() {
        pump?.cancel()
        pump = nil
        linger?.cancel()
        linger = nil
        receiver = nil
    }

    private func startPump() {
        if case .unavailable = status { status = .connecting }
        let receiver = VMScreenReceiver(params: .viewer(
            pixelWidth: pixelSize.width, pixelHeight: pixelSize.height, optimize: optimize()))
        self.receiver = receiver
        let opener = opener
        pump = Task.detached(priority: .userInitiated) { [weak self] in
            var backoff: Duration = .seconds(1)
            while !Task.isCancelled {
                let view: LiveView
                do {
                    // Every open starts on a keyframe, so there is no resume point worth passing.
                    view = try await opener(
                        NucleicLiveViewNamespace.vmScreen, receiver.currentParams.json, nil)
                } catch let error as RemoteHydrashellFeed.Unavailable {
                    await self?.setStatus(.unavailable(error.message))
                    return
                } catch {
                    guard await self?.retrying(after: error) == true else { return }
                    try? await Task.sleep(for: backoff)
                    backoff = min(backoff * 2, .seconds(30))
                    continue
                }
                backoff = .seconds(1)
                do {
                    try await withTaskCancellationHandler {
                        try await receiver.run(view) { [weak self] update in
                            await self?.apply(update)
                        }
                    } onCancel: {
                        Task { await view.close() }
                    }
                    return
                } catch {
                    guard await self?.retrying(after: error) == true else { return }
                    try? await Task.sleep(for: backoff)
                    backoff = min(backoff * 2, .seconds(30))
                }
            }
        }
    }

    private func setStatus(_ status: Status) { self.status = status }

    private func apply(_ update: VMScreenReceiver.Update) {
        switch update {
        case .picture(let picture):
            self.picture = picture
            screenStatus = nil
            if overlay != picture.overlay { overlay = picture.overlay }
            confirmedAt = picture.capturedAt
        case .unchanged(let overlay, let capturedAt):
            if let overlay, overlay != self.overlay { self.overlay = overlay }
            confirmedAt = capturedAt ?? Date()
        case .status(let status):
            // A guest that stopped takes its picture with it; one still booting has none yet.
            picture = nil
            screenStatus = status
            overlay = .live
        }
        if status != .live { status = .live }
    }

    /// Whether `error` is worth another open, recording what the monitor says meanwhile.
    private func retrying(after error: any Error) -> Bool {
        if let terminated = error as? LiveViewTerminated, let reason = terminated.reason {
            switch reason {
            case .ownerGone, .budget, .tooManyViews, .error, .replaced:
                break
            case .unsupported:
                status = .unavailable("The host's Nucleic can't stream this VM. Update it to watch remotely.")
                return false
            case .forbidden:
                status = .unavailable("This device's access level can't view this VM.")
                return false
            case .notFound:
                status = .unavailable("The host no longer has this chat.")
                return false
            case .complete:
                return false
            }
        }
        status = .reconnecting
        return true
    }
}

extension AppStore {
    /// The open peer-owned chat's VM screen, or nil for a local chat. Created on first read; it
    /// opens nothing until a monitor attaches.
    public func remoteVMScreenFeed(for sessionID: SessionID?) -> RemoteVMScreenFeed? {
        guard let sessionID, let hostID = openHostID, openSession?.id == sessionID else {
            return nil
        }
        let key = RemoteHydrashellFeed.key(hostID: hostID, sessionID: sessionID)
        if let feed = remoteVMScreenFeeds[key] { return feed }
        let feed = RemoteVMScreenFeed(
            hostID: hostID, sessionID: sessionID,
            opener: liveViewOpener(on: hostID, sessionID: sessionID, serves: \.vmScreen),
            onIdle: { [weak self] feed in
                let key = RemoteHydrashellFeed.key(hostID: feed.hostID, sessionID: feed.sessionID)
                if self?.remoteVMScreenFeeds[key] === feed { self?.remoteVMScreenFeeds[key] = nil }
            })
        remoteVMScreenFeeds[key] = feed
        return feed
    }
}
#endif
