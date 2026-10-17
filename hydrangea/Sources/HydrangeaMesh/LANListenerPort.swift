import Foundation

/// The LAN listener's fixed port per coexisting release channel, shared by the Network.framework
/// listener (`LANListener`) and the NIO one (`NIOLANListener`) so both platforms bind the same
/// port for the same build.
public enum LANListenerPort {
    /// The Package.swift `NUCLEIC_*` define is the same build identity used for bundle/container
    /// separation, so stable, rc, beta, canary, and local builds do not contend with each other.
    /// Tailnet uses 43753; keep this range separate.
    public static var channelPreferred: UInt16 {
        #if NUCLEIC_STABLE
        43_760
        #elseif NUCLEIC_RC
        43_761
        #elseif NUCLEIC_BETA
        43_762
        #elseif NUCLEIC_CANARY
        43_763
        #else
        43_764
        #endif
    }
}
