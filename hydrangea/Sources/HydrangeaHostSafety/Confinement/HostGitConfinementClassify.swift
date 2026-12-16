import Foundation

// What a confined call's exit, stderr and status byte say (freeze (b.2) `classify`; F0-3 and F0-4's tables).
//
// Order of the verdicts: the status byte wins over everything (only the helper writes it); then, for a call that failed
// (exit not 0, or no exit status), a refusal inside the location wins over an accepted loss, which wins over a refusal
// elsewhere. So no other line of the same stderr (git prints names an agent chose: refs, files) can turn a refusal
// inside the location into an accepted loss. A call that exited 0 is never a failure: `.clean` or `.acceptedLoss`, and a
// refusal seen in it is logged as a quiet denial (no path). Parsing is bounded; no log line holds a path.
//
// Fix round 1 (review R1-M1, R1-M2):
// - Within ONE line, an accepted loss is recognised only in git's own message shape, anchored at the start of the line with
//   git's fixed words and the path in its fixed position (`HostGitConfinementLine.lossForm`). Every other line is tested
//   against the refusal forms first; a line that merely CONTAINS a loss phrase (an agent can choose a branch or file name
//   holding one) is a refusal, never a loss: the safe side.
// - Git prints its fatal line LAST. The classifier reads the head AND the tail of stderr (each at most half the byte bound
//   and `classifyLineLimit` lines); when something in between was not read and no line of the head or tail decided anything,
//   a failed call is `.refusedInsideLocation` (the safe side: quarantine), never `.clean`.
extension HostGitConfinement {
    /// At most this many bytes of stderr are read (half from the head, half from the tail), and at most this many lines
    /// from each end.
    static let classifyByteLimit = 256 * 1024
    static let classifyLineLimit = 2048
    /// A path taken from a message is cut at this many bytes before it is compared.
    static let classifyPathLimit = 4096

    @_spi(HostSafety) public static func classify(
        status: Int32?, stderr: String, statusByte: UInt8?, plan: HostGitConfinementPlan
    ) -> HostGitConfinedOutcome {
        if let statusByte {
            HostGitConfinementLog.record("hostgit.confine.outcome kind=helper-failed code=\(statusByte)")
            return .helperFailed(statusByte)
        }
        var refusedInside = false
        var refusedElsewhere = false
        var loss: HostGitAcceptedLoss?
        let read = boundedLines(stderr)
        for line in read.lines {
            switch HostGitConfinementLine.read(line, plan: plan) {
            case .nothing:
                continue
            case .loss(let kind):
                if loss == nil { loss = kind }
            case .refusal(inside: true):
                refusedInside = true
            case .refusal(inside: false):
                refusedElsewhere = true
            }
        }
        if status != 0 {
            // A middle that was not read may hold the refusal; with no deciding line read, the safe side (R1-M2).
            let undecidedTruncation = read.truncated && !refusedInside && !refusedElsewhere && loss == nil
            if refusedInside || undecidedTruncation {
                let halfDone = HostGitHalfDoneState(markers: halfDoneMarkers(plan: plan, facts: .current))
                HostGitConfinementLog.record(
                    "hostgit.confine.outcome kind=refused-inside markers=\(halfDone.markers.count)"
                        + (undecidedTruncation ? " truncated=1" : ""))
                return .refusedInsideLocation(halfDone: halfDone)
            }
            if let loss {
                HostGitConfinementLog.record("hostgit.confine.outcome kind=accepted-loss loss=\(loss.rawValue)")
                return .acceptedLoss(loss)
            }
            if refusedElsewhere {
                HostGitConfinementLog.record("hostgit.confine.outcome kind=refused-elsewhere")
                return .refusedElsewhere
            }
            return .clean
        }
        if refusedInside || refusedElsewhere {
            HostGitConfinementLog.record("hostgit.confine.outcome kind=confine-quiet-denial")
        }
        if let loss {
            HostGitConfinementLog.record("hostgit.confine.outcome kind=accepted-loss loss=\(loss.rawValue)")
            return .acceptedLoss(loss)
        }
        return .clean
    }

