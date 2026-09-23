import Foundation

public final class MCPStdioTransport: MCPClientTransport, @unchecked Sendable {
    public let messages: AsyncStream<JSONValue>

    private let command: String
    private let arguments: [String]
    private let environment: [String: String]
    private let cwd: String
    private let processHost: ProcessHost
    private let continuation: AsyncStream<JSONValue>.Continuation
    private let diagnostics = MCPDiagnosticsRing(capacity: 200)
    private let lock = NSLock()
    private var handle: (any ProcessHandle)?
    private var stdoutTask: Task<Void, Never>?
    private var stderrTask: Task<Void, Never>?
    private var waitTask: Task<Void, Never>?
    private var didStart = false
    private var didClose = false

    public init(
        command: String,
        arguments: [String] = [],
        environment: [String: String] = [:],
        cwd: String = NSHomeDirectory(),
        processHost: ProcessHost = ProcessHost()
    ) {
        self.command = command
        self.arguments = arguments
        self.environment = environment
        self.cwd = cwd
        self.processHost = processHost
        var captured: AsyncStream<JSONValue>.Continuation!
        messages = AsyncStream { captured = $0 }
        continuation = captured
    }

    public var pid: Int32? {
        lock.withLock { handle?.processID }
    }

    public var diagnosticLines: [String] { diagnostics.snapshot }

    public func start() async throws {
        let shouldStart: Bool = try lock.withLock {
            if didClose { throw MCPClientError.transportClosed(nil) }
            if didStart { return false }
            didStart = true
            return true
        }
        guard shouldStart else { return }

        let launched: any ProcessHandle
        do {
            launched = try await processHost.launch(
                ProcessSpec(
                    executable: command,
                    args: arguments,
                    cwd: cwd,
                    env: environment,
                    stdinMode: .pipe))
        } catch {
            lock.withLock { didStart = false }
            throw error
        }

        let stdout = Task { [weak self, launched] in
            do {
                for try await line in launched.stdoutLines {
                    guard !line.isEmpty else { continue }
                    do {
                        self?.continuation.yield(try JSONValue(parsing: line))
                    } catch {
                        self?.diagnostics.append(
                            "Invalid JSON on MCP stdout: \(String(decoding: line, as: UTF8.self))")
                        self?.continuation.finish()
                        return
                    }
                }
            } catch {
                self?.diagnostics.append("MCP stdout failed: \(error.localizedDescription)")
            }
        }
        let stderr = Task { [weak self, launched] in
            do {
                for try await line in launched.stderrLines {
                    self?.diagnostics.append(String(decoding: line, as: UTF8.self))
                }
            } catch {
                self?.diagnostics.append("MCP stderr failed: \(error.localizedDescription)")
            }
        }
        let wait = Task { [weak self, launched] in
            let status = await launched.wait()
            if status != 0 { self?.diagnostics.append("MCP process exited with status \(status)") }
            await stdout.value
            await stderr.value
            self?.continuation.finish()
        }
        let accepted = lock.withLock {
            guard !didClose else { return false }
            handle = launched
            stdoutTask = stdout
            stderrTask = stderr
            waitTask = wait
            return true
        }
        guard accepted else {
            stdout.cancel()
            stderr.cancel()
            wait.cancel()
            await launched.terminateTree()
            throw MCPClientError.transportClosed(nil)
        }
    }

    public func send(_ message: JSONValue) async throws {
        let current: (any ProcessHandle)? = lock.withLock { didClose ? nil : handle }
        guard let current else { throw MCPClientError.transportClosed(diagnosticSummary) }
        do {
            try current.writeLine(message.encodedData())
        } catch {
            throw MCPClientError.transportClosed(diagnosticSummary ?? error.localizedDescription)
        }
    }

    public func close() async {
        let snapshot: (
            handle: (any ProcessHandle)?,
            stdout: Task<Void, Never>?,
            stderr: Task<Void, Never>?,
            wait: Task<Void, Never>?
        )? = lock.withLock {
            guard !didClose else { return nil }
            didClose = true
            defer {
                handle = nil
                stdoutTask = nil
                stderrTask = nil
                waitTask = nil
            }
            return (handle, stdoutTask, stderrTask, waitTask)
        }
        guard let snapshot else { return }

        continuation.finish()
        snapshot.stdout?.cancel()
        snapshot.stderr?.cancel()
        snapshot.wait?.cancel()
        snapshot.handle?.closeStdin()
        if let current = snapshot.handle { await current.terminateTree() }
    }

    private var diagnosticSummary: String? {
        let lines = diagnostics.snapshot
        guard !lines.isEmpty else { return nil }
        return lines.suffix(20).joined(separator: "\n")
    }
}
