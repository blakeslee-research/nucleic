import Foundation
import HydrangeaProtocol
import Observation

// The viewer side of `com.nucleic.view.files` (docs/REMOTE_LIVE_VIEWS.md §8), shared by the Mac's
// Files and Editor panels and the phone's Files sheet: a one-shot directory listing, and one
// file kept live with saves riding the same view.

/// Opens one live view on the chat's owner. The Mac passes its node-lease opener, the phone its
/// `RemoteStore` one.
public typealias RemoteFilesOpener = @Sendable (
    _ namespace: String, _ params: JSONValue, _ resume: LiveViewResume?
) async throws -> LiveView

/// A peer-owned chat's worktree, read (and written) through its owner.
public struct RemoteWorktreeFiles: Sendable {
    public let hostID: String
    public let sessionID: SessionID
    private let opener: RemoteFilesOpener
    private let deflate: @Sendable () -> Bool

    public init(
        hostID: String, sessionID: SessionID,
        deflate: @escaping @Sendable () -> Bool = { RemoteStreamingSettings.optimize() },
        opener: @escaping RemoteFilesOpener
    ) {
        self.hostID = hostID
        self.sessionID = sessionID
        self.deflate = deflate
        self.opener = opener
    }

    /// One directory's children. `path` is worktree-relative; "" is the root.
    public func list(_ path: String) async throws -> FilesListing {
        let params = FilesViewParams(
            op: .list, path: path, deflate: deflate() && LiveViewBlobCodec.canDeflate)
        let view = try await opener(NucleicLiveViewNamespace.files, params.json, nil)
        for try await frame in view.frames {
            if case .listing(let listing) = FilesViewFrame(frame) {
                await view.close()
                return listing
            }
        }
        throw LiveViewTerminated(reason: .complete)
    }

    /// A live document for the file at `path`; nothing opens until it ``RemoteFileDocument/run()``s.
    @MainActor
    public func document(_ path: String, maxBytes: Int? = nil) -> RemoteFileDocument {
        RemoteFileDocument(
            path: path,
            params: FilesViewParams(
                op: .read, path: path, maxBytes: maxBytes, live: true,
                deflate: deflate() && LiveViewBlobCodec.canDeflate),
            opener: opener)
    }

    /// A viewer's words for a listing or open that failed.
    public static func describe(_ error: any Error) -> String {
        guard let terminated = error as? LiveViewTerminated, let reason = terminated.reason else {
            return "The host is unreachable."
        }
        switch reason {
        case .unsupported: return "The host's Nucleic doesn't serve files. Update it to browse remotely."
        case .forbidden: return "This device's access level can't read this worktree."
        case .notFound: return "The host has no worktree for this chat, or the file is gone."
        default: return "The host is unreachable."
        }
    }
}

/// One remote file, kept current. Each content frame is the file's whole latest version; a save
/// names the version it was edited from, and the host refuses it with a conflict when the file
/// has moved on since.
@MainActor
@Observable
public final class RemoteFileDocument {
    public enum Phase: Equatable, Sendable {
        case connecting
        case live
        case reconnecting
        case unavailable(String)
    }

    public let path: String
    public private(set) var phase: Phase = .connecting
    public private(set) var header: FileContentHeader?
    /// The latest version's bytes (a prefix, when `header.truncated`).
    public private(set) var content = Data()
    /// Bumps on every new version, so an editor can tell a fresh arrival from its own redraw.
    public private(set) var revision = 0

    /// The content as text, when it is text.
    public var text: String? {
        guard let header, !header.isBinary else { return nil }
        return String(data: content, encoding: .utf8)
            ?? (header.truncated ? String(decoding: content, as: UTF8.self) : nil)
    }

    public var isWritable: Bool { header?.writable == true && phase == .live }

    /// Called on the main actor after each new version lands — for a holder that isn't a view.
    @ObservationIgnored public var onUpdate: (@MainActor () -> Void)?

    @ObservationIgnored private let params: FilesViewParams
    @ObservationIgnored private var running = false
    @ObservationIgnored private let opener: RemoteFilesOpener
    @ObservationIgnored private var view: LiveView?
    @ObservationIgnored private var pendingSaves: [UInt64: CheckedContinuation<FileSaveResult, Never>] = [:]
    /// Results that beat their `send` back — the event frame can land before `send` returns.
    @ObservationIgnored private var earlyResults: [UInt64: FileSaveResult] = [:]

