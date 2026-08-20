import Foundation

public enum FileHydrangeaDocumentStoreError: Error, Sendable, Equatable {
    case unsupportedVersion(Int)
    case unreadableDocument(String)
    case readBackMismatch
}

private struct HydrangeaDocumentEnvelope<Document: Codable>: Codable {
    let version: Int
    let document: Document
}

/// Small versioned JSON document store. It keeps no cached document: every read reaches the raw
/// medium, and every write is atomically replaced then decoded again before success is returned.
public actor FileHydrangeaDocumentStore<Document: Codable & Sendable> {
    private let url: URL
    private let formatVersion: Int

    public init(url: URL, formatVersion: Int = 1) {
        self.url = url
        self.formatVersion = formatVersion
    }

    public func read() throws -> Document? {
        try freshRead()
    }

    public func write(_ document: Document) throws {
        let encodedDocument = try canonicalBytes(document)
        let envelope = HydrangeaDocumentEnvelope(version: formatVersion, document: document)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(envelope)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: url, options: .atomic)

        guard let readBack = try freshRead(),
            try canonicalBytes(readBack) == encodedDocument
        else {
            throw FileHydrangeaDocumentStoreError.readBackMismatch
        }
    }

    public func remove() throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            let nsError = error as NSError
            guard nsError.domain == NSCocoaErrorDomain,
                nsError.code == CocoaError.fileNoSuchFile.rawValue
            else { throw error }
        }
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw FileHydrangeaDocumentStoreError.readBackMismatch
        }
    }

    public func rawBytes() throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch {
            let nsError = error as NSError
            if nsError.domain == NSCocoaErrorDomain,
                nsError.code == CocoaError.fileReadNoSuchFile.rawValue
            {
                return nil
            }
            throw FileHydrangeaDocumentStoreError.unreadableDocument(String(describing: error))
        }
    }

    private func freshRead() throws -> Document? {
        guard let bytes = try rawBytes() else { return nil }
        do {
            let envelope = try JSONDecoder().decode(
                HydrangeaDocumentEnvelope<Document>.self, from: bytes)
            guard envelope.version == formatVersion else {
                throw FileHydrangeaDocumentStoreError.unsupportedVersion(envelope.version)
            }
            return envelope.document
        } catch let error as FileHydrangeaDocumentStoreError {
            throw error
        } catch {
            throw FileHydrangeaDocumentStoreError.unreadableDocument(String(describing: error))
        }
    }

    private func canonicalBytes(_ document: Document) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(document)
    }
}
