// HydrangeadControl: the daemon's local control protocol, API `hydrangead-control` version 1
// (platform plan D1 slice 2, hydrangea/docs/HYDRANGEA_HYDRANGEAD_D1_PLAN.md §3.5; SDK design §4).
// The SDK surface, serialized: the daemon's control verbs carried in the CBOR envelope Hydrangea
// already owns, framed with its length prefix, with its own compatibility version and its own
// fixture corpus (hydrangea/fixtures/hydrangead-control/v1). It depends on HydrangeaProtocol alone,
// so a client (an embedding app, a runner control plane, the daemon's own CLI) links no daemon code.
//
// - `ControlEnvelope.swift`: the request and reply frames (`{"t": tag, "id": n, "body": {...}}`).
// - `ControlMessages.swift`: the bodies.
// - `ControlCodec.swift`: CBOR encoding and the 4-byte big-endian length framing.
// - `ControlClient.swift`: a blocking-on-a-thread Unix socket client with an async surface.
import Foundation
import HydrangeaProtocol

/// The protocol's identity and limits.
public enum HydrangeadControlAPI {
    /// What a client names in `hello` and the daemon answers in `welcome`.
    public static let name = "hydrangead-control"
    /// The version this build speaks. A change that is not additive starts version 2 and a `v2/`
    /// corpus; additive verbs are announced in `welcome.verbs` instead.
    public static let version = 1
    /// Every version this build accepts in `hello.versions`.
    public static let supportedVersions: [Int] = [1]
    /// Far above any legitimate control frame (a lease, an approval list); a larger length prefix
    /// closes the connection.
    public static let maxFrameSize = 4 * 1024 * 1024
    /// The envelope's key spellings follow the version-2 wire dialect.
    public static let wireDialect = HydrangeaWireDialect.v2
}
