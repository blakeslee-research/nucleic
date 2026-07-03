import Foundation
import NucleicProtocol
import NucleicTailnet

/// The tailnet listener speaks the host transport seam natively (`start()` yields accepted
/// `FrameChannel`s, `stop()` winds down); the conformance lives here because `SyncListener`
/// is host-only while `NucleicTailnet` also compiles for the phone.
extension TailnetListener: SyncListener {}

/// Host-side transport selection + embedded-node configuration for the sync server
/// (Settings ▸ Remote ▸ Connection; SYNC_PROTOCOL §3). Mirrors `PushRelayConfig.resolve`:
/// env var first (scripted runs), then the defaults key the Settings picker writes.
public enum SyncTransportSetting {
    /// Settings picker storage: `lan` | `tailnet` | `relay` (`SyncTransportHint` raw values).
    public static let defaultsKey = "nucleic.sync.transport"
    public static let envKey = "NUCLEIC_SYNC_TRANSPORT"

    /// The tailnet listener's fixed port. Unlike LAN (OS-assigned, carried in the QR
    /// because it changes), a tailnet port has no collision pressure — the IP is private to
    /// the user's tailnet — and staying fixed keeps a phone's stored hint valid forever.
    public static let tailnetPort: UInt16 = 43_753

    public static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard
    ) -> SyncTransportHint {
        let raw = environment[envKey] ?? defaults.string(forKey: defaultsKey)
        return raw.flatMap(SyncTransportHint.init(rawValue:)) ?? .lan
    }

    /// This Mac's embedded-node config. The state directory is the node's identity on the
    /// tailnet — per release channel, so a beta and a local dev build don't fight over one
    /// registration — and the auth key comes from the Keychain (`TailnetAuthStore`), needed
    /// only until that state exists.
    public static func nodeConfig(hostName: String) -> TailnetConfig {
        TailnetConfig(
            hostName: tailnetHostName(hostName),
            stateDirectory: stateDirectory,
            authKey: TailnetAuthStore.loadAuthKey())
    }

    private static var stateDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Nucleic", isDirectory: true)
            .appendingPathComponent("tailnet\(channelSuffix)", isDirectory: true)
    }

    /// The node name in the tailnet admin console: "nucleic-<mac-name>", DNS-label-safe,
    /// with the channel suffix separating a beta's node from a dev build's.
    static func tailnetHostName(_ hostName: String) -> String {
        TailnetConfig.nodeName(for: hostName, suffix: channelSuffix)
    }

    /// Same channel → suffix mapping as `ContainerManager`'s container names (Package.swift
    /// defines), so every per-channel artifact reads consistently.
    private static var channelSuffix: String {
        #if NUCLEIC_STABLE
        ""
        #elseif NUCLEIC_RC
        "-rc"
        #elseif NUCLEIC_BETA
        "-beta"
        #elseif NUCLEIC_CANARY
        "-canary"
        #else
        "-local"
        #endif
    }
}
