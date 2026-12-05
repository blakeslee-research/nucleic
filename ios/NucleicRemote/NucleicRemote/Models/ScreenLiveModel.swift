import Foundation
import Observation
import NucleicLiveViews
import HydrangeaProtocol

/// A chat's VM screen on the phone, mirrored from its Mac's `com.nucleic.view.vm-screen` live view
/// (docs/REMOTE_LIVE_VIEWS.md §6.2, §10). Decoding, keyframe recovery, and tier-quantized resizes
/// are ``VMScreenReceiver``'s, shared with the Mac's VM Monitor; this only keeps the view open and
/// publishes what arrives.
///
/// The view is open only while ``run()`` runs — the Screen sheet's `.task`, keyed on the scene
/// being active, so a backgrounded app holds no view and decodes nothing.
@MainActor
@Observable
final class ScreenLiveModel {
    typealias Status = ShellLiveModel.Status

    let sessionID: SessionID
    private(set) var status: Status = .connecting
    /// The latest picture. Kept across a heartbeat; cleared when the Mac says there's no guest.
    private(set) var picture: VMScreenPicture?
    /// Why the Mac has no picture, when it has none.
    private(set) var screenStatus: VMScreenStatus?
    /// The latest overlay, which a heartbeat can change without a new picture.
    private(set) var overlay: VMScreenOverlay = .live

    @ObservationIgnored private let opener: LiveViewOpener
    @ObservationIgnored private let receiver: VMScreenReceiver

    init(sessionID: SessionID, opener: @escaping LiveViewOpener) {
        self.sessionID = sessionID
        self.opener = opener
        // A phone-sized first guess; the sheet's first layout replaces it before much is sent.
        receiver = VMScreenReceiver(params: .viewer(
            pixelWidth: 1170, pixelHeight: 730, optimize: RemoteStreamingSettings.optimize()))
    }

    /// The screen's stage is now this many device pixels. Zooming in doesn't count: the Mac
    /// never sends more than the tier this size maps to, whatever the pinch.
    ///
    /// Debounced: a fold / unfold, a Split View drag or a rotation animates the stage through a
    /// dozen sizes, and each one used to send the Mac a display resize. The first reading goes out
    /// at once (it replaces the phone-sized guess before much is sent); later ones wait for the
    /// size to hold still, so an animation costs the Mac ONE resize, and an unchanged size none.
    func resize(pixelWidth: Int, pixelHeight: Int) {
        guard pixelWidth > 0, pixelHeight > 0 else { return }
        let size = SIMD2<Int>(pixelWidth, pixelHeight)
        guard size != requestedSize else { return }
        requestedSize = size
        resizeTask?.cancel()
        let receiver = receiver
        let settle: Duration? = hasSentResize ? Self.resizeSettle : nil
        hasSentResize = true
        resizeTask = Task {
            if let settle {
                try? await Task.sleep(for: settle)
                guard !Task.isCancelled else { return }
            }
            await receiver.resize(pixelWidth: pixelWidth, pixelHeight: pixelHeight)
        }
    }

    /// How long the stage's size must hold still before a later resize is sent to the Mac.
    static let resizeSettle: Duration = .milliseconds(300)
    @ObservationIgnored private var requestedSize: SIMD2<Int>?
    @ObservationIgnored private var hasSentResize = false
    @ObservationIgnored private var resizeTask: Task<Void, Never>?

    /// Hold the view open until the calling task is cancelled, reopening across drops.
    func run() async {
        if case .unavailable = status { status = .connecting }
        let receiver = receiver
        var backoff: Duration = .seconds(1)
        while !Task.isCancelled {
            let view: LiveView
            do {
                // Every open starts on a keyframe, so there's no resume point worth passing.
                view = try await opener(
                    NucleicLiveViewNamespace.vmScreen, receiver.currentParams.json, nil)
            } catch {
                guard retrying(after: error) else { return }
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
                guard retrying(after: error) else { return }
                try? await Task.sleep(for: backoff)
                backoff = min(backoff * 2, .seconds(30))
            }
        }
    }

    private func apply(_ update: VMScreenReceiver.Update) {
        switch update {
        case .picture(let picture):
            self.picture = picture
            screenStatus = nil
            if overlay != picture.overlay { overlay = picture.overlay }
        case .unchanged(let overlay, _):
            if let overlay, overlay != self.overlay { self.overlay = overlay }
        case .status(let status):
            picture = nil
            screenStatus = status
            overlay = .live
        }
        if status != .live { status = .live }
    }

    /// Whether `error` is worth another open, recording what the sheet says meanwhile.
    private func retrying(after error: any Error) -> Bool {
        if let terminated = error as? LiveViewTerminated, let reason = terminated.reason {
            switch reason {
            case .ownerGone, .budget, .tooManyViews, .error, .replaced:
                break
            case .unsupported:
                status = .unavailable("This Mac's Nucleic can't stream its VM. Update it to watch from here.")
                return false
            case .forbidden:
                status = .unavailable("This iPhone's access level can't view the VM.")
                return false
            case .notFound:
                status = .unavailable("The Mac no longer has this chat.")
                return false
            case .complete:
                return false
            }
        }
        status = .reconnecting
        return true
    }
}
