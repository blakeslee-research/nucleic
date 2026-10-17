#if os(Linux)
import Foundation
import Glibc

/// What `stat` says a path is.
public enum LinuxHostFileKind: Sendable, Equatable {
    case regular
    case directory
    case characterDevice
    case other
}

public enum LinuxHostOpenMode: Sendable, Equatable {
    case readOnly
    case readWrite
}

/// The outcome of opening a path and closing it again at once. The probe opens `/dev/kvm`
/// read-write (what a VMM needs) and a gate control node read-only (the kernel's own verdict on the
/// writer predicate), and never reads or writes through the descriptor.
public enum LinuxHostOpenResult: Sendable, Equatable {
    case opened
    case missing
    /// `EACCES` or `EPERM`.
    case denied
    /// Any other errno.
    case failed(Int32)
}

/// The slice of the host the probe looks at: a few procfs, sysfs and securityfs files, `/dev/kvm`
/// and the machine name. Injectable, so the ladder is tested against a fake `/dev/kvm` and a fake
/// kernel identity (C1 plan §8.2, L3).
public protocol LinuxHostFileView: Sendable {
    /// A small text file's contents (procfs and securityfs report size 0, so read to EOF); `nil`
    /// when it cannot be read.
    func contents(of path: String) -> String?
    /// `nil` when the path does not exist or cannot be stat'ed.
    func kind(of path: String) -> LinuxHostFileKind?
    func open(_ path: String, mode: LinuxHostOpenMode) -> LinuxHostOpenResult
    /// `uname -m` ("aarch64", "x86_64").
    var machine: String? { get }
}

/// The real host. `root` prefixes every path, so a test can point the file half at a directory
/// tree; the machine name always comes from `uname(2)`.
///
/// The kernel release is read from `/proc/sys/kernel/osrelease`, not `uname(2)`: a hydrangeaOS
/// userland may interpose `uname` (the agent image's `libhydrangeaos-uname` preload reports the
/// hydrangeaOS suffix on a stock kernel), and the probe must see the running kernel.
public struct LinuxHostFileSystem: LinuxHostFileView {
    public let root: String
    /// Upper bound for `contents(of:)`; every file the probe reads is a line or two.
    public static let maxContentBytes = 64 * 1024

    public init(root: String = "/") {
        self.root = root
    }

    func resolved(_ path: String) -> String {
        if root == "/" || root.isEmpty { return path }
        let base = root.hasSuffix("/") ? String(root.dropLast()) : root
        return base + (path.hasPrefix("/") ? path : "/" + path)
    }

    public func contents(of path: String) -> String? {
        let fd = Glibc.open(resolved(path), O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var data = [UInt8]()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while data.count < Self.maxContentBytes {
            let n = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            data.append(contentsOf: chunk[0..<n])
        }
        return String(decoding: data.prefix(Self.maxContentBytes), as: UTF8.self)
    }

    public func kind(of path: String) -> LinuxHostFileKind? {
        var info = stat()
        guard stat(resolved(path), &info) == 0 else { return nil }
        switch info.st_mode & S_IFMT {
        case S_IFREG: return .regular
        case S_IFDIR: return .directory
        case S_IFCHR: return .characterDevice
        default: return .other
        }
    }

    public func open(_ path: String, mode: LinuxHostOpenMode) -> LinuxHostOpenResult {
        let flags = (mode == .readWrite ? O_RDWR : O_RDONLY) | O_CLOEXEC | O_NONBLOCK
        let fd = Glibc.open(resolved(path), flags)
        guard fd >= 0 else {
            switch errno {
            case ENOENT, ENOTDIR: return .missing
            case EACCES, EPERM: return .denied
            case let other: return .failed(other)
            }
        }
        close(fd)
        return .opened
    }

    public var machine: String? {
        var info = utsname()
        guard uname(&info) == 0 else { return nil }
        let value = withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        return value.isEmpty ? nil : value
    }
}
#endif
