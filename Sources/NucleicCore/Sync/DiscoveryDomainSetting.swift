import Foundation
import HydrangeaMesh

/// App/MDM persistence facade for routed DNS-SD discovery. Environment values take precedence
/// over `UserDefaults`; the default mode is explicitly off.
public enum DiscoveryDomainSetting {
    public typealias Mode = DiscoveryDomainMode

    public static let domainsDefaultsKey = DiscoveryDomainConfiguration.domainsDefaultsKey
    public static let domainsEnvironmentKey = DiscoveryDomainConfiguration.domainsEnvironmentKey
    public static let modeDefaultsKey = DiscoveryDomainConfiguration.modeDefaultsKey
    public static let modeEnvironmentKey = DiscoveryDomainConfiguration.modeEnvironmentKey

    public static func resolveMode(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard
    ) -> Mode {
        DiscoveryDomainConfiguration.resolveMode(environment: environment, defaults: defaults)
    }

    public static func resolveDomains(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard
    ) -> [String] {
        DiscoveryDomainConfiguration.resolveDomains(environment: environment, defaults: defaults)
    }

    public static func parseDomains(_ raw: String) -> [String] {
        DiscoveryDomainConfiguration.parseDomains(raw)
    }

    public static func serializeDomains(_ domains: [String]) -> String {
        DiscoveryDomainConfiguration.serializeDomains(domains)
    }

    public static func normalize(_ raw: String) -> String? {
        DiscoveryDomainConfiguration.normalize(raw)
    }

    public static func save(
        domains: [String], mode: Mode, defaults: UserDefaults = .standard
    ) {
        defaults.set(serializeDomains(domains), forKey: domainsDefaultsKey)
        defaults.set(mode.rawValue, forKey: modeDefaultsKey)
    }
}
