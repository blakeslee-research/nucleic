#if os(Linux)
import Containerization
import ContainerizationExtras
import Foundation

/// A vendored network `Interface` cloud-hypervisor can attach: the guest side (address, gateway,
/// MAC, which `LinuxContainer` configures through the agent) plus the `vm.create` device for it.
public protocol CloudHypervisorInterface: Interface {
    var netConfig: CloudHypervisorVMConfig.Net { get }
}

/// A TAP device on the host bridge (C1 plan §4.2, "Networking").
public struct MicroVMTapInterface: CloudHypervisorInterface {
    public let tap: String
    public let ipv4Address: CIDRv4
    public let ipv4Gateway: IPv4Address?
    public let macAddress: MACAddress?

    public init(tap: String, ipv4Address: CIDRv4, ipv4Gateway: IPv4Address?, macAddress: MACAddress?) {
        self.tap = tap
        self.ipv4Address = ipv4Address
        self.ipv4Gateway = ipv4Gateway
        self.macAddress = macAddress
    }

    public var netConfig: CloudHypervisorVMConfig.Net {
        .init(tap: tap, mac: macAddress?.description)
    }
}

/// One container's network: the interface, the address the guest reaches the host at, and its
/// resolvers.
public struct MicroVMNetworkAttachment: Sendable {
    public let interface: any CloudHypervisorInterface
    public let hostGateway: String
    public let nameservers: [String]

    public init(interface: any CloudHypervisorInterface, hostGateway: String, nameservers: [String]) {
        self.interface = interface
        self.hostGateway = hostGateway
        self.nameservers = nameservers
    }
}

/// Gives each microVM its network and takes it back. `nil` in the engine's configuration means no
/// network device at all (the guest has loopback only).
public protocol MicroVMNetworkProvider: Sendable {
    func attach(_ name: String) async throws -> MicroVMNetworkAttachment
    func detach(_ name: String) async
    /// Drop every attachment and the shared state (the engine's `resetNetwork`).
    func reset() async
}

/// A short host command, injectable so network setup is testable without `CAP_NET_ADMIN`.
public protocol MicroVMCommandRunning: Sendable {
    func run(_ binary: String, _ arguments: [String]) -> (status: Int32, output: String)
}

public struct MicroVMHostCommands: MicroVMCommandRunning {
    public init() {}
    public func run(_ binary: String, _ arguments: [String]) -> (status: Int32, output: String) {
        (try? HostKernelCommand.run(binary, arguments)) ?? (-1, "\(binary) is not installed")
    }
}

