import Foundation
import HydrangeaNode
import HydrangeadControl
import Testing

@testable import HydrangeadCore

#if canImport(Glibc)
import Glibc
#endif

/// Slice 7: the files that package the daemon agree with each other and with the configuration
/// the daemon reads, and a daemon's persistence follows its state directory.
@Suite struct HydrangeadPackagingTests {
    /// `hydrangea/packaging`, found from this file's location.
    static let packaging: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("packaging", isDirectory: true)

    static func text(_ path: String) throws -> String {
        try String(contentsOf: packaging.appendingPathComponent(path), encoding: .utf8)
    }

    /// The `key=value` assignments of a unit file, comments and section headers dropped.
    static func assignments(_ unit: String) -> [String: [String]] {
        var result: [String: [String]] = [:]
        for line in unit.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("#"), !trimmed.hasPrefix("["),
                let separator = trimmed.firstIndex(of: "=")
            else { continue }
            result[String(trimmed[..<separator]), default: []]
                .append(String(trimmed[trimmed.index(after: separator)...]))
        }
        return result
    }

    @Test("two daemons with different state directories and one HOME both verify their persistence")
    func twoDaemonsOneUser() async throws {
        var (first, firstRoot) = HydrangeadDaemonTests.temporaryConfiguration()
        var (second, secondRoot) = HydrangeadDaemonTests.temporaryConfiguration()
        first.hostName = "first"
        second.hostName = "second"
        defer {
            try? FileManager.default.removeItem(atPath: firstRoot)
            try? FileManager.default.removeItem(atPath: secondRoot)
        }
        let one = HydrangeadDaemon(configuration: first)
        let two = HydrangeadDaemon(configuration: second)
        try await one.start()
        try await two.start()
        defer {
            Task {
                await one.stop()
                await two.stop()
            }
        }
        for configuration in [first, second] {
            let client = try await HydrangeadControlClient.connect(
                path: configuration.controlSocketPath, client: "tests")
            defer { client.close() }
            let node = try await client.status().node
            #expect(node.running)
            #expect(node.problems.filter { $0.contains("persistence") }.isEmpty, "\(node.problems)")
        }
        func identity(_ configuration: HydrangeadConfiguration) throws -> Data {
            try Data(contentsOf: configuration.nodeStoreRoot
                .appendingPathComponent("hydrangea/secrets/com.nucleic.host.identity"))
        }
        #expect(try identity(first) != identity(second))
    }
}
