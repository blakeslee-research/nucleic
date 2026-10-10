import Foundation
import NucleicLiveViews
import HydrangeaProtocol
import Testing

@Suite("Files view schema")
struct FilesViewSchemaTests {
    @Test("params round-trip and clamp the content cap")
    func paramsClamp() throws {
        let params = FilesViewParams(op: .read, path: "Sources/a.swift", maxBytes: 64, live: true)
        #expect(FilesViewParams(json: params.json) == params)

        let huge = FilesViewParams(op: .read, path: "a", maxBytes: 1 << 40)
        #expect(FilesViewParams(json: huge.json)?.maxBytes == FilesViewParams.maxBytesCeiling)
        let negative = FilesViewParams(op: .read, path: "a", maxBytes: -5)
        #expect(FilesViewParams(json: negative.json)?.maxBytes == 0)
        #expect(FilesViewParams(op: .list, path: "").effectiveMaxBytes == FilesViewParams.defaultMaxBytes)

        #expect(FilesViewParams(json: .string("nope")) == nil)
    }

    @Test("a save request survives encode and parse, deflated or not")
    func saveRoundTrip() throws {
        let content = Data(String(repeating: "let x = 1\n", count: 2000).utf8)
        for deflate in [false, true] {
            let request = FileSaveRequest(baseSHA256: "abc", force: deflate, content: content)
            let (body, blob) = request.encoded(deflate: deflate)
            #expect(FileSaveRequest(body: body, blob: blob) == request)
        }
        let fresh = FileSaveRequest(baseSHA256: nil, content: Data("new".utf8))
        let (body, blob) = fresh.encoded(deflate: false)
        #expect(FileSaveRequest(body: body, blob: blob) == fresh)
    }

    @Test("anything but a save input is refused")
    func saveRejectsOtherInputs() {
        #expect(FileSaveRequest(body: .object(["op": .string("delete")]), blob: Data()) == nil)
        #expect(FileSaveRequest(body: .null, blob: nil) == nil)
        let (listingBody, listingBlob) = LiveViewBlobCodec.pack(
            bytes: Data("x".utf8), kind: FilesViewParams.listingKind, deflate: false)
        var body = listingBody.objectValue ?? [:]
        body["op"] = .string(FileSaveRequest.op)
        #expect(FileSaveRequest(body: .object(body), blob: listingBlob) == nil)
    }

    @Test("listings sort folders first, case-insensitively, and cap")
    func listingSortAndCap() {
        let listing = FilesListing.sorted([
            FilesListingEntry(name: "b.swift", isDir: false),
            FilesListingEntry(name: "Zeta", isDir: true),
            FilesListingEntry(name: "A.md", isDir: false),
            FilesListingEntry(name: "alpha", isDir: true),
        ])
        #expect(listing.entries.map(\.name) == ["alpha", "Zeta", "A.md", "b.swift"])
        #expect(!listing.truncated)

        let many = (0...FilesViewParams.maxListingEntries).map {
            FilesListingEntry(name: "f\($0)", isDir: false)
        }
        let capped = FilesListing.sorted(many)
        #expect(capped.entries.count == FilesViewParams.maxListingEntries)
        #expect(capped.truncated)
    }

    @Test("listing, content, save-result and rejection frames decode")
    func framesDecode() throws {
        let listing = FilesListing(entries: [FilesListingEntry(name: "a", isDir: true)])
        let packedListing = try LiveViewBlobCodec.pack(
            listing, kind: FilesViewParams.listingKind, deflate: true)
        #expect(FilesViewFrame(frame(.replace, packedListing.body, packedListing.blob))
            == .listing(listing))

        let header = FileContentHeader(
            size: 5, truncated: false, isBinary: false, mtimeMs: 7, sha256: "h", writable: true)
        let bytes = Data("hello".utf8)
        let packed = LiveViewBlobCodec.pack(bytes: bytes, kind: FilesViewParams.contentKind, deflate: false)
        let body = FilesViewFrame.contentBody(packed: packed.body, header: header)
        #expect(FilesViewFrame(frame(.replace, body, packed.blob)) == .content(header, bytes))

        let result = FileSaveResult(inputSeq: 3, result: .conflict, sha256: "other")
        #expect(FilesViewFrame(frame(.event, result.json, nil)) == .saveResult(result))

        let rejected = JSONValue.object(["inputRejected": .number(4), "reason": .string("forbidden")])
        #expect(FilesViewFrame(frame(.event, rejected, nil))
            == .inputRejected(inputSeq: 4, reason: "forbidden"))

        #expect(FilesViewFrame(frame(.event, .object(["op": .string("other")]), nil)) == .unknown)
    }

    @Test("relative paths join and name as both ends expect")
    func relativePaths() {
        #expect(WorktreeRelativePath.join("", "a") == "a")
        #expect(WorktreeRelativePath.join("a/b", "c") == "a/b/c")
        #expect(WorktreeRelativePath.name(of: "a/b/c.swift") == "c.swift")
        #expect(WorktreeRelativePath.name(of: "") == "")
    }

    private func frame(_ mode: LiveViewFrameMode, _ body: JSONValue, _ blob: Data?) -> LiveViewFrame {
        LiveViewFrame(viewID: "v", seq: 1, epoch: "e", mode: mode, body: body, blob: blob)
    }
}
