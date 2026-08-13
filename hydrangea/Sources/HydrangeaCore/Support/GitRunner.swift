// Extraction shim: replaces Sources/NucleicCore/Git/GitRunner.swift for the standalone package.
import Foundation

/// Result of one `git` invocation.
public struct GitCommandResult: Sendable {
    public let status: Int32
    public let stdout: String
    public let stderr: String
    public var ok: Bool { status == 0 }
}

public enum GitError: Error, Sendable, Equatable {
    case spawnFailed(String)
    /// A `git` command exited non-zero. `command` is redaction-safe (argv only, no env/content).
    case commandFailed(command: String, status: Int32, stderr: String)
    case timedOut(command: String, seconds: Double)
    case notAGitRepo(String)
    case baseResolutionFailed(ref: String, stderr: String)
    case dirtyTree(path: String)
    case worktreeExists(path: String)
}

/// Runs the git plumbing Hydrangea needs without Nucleic's host credential/process machinery.
public struct GitRunner: Sendable {
    public var executable: String

    private static let spawnQueue = DispatchQueue(
        label: "hydrangea.gitrunner.spawn", qos: .utility)

    public init(executable: String = "git") {
        self.executable = executable
    }

    /// Point `process` at an executable. Foundation `Process` requires a concrete URL, so a
    /// bare `git` name is resolved from the environment's PATH.
    private func pointAtExecutable(
        _ process: Process, args: [String], cwd: String, env: [String: String]
    ) throws {
        var searchEnvironment = ProcessInfo.processInfo.environment
        for (key, value) in env { searchEnvironment[key] = value }

        let manager = FileManager.default
        let requested = executable as NSString
        var candidates: [URL] = []
        if requested.isAbsolutePath {
            candidates.append(URL(fileURLWithPath: executable))
        } else if executable.contains("/") || executable.contains("\\") {
            candidates.append(
                URL(fileURLWithPath: executable, relativeTo: URL(fileURLWithPath: cwd))
                    .standardizedFileURL)
        } else {
            #if os(Windows)
            let separator: Character = ";"
            let extensions = (searchEnvironment["PATHEXT"] ?? ".COM;.EXE;.BAT;.CMD")
                .split(separator: ";", omittingEmptySubsequences: true)
                .map(String.init)
            let names = requested.pathExtension.isEmpty
                ? [executable] + extensions.map { executable + $0.lowercased() }
                    + extensions.map { executable + $0.uppercased() }
                : [executable]
            #else
            let separator: Character = ":"
            let names = [executable]
            #endif
            let base = URL(fileURLWithPath: cwd, isDirectory: true)
            for component in (searchEnvironment["PATH"] ?? "")
                .split(separator: separator, omittingEmptySubsequences: false)
            {
                let directory = component.isEmpty
                    ? base
                    : URL(fileURLWithPath: String(component), relativeTo: base)
                for name in names {
                    candidates.append(directory.appendingPathComponent(name).standardizedFileURL)
                }
            }
        }

        let target = candidates.first { candidate in
            #if os(Windows)
            return manager.fileExists(atPath: candidate.path)
            #else
            return manager.isExecutableFile(atPath: candidate.path)
            #endif
        }
        guard let target else {
            throw GitError.spawnFailed("\(executable): not found on PATH")
        }
        process.executableURL = target
        process.arguments = args
    }

    public static let defaultTimeout: TimeInterval = 600

    @discardableResult
    public func run(
        _ args: [String], in cwd: String, env: [String: String] = [:],
        timeout: TimeInterval = GitRunner.defaultTimeout
    ) async throws -> GitCommandResult {
        let process = Process()
        try pointAtExecutable(process, args: args, cwd: cwd, env: env)
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)

        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        for (key, value) in env { environment[key] = value }
        process.environment = environment

        let termination = TerminationSignal()
        process.terminationHandler = { _ in termination.fire() }

        let outPipe: Pipe
        let errPipe: Pipe
        do {
            (outPipe, errPipe) = try await Self.spawn(process)
        } catch {
            process.terminationHandler = nil
            throw GitError.spawnFailed(
                "\(process.executableURL?.path ?? executable) (cwd \(cwd)): "
                    + error.localizedDescription)
        }

        let outTask = Task { await Self.readToEnd(outPipe.fileHandleForReading) }
        let errTask = Task { await Self.readToEnd(errPipe.fileHandleForReading) }

        let command = "\(executable) \(args.joined(separator: " "))"
        let killed = KilledFlag()
        let processBox = ProcessBox(process)
        let deadline: Task<Void, Never>? = timeout > 0
            ? Task {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard !Task.isCancelled else { return }
                killed.set()
                if processBox.process.isRunning { processBox.process.terminate() }
            }
            : nil
        await withTaskCancellationHandler {
            await termination.wait()
        } onCancel: {
            killed.set()
            if processBox.process.isRunning { processBox.process.terminate() }
        }
        deadline?.cancel()

        let out = await outTask.value
        let err = await errTask.value
        if killed.isSet {
            if Task.isCancelled { throw CancellationError() }
            throw GitError.timedOut(command: command, seconds: timeout)
        }

