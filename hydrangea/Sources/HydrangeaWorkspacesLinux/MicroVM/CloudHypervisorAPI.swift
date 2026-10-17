#if os(Linux)
import Foundation
import Glibc

/// The subset of cloud-hypervisor's `VmConfig` (its REST API's `vm.create` body) the microVM engine
/// sends (C1 plan §4.2, slice L2). Field names are the API's own snake_case; `nil` fields are left
/// out so cloud-hypervisor applies its defaults.
public struct CloudHypervisorVMConfig: Codable, Sendable, Equatable {
    public struct CPUs: Codable, Sendable, Equatable {
        public var bootVCPUs: Int
        public var maxVCPUs: Int
        enum CodingKeys: String, CodingKey {
            case bootVCPUs = "boot_vcpus"
            case maxVCPUs = "max_vcpus"
        }
        public init(bootVCPUs: Int, maxVCPUs: Int) {
            self.bootVCPUs = bootVCPUs
            self.maxVCPUs = maxVCPUs
        }
    }

    public struct Memory: Codable, Sendable, Equatable {
        public var size: UInt64
        /// virtio-fs needs the guest memory shared with the vhost-user backend.
        public var shared: Bool
        public init(size: UInt64, shared: Bool) {
            self.size = size
            self.shared = shared
        }
    }

    /// Direct kernel boot.
    public struct Payload: Codable, Sendable, Equatable {
        public var kernel: String
        public var cmdline: String
        public var initramfs: String?
        public init(kernel: String, cmdline: String, initramfs: String? = nil) {
            self.kernel = kernel
            self.cmdline = cmdline
            self.initramfs = initramfs
        }
    }

    public struct Disk: Codable, Sendable, Equatable {
        public var path: String
        public var readonly: Bool
        public var id: String?
        public init(path: String, readonly: Bool, id: String? = nil) {
            self.path = path
            self.readonly = readonly
            self.id = id
        }
    }

    /// One virtio-fs device served by a `virtiofsd` on `socket`.
    public struct FileSystem: Codable, Sendable, Equatable {
        public var tag: String
        public var socket: String
        public var numQueues: Int
        public var queueSize: Int
        public var id: String?
        enum CodingKeys: String, CodingKey {
            case tag, socket, id
            case numQueues = "num_queues"
            case queueSize = "queue_size"
        }
        public init(tag: String, socket: String, numQueues: Int = 1, queueSize: Int = 1024, id: String? = nil) {
            self.tag = tag
            self.socket = socket
            self.numQueues = numQueues
            self.queueSize = queueSize
            self.id = id
        }
    }

    /// A TAP device (`tap`), or a vhost-user backend such as `passt --vhost-user` (`vhostSocket`).
    public struct Net: Codable, Sendable, Equatable {
        public var tap: String?
        public var mac: String?
        public var vhostUser: Bool?
        public var vhostSocket: String?
        public var vhostMode: String?
        public var id: String?
        enum CodingKeys: String, CodingKey {
            case tap, mac, id
            case vhostUser = "vhost_user"
            case vhostSocket = "vhost_socket"
            case vhostMode = "vhost_mode"
        }
        public init(
            tap: String? = nil, mac: String? = nil, vhostUser: Bool? = nil,
            vhostSocket: String? = nil, vhostMode: String? = nil, id: String? = nil
        ) {
            self.tap = tap
            self.mac = mac
            self.vhostUser = vhostUser
            self.vhostSocket = vhostSocket
            self.vhostMode = vhostMode
            self.id = id
        }
    }

    /// Hybrid vsock: the device is backed by a host Unix socket, not `/dev/vhost-vsock`.
    public struct Vsock: Codable, Sendable, Equatable {
        public var cid: UInt32
        public var socket: String
        public var id: String?
        public init(cid: UInt32, socket: String, id: String? = nil) {
            self.cid = cid
            self.socket = socket
            self.id = id
        }
    }

