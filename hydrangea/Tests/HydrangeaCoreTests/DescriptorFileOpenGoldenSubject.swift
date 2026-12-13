// The app's side of the U1 golden capture (`DescriptorFileOpenGoldenTests.swift`): the app names this type
// `SessionFileOpen` (`typealias SessionFileOpen = DescriptorFileOpen` in NucleicCore). At the round's base this file
// was, in the capture's staging copy only, a verbatim copy of the old `Sources/NucleicCore/SessionFileOpen.swift`
// plus `typealias GoldenAppOpen = SessionFileOpen`.

@_spi(HostSafety) import HydrangeaHostSafety

typealias GoldenAppOpen = DescriptorFileOpen
