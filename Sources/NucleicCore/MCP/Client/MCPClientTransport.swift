import Foundation

public protocol MCPClientTransport: Sendable {
    var messages: AsyncStream<JSONValue> { get }
    var pid: Int32? { get }
    var diagnosticLines: [String] { get }

    func start() async throws
    func send(_ message: JSONValue) async throws
    func close() async
}

extension MCPClientTransport {
    public var pid: Int32? { nil }
    public var diagnosticLines: [String] { [] }
}

final class MCPDiagnosticsRing: @unchecked Sendable {
    private let lock = NSLock()
    private let capacity: Int
    private var lines: [String] = []

    init(capacity: Int = 200) {
        self.capacity = max(1, capacity)
    }

    func append(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        lines.append(line)
        if lines.count > capacity { lines.removeFirst(lines.count - capacity) }
    }

    var snapshot: [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }
}
