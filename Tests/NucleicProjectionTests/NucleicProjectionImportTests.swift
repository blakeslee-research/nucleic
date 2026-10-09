import Foundation
import NucleicProjection
import Testing

@Suite("NucleicProjection layering")
struct NucleicProjectionImportTests {
    @Test("source imports stay inside the approved dependency boundary")
    func importBoundary() throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let repository = testFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sources = repository.appendingPathComponent("Sources/NucleicProjection")
        let enumerator = try #require(
            FileManager.default.enumerator(
                at: sources, includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]))
        let files = enumerator.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }

        var imports: Set<String> = []
        for file in files {
            for line in try String(contentsOf: file, encoding: .utf8).split(separator: "\n") {
                imports.formUnion(moduleReferences(in: String(line)))
            }
        }

        #expect(imports == ["Foundation", "HydrangeaProjectionStore", "HydrangeaProtocol"])
        #expect(moduleReferences(in: "@testable import Example") == ["Example"])
        #expect(moduleReferences(in: "@preconcurrency import Example") == ["Example"])
        #expect(moduleReferences(in: "import struct Example.Value") == ["Example"])
        #expect(moduleReferences(in: "import class Example.Value") == ["Example"])
        #expect(moduleReferences(in: "import enum Example.Value") == ["Example"])
        #expect(moduleReferences(in: "import func Example.value") == ["Example"])
        #expect(moduleReferences(in: "#if canImport(Example)") == ["Example"])
    }

    private func moduleReferences(in line: String) -> Set<String> {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("#if"), let marker = trimmed.range(of: "canImport("),
            let end = trimmed[marker.upperBound...].firstIndex(of: ")")
        {
            let module = trimmed[marker.upperBound..<end].trimmingCharacters(in: .whitespaces)
            return module.isEmpty ? [] : [module]
        }

        var words = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        if words.first == "@testable" || words.first == "@preconcurrency" {
            words.removeFirst()
        }
        guard words.first == "import" else { return [] }
        words.removeFirst()
        let declarationKinds: Set<String> = ["struct", "class", "enum", "func"]
        if let first = words.first, declarationKinds.contains(first) { words.removeFirst() }
        guard let path = words.first, let module = path.split(separator: ".").first else { return [] }
        return [String(module)]
    }
}
