import Foundation
import HydrangeaProtocol

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// OPT-0.9: the one check a step checkpoint's `native.relativePath` passes before a plugin joins it to a
/// config home (`<CLAUDE_CONFIG_DIR>/<relativePath>`, `<CODEX_HOME>/<relativePath>`) and reads the file.
///
/// The path comes from a peer's checkpoint (a move to this host, a third-party host). The app filters it on
/// transfer (`AppStore+Transfer.swift`, `HostPathBytes.isPlainRelative(own, minComponents: 3)` under `projects/`),
/// but a `hydrangead` or third-party host reaches the plugin without the app, so the plugin refuses it itself.
///
/// Judged on the path's BYTES, never on `Character`s: a `/` followed by a combining mark (U+0301) or preceded by a
/// prepended-class code point (U+0600) is one grapheme cluster, so `split(separator: "/")` misses that separator while
/// the kernel walks through it. The cut is the 0x2F byte only (`HydrangeaPathBytes.components`, empty pieces kept).
///
/// `package`, not `public`: the plugins are targets of the same package.
package enum CheckpointPath {
    /// The longest path accepted, in bytes (Linux and macOS `PATH_MAX`).
    package static let maxBytes = 4096

    /// The most components accepted unless the caller says otherwise.
    package static let defaultMaxComponents = 16

    /// Whether `relativePath` is a plain relative path a peer may name below a config home:
    /// - not empty, at most `maxBytes` bytes, and valid UTF-8 as a Swift `String` always is (a peer's bytes that were
    ///   not UTF-8 never reach here as anything but U+FFFD, which is a legal name and stays inside the home);
    /// - no NUL byte (the kernel takes it as the end of the path) and no backslash;
    /// - relative: it does not start with 0x2F;
    /// - between `minComponents` and `maxComponents` components, each a usable name: no empty piece (no leading,
    ///   trailing or doubled `/`), no `.`, no `..`;
    /// - the first component is byte-for-byte one of `allowedFirstComponents` (`projects` for Claude, `sessions` for
    ///   Codex).
    /// Pure; never touches the disk.
    package static func isValid(
        _ relativePath: String, allowedFirstComponents: [String], minComponents: Int = 1,
        maxComponents: Int = defaultMaxComponents
    ) -> Bool {
        let bytes = Array(relativePath.utf8)
        guard !bytes.isEmpty, bytes.count <= maxBytes else { return false }
        guard !bytes.contains(HydrangeaPathBytes.nul), !bytes.contains(Self.backslash) else { return false }
        // OPT-0.9 fix round 1 (9-4): no C0 control byte (newline, ESC, ...) and no DEL in any name. Such a name cannot
        // climb out of the home, but it would reach an error text and a log line as a forged line or an escape.
        guard !bytes.contains(where: { $0 < 0x20 || $0 == 0x7F }) else { return false }
        guard bytes.first != HydrangeaPathBytes.slash else { return false }
        let pieces = HydrangeaPathBytes.components(bytes)
        guard pieces.count >= max(minComponents, 1), pieces.count <= maxComponents else { return false }
        guard pieces.allSatisfy({ HydrangeaPathBytes.isComponent($0) }) else { return false }
        return allowedFirstComponents.contains { Array($0.utf8) == pieces[0] }
    }

    /// `relativePath` itself when `isValid` accepts it, else nil.
    package static func validated(
        _ relativePath: String, allowedFirstComponents: [String], minComponents: Int = 1,
        maxComponents: Int = defaultMaxComponents
    ) -> String? {
        isValid(
            relativePath, allowedFirstComponents: allowedFirstComponents,
            minComponents: minComponents, maxComponents: maxComponents) ? relativePath : nil
    }

    private static let backslash: UInt8 = 0x5C
}