    public struct Balloon: Codable, Sendable, Equatable {
        public var size: UInt64
        public var deflateOnOOM: Bool
        public var freePageReporting: Bool
        enum CodingKeys: String, CodingKey {
            case size
            case deflateOnOOM = "deflate_on_oom"
            case freePageReporting = "free_page_reporting"
        }
        public init(size: UInt64, deflateOnOOM: Bool = true, freePageReporting: Bool = true) {
            self.size = size
            self.deflateOnOOM = deflateOnOOM
            self.freePageReporting = freePageReporting
        }
    }

    /// The serial port or the virtio console: `mode` is `Off`, `Null`, `File` (with `file`), `Pty`
    /// or `Tty`.
    public struct Console: Codable, Sendable, Equatable {
        public var mode: String
        public var file: String?
        public init(mode: String, file: String? = nil) {
            self.mode = mode
            self.file = file
        }
        public static let off = Console(mode: "Off")
        public static let null = Console(mode: "Null")
        public static func file(_ path: String) -> Console { Console(mode: "File", file: path) }
    }

    public struct RNG: Codable, Sendable, Equatable {
        public var src: String
        public init(src: String = "/dev/urandom") { self.src = src }
    }

    public var cpus: CPUs
    public var memory: Memory
    public var payload: Payload
    public var disks: [Disk]?
    public var fs: [FileSystem]?
    public var net: [Net]?
    public var vsock: Vsock?
    public var balloon: Balloon?
    public var serial: Console?
    public var console: Console?
    public var rng: RNG?

    public init(
        cpus: CPUs, memory: Memory, payload: Payload, disks: [Disk]? = nil,
        fs: [FileSystem]? = nil, net: [Net]? = nil, vsock: Vsock? = nil, balloon: Balloon? = nil,
        serial: Console? = nil, console: Console? = nil, rng: RNG? = nil
    ) {
        self.cpus = cpus
        self.memory = memory
        self.payload = payload
        self.disks = disks
        self.fs = fs
        self.net = net
        self.vsock = vsock
        self.balloon = balloon
        self.serial = serial
        self.console = console
        self.rng = rng
    }

    /// The request body: sorted keys, so the bytes are stable.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}

/// `vm.info`'s answer, as much of it as the engine reads.
public struct CloudHypervisorVMInfo: Decodable, Sendable, Equatable {
    /// `Created`, `Running`, `Shutdown`, `Paused` or `BreakPoint`.
    public let state: String
    public let memoryActualSize: UInt64?
    enum CodingKeys: String, CodingKey {
        case state
        case memoryActualSize = "memory_actual_size"
    }
}

/// `vmm.ping`'s answer.
public struct CloudHypervisorPing: Decodable, Sendable, Equatable {
    public let version: String
    public let pid: Int32?
}

public enum CloudHypervisorAPIError: Error, Equatable, CustomStringConvertible {
    /// The API socket could not be reached or the exchange broke off.
    case unreachable(String)
    /// The VMM answered with a non-success status; cloud-hypervisor puts its error chain in the body.
    case status(code: Int, endpoint: String, body: String)
    case malformedResponse(String)

    public var description: String {
        switch self {
        case .unreachable(let why): return "cloud-hypervisor API unreachable: \(why)"
        case .status(let code, let endpoint, let body):
            return "cloud-hypervisor \(endpoint) failed (\(code)): \(body)"
        case .malformedResponse(let why): return "cloud-hypervisor answered malformed HTTP: \(why)"
        }
    }
}

/// cloud-hypervisor's REST API over its `--api-socket` (HTTP/1.1 on a Unix socket, under
/// `/api/v1/`). One connection per request, bounded by `timeout`. Blocking, like every other short
/// host call in this target; each call is a local round trip.
public struct CloudHypervisorAPIClient: Sendable {
    public let socketPath: String
    public let timeout: Duration

