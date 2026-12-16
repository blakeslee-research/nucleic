import Foundation

/// The XPC interface the Endpoint Security daemon (`HydrangeaVMAgentES`) vends on its Mach service
/// (`AgentWire.EndpointSecurity.machServiceName`) and the agent calls. Both sides link this one
/// declaration, so the selectors cannot drift.
///
/// Replies are JSON objects as `Data`, in the wire's own shapes, so the agent forwards them with no
/// translation of its own:
/// - ``status(withReply:)``: the `es` status object.
/// - ``drain(afterSeq:maxBytes:withReply:)``: the `es-events` reply body (`es`, `bootID`, `events`,
///   `truncated`), without `ok`.
@objc(HydrangeaESServiceProtocol)
public protocol ESServiceProtocol {
    func status(withReply reply: @escaping (Data) -> Void)
    func drain(afterSeq: UInt64, maxBytes: Int, withReply reply: @escaping (Data) -> Void)
}

/// The Team ID the running process is signed with, or nil (ad-hoc, unsigned, or unreadable).
public func currentProcessTeamID() -> String? {
    var code: SecCode?
    guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
    var staticCode: SecStaticCode?
    guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
    var info: CFDictionary?
    guard
        SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
            == errSecSuccess,
        let dictionary = info as? [String: Any]
    else { return nil }
    return dictionary[kSecCodeInfoTeamIdentifier as String] as? String
}
