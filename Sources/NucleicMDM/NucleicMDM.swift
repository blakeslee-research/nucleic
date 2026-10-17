// The app's MDM module is now the SDK's `HydrangeaWorkspacesMDM` (hydrangea/docs/
// HYDRANGEA_WORKSPACES_C1_PLAN.md §2.3, slice M1). This shim re-exports it and holds Nucleic's
// branding; since M2 every caller passes that branding explicitly, so no pre-move entry point is
// left here. Removed in X1, when the constant moves beside the app's base-image host port.
@_exported import HydrangeaWorkspacesMDM
import Foundation
import HydrangeaWorkspaces

extension MacOSBaseImageBranding {
    /// Nucleic's strings, byte for byte what the app wrote before the move. Pinned by
    /// `hydrangea/fixtures/macos-base/v1/branding.json` (`MacOSBaseImageGoldenTests`); changing any
    /// of them changes what every new base's guest is given, and the enrollment-profile fields
    /// would no longer match an enrolled base.
    public static let nucleic = MacOSBaseImageBranding(
        mdmServerDNSName: "mdm.nucleic.internal",
        mdmPort: 8443,
        organization: "Nucleic",
        deviceName: "Nucleic macOS Guest",
        rootCACommonName: "Nucleic MDM Root CA",
        signingCommonName: "Nucleic Profile Signing",
        deviceIdentityCommonName: "Nucleic Managed Device",
        enrollmentProfileIdentifier: "xyz.blakeslee.nucleic.mdm.enroll",
        enrollmentProfileDescription:
            "Enrolls this macOS guest in the local Nucleic MDM so it can receive privacy "
            + "(PPPC/FDA) and notification-policy profiles with SIP enabled.",
        payloadDisplayNames: PayloadDisplayNames(
            profile: "Nucleic MDM Enrollment",
            rootCertificate: "Nucleic MDM Root CA",
            deviceIdentity: "Nucleic Device Identity",
            management: "Nucleic Device Management"),
        pkcs12FriendlyName: "Nucleic Device Identity",
        artifactFileNames: ArtifactFileNames(
            caCertificate: "nucleic-mdm-ca.cer",
            enrollmentProfile: "nucleic-mdm-enroll.mobileconfig",
            enrollScript: "mdm-enroll.sh",
            deviceIdentityPKCS12: "nucleic-device.p12"),
        enrollScriptHeader:
            "# Nucleic MDM enroll — staged + run by provisioning (docs/MACOS_VM_MDM.md §4). "
            + "Console user,",
        packageInstallerHeader:
            "# Nucleic common-package installer (generated from Settings → Common packages)")
}