    init(path: String, params: FilesViewParams, opener: @escaping RemoteFilesOpener) {
        self.path = path
        self.params = params
        self.opener = opener
    }

    /// Keep the document live for as long as the calling task runs — an editor's `.task`. One
    /// runner at a time; a second call returns at once.
    public func run() async {
        guard !running else { return }
        running = true
        defer { running = false }
        var backoff: Duration = .seconds(1)
        while !Task.isCancelled {
            let view: LiveView
            do {
                view = try await opener(NucleicLiveViewNamespace.files, params.json, nil)
            } catch {
                guard retrying(after: error) else { return }
                try? await Task.sleep(for: backoff)
                backoff = min(backoff * 2, .seconds(30))
                continue
            }
            self.view = view
            backoff = .seconds(1)
            do {
                try await withTaskCancellationHandler {
                    for try await frame in view.frames { apply(FilesViewFrame(frame)) }
                } onCancel: {
                    Task { await view.close() }
                }
                detach()
                return
            } catch {
                detach()
                guard retrying(after: error) else { return }
                try? await Task.sleep(for: backoff)
                backoff = min(backoff * 2, .seconds(30))
            }
        }
        detach()
    }

    /// Write `data` over the file, unless it changed since `base` — the hash of the version the
    /// edit started from — or `force` (the editor's Overwrite). Answers `failed` when the view
    /// isn't open.
    public func save(_ data: Data, base: String?, force: Bool = false) async -> FileSaveResult {
        guard let view else {
            return FileSaveResult(inputSeq: 0, result: .failed, message: "Not connected to the host.")
        }
        let request = FileSaveRequest(baseSHA256: base, force: force, content: data)
        let encoded = request.encoded(deflate: params.deflate)
        let seq: UInt64
        do {
            seq = try await view.send(encoded.body, blob: encoded.blob)
        } catch {
            return FileSaveResult(inputSeq: 0, result: .failed, message: "The host closed the file.")
        }
        if let early = earlyResults.removeValue(forKey: seq) { return early }
        return await withCheckedContinuation { pendingSaves[seq] = $0 }
    }

    private func apply(_ frame: FilesViewFrame) {
        switch frame {
        case .content(let header, let bytes):
            self.header = header
            content = bytes
            revision += 1
            if phase != .live { phase = .live }
            onUpdate?()
        case .saveResult(let result):
            // The save's own echo is suppressed host-side, so adopt its hash as the new base.
            if result.result == .ok, var header {
                header.sha256 = result.sha256
                header.mtimeMs = result.mtimeMs
                header.missing = nil
                self.header = header
            }
            resolve(result.inputSeq, result)
        case .inputRejected(let seq, let reason):
            let message = reason == LiveViewCloseReason.forbidden.rawValue
                ? "This device's access level can't save files."
                : "The host couldn't save this file."
            resolve(seq, FileSaveResult(inputSeq: seq, result: .failed, message: message))
        case .listing, .unknown:
            break
        }
    }

    private func resolve(_ seq: UInt64, _ result: FileSaveResult) {
        if let continuation = pendingSaves.removeValue(forKey: seq) {
            continuation.resume(returning: result)
        } else {
            earlyResults[seq] = result
        }
    }

    /// The view is gone: every save still waiting learns so.
    private func detach() {
        view = nil
        earlyResults.removeAll()
        let waiting = pendingSaves
        pendingSaves.removeAll()
        for (seq, continuation) in waiting {
            continuation.resume(returning: FileSaveResult(
                inputSeq: seq, result: .failed, message: "Lost the connection before the host answered."))
        }
    }

    private func retrying(after error: any Error) -> Bool {
        if let terminated = error as? LiveViewTerminated, let reason = terminated.reason {
            switch reason {
            case .ownerGone, .budget, .tooManyViews, .error, .replaced:
                break
            case .unsupported, .forbidden, .notFound:
                phase = .unavailable(RemoteWorktreeFiles.describe(error))
                return false
            case .complete:
                return false
            }
        }
        phase = .reconnecting
        return true
    }
}
