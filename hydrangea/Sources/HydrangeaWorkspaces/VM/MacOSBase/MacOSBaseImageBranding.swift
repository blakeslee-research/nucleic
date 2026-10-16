import Foundation

/// Every string the macOS base-image pipeline writes into a guest, a certificate or a profile that
/// names the product (C1 plan §2.3.1). The SDK carries no default: the embedding app supplies a value
/// that reproduces its existing bytes exactly (pinned by the `hydrangea/fixtures/macos-base/v1`
/// golden corpus, §2.3.2), and a daemon with no product of its own supplies neutral strings.
///
/// Nothing here is a secret, and none of it is persisted with a base: the per-base MDM state keeps
/// its own copy of the server name, port, organization and device name (`MDMConfiguration`), so a
/// change to the branding never re-points an enrolled base.
public struct MacOSBaseImageBranding: Sendable, Equatable, Codable {
    /// `PayloadDisplayName` of each enrollment-profile payload, as System Settings shows them.
    public struct PayloadDisplayNames: Sendable, Equatable, Codable {
        /// The top-level configuration profile.
        public var profile: String
        /// The `com.apple.security.root` payload carrying the local CA.
        public var rootCertificate: String
        /// The `com.apple.security.pkcs12` payload carrying the device identity.
        public var deviceIdentity: String
        /// The `com.apple.mdm` management payload.
        public var management: String

        public init(profile: String, rootCertificate: String, deviceIdentity: String, management: String) {
            self.profile = profile
            self.rootCertificate = rootCertificate
            self.deviceIdentity = deviceIdentity
            self.management = management
        }
    }

    /// File names the pipeline stages into the guest share or names inside a profile.
    public struct ArtifactFileNames: Sendable, Equatable, Codable {
        /// The CA root (DER), staged for the guest's trust pre-flight and named by the root payload.
        public var caCertificate: String
        /// The enrollment `.mobileconfig`.
        public var enrollmentProfile: String
        /// The in-guest enroll script.
        public var enrollScript: String
        /// `PayloadCertificateFileName` of the device-identity PKCS#12 payload.
        public var deviceIdentityPKCS12: String

        public init(
            caCertificate: String, enrollmentProfile: String, enrollScript: String,
            deviceIdentityPKCS12: String
        ) {
            self.caCertificate = caCertificate
            self.enrollmentProfile = enrollmentProfile
            self.enrollScript = enrollScript
            self.deviceIdentityPKCS12 = deviceIdentityPKCS12
        }
    }

    /// The DNS name the MDM server's TLS leaf is issued for and the profile's URLs use. A name, never
    /// an IP; the guest pins it to the NAT gateway in `/etc/hosts`.
    public var mdmServerDNSName: String
    /// The port the host MDM listener binds.
    public var mdmPort: Int
    /// The organization in the CA subject and the profile's `PayloadOrganization`.
    public var organization: String
    /// The enrolled device's label (Device Management) and the device identity's subject.
    public var deviceName: String
    /// The local root CA's common name.
    public var rootCACommonName: String
    /// The common name of the leaf that signs profiles.
    public var signingCommonName: String
    /// The device identity's common name when the CSR carries no subject.
    public var deviceIdentityCommonName: String
    /// The enrollment profile's top-level `PayloadIdentifier`; payload identifiers append to it.
    public var enrollmentProfileIdentifier: String
    /// The enrollment profile's `PayloadDescription`.
    public var enrollmentProfileDescription: String
    public var payloadDisplayNames: PayloadDisplayNames
    /// The `friendlyName` bag attribute of the device identity's PKCS#12, which also labels the
    /// keychain item the import creates.
    public var pkcs12FriendlyName: String
    public var artifactFileNames: ArtifactFileNames
    /// The comment line that follows the enroll script's shebang (including its leading `# `). The
    /// script's next comment line continues it ("SIP-on; only the /etc/hosts pin uses passwordless
    /// sudo. …"), so it should end mid-sentence the way the app's does.
    public var enrollScriptHeader: String
    /// The first line of the generated common-package installer (including its leading `# `).
    public var packageInstallerHeader: String

    public init(
        mdmServerDNSName: String,
        mdmPort: Int,
        organization: String,
        deviceName: String,
        rootCACommonName: String,
        signingCommonName: String,
        deviceIdentityCommonName: String,
        enrollmentProfileIdentifier: String,
        enrollmentProfileDescription: String,
        payloadDisplayNames: PayloadDisplayNames,
        pkcs12FriendlyName: String,
        artifactFileNames: ArtifactFileNames,
        enrollScriptHeader: String,
        packageInstallerHeader: String
    ) {
        self.mdmServerDNSName = mdmServerDNSName
        self.mdmPort = mdmPort
        self.organization = organization
        self.deviceName = deviceName
        self.rootCACommonName = rootCACommonName
        self.signingCommonName = signingCommonName
        self.deviceIdentityCommonName = deviceIdentityCommonName
        self.enrollmentProfileIdentifier = enrollmentProfileIdentifier
        self.enrollmentProfileDescription = enrollmentProfileDescription
        self.payloadDisplayNames = payloadDisplayNames
        self.pkcs12FriendlyName = pkcs12FriendlyName
        self.artifactFileNames = artifactFileNames
        self.enrollScriptHeader = enrollScriptHeader
        self.packageInstallerHeader = packageInstallerHeader
    }
}
