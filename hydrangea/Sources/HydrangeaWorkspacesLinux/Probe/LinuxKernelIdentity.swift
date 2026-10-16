#if os(Linux)
import Foundation

/// The running kernel as the probe sees it.
public struct LinuxKernelIdentity: Sendable, Equatable {
    /// `/proc/sys/kernel/osrelease` ("6.18.15-hydrangeaos26.07").
    public let release: String?
    /// Normalized: "arm64" or "x86_64"; another machine name passes through.
    public let architecture: String?
    public let commandLine: LinuxKernelCommandLine

    public init(release: String?, architecture: String?, commandLine: LinuxKernelCommandLine) {
        self.release = release
        self.architecture = architecture
        self.commandLine = commandLine
    }

    public init(reading view: any LinuxHostFileView) {
        self.init(
            release: view.contents(of: "/proc/sys/kernel/osrelease")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .flatMap { $0.isEmpty ? nil : $0 },
            architecture: view.machine.map(Self.normalizedArchitecture),
            commandLine: LinuxKernelCommandLine(view.contents(of: "/proc/cmdline") ?? ""))
    }

    /// A hydrangeaOS kernel build (`LOCALVERSION -hydrangeaos…`). A hint for the reason text only:
    /// whether the gate is in the kernel is decided by securityfs, never by the release string.
    public var isHydrangeaOSBuild: Bool {
        release?.contains("-hydrangeaos") ?? false
    }

    public static func normalizedArchitecture(_ machine: String) -> String {
        switch machine {
        case "aarch64", "arm64": return "arm64"
        case "x86_64", "amd64": return "x86_64"
        default: return machine
        }
    }
}

/// `/proc/cmdline`, split the way the kernel's `next_arg` splits it: on whitespace outside double
/// quotes, with the quotes around a whole argument or around its value removed. Arguments after a
/// bare `--` belong to init and are not kernel parameters.
public struct LinuxKernelCommandLine: Sendable, Equatable {
    public struct Parameter: Sendable, Equatable {
        public let key: String
        /// `nil` for a bare flag (`ro`), "" for `key=`.
        public let value: String?
    }

    public let raw: String
    public let parameters: [Parameter]

    public init(_ raw: String) {
        self.raw = raw
        var parameters: [Parameter] = []
        for token in Self.tokens(raw) {
            var token = Substring(token)
            if token.hasPrefix("\"") {
                token = token.dropFirst()
                if token.hasSuffix("\"") { token = token.dropLast() }
            }
            guard let equals = token.firstIndex(of: "=") else {
                if token == "--" { break }
                if !token.isEmpty { parameters.append(Parameter(key: String(token), value: nil)) }
                continue
            }
            var value = token[token.index(after: equals)...]
            if value.hasPrefix("\"") {
                value = value.dropFirst()
                if value.hasSuffix("\"") { value = value.dropLast() }
            }
            parameters.append(Parameter(key: String(token[..<equals]), value: String(value)))
        }
        self.parameters = parameters
    }

    /// Every value given for `key`, in order.
    public func values(for key: String) -> [String] {
        parameters.compactMap { $0.key == key ? $0.value : nil }
    }

    /// `hydrangeaos_gate.writer=` as the gate's `hg_setup_writer` resolves it: each occurrence is
    /// trimmed and validated in order, an invalid one is ignored (keeping any earlier accepted
    /// value), and the last accepted one wins.
    public var gateWriter: LinuxGateWriterParameter {
        var result = LinuxGateWriterParameter.absent
        for value in values(for: LinuxGateWriterParameter.key) {
            if let path = LinuxGateWriterParameter.acceptedPath(value) {
                result = .accepted(path)
            } else if case .accepted = result {
                continue
            } else {
                result = .rejected(value)
            }
        }
        return result
    }

    private static func tokens(_ raw: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inQuote = false
        for character in raw {
            if character == "\"" { inQuote.toggle() }
            if !inQuote && character.isWhitespace {
                if !current.isEmpty { tokens.append(current) }
                current = ""
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }
}

/// The host-OS gate writer boot parameter (C1 plan §4.3.1, K1).
public enum LinuxGateWriterParameter: Sendable, Equatable {
    /// Not on the cmdline: the gate's control plane is PID-1-only.
    case absent
    /// Present, but every value is one the kernel ignores (the control plane stays PID-1-only).
    case rejected(String)
    /// The cgroup v2 path (init cgroup namespace) whose subtree may write, trailing `/` trimmed.
    case accepted(String)

    public static let key = "hydrangeaos_gate.writer"
    /// `HG_WRITER_MAX` in the gate: a path of this many bytes or more is rejected.
    public static let maxBytes = 256

    public var path: String? {
        if case .accepted(let path) = self { return path }
        return nil
    }

    /// Mirrors `hg_setup_writer` + `hg_writer_path_valid`: trim trailing `/` (never below one
    /// byte), then require an absolute path below `/`, under 256 bytes, with no empty, `.` or `..`
    /// component.
    public static func acceptedPath(_ value: String) -> String? {
        var bytes = Array(value.utf8)
        while bytes.count > 1 && bytes.last == UInt8(ascii: "/") { bytes.removeLast() }
        guard bytes.count >= 2, bytes.count < maxBytes, bytes.first == UInt8(ascii: "/") else {
            return nil
        }
        let components = bytes.dropFirst().split(
            separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
        for component in components {
            if component.isEmpty || component.elementsEqual(".".utf8)
                || component.elementsEqual("..".utf8)
            {
                return nil
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// The gate's componentwise subtree test: `/a/b/c` is under `/a/b`, `/a/bc` is not.
    /// Bytewise, like the kernel's `memcmp`.
    public static func cgroup(_ path: String, isUnder writer: String) -> Bool {
        let path = Array(path.utf8)
        let writer = Array(writer.utf8)
        guard path.count >= writer.count, path.starts(with: writer) else { return false }
        return path.count == writer.count || path[writer.count] == UInt8(ascii: "/")
    }
}
#endif
