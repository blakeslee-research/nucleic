import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaContinuity

@testable import HydrangeaNode

@Suite("HydrangeaNode dispatch profile")
struct HydrangeaNodeProfileTests {
    @Test("A full profile without dispatch is rejected")
    func fullProfileWithoutDispatchDelegateIsRejected() {
        #expect(throws: HydrangeaNode.ConfigurationError.dispatchDelegateRequired(profile: .full)) {
            _ = try HydrangeaNode(
                configuration: configuration(profile: .full),
                delegates: delegates(dispatch: nil))
        }
    }

    @Test("Phone and headless profiles deliberately accept nil dispatch")
    func nonFullProfilesWithoutDispatchDelegateAreAccepted() throws {
        _ = try HydrangeaNode(
            configuration: configuration(profile: .phone),
            delegates: delegates(dispatch: nil))
        _ = try HydrangeaNode(
            configuration: configuration(profile: .headless),
            delegates: delegates(dispatch: nil))
    }

    @Test("A full profile accepts a wired dispatch delegate")
    func fullProfileWithDispatchDelegateIsAccepted() throws {
        _ = try HydrangeaNode(
            configuration: configuration(profile: .full),
            delegates: delegates(dispatch: FakeDispatchDelegate()))
    }

    @Test("The dependency-injected public init validates the dispatch delegate like the facade")
    func dependencyInjectedInitRejectsFullProfileWithoutDispatch() throws {
        func dependencies(_ delegates: HydrangeaNode.Delegates) -> HydrangeaNodeServerDependencies {
            .live(
                hostObservation: delegates.hostObservation,
                hostControl: delegates.hostControl,
                appMessages: delegates.appMessages,
                liveViews: delegates.liveViews)
        }
        let missing = delegates(dispatch: nil)
        #expect(throws: HydrangeaNode.ConfigurationError.dispatchDelegateRequired(profile: .full)) {
            _ = try HydrangeaNode(
                configuration: configuration(profile: .full),
                delegates: missing,
                serverDependencies: dependencies(missing))
        }
        let wired = delegates(dispatch: FakeDispatchDelegate())
        _ = try HydrangeaNode(
            configuration: configuration(profile: .full),
            delegates: wired,
            serverDependencies: dependencies(wired))
    }

    @Test("Profile governs dispatch only")
    func otherOptionalDelegatesRemainOptional() throws {
        let configured = delegates(dispatch: FakeDispatchDelegate())
        #expect(configured.credentials == nil)
        #expect(configured.intelligence == nil)
        #expect(configured.transferPayloads == nil)
        _ = try HydrangeaNode(
            configuration: configuration(profile: .full),
            delegates: configured)
    }

    @Test("The fake card preserves the v1-empty scoring fields")
    func fakeDispatchPresenceCardIsV1Empty() async {
        let card = await FakeDispatchDelegate().presenceCard()
        #expect(card.maxConcurrent == nil)
        #expect(card.backends.isEmpty)
    }

    private func configuration(
        profile: HydrangeaNode.Profile
    ) -> HydrangeaNode.Configuration {
        HydrangeaNode.Configuration(
            hostName: "Profile Test",
            selfKind: .mac,
            transports: TransportSelection(enabled: [], directPathEnabled: false),
            inboundPairingPolicy: .requireApproval,
            durabilityStoreRoot: FileManager.default.temporaryDirectory
                .appendingPathComponent("hydrangea-profile-tests", isDirectory: true),
            profile: profile)
    }

    private func delegates(
        dispatch: (any HydrangeaDispatchDelegate)?
    ) -> HydrangeaNode.Delegates {
        HydrangeaNode.Delegates(
            host: NodeTestHostDelegate(),
            durability: NodeTestEmptyDurabilityDataSource(),
            dispatch: dispatch)
    }
}
