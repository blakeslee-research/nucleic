import Foundation

/// The viewer's "Optimize remote streaming" setting (docs/REMOTE_LIVE_VIEWS.md §10.1). One switch
/// on the **viewing** device, on by default, that each view carries in its params: deflated text
/// blobs, and for the VM screen H.264 with change detection and adaptive bitrate. Off falls back to
/// plain blobs and per-frame JPEG. The structural savings (batching, credit, pausing, tiers, relay
/// caps) are not behind it; turning them off would only waste bandwidth.
public enum RemoteStreamingSettings {
    public static let optimizeKey = "remoteStreaming.optimize"

    /// Read through `object(forKey:)` so an unset key is the default, on.
    public static func optimize(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: optimizeKey) as? Bool ?? true
    }
}
