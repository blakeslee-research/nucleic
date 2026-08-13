import AppKit
import Testing

@testable import NucleicApp

/// Covers the High Contrast setting: how an appearance is classified light/dark, and the one place
/// the contrast flag crosses from stored setting into the color providers.
///
/// The regression these guard against is a desync between the toggle and the screen. That was
/// possible because the flag's in-memory mirror was written by one observer while a *different*
/// one re-keyed the view tree that made the providers re-read it — one `UserDefaults` write woke
/// both in no fixed order, and a rebuild that went first resolved every color against the previous
/// value. `HighContrast.sync` collapses those into a single ordered step, and the last two tests
/// pin the property that makes the collapse work: the value written to the mirror is the value
/// handed back to key the rebuild.
@MainActor
@Suite("Appearance high contrast")
struct AppearanceHighContrastTests {
    /// The eight system appearances and whether each is dark. All four `.accessibilityHighContrast*`
    /// names are included because macOS hands them to us when System Settings → Accessibility →
    /// Display → Increase contrast is on, even though we can't construct one ourselves.
    private static let systemAppearances: [(NSAppearance.Name, Bool)] = [
        (.aqua, false),
        (.vibrantLight, false),
        (.darkAqua, true),
        (.vibrantDark, true),
        (.accessibilityHighContrastAqua, false),
        (.accessibilityHighContrastVibrantLight, false),
        (.accessibilityHighContrastDarkAqua, true),
        (.accessibilityHighContrastVibrantDark, true),
    ]

    private static func appearance(_ name: NSAppearance.Name) throws -> NSAppearance {
        try #require(NSAppearance(named: name), "system appearance \(name.rawValue) unavailable")
    }

    // MARK: - Classifying an appearance

    @Test func classifiesEverySystemAppearance() throws {
        for (name, expected) in Self.systemAppearances {
            #expect(AppearanceClassifier.isDark(try Self.appearance(name)) == expected,
                    "\(name.rawValue)")
        }
    }

    /// `isDark` reads its name sets to stay off `bestMatch`, which is too expensive for a path that
    /// runs on every color resolve during render. That shortcut is only sound while the sets agree
    /// with AppKit, so check each against AppKit's own answer — this is what would catch them
    /// drifting if a future macOS reclassified one of these.
    @Test func nameSetsAgreeWithBestMatch() throws {
        for (name, _) in Self.systemAppearances {
            let appearance = try Self.appearance(name)
            let viaBestMatch = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            #expect(AppearanceClassifier.isDark(appearance) == viaBestMatch, "\(name.rawValue)")
        }
    }

    /// Why High Contrast can't be carried by the appearance the way light/dark is, asserted rather
    /// than left as a comment: AppKit will not construct its own high-contrast appearances on
    /// request. Asking for one hands back the plain variant — the *same object*, not merely an
    /// equivalent one — so setting `NSApp.appearance` to it would be a no-op, and classifying an
    /// appearance could never recover the app's own setting. Those names only ever arrive from the
    /// system, when the OS-wide Increase contrast setting is on.
    ///
    /// If this ever starts failing, the far better design is available: fold the setting into
    /// `NSApp.appearance`, let AppKit drive the recolor, and drop the `.id` re-keying entirely.
    @Test func appKitRefusesToBuildItsHighContrastAppearances() throws {
        let pairs: [(NSAppearance.Name, NSAppearance.Name)] = [
            (.accessibilityHighContrastAqua, .aqua),
            (.accessibilityHighContrastDarkAqua, .darkAqua),
            (.accessibilityHighContrastVibrantLight, .vibrantLight),
            (.accessibilityHighContrastVibrantDark, .vibrantDark),
        ]
        for (requested, collapsesTo) in pairs {
            let appearance = try Self.appearance(requested)
            #expect(appearance === (try Self.appearance(collapsesTo)), "\(requested.rawValue)")
            #expect(appearance.name == collapsesTo, "\(requested.rawValue)")
        }
    }

    // MARK: - The setting reaching the providers

    /// `sync` returns exactly what it was given, so a caller can key its `.id` on the return value
    /// and be certain the mirror it just wrote is the one that rebuild will resolve against. A
    /// `sync` that returned anything else — or wrote anything else — would reopen the desync.
    @Test func syncMirrorsTheValueItReturns() {
        let original = HighContrast.isEnabled
        defer { HighContrast.sync(original) }

        for enabled in [true, false, true] {
            #expect(HighContrast.sync(enabled) == enabled)
            #expect(HighContrast.isEnabled == enabled)
        }
    }

    private static func resolve(_ color: NSColor, in name: NSAppearance.Name) throws -> NSColor {
        var resolved: NSColor?
        try Self.appearance(name).performAsCurrentDrawingAppearance {
            resolved = color.usingColorSpace(.sRGB)
        }
        return try #require(resolved, "\(name.rawValue) resolved no sRGB value")
    }

    /// The other half of that guarantee: a provider resolved *after* `sync` reflects the value
    /// `sync` was given, in both schemes and in both directions. Together with the test above, the
    /// contrast on screen is a function of the value keying the rebuild — which is the value the
    /// switch is showing.
    @Test func providersFollowTheSyncedValue() throws {
        let original = HighContrast.isEnabled
        defer { HighContrast.sync(original) }
        let color = AppTheme.primaryTextNSColor

        for scheme: NSAppearance.Name in [.aqua, .darkAqua] {
            HighContrast.sync(false)
            let normal = try Self.resolve(color, in: scheme)
            HighContrast.sync(true)
            let boosted = try Self.resolve(color, in: scheme)
            #expect(normal != boosted, "\(scheme.rawValue)")

            // Back again from the same color object: the mirror is read per resolve, not latched
            // at first use, so a toggle off has to walk the value back.
            HighContrast.sync(false)
            #expect(try Self.resolve(color, in: scheme) == normal, "\(scheme.rawValue)")

            // High contrast pushes prose away from its background: darker on light, lighter on dark.
            if scheme == .aqua {
                #expect(boosted.brightnessComponent < normal.brightnessComponent)
            } else {
                #expect(boosted.brightnessComponent > normal.brightnessComponent)
            }
        }
    }
}
