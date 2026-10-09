import Foundation
import HydrangeaProtocol

/// What the relay says about a host's own room.
public enum HydrangeaRelayPresenceProbeResult: Sendable, Equatable {
    /// The room has no host socket anywhere: the host is gone, not merely unreachable from here.
    case hostAbsent
    case hostPresent
    /// The relay could not be asked. Never a reason to resuscitate: an observer cut off from the
    /// relay cannot tell a dead host from its own outage (AGENT_RESUSCITATION §6.1, decision 4).
    case unreachable(String)
}

/// Asks the relay whether a host holds its own room (AGENT_RESUSCITATION §6.1). It joins the
/// room as an ordinary client, as a phone does, reads the presence broadcast the relay sends on
/// admission, and leaves. A lingering socket from a host that just died reads as present, which
/// errs on the side of not resuscitating.
public struct HydrangeaRelayPresenceProbe: Sendable {
    public typealias Connect = @Sendable (
        _ base: URL, _ membershipToken: String
    ) async throws -> any RelayRoomSocket

    private let connect: Connect
    private let sleep: @Sendable (Duration) async throws -> Void
    private let timeout: Duration

    /// The timeout reads the node clock (AGENT_RESUSCITATION §12), so a drill's virtual time
    /// drives it; `sleep` overrides it for tests that need a bespoke timer.
    public init(
        timeout: Duration = .seconds(10),
        clock: HydrangeaNodeClock = .continuous,
        sleep: (@Sendable (Duration) async throws -> Void)? = nil,
        connect: @escaping Connect = Self.liveConnect
    ) {
        self.timeout = timeout
        self.sleep = sleep ?? clock.sleep
        self.connect = connect
    }

    public static let liveConnect: Connect = { base, membershipToken in
        let token = try await RelayAPI.connectionToken(base: base, membershipToken: membershipToken)
        return try await RelayWebSocket.connect(
            url: RelayAPI.webSocketURL(base: base, connectionToken: token))
    }

    public func probe(base: URL, membershipToken: String) async -> HydrangeaRelayPresenceProbeResult {
        let socket: any RelayRoomSocket
        do {
            socket = try await connect(base, membershipToken)
        } catch {
            return .unreachable("could not join the room: \(error)")
        }
        defer { socket.close() }
        let timeout = self.timeout
        let sleep = self.sleep
        return await withTaskGroup(of: HydrangeaRelayPresenceProbeResult.self) { group in
            group.addTask {
                for await message in socket.messages() {
                    guard case .text(let text) = message,
                          let presence = RelayPresence.parse(text)
                    else { continue }
                    return presence.hasHost ? .hostPresent : .hostAbsent
                }
                return .unreachable("the relay closed the room before reporting presence")
            }
            group.addTask {
                do {
                    try await sleep(timeout)
                } catch {
                    return .unreachable("probe cancelled")
                }
                return .unreachable("no presence within \(timeout)")
            }
            let first = await group.next() ?? .unreachable("probe produced no result")
            group.cancelAll()
            socket.close()
            return first
        }
    }
}
