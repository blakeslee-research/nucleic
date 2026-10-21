import Foundation

// The routing requirements of ``WorkspaceHost`` (C1 X1): where an embedder reaches the `.vm`
// placement's provider (A2 P6), the macOS base-image pipeline's inputs (M3) and a container's gate
// record stream (C3 A5) through the host instead of a manager. The defaults serve nothing, so a host
// with no VM family, no macOS base and no gate (and every host written before them) still conforms.

extension WorkspaceHost {
    /// Default: no `.vm` placement.
    public func vmExecProvider() -> (any WorkspaceExecProvider)? { nil }

    /// Default: no macOS base is built here.
    public var macOSBaseImageBranding: MacOSBaseImageBranding? { nil }

    /// Default: no macOS base-image host port.
    public func macOSBaseImageHost(_ families: WorkspaceFamilies) -> (any MacOSBaseImageHostPort)? {
        nil
    }

    /// Default: no base-image provisioner.
    public func baseImageProvisioner(_ families: WorkspaceFamilies)
        -> (any VMBaseImageProvisioner)?
    {
        nil
    }

    /// Default: no gate transport.
    public func gateTransport(_ families: WorkspaceFamilies, name: String) async
        -> (any HydrangeaGateTransport)?
    {
        nil
    }

    /// Stream container `name`'s gate records (event batches, resolver answers, cgroup bindings, in
    /// the guest's order) to `onRecords` until the guest ends the stream or the calling task is
    /// cancelled (C3 A5's subscription). Returns `false` at once when no transport serves `name`.
    @discardableResult
    public func gateRecords(
        _ families: WorkspaceFamilies, name: String,
        onRecords: @Sendable @escaping ([HydrangeaGateStreamRecord]) async -> Void
    ) async throws -> Bool {
        guard let transport = await gateTransport(families, name: name) else { return false }
        try await transport.records(onRecords: onRecords)
        return true
    }
}