/// OPT-0.9 fix round 1 (9-1): the checkpoint's file, opened so that a path that passed `CheckpointPath.isValid` (a
/// spelling) cannot lead the read anywhere but to a regular file below the session home.
///
/// A plugin reads the transcript or rollout a peer's checkpoint names, below a home an agent can write
/// (`claude-home`, `CODEX_HOME`). The agent can plant `projects/x/y.jsonl -> /dev/zero` (a read that never ends), a FIFO
/// (an open that never returns) or a link to a file outside the home. So the file is reached like this:
/// 1. containment: the parent directory, with links resolved (`realpath`), still lies inside the home, with links
///    resolved. The home is the path with the checkpoint's `relativePath` taken off the end (`localTranscriptPath`
///    and `localRolloutPath` build `home + "/" + relativePath`); with no `relativePath` the home is not known and
///    this step is skipped (the other steps still hold); with a `relativePath` the path does not end in, it is
///    `.refused` (the caller and the checkpoint disagree about the layout);
/// 2. the last component is opened without following a link (`O_NOFOLLOW`), without blocking on a FIFO
///    (`O_NONBLOCK`) and without leaking the descriptor to a child (`O_CLOEXEC`);
/// 3. `fstat` on that open descriptor: a regular file only. Its size is the one the reads below use, so a file that
///    grows afterwards is read no further than the size seen here;
/// 4. every read is `pread` on that descriptor, in 64 KiB chunks, and never past an upper bound the caller names.
/// Anything wrong in 1 to 3 is `.refused`; a file or folder that is simply not there (or not readable) is `.absent`,
/// the answer the plugins always gave for it. A link swapped in between steps 1 and 2 is the one thing left, and needs
/// write access to the home at that instant (the same party that could swap the file after this check).
///
/// `package`, not `public`. No hashing here: the plugin targets that need SHA-256 own the Crypto dependency, and feed
/// it the chunks.
package final class CheckpointFile: @unchecked Sendable {
    package enum Opening {
        /// No such file, or not readable by this process: the caller skips its checks, as it always did.
        case absent
        /// A link, a device, a FIFO, a directory, or something outside the home: treated as a mismatching file.
        case refused
        case opened(CheckpointFile)
    }

    /// The most bytes of a checkpoint's file held in memory: 1 GiB, the app's `CodexRolloutFiles.readLimit` (the same
    /// files, read into memory the same way at handoff, so a bound the app already accepts for them).
    package static let readLimit = 1 << 30

    /// The size `fstat` reported on the open descriptor, in bytes.
    package let size: UInt64

    private let descriptor: Int32

    private init(descriptor: Int32, size: UInt64) {
        self.descriptor = descriptor
        self.size = size
    }

    deinit { _ = close(descriptor) }

    /// Open `path` under the rules above. `relativePath` is the checkpoint's, to find the home.
    package static func at(path: String, relativePath: String?) -> Opening {
        let bytes = Array(path.utf8)
        guard !bytes.contains(HydrangeaPathBytes.nul),
            let cut = bytes.lastIndex(of: HydrangeaPathBytes.slash)
        else { return .refused }
        let name = Array(bytes[(cut + 1)...])
        guard HydrangeaPathBytes.isComponent(name) else { return .refused }
        let parent = cut == 0 ? "/" : String(decoding: bytes[..<cut], as: UTF8.self)

        // 1. Containment.
        switch resolve(parent) {
        case .failed(let code):
            return notThere(code) ? .absent : .refused
        case .resolved(let resolvedParent):
            if let relativePath {
                // The home is the path with `relativePath` taken off the end. A path that does not end in it
                // means the caller and the checkpoint disagree about the layout: the home cannot be known, so
                // the file is refused rather than read without a containment check.
                let tail = Array(("/" + relativePath).utf8)
                guard bytes.count > tail.count, bytes.suffix(tail.count).elementsEqual(tail) else {
                    return .refused
                }
                let home = String(decoding: bytes[..<(bytes.count - tail.count)], as: UTF8.self)
                switch resolve(home) {
                case .failed(let code):
                    return notThere(code) ? .absent : .refused
                case .resolved(let resolvedHome):
                    let inside = resolvedHome.hasSuffix("/") ? resolvedHome : resolvedHome + "/"
                    let parentSlash = resolvedParent.hasSuffix("/") ? resolvedParent : resolvedParent + "/"
                    guard parentSlash.utf8.starts(with: inside.utf8) else { return .refused }
                }
            }
        }

        // 2 and 3. Open the last component as it stands, and look at what was opened.
        let descriptor = path.withCString { open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        guard descriptor >= 0 else { return notThere(errno) ? .absent : .refused }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & 0o170000) == 0o100000, info.st_size >= 0 else {
            _ = close(descriptor)
            return .refused
        }
        return .opened(CheckpointFile(descriptor: descriptor, size: UInt64(info.st_size)))
    }

    /// Calls `body` with the file's first `count` bytes, in chunks of at most 64 KiB, in order. False (and what
    /// `body` was given is to be discarded) when `count` is more than the file's size, or a read fails, or the file
    /// ended early. With `count` over the size, nothing is read.
    package func forEachChunk(firstBytes count: UInt64, _ body: (UnsafeRawBufferPointer) -> Void) -> Bool {
        guard count <= size else { return false }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var offset: UInt64 = 0
        while offset < count {
            let want = Int(min(UInt64(buffer.count), count - offset))
            let got = buffer.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, want, off_t(offset)) }
            if got < 0 {
                if errno == EINTR { continue }
                return false
            }
            if got == 0 { return false }
            buffer.withUnsafeBytes { body(UnsafeRawBufferPointer(rebasing: $0[..<got])) }
            offset += UInt64(got)
        }
        return true
    }

    /// The file's first `count` bytes, or nil when `count` is more than the file holds or more than `limit`, or a
    /// read fails. Nothing is read in the first two cases.
    package func bytes(firstBytes count: UInt64, limit: Int = CheckpointFile.readLimit) -> Data? {
        guard count <= size, count <= UInt64(max(limit, 0)) else { return nil }
        var data = Data()
        data.reserveCapacity(Int(count))
        guard forEachChunk(firstBytes: count, { data.append(contentsOf: $0) }) else { return nil }
        return data
    }

    private enum Resolution {
        case resolved(String)
        case failed(Int32)
    }

    private static func resolve(_ path: String) -> Resolution {
        guard let resolved = realpath(path, nil) else { return .failed(errno) }
        defer { free(resolved) }
        return .resolved(String(cString: resolved))
    }

    /// An error that means "the file is not there for us to read" rather than "something is wrong with it".
    private static func notThere(_ code: Int32) -> Bool {
        code == ENOENT || code == ENOTDIR || code == EACCES
    }
}
