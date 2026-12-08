import Foundation
import HydrangeaProtocol
import HydrangeaToolServer
import HydrangeadControl
import Testing

@testable import HydrangeadCore

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// A peer source the test points at whoever connects next, so one daemon serves several users.
/// The listener reads it as it accepts, before the `hello`, so a test that awaits each `welcome`
/// before the next dial never races it.
final class SwitchablePeerCredentials: HydrangeadPeerCredentialSource, @unchecked Sendable {
    private let lock = NSLock()
    private var current: HydrangeadPeerCredentials

    init(_ peer: HydrangeadPeerCredentials) { current = peer }

    var next: HydrangeadPeerCredentials {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }

    func credentials(ofConnectedSocket fd: Int32) -> HydrangeadPeerCredentials? { next }
}

/// A connection the registry can count and close, without a socket.
final class FakeClientConnection: HydrangeadClientConnection, @unchecked Sendable {
    private let lock = NSLock()
    private var closedFlag = false
    var closed: Bool { lock.withLock { closedFlag } }
    func close() { lock.withLock { closedFlag = true } }
}

/// Node tenancy T1: the multi-client control socket (plan §3.2, §9 "client registry, ownership,
/// routing and caps").
@Suite(.serialized) struct HydrangeadMultiClientTests {
    /// The daemon's own user (the test process).
    static var me: HydrangeadPeerCredentials {
        HydrangeadPeerCredentials(uid: UInt32(geteuid()), gid: UInt32(getegid()), pid: getpid())
    }
    /// Another user, admitted through the daemon's group.
    static var guest: HydrangeadPeerCredentials {
        HydrangeadPeerCredentials(uid: 4242, gid: 4242, groups: [UInt32(getegid())], pid: 7)
    }

    /// A daemon with no plugins (every start answers notInstalled; leases still work) whose control
    /// socket admits the test's own group, so a second uid can connect.
    static func daemon(_ peers: SwitchablePeerCredentials)
        -> (HydrangeadDaemon, HydrangeadConfiguration, String)
    {
        HydrangeadControlV1Tests.daemon(
            { $0.control.allowedGroups = [String(getegid())] }, peer: peers,
            plugins: HydrangeadPluginRegistry())
    }

    static func connect(
        _ configuration: HydrangeadConfiguration, _ peers: SwitchablePeerCredentials,
        as peer: HydrangeadPeerCredentials, name: String
    ) async throws -> HydrangeadControlClient {
        peers.next = peer
        return try await HydrangeadControlClient.connect(
            path: configuration.controlSocketPath, client: name, clientVersion: "test-1")
    }

    /// The error code a call threw, or nil when it succeeded.
    static func code(_ body: () async throws -> Void) async -> ControlErrorCode? {
        do {
            try await body()
            return nil
        } catch let error as ControlError {
            return error.code
        } catch {
            return ControlErrorCode(rawValue: "other: \(error)")
        }
    }