/// TAP devices on one host bridge with nftables masquerade, the plan's rootful mode: the daemon
/// holds `CAP_NET_ADMIN` (systemd `AmbientCapabilities=`). Addresses come from one IPv4 /24; the
/// bridge holds `.1`, which is each guest's gateway and, by default, its resolver (the daemon runs a
/// forwarder there; C3's resolver shim forwards to it unchanged).
public actor MicroVMBridgeNetwork: MicroVMNetworkProvider {
    public struct Configuration: Sendable, Equatable {
        public var bridge: String
        /// The first three octets of the /24, e.g. `172.31.250`.
        public var subnetPrefix: String
        public var tapPrefix: String
        /// Who may open the TAP (`ip tuntap … user`): the cloud-hypervisor process's uid.
        public var tapOwner: UInt32?
        public var masquerade: Bool
        /// `nil` = the bridge address.
        public var nameservers: [String]?

        public init(
            bridge: String = "hgbr0", subnetPrefix: String = "172.31.250", tapPrefix: String = "hgtap",
            tapOwner: UInt32? = nil, masquerade: Bool = true, nameservers: [String]? = nil
        ) {
            self.bridge = bridge
            self.subnetPrefix = subnetPrefix
            self.tapPrefix = tapPrefix
            self.tapOwner = tapOwner
            self.masquerade = masquerade
            self.nameservers = nameservers
        }

        public var gateway: String { subnetPrefix + ".1" }
    }

    public let configuration: Configuration
    private let commands: any MicroVMCommandRunning
    private var bridgeReady = false
    /// Host octet (2…254) by container name.
    private var leases: [String: Int] = [:]

    public init(configuration: Configuration = .init(), commands: any MicroVMCommandRunning = MicroVMHostCommands()) {
        self.configuration = configuration
        self.commands = commands
    }

    public func attach(_ name: String) async throws -> MicroVMNetworkAttachment {
        try ensureBridge()
        if let octet = leases[name] { removeTap(octet) }
        guard let octet = leases[name] ?? (2...254).first(where: { !leases.values.contains($0) }) else {
            throw MicroVMError.network("the \(configuration.subnetPrefix).0/24 microVM subnet is full")
        }
        let tap = tapName(octet)
        var add = ["tuntap", "add", "dev", tap, "mode", "tap"]
        if let owner = configuration.tapOwner { add += ["user", "\(owner)"] }
        try check("ip", add)
        do {
            try check("ip", ["link", "set", tap, "master", configuration.bridge])
            try check("ip", ["link", "set", tap, "up"])
        } catch {
            removeTap(octet)
            throw error
        }
        leases[name] = octet
        let address = try CIDRv4("\(configuration.subnetPrefix).\(octet)/24")
        let gateway = try IPv4Address(configuration.gateway)
        let interface = MicroVMTapInterface(
            tap: tap, ipv4Address: address, ipv4Gateway: gateway, macAddress: Self.mac(octet: octet))
        return MicroVMNetworkAttachment(
            interface: interface, hostGateway: configuration.gateway,
            nameservers: configuration.nameservers ?? [configuration.gateway])
    }

    public func detach(_ name: String) async {
        guard let octet = leases.removeValue(forKey: name) else { return }
        removeTap(octet)
    }

    public func reset() async {
        for octet in leases.values { removeTap(octet) }
        leases = [:]
        if configuration.masquerade {
            _ = commands.run("nft", ["delete", "table", "ip", Self.nftTable])
        }
        _ = commands.run("ip", ["link", "del", configuration.bridge])
        bridgeReady = false
    }

    static let nftTable = "hydrangea_microvm"

    /// Locally administered, unicast, stable per address.
    static func mac(octet: Int) -> MACAddress {
        MACAddress(0x02_68_67_00_00_00 | UInt64(octet))
    }

    func tapName(_ octet: Int) -> String { "\(configuration.tapPrefix)\(octet)" }

    private func removeTap(_ octet: Int) {
        _ = commands.run("ip", ["link", "del", tapName(octet)])
    }

    private func ensureBridge() throws {
        guard !bridgeReady else { return }
        let bridge = configuration.bridge
        if commands.run("ip", ["link", "show", bridge]).status != 0 {
            try check("ip", ["link", "add", "name", bridge, "type", "bridge"])
            try check("ip", ["addr", "add", configuration.gateway + "/24", "dev", bridge])
        }
        try check("ip", ["link", "set", bridge, "up"])
        if configuration.masquerade {
            let subnet = configuration.subnetPrefix + ".0/24"
            _ = commands.run("nft", ["delete", "table", "ip", Self.nftTable])
            try check("nft", ["add", "table", "ip", Self.nftTable])
            try check("nft", [
                "add", "chain", "ip", Self.nftTable, "postrouting",
                "{ type nat hook postrouting priority 100 ; }",
            ])
            try check("nft", [
                "add", "rule", "ip", Self.nftTable, "postrouting", "ip", "saddr", subnet, "oifname",
                "!=", bridge, "masquerade",
            ])
            try check("sysctl", ["-w", "net.ipv4.ip_forward=1"])
        }
        bridgeReady = true
    }

    private func check(_ binary: String, _ arguments: [String]) throws {
        let result = commands.run(binary, arguments)
        guard result.status == 0 else {
            throw MicroVMError.network(
                "\(binary) \(arguments.joined(separator: " ")): \(result.output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }
}
#endif
