import Foundation
import Testing

@testable import NucleicCore

enum Fixtures {
    static func url(_ name: String) -> URL {
        guard
            let url = Bundle.module.url(
                forResource: name, withExtension: "ndjson", subdirectory: "Fixtures/claude")
        else {
            fatalError("missing fixture \(name)")
        }
        return url
    }

    static func lines(_ name: String) throws -> [Data] {
        let data = try Data(contentsOf: url(name))
        return data.split(separator: 0x0A, omittingEmptySubsequences: true).map(Data.init)
    }

    /// Run a whole fixture through a fresh decoder, returning just the kinds.
    static func decode(_ name: String) throws -> [AgentEvent.Kind] {
        let decoder = ClaudeStreamDecoder()
        return try lines(name).flatMap { decoder.decode(line: $0).map(\.kind) }
    }
}

/// Locates executable products (fake-claude, fake-grok) for the current build.
/// Under the native SwiftPM backend Bundle.module sits directly in the products
/// directory; under the SwiftBuild backend it is nested inside the xctest bundle
/// (NucleicCoreTests.xctest/Contents/Resources/), so walk up from the bundle
/// until a directory containing the executables is found.
var productsDirectory: URL {
    var dir = Bundle.module.bundleURL.deletingLastPathComponent()
    for _ in 0..<8 {
        if FileManager.default.fileExists(atPath: dir.appendingPathComponent("fake-claude").path) {
            return dir
        }
        let parent = dir.deletingLastPathComponent()
        if parent.path == dir.path { break }
        dir = parent
    }
    return Bundle.module.bundleURL.deletingLastPathComponent()
}
