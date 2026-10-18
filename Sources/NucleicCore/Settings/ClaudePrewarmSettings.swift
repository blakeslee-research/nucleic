import Foundation

/// Off until real Claude proves stream-json resume with open, empty stdin is inert.
public enum ClaudePrewarmSettings {
    public static let defaultsKey = "nucleic.resuscitation.claudePrewarm"
    public static var enabled: Bool { UserDefaults.standard.bool(forKey: defaultsKey) }
}
