import Foundation
import HydrangeaProtocol

/// The environment layout in force when an event was recorded: what scope classification is a
/// function of (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §3.6). Scopes are stored on the event and
/// never recomputed, because paths and mounts differ per host.
public struct HydrangeaTraceLayout: Sendable, Hashable {
    public var environmentKind: HydrangeaTraceEnvironmentRef.Kind
    /// The session's canonical worktree, as the environment sees it.
    public var worktree: String?
    /// The repo's common git dir.
    public var gitDir: String?
    /// Every other writable host-shared mount (agent home, extra mounts).
    public var sharedMounts: [String]
    /// `address:port` of each host service the environment may reach (token proxy, approvals).
    public var hostServices: [String]
    /// Extra private subnets in CIDR form (the vmnet subnet), beyond the RFC ranges.
    public var privateSubnets: [String]

    public init(
        environmentKind: HydrangeaTraceEnvironmentRef.Kind, worktree: String? = nil,
        gitDir: String? = nil, sharedMounts: [String] = [], hostServices: [String] = [],
        privateSubnets: [String] = []
    ) {
        self.environmentKind = environmentKind
        self.worktree = worktree
        self.gitDir = gitDir
        self.sharedMounts = sharedMounts
        self.hostServices = hostServices
        self.privateSubnets = privateSubnets
    }
}

/// Pure scope classifiers (§3.6).
public enum HydrangeaTraceScopes {
    public typealias FileScope = HydrangeaTraceFileWrite.Scope
    public typealias NetworkScope = HydrangeaTraceNetworkConnect.Scope
    public typealias Family = HydrangeaTraceNetworkConnect.Family

    // MARK: Files

    /// Where `path` lies. The most specific root wins, so a git dir nested in the worktree (a root
    /// checkout's `.git`) still reads as `gitDir`. A path under no root is `host` for a host-side
    /// environment and `containerLocal` for any other (its own rootfs, gone with it). With no
    /// layout, or a relative path, the answer is `unknown`.
    public static func fileScope(path: String, layout: HydrangeaTraceLayout?) -> FileScope {
        guard let layout, path.hasPrefix("/") else { return .unknown }
        var best: (length: Int, scope: FileScope)?
        func consider(_ root: String?, _ scope: FileScope) {
            guard let root, isUnder(path, root) else { return }
            let length = components(root).count
            if best == nil || length > best!.length { best = (length, scope) }
        }
        consider(layout.worktree, .worktree)
        consider(layout.gitDir, .gitDir)
        for mount in layout.sharedMounts { consider(mount, .sharedMount) }
        if let best { return best.scope }
        return layout.environmentKind == .host ? .host : .containerLocal
    }

    /// Componentwise prefix: `/a/b` is under `/a` but `/ab` is not.
    public static func isUnder(_ path: String, _ root: String) -> Bool {
        let rootParts = components(root)
        let pathParts = components(path)
        return pathParts.count >= rootParts.count && Array(pathParts.prefix(rootParts.count)) == rootParts
    }

    static func components(_ path: String) -> [Substring] {
        path.split(separator: "/", omittingEmptySubsequences: true).filter { $0 != "." }
    }

    // MARK: Network

    /// A kernel connect's formatted address (`tcp4 1.2.3.4:443`, `tcp6 [::1]:443`, `udp4 1.2.3.4:53`,
    /// `udp6 [::1]:53`, `unix`, `unix /path`, `af=N`) as its parts.
    public static func parseConnect(
        _ text: String
    ) -> (family: Family, address: String?, port: Int?) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let parts = trimmed.split(separator: " ", maxSplits: 1).map(String.init)
        guard let head = parts.first else { return (.other, nil, nil) }
        let rest = parts.count > 1 ? parts[1] : nil
        switch head {
        case "tcp4", "udp4":
            let family: Family = head == "udp4" ? .udp4 : .tcp4
            guard let rest, let colon = rest.lastIndex(of: ":") else { return (family, rest, nil) }
            return (family, String(rest[..<colon]), Int(rest[rest.index(after: colon)...]))
        case "tcp6", "udp6":
            let family: Family = head == "udp6" ? .udp6 : .tcp6
            guard let rest else { return (family, nil, nil) }
            if rest.hasPrefix("["), let close = rest.firstIndex(of: "]") {
                let address = String(rest[rest.index(after: rest.startIndex)..<close])
                let after = rest[rest.index(after: close)...]
                let port = after.hasPrefix(":") ? Int(after.dropFirst()) : nil
                return (family, address, port)
            }
            return (family, rest, nil)
        case "unix":
            return (.unix, rest, nil)
        default:
            return (.other, trimmed.isEmpty ? nil : trimmed, nil)
        }
    }

    /// Where a connect went. An address that does not parse is `unknown`.
    public static func networkScope(
        family: Family, address: String?, port: Int?, layout: HydrangeaTraceLayout?
    ) -> NetworkScope {
        if family == .unix { return .unix }
        guard let address, let ip = IPAddress(address) else { return .unknown }
        if ip.isLoopback { return .loopback }
        if let layout, let port {
            let spelled = ip.isV4 ? "\(address):\(port)" : "[\(address)]:\(port)"
            if layout.hostServices.contains(spelled)
                || layout.hostServices.contains("\(address):\(port)")
            {
                return .hostService
            }
        }
        if ip.isPrivate { return .privateNetwork }
        for subnet in layout?.privateSubnets ?? [] where ip.isIn(cidr: subnet) {
            return .privateNetwork
        }
        return .internet
    }
}