    public init(socketPath: String, timeout: Duration = .seconds(10)) {
        self.socketPath = socketPath
        self.timeout = timeout
    }

    public func ping() throws -> CloudHypervisorPing {
        try decode(CloudHypervisorPing.self, request("GET", "vmm.ping"), "vmm.ping")
    }

    public func create(_ config: CloudHypervisorVMConfig) throws {
        _ = try request("PUT", "vm.create", body: config.encoded())
    }

    public func boot() throws { _ = try request("PUT", "vm.boot") }
    public func shutdown() throws { _ = try request("PUT", "vm.shutdown") }
    public func delete() throws { _ = try request("PUT", "vm.delete") }
    public func pause() throws { _ = try request("PUT", "vm.pause") }
    public func resume() throws { _ = try request("PUT", "vm.resume") }
    /// Ends the cloud-hypervisor process itself.
    public func shutdownVMM() throws { _ = try request("PUT", "vmm.shutdown") }

    public func info() throws -> CloudHypervisorVMInfo {
        try decode(CloudHypervisorVMInfo.self, request("GET", "vm.info"), "vm.info")
    }

    /// Hotplug one virtio-fs device.
    public func addFileSystem(_ fs: CloudHypervisorVMConfig.FileSystem) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        _ = try request("PUT", "vm.add-fs", body: encoder.encode(fs))
    }

