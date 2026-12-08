import Foundation
import Testing

@testable import NucleicCore

@Suite("Worktree raw-shell write analysis")
struct WorktreeMutationGuardTests {
    private func writes(_ command: String) -> [String] {
        WorktreeMutationGuard.analyze(command: command).writes
    }
    private func denied(_ command: String) -> Bool {
        WorktreeMutationGuard.denialReason(command: command) != nil
    }

    // MARK: In-place editors — named, therefore lockable rather than blocked

    @Test func namesInPlaceEditorTargets() {
        #expect(writes("sed -i 's/a/b/' src/main.swift") == ["src/main.swift"])
        #expect(writes("sed -i.bak 's/a/b/' file.txt") == ["file.txt"])
        #expect(writes("sed -e 's/x/y/' -i file.txt") == ["file.txt"])
        #expect(writes("perl -i -pe 's/a/b/' file") == ["file"])
        #expect(writes("perl -pi -e 's/a/b/' file") == ["file"])
        #expect(writes("awk -i inplace '{print}' file") == ["file"])
        #expect(writes("ed notes.txt") == ["notes.txt"])
        #expect(writes("dd of=out.bin if=/dev/zero") == ["out.bin"])
        #expect(writes("truncate -s 0 log.txt") == ["log.txt"])
        // None of these are denied any more — they take locks instead.
        #expect(!denied("sed -i 's/a/b/' src/main.swift"))
        #expect(!denied("truncate -s 0 log.txt"))
    }

    // MARK: Redirection authoring

    @Test func namesAuthoringRedirects() {
        #expect(writes("echo 'hello' > greeting.txt") == ["greeting.txt"])
        #expect(writes("echo 'x' >> config.yaml") == ["config.yaml"])
        #expect(writes("printf 'a\\nb\\n' > list.txt") == ["list.txt"])
        #expect(writes("cat > Sources/Foo.swift") == ["Sources/Foo.swift"])
        #expect(writes("sed 's/a/b/' in.txt > out.txt") == ["out.txt"])
        #expect(writes("echo x | tee tracked.txt") == ["tracked.txt"])
    }

    // MARK: Build/tooling output is an artifact, not an edit — never locked

    // MARK: Non-mutating commands

    // MARK: Chaining / prefixes / `cd`

    // MARK: Targets that cannot be named are still denied — a lock needs a path

    @Test func deniesUnnameableTargets() {
        #expect(denied("patch -p1 < changes.diff"))     // the target lives inside the diff
        #expect(denied("sed -i 's/a/b/' *.swift"))      // a glob names a set, not a file
        #expect(denied("echo x > $OUT"))                // unexpanded variable
        #expect(denied("cat > ~/notes.md"))             // `~` is expanded by the shell, not us
        #expect(denied("cd $DIR && echo x > f.txt"))    // lost track of the directory
        #expect(denied("(cd sub && echo x > f.txt)"))   // a subshell scopes its own cd
        // …and nothing unnameable is smuggled through as a lockable write.
        #expect(writes("patch -p1 < changes.diff").isEmpty)
        #expect(writes("echo x > $OUT").isEmpty)
    }

    // MARK: `apply_patch` run from the shell
    //
    // The bypass this whole section exists for: a Codex session denied on the `apply_patch` *tool*
    // re-ran the identical envelope as a shell command, and the guard — which modeled only
    // redirection and in-place editors — read it as writing nothing, so it ran unlocked. hydrashell
    // can't backstop that either: codex applies the envelope internally, spawning no process at
    // all, so there is no `redirect` event to claim afterwards.

    /// An envelope Nucleic can't see (piped in, or read from a file) names no paths to lock.
    @Test func deniesAShellApplyPatchWhoseEnvelopeIsHidden() {
        #expect(denied("apply_patch < patch.txt"))
        #expect(writes("apply_patch < patch.txt").isEmpty)
    }

    // MARK: Copy / move / link

    /// A recursive copy writes whatever the source tree holds, which we'd have to walk to know.
    @Test func deniesRecursiveCopiesIntoTheWorktree() {
        #expect(denied("cp -r /tmp/gen Sources/gen"))
        #expect(denied("rsync -a /tmp/src/ Sources/"))
        #expect(denied("mv Sources/Foo.swift $DEST"))
        // …but a copy *out* of the worktree writes no worktree file, recursive or not.
        #expect(!denied("cp -r Sources /tmp/backup"))
        #expect(writes("cp Sources/Foo.swift /tmp/backup.swift").isEmpty)
        #expect(writes("install -d build/artifacts").isEmpty)
    }

    // MARK: VCS content restores

    // MARK: Inline interpreter programs

    // MARK: Nested shells

    /// One more layer of shell hides nothing: the payload is a command line in its own right.
    @Test func analyzesNestedShellPayloads() {
        #expect(writes("bash -c 'echo x > Sources/Foo.swift'") == ["Sources/Foo.swift"])
        #expect(writes("sudo sh -c 'sed -i s/a/b/ Sources/Foo.swift'") == ["Sources/Foo.swift"])
        #expect(writes("bash -lc 'cd Sources && echo x > Foo.swift'") == ["Sources/Foo.swift"])
        #expect(writes(#"bash -c "bash -c 'echo x > deep.txt'""#) == ["deep.txt"])
        #expect(denied("bash -c 'echo x > $OUT'"))
        #expect(writes("bash script.sh").isEmpty)
    }

    // MARK: Resolving to lockable paths

}