    @Test("a pending client is refused beyond its own sessions and admitted after approval")
    func pendingThenApproved() async throws {
        let peers = SwitchablePeerCredentials(Self.me)
        let (daemon, configuration, root) = Self.daemon(peers)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await daemon.start()
        defer { Task { await daemon.stop() } }

        let operatorClient = try await Self.connect(configuration, peers, as: Self.me, name: "org.example.operator")
        defer { operatorClient.close() }
        let guest = try await Self.connect(configuration, peers, as: Self.guest, name: "com.example.guest")
        defer { guest.close() }
        let guestID = try #require(guest.welcome.client?.clientID)
        #expect(guest.welcome.client?.state == .pending)
        #expect(guest.welcome.client?.uid == 4242)
        #expect(guest.welcome.client?.clientVersion == "test-1")
        #expect(guest.welcome.peer.grant == .group)

        // What it started or leased is its own.
        try await guest.ping()
        _ = try await guest.status()
        let own = SessionID(rawValue: "S-guest")
        _ = try await guest.openLease(ControlLeaseOpen(sessionID: own, backend: .claudeCode))
        #expect(try await guest.sessions().map(\.sessionID) == [own])

        // Beyond it: another client's session, the pairing verbs, every scope all, the client verbs.
        let theirs = SessionID(rawValue: "S-operator")
        _ = try await operatorClient.openLease(ControlLeaseOpen(sessionID: theirs, backend: .claudeCode))
        #expect(await Self.code { try await guest.sendInput(theirs, AgentInput(text: "x")) } == .clientNotApproved)
        #expect(await Self.code { _ = try await guest.stopSession(theirs) } == .clientNotApproved)
        #expect(await Self.code { _ = try await guest.sessionEvents(theirs) } == .clientNotApproved)
        #expect(
            await Self.code { _ = try await guest.openLease(ControlLeaseOpen(sessionID: theirs, backend: .codex)) }
                == .clientNotApproved)
        #expect(await Self.code { _ = try await guest.pairingRequests() } == .clientNotApproved)
        #expect(await Self.code { _ = try await guest.pairedDevices() } == .clientNotApproved)
        #expect(await Self.code { _ = try await guest.openPairingWindow() } == .clientNotApproved)
        #expect(await Self.code { _ = try await guest.sessions(scope: .all) } == .clientNotApproved)
        #expect(await Self.code { _ = try await guest.approvals(scope: .all) } == .clientNotApproved)
        #expect(await Self.code { _ = try await guest.clients() } == .clientNotApproved)
        // An unknown session is still an unknown session, not a refusal.
        #expect(
            await Self.code { try await guest.sendInput(SessionID(rawValue: "S-none"), AgentInput(text: "x")) }
                == .unknownSession)

        // The operator lists it and approves it; the open connection picks the rights up at once.
        let listed = try await operatorClient.clients()
        #expect(listed.map(\.name).contains("com.example.guest"))
        #expect(listed.first { $0.clientID == guestID }?.connections == 1)
        let approved = try await operatorClient.approveClient(
            guestID, rights: [.sessionsOwn, .sessionsAll, .pairingAdmin])
        #expect(approved.state == .approved)
        #expect(Set(try await guest.sessions(scope: .all).map(\.sessionID)) == [own, theirs])
        #expect(try await guest.sessions().map(\.sessionID) == [own])
        #expect(try await guest.pairedDevices().isEmpty)
        #expect(try await guest.stopSession(theirs))

        // The client verbs stay the daemon user's, even for an operator right on another uid.
        _ = try await operatorClient.approveClient(guestID, rights: [.operator])
        #expect(await Self.code { _ = try await guest.clients() } == .clientNotApproved)
        // Rights are checked by name.
        #expect(
            await Self.code { _ = try await operatorClient.approveClient(guestID, rights: ["sessions.everything"]) }
                == .invalidRequest)
    }

    @Test("revoke closes the client's connections, releases its leases and refuses its hello")
    func revoke() async throws {
        let peers = SwitchablePeerCredentials(Self.me)
        let (daemon, configuration, root) = Self.daemon(peers)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await daemon.start()
        defer { Task { await daemon.stop() } }

        let operatorClient = try await Self.connect(configuration, peers, as: Self.me, name: "org.example.operator")
        defer { operatorClient.close() }
        let first = try await Self.connect(configuration, peers, as: Self.guest, name: "com.example.guest")
        let second = try await Self.connect(configuration, peers, as: Self.guest, name: "com.example.guest")
        #expect(first.welcome.client?.clientID == second.welcome.client?.clientID)
        let session = SessionID(rawValue: "S-revoked")
        let lease = try await first.openLease(ControlLeaseOpen(sessionID: session, backend: .claudeCode))
        let token = try ToolEndpointLeaseCoding.decode(lease.lease).token
        #expect(await daemon.toolServer.session(forToken: token) == session)

        // An operator cannot lock itself out.
        let operatorID = try #require(operatorClient.welcome.client?.clientID)
        #expect(await Self.code { _ = try await operatorClient.revokeClient(operatorID) } == .invalidRequest)

        let revoked = try await operatorClient.revokeClient("com.example.guest")
        #expect(revoked.revoked)
        #expect(revoked.closedConnections == 2)
        #expect(revoked.releasedLeases == 1)
        #expect(await daemon.toolServer.session(forToken: token) == nil)
        #expect(try await operatorClient.sessions(scope: .all).first { $0.sessionID == session }?.state == .finished)
        await #expect(throws: HydrangeadControlClient.Failure.closed) { try await first.ping() }
        await #expect(throws: HydrangeadControlClient.Failure.closed) { try await second.ping() }
        #expect(
            await Self.code {
                _ = try await Self.connect(configuration, peers, as: Self.guest, name: "com.example.guest")
            } == .clientNotApproved)
        #expect(try await operatorClient.clients().first { $0.name == "com.example.guest" }?.state == .revoked)
        // Revoking again changes nothing.
        #expect(try await operatorClient.revokeClient("com.example.guest").revoked == false)

        // Approval lets it back in.
        _ = try await operatorClient.approveClient("com.example.guest")
        let back = try await Self.connect(configuration, peers, as: Self.guest, name: "com.example.guest")
        defer { back.close() }
        #expect(back.welcome.client?.state == .approved)
        #expect(back.welcome.client?.rights == [.sessionsOwn, .meshDispatch])
    }

    @Test("client records, approvals and the spent bootstrap survive a daemon restart")
    func restart() async throws {
        let peers = SwitchablePeerCredentials(Self.me)
        let (first, configuration, root) = Self.daemon(peers)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await first.start()
        let operatorClient = try await Self.connect(configuration, peers, as: Self.me, name: "org.example.operator")
        let guest = try await Self.connect(configuration, peers, as: Self.guest, name: "com.example.guest")
        let operatorID = try #require(operatorClient.welcome.client?.clientID)
        let guestID = try #require(guest.welcome.client?.clientID)
        _ = try await operatorClient.approveClient(guestID, rights: [.sessionsOwn, .meshView])
        guest.close()
        operatorClient.close()
        await first.stop()

        let file = (configuration.stateDirectory as NSString).appendingPathComponent("clients.json")
        let attributes = try FileManager.default.attributesOfItem(atPath: file)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        let second = HydrangeadDaemon(
            configuration: configuration, plugins: HydrangeadPluginRegistry(), peerCredentials: peers)
        try await second.start()
        defer { Task { await second.stop() } }
        let guestAgain = try await Self.connect(configuration, peers, as: Self.guest, name: "com.example.guest")
        defer { guestAgain.close() }
        #expect(guestAgain.welcome.client?.clientID == guestID)
        #expect(guestAgain.welcome.client?.state == .approved)
        #expect(guestAgain.welcome.client?.rights == [.sessionsOwn, .meshView])
        let operatorAgain = try await Self.connect(configuration, peers, as: Self.me, name: "org.example.operator")
        defer { operatorAgain.close() }
        #expect(operatorAgain.welcome.client?.clientID == operatorID)
        #expect(operatorAgain.welcome.client?.rights.contains(.operator) == true)
        // The bootstrap fired once, in the first run: a new named client is pending.
        let newcomer = try await Self.connect(configuration, peers, as: Self.me, name: "org.example.newcomer")
        defer { newcomer.close() }
        #expect(newcomer.welcome.client?.state == .pending)
        let listed = try await operatorAgain.clients()
        #expect(Array(listed.map(\.clientID).prefix(2)) == [operatorID, guestID])
        #expect(listed.first { $0.clientID == guestID }?.connections == 1)
    }

    @Test("a Team ID pin is refused where it cannot be checked, and an unverifiable pin refuses the hello")
    func teamIDPin() throws {
        let registry = HydrangeadClientRegistry(
            path: nil, daemonUID: 1000, verifyTeamID: { _, _ in false })
        let me = HydrangeadPeerCredentials(uid: 1000, gid: 1000)
        let other = HydrangeadPeerCredentials(uid: 2000, gid: 2000)
        let operatorInfo = try registry.admit(
            peer: me, declared: "org.example.operator", clientVersion: nil, executable: nil,
            connection: FakeClientConnection())
        let pinned = try registry.admit(
            peer: other, declared: "com.example.signed", clientVersion: nil, executable: nil,
            connection: FakeClientConnection())
        if HydrangeadCodeSignature.canVerify {
            _ = try registry.approve(pinned.clientID, rights: nil, teamID: "ABCDE12345", by: operatorInfo.clientID)
            do {
                _ = try registry.admit(
                    peer: other, declared: "com.example.signed", clientVersion: nil, executable: nil,
                    connection: FakeClientConnection())
                Issue.record("a connection failing its Team ID pin was admitted")
            } catch let error as ControlError {
                #expect(error.code == .clientNotApproved)
            }
        } else {
            do {
                _ = try registry.approve(pinned.clientID, rights: nil, teamID: "ABCDE12345", by: operatorInfo.clientID)
                Issue.record("a Team ID pin was accepted where it cannot be checked")
            } catch let error as ControlError {
                #expect(error.code == .invalidRequest)
            }
        }
        #expect(throws: ControlError.self) {
            _ = try registry.approve(pinned.clientID, rights: nil, teamID: "lowercase!", by: operatorInfo.clientID)
        }
    }

    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    static func bytes(_ hex: String) -> Data {
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16) ?? 0)
            index = next
        }
        return Data(bytes)
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func next() -> Int { lock.withLock { value += 1; return value } }
    }

}