    public func removeDevice(id: String) throws {
        _ = try request("PUT", "vm.remove-device", body: Data(#"{"id":"\#(id)"}"#.utf8))
    }

    private func decode<T: Decodable>(_ type: T.Type, _ body: Data, _ endpoint: String) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: body)
        } catch {
            throw CloudHypervisorAPIError.malformedResponse(
                "\(endpoint): \(String(decoding: body, as: UTF8.self))")
        }
    }

    /// One exchange: the response body on a 2xx status, else `.status`.
    func request(_ method: String, _ endpoint: String, body: Data? = nil) throws -> Data {
        let fd = try UnixSocket.connect(socketPath, timeout: timeout)
        defer { close(fd) }
        var head = "\(method) /api/v1/\(endpoint) HTTP/1.1\r\nHost: localhost\r\nAccept: */*\r\n"
        if let body {
            head += "Content-Type: application/json\r\nContent-Length: \(body.count)\r\n"
        } else if method == "PUT" {
            head += "Content-Length: 0\r\n"
        }
        head += "\r\n"
        var bytes = Data(head.utf8)
        if let body { bytes.append(body) }
        try UnixSocket.writeAll(fd, bytes)
        let response = try HTTPResponseReader.read(fd)
        guard (200..<300).contains(response.status) else {
            throw CloudHypervisorAPIError.status(
                code: response.status, endpoint: endpoint,
                body: String(decoding: response.body, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return response.body
    }
}

/// A minimal HTTP/1.1 response reader: the status line, `Content-Length` (absent means an empty
/// body, as on cloud-hypervisor's 204s) or chunked transfer coding. The connection stays open on
/// keep-alive, so the reader never waits for EOF when a length is known.
enum HTTPResponseReader {
    struct Response {
        let status: Int
        let headers: [String: String]
        let body: Data
    }

    static func read(_ fd: Int32) throws -> Response {
        var buffer = Data()
        var headerEnd: Range<Data.Index>?
        while headerEnd == nil {
            let chunk = try UnixSocket.readSome(fd)
            if chunk.isEmpty {
                throw CloudHypervisorAPIError.malformedResponse("connection closed before headers")
            }
            buffer.append(chunk)
            headerEnd = buffer.range(of: Data("\r\n\r\n".utf8))
        }
        let headText = String(decoding: buffer[..<headerEnd!.lowerBound], as: UTF8.self)
        var lines = headText.components(separatedBy: "\r\n")
        let statusLine = lines.removeFirst().split(separator: " ", maxSplits: 2)
        guard statusLine.count >= 2, statusLine[0].hasPrefix("HTTP/"), let status = Int(statusLine[1])
        else { throw CloudHypervisorAPIError.malformedResponse("status line \(headText.prefix(80))") }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...]
                .trimmingCharacters(in: .whitespaces)
        }
        var body = Data(buffer[headerEnd!.upperBound...])
        if headers["transfer-encoding"]?.lowercased() == "chunked" {
            return Response(status: status, headers: headers, body: try dechunk(body, fd))
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        while body.count < length {
            let chunk = try UnixSocket.readSome(fd)
            if chunk.isEmpty { break }
            body.append(chunk)
        }
        return Response(status: status, headers: headers, body: body.prefix(length))
    }

    private static func dechunk(_ initial: Data, _ fd: Int32) throws -> Data {
        var pending = initial
        var body = Data()
        func line() throws -> String {
            while pending.range(of: Data("\r\n".utf8)) == nil {
                let chunk = try UnixSocket.readSome(fd)
                if chunk.isEmpty { throw CloudHypervisorAPIError.malformedResponse("truncated chunk") }
                pending.append(chunk)
            }
            let range = pending.range(of: Data("\r\n".utf8))!
            let text = String(decoding: pending[..<range.lowerBound], as: UTF8.self)
            pending = Data(pending[range.upperBound...])
            return text
        }
        while true {
            guard let size = Int(try line().split(separator: ";")[0], radix: 16) else {
                throw CloudHypervisorAPIError.malformedResponse("chunk size")
            }
            if size == 0 { return body }
            while pending.count < size + 2 {
                let chunk = try UnixSocket.readSome(fd)
                if chunk.isEmpty { throw CloudHypervisorAPIError.malformedResponse("truncated chunk") }
                pending.append(chunk)
            }
            body.append(pending.prefix(size))
            pending = Data(pending.dropFirst(size + 2))
        }
    }
}

/// Blocking `AF_UNIX` stream helpers shared by the API client and hybrid vsock.
enum UnixSocket {
    static func address(_ path: String) throws -> (sockaddr_un, socklen_t) {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < capacity else {
            throw CloudHypervisorAPIError.unreachable("socket path too long (\(bytes.count) bytes): \(path)")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return (address, socklen_t(MemoryLayout<sockaddr_un>.size))
    }

    /// A connected, blocking descriptor with `timeout` on every read and write.
    static func connect(_ path: String, timeout: Duration) throws -> Int32 {
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0)
        guard fd >= 0 else { throw CloudHypervisorAPIError.unreachable("socket: \(errnoText())") }
        setTimeout(fd, timeout)
        var (address, length) = try address(path)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Glibc.connect(fd, $0, length) }
        }
        guard result == 0 else {
            let why = errnoText()
            close(fd)
            throw CloudHypervisorAPIError.unreachable("connect \(path): \(why)")
        }
        return fd
    }

    static func setTimeout(_ fd: Int32, _ timeout: Duration) {
        let seconds = timeout.components.seconds
        var value = timeval(
            tv_sec: Int(seconds), tv_usec: Int(timeout.components.attoseconds / 1_000_000_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
    }

    static func clearTimeout(_ fd: Int32) {
        var value = timeval(tv_sec: 0, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
    }

    static func writeAll(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = send(fd, raw.baseAddress! + offset, raw.count - offset, Int32(MSG_NOSIGNAL))
                if written < 0 {
                    if errno == EINTR { continue }
                    throw CloudHypervisorAPIError.unreachable("write: \(errnoText())")
                }
                offset += written
            }
        }
    }

    /// Up to 64 KiB; empty at EOF.
    static func readSome(_ fd: Int32) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = recv(fd, &buffer, buffer.count, 0)
            if count >= 0 { return Data(buffer[0..<count]) }
            if errno == EINTR { continue }
            throw CloudHypervisorAPIError.unreachable("read: \(errnoText())")
        }
    }

    static func errnoText() -> String { String(cString: strerror(errno)) }
}
#endif
