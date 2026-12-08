import Foundation
import Testing

@testable import HydrangeaNode

@Suite("Hydrangea persistence document store")
struct HydrangeaPersistenceDocumentStoreTests {

    @Test("writes are deterministic, atomically reopened, and removable")
    func writeReopenAndRemove() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("nested/document.json")
        let document = TestDocument(name: "Hydrangea", values: [3, 1, 2])
        let store = FileHydrangeaDocumentStore<TestDocument>(url: url)

        #expect(try await store.read() == nil)
        try await store.write(document)
        #expect(try await store.read() == document)
        #expect(String(decoding: try #require(await store.rawBytes()), as: UTF8.self)
            == #"{"document":{"name":"Hydrangea","values":[3,1,2]},"version":1}"#)

        let reopened = FileHydrangeaDocumentStore<TestDocument>(url: url)
        #expect(try await reopened.read() == document)
        try await reopened.remove()
        #expect(try await reopened.read() == nil)
        try await reopened.remove()
    }

    @Test("corrupt documents fail closed on a fresh medium read")
    func corruptDocumentFailsClosed() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("document.json")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = FileHydrangeaDocumentStore<TestDocument>(url: url)
        try await store.write(TestDocument(name: "valid", values: []))
        try Data("not json".utf8).write(to: url, options: .atomic)

        do {
            _ = try await store.read()
            Issue.record("corrupt bytes were accepted")
        } catch let error as FileHydrangeaDocumentStoreError {
            guard case .unreadableDocument = error else {
                Issue.record("unexpected error: \(error)")
                return
            }
        }
    }

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-persistence-\(UUID().uuidString)", isDirectory: true)
    }
}

private struct TestDocument: Codable, Sendable, Equatable {
    let name: String
    let values: [Int]
}
