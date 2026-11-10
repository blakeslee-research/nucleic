import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
#if os(macOS) && canImport(Security)
import Security
#endif

/// The executable behind a connected peer, where the platform names it (node tenancy §3.2, T1).
/// Telemetry for the registry and the log only: a pid can be reused and `/proc/<pid>/exe` read
/// after the fact names whatever holds the pid then, so nothing is ever decided on it.
enum HydrangeadPeerExecutable {
    static func path(pid: Int32?) -> String? {
        guard let pid, pid > 0 else { return nil }
        #if os(Linux)
        // Linux's PATH_MAX, plus the terminator readlink does not write.
        var buffer = [CChar](repeating: 0, count: 4097)
        let count = readlink("/proc/\(pid)/exe", &buffer, buffer.count - 1)
        guard count > 0 else { return nil }
        return String(decoding: buffer.prefix(count).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        #else
        return nil
        #endif
    }
}

/// The Darwin Team-ID pin (§3.2): a client entry that pins a Team ID admits a connection only when
/// the peer's code signature, found through its audit token (`LOCAL_PEERTOKEN`), satisfies
/// `anchor apple generic and certificate leaf[subject.OU] = "<TEAMID>"`. Elsewhere nothing can be
/// checked, so a pin is refused at approval and an imported one never verifies (fail closed).
enum HydrangeadCodeSignature {
    #if os(macOS) && canImport(Security)
    static let canVerify = true
    #else
    static let canVerify = false
    #endif

    static func peer(_ peer: HydrangeadPeerCredentials, carriesTeamID teamID: String) -> Bool {
        #if os(macOS) && canImport(Security)
        guard let token = peer.auditToken, token.count == 32,
            teamID.utf8.count == 10,
            teamID.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) })
        else { return false }
        let attributes = [kSecGuestAttributeAudit as String: Data(token)] as CFDictionary
        var guest: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, SecCSFlags(), &guest) == errSecSuccess,
            let guest
        else { return false }
        var requirement: SecRequirement?
        let text = "anchor apple generic and certificate leaf[subject.OU] = \"\(teamID)\""
        guard SecRequirementCreateWithString(text as CFString, SecCSFlags(), &requirement) == errSecSuccess,
            let requirement
        else { return false }
        return SecCodeCheckValidity(guest, SecCSFlags(), requirement) == errSecSuccess
        #else
        return false
        #endif
    }
}
