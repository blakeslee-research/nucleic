import Foundation
#if canImport(os)
import os
#endif

/// The on-disk format guard for the data root (incident 2026-10-23, D7 cross-channel exposure).
///
/// Beta and Canary share ONE data root, and canonical writing has no compatibility gate, so an
/// older build could read transcript records a newer build had written and then write back over
/// them. Owner decision (2026-10-25): keep the shared root, add no migration, and make an OLDER
/// build refuse to WRITE (never to read) a root a NEWER build has advanced. Tolerant readers are
/// a separate task.
///
/// A small marker file, ``NucleicPaths/dataRootFormatMarkerURL``, records the highest format
/// version any build has stamped plus which build stamped it. On launch ``resolve(markerURL:currentVersion:build:now:warn:)``
/// returns a ``Verdict``:
/// - marker absent, unreadable/corrupt, or lower than ``currentVersion``: the build stamps the
///   marker (atomic write) and the root is ``Verdict/writable``. A corrupt marker is logged and
///   treated as absent — it never makes a root read-only by accident.
/// - marker equal: writable, marker untouched.
/// - marker higher: ``Verdict/readOnly``; the marker is left alone and every write entry point
///   must refuse with ``DataRootReadOnlyError`` (see ``Verdict/requireWritable()``).
public enum DataRootFormatVersion {
    /// This build's on-disk format version. 1 is the first stamped format.
    ///
    /// **Bump this whenever the on-disk transcript / database / archive format gains records or
    /// columns an older reader cannot understand** (a new `AgentEvent` kind, a new migration, a
    /// new archive layout). Forgetting to bump is the failure this guard exists to prevent.
    public static let currentVersion = 1

    public static let markerFileName = "format-version.json"

    private static let verdictLock = NSLock()
    private nonisolated(unsafe) static var launchVerdicts: [String: Verdict] = [:]
    private nonisolated(unsafe) static var sessionVerdicts: [String: Verdict] = [:]

    public static func registerSessionsRoot(_ root: URL, verdict: Verdict) {
        verdictLock.lock()
        defer { verdictLock.unlock() }
        sessionVerdicts[root.standardizedFileURL.path] = verdict
    }

    /// Openers and AppStore share one launch decision for each data root.
    public static func verdict(forDataRoot root: URL) -> Verdict {
        verdictLock.lock()
        defer { verdictLock.unlock() }
        let key = root.standardizedFileURL.path
        if let verdict = launchVerdicts[key] { return verdict }
        let verdict = resolve(markerURL: root.appendingPathComponent(markerFileName))
        launchVerdicts[key] = verdict
        return verdict
    }

    public static func verdict(forSessionDirectory directory: URL) -> Verdict {
        let sessions = directory.deletingLastPathComponent().standardizedFileURL
        verdictLock.lock()
        let registered = sessionVerdicts[sessions.path]
        verdictLock.unlock()
        if let registered { return registered }
        let root = sessions.deletingLastPathComponent()
        let marker = root.appendingPathComponent(markerFileName)
        guard FileManager.default.fileExists(atPath: marker.path) else { return .writable }
        return verdict(forDataRoot: root)
    }

    /// The marker's JSON shape.
    public struct Marker: Codable, Equatable, Sendable {
        public var version: Int
        /// The build that stamped it (`CFBundleShortVersionString (CFBundleVersion)`).
        public var writtenBy: String
        public var writtenAt: Date

        public init(version: Int, writtenBy: String, writtenAt: Date) {
            self.version = version
            self.writtenBy = writtenBy
            self.writtenAt = writtenAt
        }
    }

    public enum Verdict: Equatable, Sendable {
        case writable
        /// A newer build advanced the root; `writtenBy` is that build, `version` its format.
        case readOnly(version: Int, writtenBy: String)

        public var isReadOnly: Bool {
            if case .readOnly = self { return true }
            return false
        }

        /// The persistent UI notice, or nil when writable.
        public var notice: String? {
            guard case .readOnly(_, let build) = self else { return nil }
            return "This data was last written by a newer Nucleic (\(build)); "
                + "this build will not modify it."
        }

        /// Throws ``DataRootReadOnlyError`` when read-only. Call at store construction/open.
        public func requireWritable() throws {
            if case .readOnly(let version, let build) = self {
                throw DataRootReadOnlyError(foundVersion: version, writtenBy: build)
            }
        }
    }

    /// Decides this launch's verdict, stamping the marker when the root may be written.
    /// `currentVersion` and `build` are parameters only so tests can play an older/newer build.
    public static func resolve(
        markerURL: URL = NucleicPaths.dataRootFormatMarkerURL,
        currentVersion: Int = DataRootFormatVersion.currentVersion,
        build: String = DataRootFormatVersion.currentBuildDescription,
        now: Date = Date(),
        warn: (String) -> Void = DataRootFormatVersion.logWarning
    ) -> Verdict {
        var existing: Marker?
        if let data = try? Data(contentsOf: markerURL) {
            do {
                existing = try makeDecoder().decode(Marker.self, from: data)
            } catch {
                warn("Ignoring corrupt data-root marker at \(markerURL.path): \(error)")
            }
        }
        if let existing, existing.version > currentVersion {
            return .readOnly(version: existing.version, writtenBy: existing.writtenBy)
        }
        // Equal: leave the marker (and its writtenBy) alone — nothing advanced.
        if let existing, existing.version == currentVersion { return .writable }
        let marker = Marker(version: currentVersion, writtenBy: build, writtenAt: now)
        do {
            try stamp(marker, to: markerURL)
        } catch {
            // Failing to stamp must not lock the user out; the next launch retries.
            warn("Could not stamp data-root marker at \(markerURL.path): \(error)")
        }
        return .writable
    }

    /// Atomic temp-file + rename write. Concurrent launches each write a complete document, so
    /// the marker is never torn. A re-read just before the rename keeps a slower, older launch
    /// from downgrading a marker a newer launch stamped in the meantime.
    static func stamp(_ marker: Marker, to url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(marker)
        let temp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(markerFileName).\(UUID().uuidString).tmp")
        try data.write(to: temp)
        defer { try? fm.removeItem(at: temp) }
        if let current = try? Data(contentsOf: url),
            let raced = try? makeDecoder().decode(Marker.self, from: current),
            raced.version > marker.version
        {
            return
        }
        if rename(temp.path, url.path) != 0 {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    public static var currentBuildDescription: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "unknown"
        let build = info?["CFBundleVersion"] as? String ?? "unknown"
        return "\(version) (\(build))"
    }

    public static func logWarning(_ message: String) {
        #if canImport(os)
        Logger(subsystem: "com.nucleic", category: "data-root-format").warning(
            "\(message, privacy: .public)")
        #else
        FileHandle.standardError.write(Data("[data-root-format] \(message)\n".utf8))
        #endif
    }

    private static func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}

/// The single typed error every gated write entry point throws when the data root was advanced by
/// a newer build.
public struct DataRootReadOnlyError: Error, Equatable, LocalizedError, Sendable {
    public let foundVersion: Int
    public let writtenBy: String

    public var errorDescription: String? {
        "This data was last written by a newer Nucleic (\(writtenBy)); this build will not modify it."
    }
}
