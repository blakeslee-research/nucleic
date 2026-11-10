import Foundation
import HydrangeadControl
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// The process on the other end of a control connection, as the kernel reports it.
public struct HydrangeadPeerCredentials: Sendable, Equatable {
    public var uid: UInt32
    /// The primary group.
    public var gid: UInt32
    /// Supplementary groups, where the platform reports them (Linux `SO_PEERGROUPS`, Darwin
    /// `xucred`).
    public var groups: [UInt32]
    public var pid: Int32?
    /// The peer's audit token (Darwin `LOCAL_PEERTOKEN`, 32 bytes): what a client entry's Team-ID
    /// pin is checked against (node tenancy T1). Absent elsewhere.
    public var auditToken: [UInt8]?

    public init(
        uid: UInt32, gid: UInt32, groups: [UInt32] = [], pid: Int32? = nil,
        auditToken: [UInt8]? = nil
    ) {
        self.uid = uid
        self.gid = gid
        self.groups = groups
        self.pid = pid
        self.auditToken = auditToken
    }
}

/// Where the listener learns a connection's peer. The system source reads the kernel's record;
/// tests substitute a fixed one to stand for another user.
public protocol HydrangeadPeerCredentialSource: Sendable {
    func credentials(ofConnectedSocket fd: Int32) -> HydrangeadPeerCredentials?
}

/// `SO_PEERCRED` (+ `SO_PEERGROUPS`) on Linux, `LOCAL_PEERCRED` (+ `LOCAL_PEERPID`) on Darwin.
public struct HydrangeadSystemPeerCredentials: HydrangeadPeerCredentialSource {
    public init() {}

    public func credentials(ofConnectedSocket fd: Int32) -> HydrangeadPeerCredentials? {
        #if os(Linux)
        // `struct ucred` is not imported by the Glibc module; its layout is fixed by the ABI.
        struct UCred {
            var pid: Int32 = 0
            var uid: UInt32 = 0
            var gid: UInt32 = 0
        }
        var cred = UCred()
        var length = socklen_t(MemoryLayout<UCred>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &cred, &length) == 0 else { return nil }
        var groups = [UInt32](repeating: 0, count: 256)
        var groupsLength = socklen_t(groups.count * MemoryLayout<UInt32>.size)
        let supplementary: [UInt32]
        if getsockopt(fd, SOL_SOCKET, SO_PEERGROUPS, &groups, &groupsLength) == 0 {
            supplementary = Array(groups.prefix(Int(groupsLength) / MemoryLayout<UInt32>.size))
        } else {
            supplementary = []
        }
        return HydrangeadPeerCredentials(
            uid: cred.uid, gid: cred.gid, groups: supplementary, pid: cred.pid)
        #elseif canImport(Darwin)
        // `struct xucred` (sys/ucred.h), read at SOL_LOCAL / LOCAL_PEERCRED.
        struct XUCred {
            var version: UInt32 = 0
            var uid: UInt32 = 0
            var ngroups: Int16 = 0
            var groups: (
                UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32,
                UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32
            ) = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        }
        let solLocal: Int32 = 0
        let localPeerCred: Int32 = 0x001
        let localPeerPID: Int32 = 0x002
        var cred = XUCred()
        var length = socklen_t(MemoryLayout<XUCred>.size)
        guard getsockopt(fd, solLocal, localPeerCred, &cred, &length) == 0 else { return nil }
        let count = max(0, min(Int(cred.ngroups), 16))
        let groups = withUnsafeBytes(of: cred.groups) { raw in
            Array(raw.bindMemory(to: UInt32.self).prefix(count))
        }
        var pid: Int32 = 0
        var pidLength = socklen_t(MemoryLayout<Int32>.size)
        let hasPID = getsockopt(fd, solLocal, localPeerPID, &pid, &pidLength) == 0
        // `audit_token_t` (eight 32-bit words) at LOCAL_PEERTOKEN, for the Team-ID pin (T1).
        let localPeerToken: Int32 = 0x006
        var token = [UInt8](repeating: 0, count: 32)
        var tokenLength = socklen_t(token.count)
        let hasToken = getsockopt(fd, solLocal, localPeerToken, &token, &tokenLength) == 0
            && tokenLength == 32
        // xucred's first group is the effective (primary) group.
        return HydrangeadPeerCredentials(
            uid: cred.uid, gid: groups.first ?? 0, groups: Array(groups.dropFirst()),
            pid: hasPID ? pid : nil, auditToken: hasToken ? token : nil)
        #else
        return nil
        #endif
    }
}

/// Who may use the control socket: the daemon's own user, or a member (primary or supplementary)
/// of a group the configuration allows. Everyone else gets `unauthorized` and a closed connection.
public struct HydrangeadControlAuthorizer: Sendable, Equatable {
    public var daemonUID: UInt32
    public var allowedGIDs: Set<UInt32>

    public init(daemonUID: UInt32, allowedGIDs: Set<UInt32> = []) {
        self.daemonUID = daemonUID
        self.allowedGIDs = allowedGIDs
    }

    /// The running process's user, and `groups` resolved by name or number. An unknown name throws.
    public static func system(allowedGroups groups: [String]) throws -> HydrangeadControlAuthorizer {
        HydrangeadControlAuthorizer(
            daemonUID: UInt32(geteuid()),
            allowedGIDs: Set(try groups.map { try Self.resolveGroup($0) }))
    }

    public static func resolveGroup(_ group: String) throws -> UInt32 {
        if let gid = UInt32(group) { return gid }
        guard let entry = getgrnam(group) else {
            throw HydrangeadConfigurationError.invalid("control.allowedGroups", group)
        }
        return UInt32(entry.pointee.gr_gid)
    }

    public func grant(_ peer: HydrangeadPeerCredentials) -> ControlGrant? {
        if peer.uid == daemonUID { return .sameUser }
        if allowedGIDs.contains(peer.gid) || !allowedGIDs.isDisjoint(with: peer.groups) {
            return .group
        }
        return nil
    }
}
