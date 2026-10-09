// NucleicCore builds on the shared, platform-agnostic value types in NucleicProtocol
// (the sync wire layer, plus the identifiers/event model it projects). Re-export them so
// the rest of NucleicCore — and anything importing NucleicCore — keeps referencing
// AgentEvent, SessionID, Decision, DiffStat, SessionStatus, the wire messages, etc.
// unqualified, exactly as before the NucleicProtocol split.
@_exported import HydrangeaProtocol
