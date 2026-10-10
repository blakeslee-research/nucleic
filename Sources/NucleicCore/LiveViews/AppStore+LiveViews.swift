import Foundation
import NucleicLiveViews
import HydrangeaProtocol

/// The viewer side of remote live views (docs/REMOTE_LIVE_VIEWS.md §10): which feed a side panel
/// reads for the open chat, and the opener that reaches the owning peer through the node lease.
extension AppStore {
    /// Where the Hydrashell Viewer reads `sessionID`'s rows: the local log for a chat this Mac
    /// owns, the owner's live view for the open peer-owned chat.
    public func hydrashellFeed(for sessionID: SessionID?) -> any HydrashellFeed {
        remoteHydrashellFeed(for: sessionID) ?? hydrashellEvents
    }

    /// The open peer-owned chat's remote feed, or nil for a local chat. Created on first read;
    /// it opens nothing until a panel attaches.
    public func remoteHydrashellFeed(for sessionID: SessionID?) -> RemoteHydrashellFeed? {
        guard let sessionID, let hostID = openHostID, openSession?.id == sessionID else {
            return nil
        }
        let key = RemoteHydrashellFeed.key(hostID: hostID, sessionID: sessionID)
        if let feed = remoteHydrashellFeeds[key] { return feed }
        let feed = RemoteHydrashellFeed(
            hostID: hostID, sessionID: sessionID,
            opener: liveViewOpener(on: hostID, sessionID: sessionID, serves: \.shell),
            onIdle: { [weak self] feed in
                let key = RemoteHydrashellFeed.key(hostID: feed.hostID, sessionID: feed.sessionID)
                if self?.remoteHydrashellFeeds[key] === feed {
                    self?.remoteHydrashellFeeds[key] = nil
                }
            })
        remoteHydrashellFeeds[key] = feed
        return feed
    }

    /// The open peer-owned chat's worktree, read through its owner, or nil for a local chat. Cheap
    /// to make: each listing and document opens its own view.
    public func remoteWorktreeFiles(for sessionID: SessionID?) -> RemoteWorktreeFiles? {
        guard let sessionID, let hostID = openHostID, openSession?.id == sessionID else {
            return nil
        }
        return RemoteWorktreeFiles(
            hostID: hostID, sessionID: sessionID,
            opener: liveViewOpener(on: hostID, sessionID: sessionID, serves: \.files))
    }

    /// A shell on the open peer-owned chat's owner, for the Terminal panel; nil when the chat is
    /// this Mac's own (its panel attaches to ``terminalHost`` directly). Nothing opens until the
    /// terminal ``RemoteTerminal/run()``s.
    public func remoteTerminal(for sessionID: SessionID?) -> RemoteTerminal? {
        guard let sessionID, let hostID = openHostID, openSession?.id == sessionID else {
            return nil
        }
        return RemoteTerminal(
            hostID: hostID, sessionID: sessionID,
            opener: liveViewOpener(on: hostID, sessionID: sessionID, serves: \.terminal))
    }

    /// The open peer-owned chat's host, by the name it goes by on the mesh.
    public func remoteHostName(_ hostID: String) -> String? {
        meshPeers.first { $0.deviceID == hostID }?.label
    }

    /// Whether this host serves remote VM screens: it runs guests and can encode them.
    nonisolated var servesVMScreenLiveView: Bool {
        #if canImport(VideoToolbox) && canImport(Virtualization)
        macVMSupported
        #else
        false
        #endif
    }

    /// Opens views of one panel's namespaces on `hostID`, provided its peer facet says it serves
    /// that panel in a schema this build reads. The facet is checked per open so a host that
    /// updates mid-session starts serving on the next reconnect.
    func liveViewOpener(
        on hostID: String, sessionID: SessionID,
        serves panel: KeyPath<NucleicViewsFacet, Int?> & Sendable
    ) -> RemoteHydrashellFeed.Opener {
        { [weak self] namespace, params, resume in
            let (lease, facets) = await MainActor.run { [weak self] in
                (
                    self?.hydrangeaNodeClientLease,
                    self?.meshPeers.first { $0.deviceID == hostID }?.appFacets
                )
            }
            guard NucleicViewsFacet(facets: facets)?.serves(panel) == true else {
                throw RemoteHydrashellFeed.Unavailable(
                    "The host's Nucleic doesn't serve this panel. Update it to watch remotely.")
            }
            guard let lease else {
                throw WireError(code: .unsupported, message: "node client unavailable")
            }
            return try await lease.openLiveView(
                namespace: namespace, sessionID: sessionID, params: params, resume: resume,
                on: hostID)
        }
    }
}

extension RemoteHydrashellFeed {
    static func key(hostID: String, sessionID: SessionID) -> String {
        "\(hostID)\u{1F}\(sessionID.rawValue)"
    }
}
