import HydrangeaProtocol

// The Intelligence rail's vocabulary — the level ladder, prompt purposes, the deterministic
// classifier, and the rail's fraction↔level geometry — lives in **NucleicProtocol**
// (`Intelligence/PromptPurpose.swift`, `Intelligence/IntelligenceSliderMath.swift`), because the
// iOS remote renders its own rail and links only that package. Nothing about these types is
// host-specific: they are pure Foundation, and both surfaces must agree on them exactly or the
// phone's preview would name a different stop than the Mac routes.
//
// NucleicCore re-exports them under their original names so every host call site — the router,
// the composers, the session record, the tests — is unchanged by where they now live.

public typealias IntelligenceLevel = HydrangeaProtocol.IntelligenceLevel
public typealias PromptPurpose = HydrangeaProtocol.PromptPurpose
public typealias PurposeVerdict = HydrangeaProtocol.PurposeVerdict
public typealias HeuristicPurposeClassifier = HydrangeaProtocol.HeuristicPurposeClassifier
public typealias IntelligenceSliderMath = HydrangeaProtocol.IntelligenceSliderMath