        return GitCommandResult(
            status: process.terminationStatus,
            stdout: String(decoding: out, as: UTF8.self),
            stderr: String(decoding: err, as: UTF8.self))
    }

    /// Runs a command with stdin and/or stdout redirected to files for git's binary plumbing.
    @discardableResult
    public func runRedirected(
        _ args: [String], in cwd: String, env: [String: String] = [:],
        stdinFile: URL? = nil, stdoutFile: URL? = nil,
        timeout: TimeInterval = GitRunner.defaultTimeout
    ) async throws -> GitCommandResult {
        let process = Process()
        try pointAtExecutable(process, args: args, cwd: cwd, env: env)
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)

        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        for (key, value) in env { environment[key] = value }
        process.environment = environment

        let termination = TerminationSignal()
        process.terminationHandler = { _ in termination.fire() }

        var inHandle: FileHandle?
        var outHandle: FileHandle?
        let errPipe: Pipe
        do {
            if let stdinFile {
                let handle = try FileHandle(forReadingFrom: stdinFile)
                inHandle = handle
                process.standardInput = handle
            } else {
                process.standardInput = FileHandle.nullDevice
            }
            if let stdoutFile {
                FileManager.default.createFile(atPath: stdoutFile.path, contents: nil)
                let handle = try FileHandle(forWritingTo: stdoutFile)
                outHandle = handle
                process.standardOutput = handle
            } else {
                process.standardOutput = FileHandle.nullDevice
            }
            errPipe = try await Self.spawnRedirected(process)
        } catch {
            process.terminationHandler = nil
            try? inHandle?.close()
            try? outHandle?.close()
            throw GitError.spawnFailed(
                "\(process.executableURL?.path ?? executable) (cwd \(cwd)): "
                    + error.localizedDescription)
        }
        defer {
            try? inHandle?.close()
            try? outHandle?.close()
        }

        let errTask = Task { await Self.readToEnd(errPipe.fileHandleForReading) }
        let command = "\(executable) \(args.joined(separator: " "))"
        let killed = KilledFlag()
        let processBox = ProcessBox(process)
        let deadline: Task<Void, Never>? = timeout > 0
            ? Task {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard !Task.isCancelled else { return }
                killed.set()
                if processBox.process.isRunning { processBox.process.terminate() }
            }
            : nil
        await withTaskCancellationHandler {
            await termination.wait()
        } onCancel: {
            killed.set()
            if processBox.process.isRunning { processBox.process.terminate() }
        }
        deadline?.cancel()

        let err = await errTask.value
        if killed.isSet {
            if Task.isCancelled { throw CancellationError() }
            throw GitError.timedOut(command: command, seconds: timeout)
        }
        return GitCommandResult(
            status: process.terminationStatus,
            stdout: "",
            stderr: String(decoding: err, as: UTF8.self))
    }

    private static func spawnRedirected(_ process: Process) async throws -> Pipe {
        let box = ProcessBox(process)
        return try await withCheckedThrowingContinuation { continuation in
            spawnQueue.async {
                let errPipe = Pipe()
                box.process.standardError = errPipe
                do {
                    try box.process.run()
                    continuation.resume(returning: errPipe)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Runs a command and returns trimmed stdout, throwing `GitError.commandFailed`
    /// on a non-zero exit. `acceptStatuses` lets callers treat expected non-zero exits
    /// (e.g. `git diff --no-index` returning 1 for "files differ") as success.
    @discardableResult
    public func checked(
        _ args: [String], in cwd: String, env: [String: String] = [:],
        acceptStatuses: Set<Int32> = [0], timeout: TimeInterval = GitRunner.defaultTimeout
    ) async throws -> String {
        let result = try await run(args, in: cwd, env: env, timeout: timeout)
        guard acceptStatuses.contains(result.status) else {
            throw GitError.commandFailed(
                command: "git " + args.joined(separator: " "),
                status: result.status,
                stderr: result.stderr)
        }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func spawn(_ process: Process) async throws -> (out: Pipe, err: Pipe) {
        let box = ProcessBox(process)
        return try await withCheckedThrowingContinuation { continuation in
            spawnQueue.async {
                let outPipe = Pipe()
                let errPipe = Pipe()
                box.process.standardOutput = outPipe
                box.process.standardError = errPipe
                box.process.standardInput = FileHandle.nullDevice
                do {
                    try box.process.run()
                    continuation.resume(returning: (outPipe, errPipe))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func readToEnd(_ handle: FileHandle) async -> Data {
        return await withCheckedContinuation { continuation in
            let box = HandleBox(handle)
            let thread = Thread {
                let data = (try? box.handle.readToEnd()) ?? nil
                try? box.handle.close()
                continuation.resume(returning: data ?? Data())
            }
            thread.name = "hydrangea.gitrunner.drain"
            thread.start()
        }
    }
}

private struct HandleBox: @unchecked Sendable {
    let handle: FileHandle
    init(_ handle: FileHandle) { self.handle = handle }
}

private struct ProcessBox: @unchecked Sendable {
    let process: Process
    init(_ process: Process) { self.process = process }
}

private final class KilledFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class TerminationSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var continuation: CheckedContinuation<Void, Never>?

    func fire() {
        lock.lock()
        fired = true
        let saved = continuation
        continuation = nil
        lock.unlock()
        saved?.resume()
    }

    func wait() async {
        await withCheckedContinuation { (newContinuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if fired {
                lock.unlock()
                newContinuation.resume()
            } else {
                continuation = newContinuation
                lock.unlock()
            }
        }
    }
}
