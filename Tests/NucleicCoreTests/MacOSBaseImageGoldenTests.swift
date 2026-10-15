#if os(macOS)
import Foundation
import NucleicMDM
import Testing

@testable import NucleicCore

/// Nucleic's half of the macOS base-image golden corpus (`hydrangea/fixtures/macos-base/v1/`,
/// hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md §2.3.2). The SDK's `MacOSBaseGoldenCorpusTests`
/// renders every MDM file from the corpus's `branding.json` and must reproduce the bytes captured
/// before the module moved (C1 M1); this suite pins that the app's branding *is* that file, that the
/// pre-move entry points the app still calls produce the same bytes, and the base-stamp and
/// package inputs that stay in the app until M2/M3.
///
/// The base stamp matters most: `reprovisionStaleBaseImagesIfNeeded` rebuilds any base whose
/// recorded recipe differs from the current one, so a changed number here re-provisions (and
/// re-enrolls) every user's base.
///
/// After an intentional change, regenerate the app-owned files with
///
///     NUCLEIC_UPDATE_MACOS_BASE_FIXTURES=1 swift test --filter MacOSBaseImageGoldenTests
///
/// then the SDK's (`HYDRANGEA_UPDATE_MACOS_BASE_FIXTURES=1` in `hydrangea/`), and review the diff.
@Suite("macOS base image golden (C1 M1)")
struct MacOSBaseImageGoldenTests {
    static let corpus: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // NucleicCoreTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // repo root
        .appendingPathComponent("hydrangea/fixtures/macos-base/v1", isDirectory: true)

    static var regenerate: Bool {
        ProcessInfo.processInfo.environment["NUCLEIC_UPDATE_MACOS_BASE_FIXTURES"] == "1"
    }

    /// The same fixed topic the SDK's corpus renders with.
    static let topicUUID = UUID(uuidString: "6F1A2B3C-4D5E-4F60-8172-8394A5B6C7D8")!

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value) + Data("\n".utf8)
    }

    /// Compare `bytes` with the corpus file `name`, or rewrite it when regenerating.
    static func pin(_ bytes: Data, as name: String) throws {
        let url = corpus.appendingPathComponent(name)
        if regenerate {
            try bytes.write(to: url)
            return
        }
        let pinned = try Data(contentsOf: url)
        #expect(
            bytes == pinned,
            "\(name) differs from the corpus:\n\(String(decoding: bytes, as: UTF8.self))")
    }

    @Test func theAppsBrandingIsTheCorpusBranding() throws {
        try Self.pin(Self.encode(MacOSBaseImageBranding.nucleic), as: "branding.json")
        let decoded = try JSONDecoder().decode(
            MacOSBaseImageBranding.self,
            from: Data(contentsOf: Self.corpus.appendingPathComponent("branding.json")))
        #expect(decoded == .nucleic)
    }

    /// The entry points the app's MDM glue and `mdm-spike` still call resolve to Nucleic's branding
    /// and render the corpus bytes.
    @Test func thePreMoveEntryPointsRenderTheCorpus() throws {
        let legacy = MDMConfiguration.generate(topicUUID: Self.topicUUID)
        #expect(legacy == .generate(branding: .nucleic, topicUUID: Self.topicUUID))
        try Self.pin(Self.encode(legacy), as: "mdm-configuration.json")
        #expect(MDMConfiguration.generate(port: 9443).port == 9443)

        let names = try JSONDecoder().decode(
            [String: String].self,
            from: Data(contentsOf: Self.corpus.appendingPathComponent("artifact-file-names.json")))
        #expect(MDMServerController.Artifact.caCert == names["caCertificate"])
        #expect(MDMServerController.Artifact.profile == names["enrollmentProfile"])
        #expect(MDMServerController.Artifact.enrollScript == names["enrollScript"])
        #expect(MacOSBaseImageBranding.nucleic.artifactFileNames.deviceIdentityPKCS12
            == names["deviceIdentityPKCS12"])

        let controller = try MDMServerController.makeFresh(config: legacy)
        #expect(controller.branding == .nucleic)
        let script = try Data(contentsOf: Self.corpus.appendingPathComponent("mdm-enroll.sh"))
        #expect(Data(controller.enrollScript().utf8) == script)
        let open = try String(
            contentsOf: Self.corpus.appendingPathComponent("open-enrollment-profile-command.txt"),
            encoding: .utf8)
        #expect(
            controller.openEnrollmentProfileCommand(
                guestShareDirectory: "/Volumes/My Shared Files/mdm") + "\n" == open)
    }

    struct BaseStamp: Codable, Equatable {
        var macOSProvisioningRecipe: Int
        var linuxProvisioningRecipe: Int
    }

    #if arch(arm64)
    /// The recipe numbers every existing base was sealed with. Unchanged by the move, so no base
    /// is rebuilt or re-enrolled because of it.
    @Test func theBaseStampIsUnchanged() throws {
        try Self.pin(
            Self.encode(BaseStamp(
                macOSProvisioningRecipe: MacVMEngine.macOSProvisioningRecipe,
                linuxProvisioningRecipe: MacVMEngine.linuxProvisioningRecipe)),
            as: "base-stamp.json")
    }
    #endif

    struct CatalogEntry: Codable, Equatable {
        var id: String
        var name: String
        var summary: String
        var available: Bool
        var installable: Bool
        var unavailableNote: String?
        var installScript: String?
    }

    /// The common-package catalog the user selects from, and the installer header the branding now
    /// carries (the installer itself moves in M2; until then its literal must equal the branding's).
    @Test func thePackageSelectionInputsAreUnchanged() throws {
        try Self.pin(
            Self.encode(MacVMPackage.catalog.map {
                CatalogEntry(
                    id: $0.id, name: $0.name, summary: $0.summary, available: $0.available,
                    installable: $0.isInstallable, unavailableNote: $0.unavailableNote,
                    installScript: $0.installScript)
            }),
            as: "common-packages.json")
        let source = try String(
            contentsOf: Self.corpus
                .deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/NucleicCore/MacVM/MacVMPackage.swift"),
            encoding: .utf8)
        #expect(source.contains(
            "var body = \"\(MacOSBaseImageBranding.nucleic.packageInstallerHeader)\\n\""))
    }
}
#endif