/// A parsed IPv4 or IPv6 address, as 16 bytes (IPv4 as IPv4-mapped IPv6).
struct IPAddress: Hashable {
    let bytes: [UInt8]
    let isV4: Bool

    init?(_ text: String) {
        var text = text
        if let percent = text.firstIndex(of: "%") { text = String(text[..<percent]) }  // zone id
        if let v4 = Self.parseV4(text) {
            bytes = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF] + v4
            isV4 = true
        } else if let v6 = Self.parseV6(text) {
            bytes = v6
            isV4 = Array(v6.prefix(12)) == [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF]
        } else {
            return nil
        }
    }

    private var v4: [UInt8] { Array(bytes.suffix(4)) }

    var isLoopback: Bool {
        if isV4 { return v4[0] == 127 || v4 == [0, 0, 0, 0] }
        return bytes == [UInt8](repeating: 0, count: 15) + [1]
            || bytes == [UInt8](repeating: 0, count: 16)
    }

    var isPrivate: Bool {
        if isV4 {
            let a = v4[0], b = v4[1]
            return a == 10
                || (a == 172 && (16...31).contains(b))
                || (a == 192 && b == 168)
                || (a == 169 && b == 254)  // link-local
                || (a == 100 && (64...127).contains(b))  // shared address space (CGNAT, tailnets)
        }
        return (bytes[0] & 0xFE) == 0xFC  // ULA fc00::/7
            || (bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80)  // link-local fe80::/10
    }

    func isIn(cidr: String) -> Bool {
        let parts = cidr.split(separator: "/", maxSplits: 1)
        guard let base = IPAddress(String(parts[0])), base.isV4 == isV4 else { return false }
        let width = isV4 ? 32 : 128
        let prefix = parts.count > 1 ? (Int(parts[1]) ?? width) : width
        let bits = (isV4 ? 96 : 0) + min(max(prefix, 0), width)
        for bit in 0..<bits {
            let byte = bit / 8
            let mask = UInt8(0x80) >> UInt8(bit % 8)
            if bytes[byte] & mask != base.bytes[byte] & mask { return false }
        }
        return true
    }

    private static func parseV4(_ text: String) -> [UInt8]? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var out: [UInt8] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy(\.isASCIIDigit),
                let value = UInt8(part)
            else { return nil }
            out.append(value)
        }
        return out
    }

    private static func parseV6(_ text: String) -> [UInt8]? {
        guard text.contains(":") else { return nil }
        let halves = text.components(separatedBy: "::")
        guard halves.count <= 2 else { return nil }
        func groups(_ part: String) -> [UInt8]? {
            if part.isEmpty { return [] }
            var out: [UInt8] = []
            let fields = part.split(separator: ":", omittingEmptySubsequences: false)
            for (offset, field) in fields.enumerated() {
                if offset == fields.count - 1, field.contains(".") {
                    guard let v4 = parseV4(String(field)) else { return nil }
                    out += v4
                    continue
                }
                guard !field.isEmpty, field.count <= 4, let value = UInt16(field, radix: 16)
                else { return nil }
                out += [UInt8(value >> 8), UInt8(value & 0xFF)]
            }
            return out
        }
        guard let head = groups(halves[0]) else { return nil }
        if halves.count == 1 { return head.count == 16 ? head : nil }
        guard let tail = groups(halves[1]), head.count + tail.count < 16 else { return nil }
        return head + [UInt8](repeating: 0, count: 16 - head.count - tail.count) + tail
    }
}

extension Character {
    fileprivate var isASCIIDigit: Bool { ("0"..."9").contains(self) }
}