    /// The lines of `stderr` that are read: all of them when it holds at most `classifyByteLimit` bytes and twice
    /// `classifyLineLimit` lines; otherwise the first lines of its first half-bound bytes and the last lines of its last
    /// half-bound bytes (a line cut by either bound is dropped), at most `classifyLineLimit` from each end, with
    /// `truncated` set.
    static func boundedLines(_ stderr: String) -> (lines: [Substring], truncated: Bool) {
        let newline = UInt8(ascii: "\n")
        let utf8 = stderr.utf8
        func lines(_ bytes: some Collection<UInt8>) -> [Substring] {
            String(decoding: bytes, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true)
        }
        if utf8.count <= classifyByteLimit {
            let all = lines(utf8)
            if all.count <= 2 * classifyLineLimit { return (all, false) }
            return (Array(all.prefix(classifyLineLimit) + all.suffix(classifyLineLimit)), true)
        }
        let half = classifyByteLimit / 2
        var head = Array(utf8.prefix(half))
        if let last = head.lastIndex(of: newline) { head.removeSubrange((last + 1)...) } else { head = [] }
        var tail = Array(utf8.suffix(half))
        if let first = tail.firstIndex(of: newline) { tail.removeSubrange(...first) } else { tail = [] }
        return (Array(lines(head).prefix(classifyLineLimit) + lines(tail).suffix(classifyLineLimit)), true)
    }

    /// The operation markers git left in the plan's git directory (`lstat`, no link followed), in `Marker` order.
    static func halfDoneMarkers(
        plan: HostGitConfinementPlan, facts: HostGitConfinementFileFacts
    ) -> [HostGitHalfDoneState.Marker] {
        guard let directoryBytes = plan.markerDirectory else { return [] }
        let directory = String(decoding: directoryBytes, as: UTF8.self)
        return HostGitHalfDoneState.Marker.allCases.filter { marker in
            switch facts.kind(directory + "/" + marker.rawValue) {
            case .some(.missing), .none: return false
            default: return true
            }
        }
    }
}

/// One stderr line, read against a plan.
enum HostGitConfinementLine: Equatable {
    case nothing
    case loss(HostGitAcceptedLoss)
    case refusal(inside: Bool)

    static let notPermitted = "Operation not permitted"

    /// The phrases of the four accepted losses. A line holding one that is NOT git's own message of that loss (an agent
    /// can choose a branch or file name holding the phrase) is read as a refusal: the safe side.
    static let lossPhrases = [
        "could not lock config file", "unable to get credential storage lock", "does not appear to be a git repository",
        "info/alternates", "alternate object",
    ]

    static func read(_ line: Substring, plan: HostGitConfinementPlan) -> HostGitConfinementLine {
        let text = String(line)
        let candidates = absolutePaths(in: text)

        // 1. An accepted loss in git's own message shape, the whole line (F0-4, F0-5, F0-6; fix round 1, R1-M1).
        if let form = lossForm(text, plan: plan) { return form }
        // 1b. The root-entry rule of the fix round (R1-H1) refused removing a writable root's OWN folder: git's
        //     `worktree remove` of a work tree that is itself a root of the call ends with this line (exit 255; the work
        //     tree's content is gone, its registration too, the empty folder stays). No link redirected anything and
        //     nothing is half-done in the repository: a refusal, not one that quarantines (measured, macOS 27.2).
        if isRootEntryRemoval(text, plan: plan) { return .refusal(inside: false) }

        // 2. Refusals.
        if text.hasPrefix("fatal: Unable to read current working directory") {
            return .refusal(inside: false)
        }
        if text.contains("Cannot save the current status") {
            return .refusal(inside: true)
        }
        if text.contains(notPermitted) || text.contains("unable to create directory for ")
            || text.contains("Couldn't load public key ") || text.contains("update_ref failed for ref")
        {
            // A refusal that names no absolute path (a temporary file, a reference) is taken as inside the location:
            // git writes nowhere else under the confinement but the area and the index copy.
            return .refusal(inside: candidates.isEmpty || isInside(candidates, plan: plan))
        }

        // 3. A loss phrase out of its shape (a git whose words differ, or a name an agent chose): never a loss, never
        //    nothing. Inside unless every path it names lies outside the location.
        if lossPhrases.contains(where: text.contains) {
            return .refusal(inside: candidates.isEmpty || isInside(candidates, plan: plan))
        }
        return .nothing
    }

