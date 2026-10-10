import Foundation
import HydrangeaProtocol

public struct ObsidianCLIInvocation: Sendable, Equatable {
    public let verb: String
    /// Exact selected-vault path. Obsidian's CLI resolves the current vault from cwd, which is
    /// both unambiguous and compatible with the opaque registry IDs Nucleic persists. Those
    /// registry IDs are not reliable `vault=` selectors across built-in and plugin verbs.
    public let workingDirectory: String?
    public let positional: [String]
    public let flags: [String: String]

    public init(
        _ verb: String, workingDirectory: String? = nil, positional: [String] = [],
        flags: [String: String] = [:]
    ) {
        self.verb = verb
        self.workingDirectory = workingDirectory
        self.positional = positional
        self.flags = flags
    }

    /// Every argument is a distinct argv element. No shell parsing ever occurs.
    public var arguments: [String] {
        var result = [verb]
        result.append(contentsOf: positional)
        result.append(contentsOf: flags.keys.sorted().map { "\($0)=\(flags[$0]!)" })
        return result
    }
}

public struct ObsidianCLIOutput: Sendable, Equatable {
    public let stdout: String
    public let stderr: String
    public let status: Int32
    public let stdoutTruncated: Bool

    public init(stdout: String, stderr: String = "", status: Int32 = 0, stdoutTruncated: Bool = false) {
        self.stdout = stdout
        self.stderr = stderr
        self.status = status
        self.stdoutTruncated = stdoutTruncated
    }
}

/// Injection seam used by the manager. Tests provide a command-aware fake and never spawn a real
/// Obsidian process.
public protocol ObsidianCLITransport: Sendable {
    func run(_ invocation: ObsidianCLIInvocation) async throws -> ObsidianCLIOutput
}

public extension ObsidianCLITransport {
    func bridge(_ invocation: ObsidianCLIInvocation) async throws -> JSONValue {
        let output = try await run(invocation)
        return try ObsidianCLI.decodeBridgeOutput(output)
    }
}

