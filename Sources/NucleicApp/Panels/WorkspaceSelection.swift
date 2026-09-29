import SwiftUI

/// Shared "currently-opened file" for the workspace, written by the file explorer
/// and read by editor panels — so clicking a file in one panel opens it in another.
/// App-wide (one selection at a time); `PaneledChatView` clears it when the open
/// chat changes so a path from one worktree never leaks into another.
@MainActor
@Observable
final class FileSelectionStore {
    /// What's open: a file on this Mac, or one in a peer-owned chat's worktree on its host.
    enum Target: Hashable {
        case local(URL)
        case remote(RemoteFileRef)
    }

    private(set) var target: Target?

    /// The open local file, if the selection is one.
    var selected: URL? {
        if case .local(let url) = target { url } else { nil }
    }

    /// The open file's name, for the Editor's header.
    var displayName: String? {
        switch target {
        case .local(let url): url.lastPathComponent
        case .remote(let ref): ref.name
        case nil: nil
        }
    }

    func open(_ url: URL) { target = .local(url) }
    func open(_ ref: RemoteFileRef) { target = .remote(ref) }
    func clear() { target = nil }
}

/// A file in a peer-owned chat's worktree: which host, which chat, and the worktree-relative path.
struct RemoteFileRef: Hashable {
    let hostID: String
    let sessionID: String
    let path: String

    var name: String { (path as NSString).lastPathComponent }
}
