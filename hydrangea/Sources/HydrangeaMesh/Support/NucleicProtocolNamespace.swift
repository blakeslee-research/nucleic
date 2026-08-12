// Extraction shim: SyncHostBridge's convergent source qualifies SessionSummary through the old
// NucleicProtocol module name. The module itself is now HydrangeaProtocol, so this namespace
// preserves that single qualified lookup without changing the copied file beyond import lines.
import HydrangeaProtocol

public enum NucleicProtocol {
    public typealias SessionSummary = HydrangeaProtocol.SessionSummary
}
