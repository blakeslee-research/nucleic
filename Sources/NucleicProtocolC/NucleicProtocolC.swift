import Foundation
import NucleicProtocol
import NucleicRemoteProjection

// The renderer protocol client DLL (docs/WINDOWS_PORT.md §6): NucleicProtocol's SyncClient +
// the shared transcript projection behind a flat C ABI (`include/nucleic_protocol.h`), P/Invoked
// by the WinUI 3 app. Compiled only on Windows (a `.library(type: .dynamic)` product).
//
// Placeholder: the client/projection entry points, the ClientMsg/HostMsg JSON bridge, and the
// `fixtures/protocol-abi/` golden fixtures land with work item 10 (docs/WINDOWS_PORT.md §12).
// `np_free` is real now — it is the allocation contract every string-returning entry point
// shares, so the C header can stay stable from day one.

/// Free a string previously returned by any `np_*` entry point. Accepts NULL.
@_cdecl("np_free")
public func np_free(_ pointer: UnsafeMutablePointer<CChar>?) {
    guard let pointer else { return }
    pointer.deallocate()
}

/// Duplicate a Swift string into a C string the caller must release with ``np_free``.
/// Internal helper for the entry points that follow in work item 10.
func npString(_ string: String) -> UnsafeMutablePointer<CChar> {
    let utf8 = Array(string.utf8CString)
    let out = UnsafeMutablePointer<CChar>.allocate(capacity: utf8.count)
    out.initialize(from: utf8, count: utf8.count)
    return out
}