    /// The four accepted losses, each only as the WHOLE line git prints for it, anchored at the start with git's fixed
    /// words and the path in its place (message texts of git 2.54.0, Apple Git-157, as F0 measured them, and the format
    /// strings of git's sources since 2.39; the app pins `LC_ALL=C`, so the English forms are the ones printed):
    /// - `error: could not lock config file <profile>/config` with nothing after it, or `: <errno text>` (config.c: the
    ///   rename-section path has no errno, the set path has one): `branchConfigLock`, only for the plan's profile folder;
    /// - `fatal: unable to get credential storage lock: Operation not permitted`, or with ` in <digits> ms` before the
    ///   colon (credential-store.c, `die_errno`; newer gits print the timeout): `credentialStoreOutside`;
    /// - `fatal: '<absolute path>' does not appear to be a git repository` (transport, `die`): `localRemoteOutside` when the
    ///   path lies outside the location, an ordinary failure (`.nothing`) when it lies inside it or is a remote's name;
    /// - `error: object directory <absolute path> does not exist; check .git/objects/info/alternates` (object-file.c):
    ///   `alternateOutside` when the path lies outside the location, `.nothing` when inside (a missing alternate there is
    ///   no refusal).
    /// Nil for any other line.
    static func lossForm(_ text: String, plan: HostGitConfinementPlan) -> HostGitConfinementLine? {
        let configLock = "error: could not lock config file "
        if text.hasPrefix(configLock) {
            for spelling in plan.profileSpellings {
                let expected = configLock + String(decoding: spelling, as: UTF8.self) + "/config"
                if text == expected || text.hasPrefix(expected + ": ") { return .loss(.branchConfigLock) }
            }
            return nil
        }
        let credential = "fatal: unable to get credential storage lock"
        if text.hasPrefix(credential) {
            var rest = Substring(text.dropFirst(credential.count))
            if rest.hasPrefix(" in ") {
                rest = rest.dropFirst(4)
                let digits = rest.prefix { $0.isASCII && $0.isNumber }
                guard !digits.isEmpty else { return nil }
                rest = rest.dropFirst(digits.count)
                guard rest.hasPrefix(" ms") else { return nil }
                rest = rest.dropFirst(3)
            }
            return rest == ": " + notPermitted ? .loss(.credentialStoreOutside) : nil
        }
        let remoteHead = "fatal: '"
        let remoteTail = "' does not appear to be a git repository"
        if text.hasPrefix(remoteHead), text.hasSuffix(remoteTail), text.count > remoteHead.count + remoteTail.count {
            let path = String(text.dropFirst(remoteHead.count).dropLast(remoteTail.count))
            guard path.hasPrefix("/") else { return .nothing }
            return isInside([cut(path)], plan: plan) ? .nothing : .loss(.localRemoteOutside)
        }
        let alternateHead = "error: object directory "
        let alternateTail = " does not exist; check .git/objects/info/alternates"
        if text.hasPrefix(alternateHead), text.hasSuffix(alternateTail),
           text.count > alternateHead.count + alternateTail.count
        {
            let path = String(text.dropFirst(alternateHead.count).dropLast(alternateTail.count))
            guard path.hasPrefix("/") else { return nil }
            return isInside([cut(path)], plan: plan) ? .nothing : .loss(.alternateOutside)
        }
        return nil
    }

