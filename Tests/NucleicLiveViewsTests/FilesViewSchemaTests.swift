import Foundation
import NucleicLiveViews
import HydrangeaProtocol
import Testing

@Suite("Files view schema")
struct FilesViewSchemaTests {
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
}