/// Thin first-party CLI client. Binary lookup is deterministic and its only last-resort PATH
/// search is `/usr/bin/env obsidian`; command text is never interpreted by a shell.
public actor ObsidianCLI: ObsidianCLITransport {
    public static let stdoutLimit = 1 * 1024 * 1024
    public static let truncationMarker = "\n… [stdout truncated by Nucleic]"

    private let executableOverride: String?
    private let timeout: Duration
    private let processHost: ProcessHost
    private let fileManager: FileManager

    public init(
        executableOverride: String? = nil, timeout: Duration = .seconds(20),
        processHost: ProcessHost = ProcessHost(), fileManager: FileManager = .default
    ) {
        self.executableOverride = executableOverride
        self.timeout = timeout
        self.processHost = processHost
        self.fileManager = fileManager
    }

    public func run(_ invocation: ObsidianCLIInvocation) async throws -> ObsidianCLIOutput {
        try Task.checkCancellation()
        let target = try resolveExecutable()
        let args = target.prefix + invocation.arguments
        let handle: any ProcessHandle
        do {
            handle = try await processHost.launch(ProcessSpec(
                executable: target.path, args: args,
                cwd: invocation.workingDirectory ?? NSHomeDirectory(), stdinMode: .closed))
        } catch {
            throw ObsidianError.binaryMissing(target.path)
        }

        async let stdout = Self.collect(handle.stdoutLines, limit: Self.stdoutLimit)
        async let stderr = Self.collect(handle.stderrLines, limit: 64 * 1024)
        let nanoseconds = Self.nanoseconds(timeout)
        let exited = await withTaskCancellationHandler {
            await handle.waitForExit(within: nanoseconds)
        } onCancel: {
            Task { await handle.terminate() }
        }
        guard exited else {
            await handle.terminate()
            _ = try? await stdout
            _ = try? await stderr
            throw ObsidianError.timedOut(seconds: Self.seconds(timeout))
        }
        try Task.checkCancellation()

        let status = await handle.wait()
        let stdoutResult = try await stdout
        let stderrResult = try await stderr
        let output = ObsidianCLIOutput(
            stdout: stdoutResult.text, stderr: stderrResult.text, status: status,
            stdoutTruncated: stdoutResult.truncated)
        if status == 127 && target.path == "/usr/bin/env" {
            throw ObsidianError.binaryMissing("/usr/bin/env obsidian")
        }
        guard status == 0 else {
            throw ObsidianError.nonzeroExit(status: status, stderr: stderrResult.text)
        }
        return output
    }

    /// Decode the bridge's `{ok,data|error}` envelope, preserving `data` as lenient `JSONValue`.
    public nonisolated static func decodeBridgeOutput(_ output: ObsidianCLIOutput) throws -> JSONValue {
        guard !output.stdoutTruncated else { throw ObsidianError.outputTruncated(limit: stdoutLimit) }
        let value: JSONValue
        do { value = try JSONValue(parsing: output.stdout) }
        catch {
            throw ObsidianError.nonJSONOutput(String(output.stdout.prefix(512)))
        }
        guard let object = value.objectValue, let ok = object["ok"]?.boolValue else {
            throw ObsidianError.nonJSONOutput(String(output.stdout.prefix(512)))
        }
        if ok { return object["data"] ?? .null }
        guard let error = object["error"]?.objectValue,
              let rawCode = error["code"]?.stringValue,
              let code = ObsidianBridgeErrorCode(rawValue: rawCode),
              let message = error["message"]?.stringValue
        else {
            throw ObsidianError.nonJSONOutput(String(output.stdout.prefix(512)))
        }
        throw ObsidianError.bridge(code: code, message: message, details: error["details"])
    }

    private func resolveExecutable() throws -> (path: String, prefix: [String]) {
        try Self.resolveExecutable(
            executableOverride: executableOverride, fileManager: fileManager)
    }

    /// Resolve the registered shim first, then the binary bundled in Obsidian.app. CLI
    /// registration is optional for Nucleic: the app bundle is already the authoritative install,
    /// and launching its helper directly avoids dropping to file access merely because the user
    /// declined or lost the `/usr/local/bin` symlink.
    nonisolated static func resolveExecutable(
        executableOverride: String?, fileManager: FileManager,
        candidatePaths: [String]? = nil
    ) throws -> (path: String, prefix: [String]) {
        if let override = executableOverride?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty
        {
            guard fileManager.isExecutableFile(atPath: override) else {
                throw ObsidianError.binaryMissing(override)
            }
            return (override, [])
        }
        let paths = candidatePaths ?? defaultExecutablePaths(
            homeDirectory: fileManager.homeDirectoryForCurrentUser)
        for path in paths
        where fileManager.isExecutableFile(atPath: path) {
            return (path, [])
        }
        return ("/usr/bin/env", ["obsidian"])
    }

    nonisolated static func defaultExecutablePaths(homeDirectory: URL) -> [String] {
        [
            "/usr/local/bin/obsidian",
            "/opt/homebrew/bin/obsidian",
            "/Applications/Obsidian.app/Contents/MacOS/obsidian-cli",
            homeDirectory.appendingPathComponent(
                "Applications/Obsidian.app/Contents/MacOS/obsidian-cli"
            ).path,
        ]
    }

    private nonisolated static func collect(
        _ stream: AsyncThrowingStream<Data, Error>, limit: Int
    ) async throws -> (text: String, truncated: Bool) {
        var data = Data()
        var truncated = false
        for try await line in stream {
            let separator = data.isEmpty ? Data() : Data([0x0A])
            let available = max(0, limit - data.count)
            let combined = separator + line
            if combined.count <= available { data.append(combined) }
            else {
                data.append(combined.prefix(available))
                truncated = true
            }
        }
        var text = String(decoding: data, as: UTF8.self)
        if truncated { text += truncationMarker }
        return (text, truncated)
    }

    private nonisolated static func nanoseconds(_ duration: Duration) -> UInt64 {
        let c = duration.components
        let seconds = max(0, c.seconds)
        let attoseconds = max(0, c.attoseconds)
        return UInt64(seconds) * 1_000_000_000 + UInt64(attoseconds / 1_000_000_000)
    }

    private nonisolated static func seconds(_ duration: Duration) -> Double {
        let c = duration.components
        return Double(c.seconds) + Double(c.attoseconds) / 1e18
    }
}