    /// `error: failed to delete '<path>': Operation not permitted` (builtin/worktree.c, `error_errno`), the whole line,
    /// where `<path>` is, byte for byte, one of the plan's writable root values (`RW0`…`RW7`, `SCRATCH`).
    static func isRootEntryRemoval(_ text: String, plan: HostGitConfinementPlan) -> Bool {
        let head = "error: failed to delete '"
        let tail = "': " + notPermitted
        guard text.hasPrefix(head), text.hasSuffix(tail), text.utf8.count > head.utf8.count + tail.utf8.count else {
            return false
        }
        let path = Array(text.utf8.dropFirst(head.utf8.count).dropLast(tail.utf8.count))
        return plan.valueBytes.prefix(HostGitConfinementKey.scratchIndex + 1).contains(path)
    }

    /// `path` cut at `classifyPathLimit` bytes.
    private static func cut(_ path: String) -> String {
        String(decoding: path.utf8.prefix(HostGitConfinement.classifyPathLimit), as: UTF8.self)
    }

    /// True when any of `paths` lies inside one of the plan's location spellings (folded, whole components).
    static func isInside(_ paths: [String], plan: HostGitConfinementPlan) -> Bool {
        let roots = plan.locationSpellings.map { HostGitConfinementPaths.folded(String(decoding: $0, as: UTF8.self)) }
        return paths.contains { path in
            let folded = HostGitConfinementPaths.folded(path)
            return roots.contains { HostGitConfinementPaths.isInside(folded: folded, root: $0) }
        }
    }

    /// The absolute paths a line names: the content of every `'…'` pair that starts with `/`, and every unquoted run
    /// that starts with `/` at the line's start or after a space and ends at the next `": "` (or the line's end, a
    /// trailing `?` or `.` dropped). Each cut at `classifyPathLimit` bytes.
    static func absolutePaths(in line: String) -> [String] {
        let bytes = Array(line.utf8)
        var paths: [[UInt8]] = []
        var index = 0
        var quoted = false
        var quoteStart = 0
        func isWordByte(_ position: Int) -> Bool {
            guard position >= 0, position < bytes.count else { return false }
            let byte = bytes[position]
            return (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
        }
        while index < bytes.count {
            let byte = bytes[index]
            // An apostrophe inside a word ("Couldn't") neither opens nor closes a quotation.
            if byte == UInt8(ascii: "'"), !(isWordByte(index - 1) && isWordByte(index + 1)) {
                if quoted {
                    let content = Array(bytes[quoteStart..<index])
                    if content.first == HostGitConfinementPaths.slash { paths.append(content) }
                    quoted = false
                } else {
                    quoted = true
                    quoteStart = index + 1
                }
                index += 1
                continue
            }
            if !quoted, byte == HostGitConfinementPaths.slash,
               index == 0 || bytes[index - 1] == UInt8(ascii: " ")
            {
                var end = index
                while end < bytes.count {
                    if bytes[end] == UInt8(ascii: ":"), end + 1 < bytes.count, bytes[end + 1] == UInt8(ascii: " ") {
                        break
                    }
                    if bytes[end] == UInt8(ascii: "'") { break }
                    end += 1
                }
                var run = Array(bytes[index..<end])
                while let last = run.last, last == UInt8(ascii: "?") || last == UInt8(ascii: ".")
                    || last == UInt8(ascii: " ") || last == UInt8(ascii: ":")
                {
                    run.removeLast()
                }
                if run.count > 1 || run == [HostGitConfinementPaths.slash] { paths.append(run) }
                index = end
                continue
            }
            index += 1
        }
        return paths.map { String(decoding: $0.prefix(HostGitConfinement.classifyPathLimit), as: UTF8.self) }
    }
}
