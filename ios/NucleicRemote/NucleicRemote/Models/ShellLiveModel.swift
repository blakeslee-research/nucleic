import Foundation
import Observation
import NucleicLiveViews
import HydrangeaProtocol

/// Opens a live view on the Mac running a chat (`RemoteStore.liveViewOpener(session:)`).
typealias LiveViewOpener = @Sendable (
    _ namespace: String, _ params: JSONValue, _ resume: LiveViewResume?
) async throws -> LiveView

/// A chat's hydrashell rows on the phone, mirrored from its Mac's `com.nucleic.view.shell` live
/// view (docs/REMOTE_LIVE_VIEWS.md §6.1, §10). The phone asks for a short tail and a small
/// preview head; the rest of a row's output is fetched when it is expanded.
///
/// The view is open only while ``run()`` runs — the Shell sheet's `.task`, keyed on the scene
/// being active, so a backgrounded app holds no view at all. A reopen passes the last frame's
/// resume point, so a Mac still on the same epoch continues with deltas instead of a snapshot.
@MainActor
@Observable
final class ShellLiveModel {
    enum Status: Equatable {
        case connecting
        case live
        case reconnecting
        case unavailable(String)
    }

    let sessionID: SessionID
    private(set) var status: Status = .connecting
    private(set) var timeline = ShellViewTimeline(capacity: ShellViewParams.phoneTail)
    /// Rows whose whole preview is being fetched.
    private(set) var loading: Set<UInt64> = []

    @ObservationIgnored private var resume: LiveViewResume?
    @ObservationIgnored private let opener: LiveViewOpener

    init(sessionID: SessionID, opener: @escaping LiveViewOpener) {
        self.sessionID = sessionID
        self.opener = opener
    }

    private var params: JSONValue {
        ShellViewParams(
            tail: ShellViewParams.phoneTail,
            deflate: RemoteStreamingSettings.optimize() && LiveViewBlobCodec.canDeflate
        ).json
    }

    /// Hold the view open until the calling task is cancelled, reopening across drops.
    func run() async {
        if case .unavailable = status { status = .connecting }
        var backoff: Duration = .seconds(1)
        while !Task.isCancelled {
            let view: LiveView
            do {
                view = try await opener(NucleicLiveViewNamespace.shell, params, resume)
            } catch {
                guard retrying(after: error) else { return }
                try? await Task.sleep(for: backoff)
                backoff = min(backoff * 2, .seconds(30))
                continue
            }
            do {
                try await withTaskCancellationHandler {
                    for try await frame in view.frames {
                        // Decode off the main actor; only the fold runs here.
                        let decoded = await Self.decode(frame)
                        if timeline.apply(decoded, epoch: frame.epoch), status != .live {
                            status = .live
                        }
                        resume = view.resumePoint
                        backoff = .seconds(1)
                    }
                } onCancel: {
                    Task { await view.close() }
                }
                // We closed it, or the Mac completed the view.
                return
            } catch {
                guard retrying(after: error) else { return }
                try? await Task.sleep(for: backoff)
                backoff = min(backoff * 2, .seconds(30))
            }
        }
    }

    private nonisolated static func decode(_ frame: LiveViewFrame) async -> ShellViewFrame {
        ShellViewFrame(frame)
    }

    /// Whether `error` is worth another open, recording what the sheet says meanwhile.
    private func retrying(after error: any Error) -> Bool {
        if let terminated = error as? LiveViewTerminated, let reason = terminated.reason {
            switch reason {
            case .ownerGone, .budget, .tooManyViews, .error, .replaced:
                break
            case .unsupported:
                status = .unavailable("This Mac's Nucleic doesn't serve the shell viewer. Update it to watch from here.")
                return false
            case .forbidden:
                status = .unavailable("This iPhone's access level can't view the shell.")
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

    func clear() { timeline.clear() }

    /// Fetch the rest of `seq`'s preview through a one-shot `shell-payload` view.
    func loadPayload(of seq: UInt64) {
        guard timeline.row(seq: seq)?.previewMore == true, !loading.contains(seq),
            let epoch = timeline.epoch
        else { return }
        loading.insert(seq)
        let params = ShellPayloadParams(
            seq: seq, epoch: epoch,
            deflate: RemoteStreamingSettings.optimize() && LiveViewBlobCodec.canDeflate
        ).json
        let opener = opener
        Task { [weak self] in
            let preview = await Self.fetchPayload(opener: opener, params: params)
            guard let self else { return }
            self.loading.remove(seq)
            if let preview { self.timeline.setPreview(preview, seq: seq, epoch: epoch) }
        }
    }

    private nonisolated static func fetchPayload(
        opener: LiveViewOpener, params: JSONValue
    ) async -> String? {
        guard let view = try? await opener(NucleicLiveViewNamespace.shellPayload, params, nil)
        else { return nil }
        defer { Task { await view.close() } }
        do {
            for try await frame in view.frames {
                let unpacked = try LiveViewBlobCodec.unpack(body: frame.body, blob: frame.blob)
                guard unpacked.kind == ShellPayloadParams.kind else { return nil }
                return String(decoding: unpacked.blob, as: UTF8.self)
            }
        } catch {}
        return nil
    }
}
