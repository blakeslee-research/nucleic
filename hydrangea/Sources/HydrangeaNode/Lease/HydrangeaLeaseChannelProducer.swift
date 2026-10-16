import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaWorkspaces

/// One borrower's lease view on the grantor (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §2.1,
/// §8.4): the live-view producer the node's SDK routing opens for
/// `org.hydrangea.workspace.lease`. It holds no state of its own; the grantor service owns the
/// table, the borrower's output pump and the drain, so a re-opened view continues the same leases.
///
/// - inputs decode as `WorkspaceLeaseInput` and reach the service, which renews the borrower on
///   every one (`heard`) and applies `ack` positions to the rings;
/// - `resync()` rewinds every ring of the borrower and owes a leading `replace`;
/// - `cancel()` detaches the view; the leases stay, orphaned by silence on the node clock.
final class HydrangeaLeaseChannelProducer: SyncLiveViewProducer, @unchecked Sendable {
    let borrower: String
    let channelID: UUID
    private let grantor: HydrangeaLeaseGrantor

    private init(grantor: HydrangeaLeaseGrantor, borrower: String, channelID: UUID) {
        self.grantor = grantor
        self.borrower = borrower
        self.channelID = channelID
    }

    /// Open a borrower's view. The params' channel version is read leniently: a missing or older
    /// version is served as version 1, the only shape there is.
    static func open(
        _ request: SyncLiveViewRequest, sink: any HydrangeaLeaseChannelSink,
        grantor: HydrangeaLeaseGrantor
    ) async throws -> HydrangeaLeaseChannelProducer {
        if request.params != .null {
            guard (try? request.params.decoded(as: WorkspaceLeaseChannelParams.self)) != nil else {
                throw LiveViewTerminated(reason: .error)
            }
        }
        let id = await grantor.attach(
            borrower: request.peer.deviceID, sink: sink, resume: request.resume)
        return HydrangeaLeaseChannelProducer(
            grantor: grantor, borrower: request.peer.deviceID, channelID: id)
    }

    func handleInput(_ input: LiveViewInput) async throws {
        let decoded: WorkspaceLeaseInput
        do {
            decoded = try WorkspaceLeaseInput(body: input.body)
        } catch {
            throw LiveViewTerminated(reason: .error)
        }
        await grantor.receive(decoded, blob: input.blob, from: borrower)
    }

    func resync() async { await grantor.resync(borrower: borrower, channel: channelID) }

    func cancel() async { await grantor.detach(borrower: borrower, channel: channelID) }
}
