// Extraction shim: copies only TransferReply and TransferChannel from
// Sources/NucleicCore/Transfer/TransferChannel.swift. The rest of the origin imports Crypto and
// app-owned transfer environment types, while PeerClient needs only this channel surface.
import Foundation
import HydrangeaProtocol

/// A reply the source coordinator observes from the destination during a transfer. The
/// production adapter maps `SyncClient.Event` transfer cases (and connection loss) onto these;
/// the loopback test maps the importer's `HostMsg` replies onto them.
public enum TransferReply: Sendable, Equatable {
    case accept(TransferAccept)
    case reject(TransferReject)
    case ready(String)
    case committed(String)
    case chunkAck(TransferChunkAck)
    /// The channel dropped mid-transfer (peer offline / revoked). Carries a human reason.
    case disconnected(String)
}

/// The source's channel to the destination: send transfer verbs (as `ClientMsg`, since the
/// source is a client of the destination) and observe replies. In production this wraps the
/// `SyncClient` `PeerClient` holds for the destination Mac; in tests it's an in-memory loopback
/// to a `SessionTransferImporter`.
public protocol TransferChannel: Sendable {
    func send(_ msg: ClientMsg) async
    func replies() -> AsyncStream<TransferReply>
}
