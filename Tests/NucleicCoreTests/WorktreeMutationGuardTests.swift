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

    /// BSD `sed` spells the in-place suffix as a separate (usually empty) argument, so the file
    /// operand sits one token further along than on GNU. The macOS host runs BSD sed.
    @Test func handlesBSDSedInPlaceSuffix() {
        #expect(writes("sed -i '' 's/a/b/' file.txt") == ["file.txt"])
    }

    @Test func allowsStreamEditorsWithoutInPlace() {
        // sed/awk that only read and print write nothing unless they redirect to a real file.
        #expect(writes("sed 's/a/b/' file.txt").isEmpty)
        #expect(writes("awk '{print $1}' data.csv").isEmpty)
        #expect(writes("grep -n foo file.txt").isEmpty)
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

    @Test func namesHeredocAuthoring() {
        let cmd = "cat > Sources/New.swift <<'EOF'\nlet x = 1\nEOF"
        #expect(writes(cmd) == ["Sources/New.swift"])
    }

    @Test func ignoresEphemeralRedirects() {
        #expect(writes("echo 'hi' > /tmp/scratch.txt").isEmpty)
        #expect(writes("echo 'hi' > /dev/null").isEmpty)
        #expect(writes("cat foo > $TMPDIR/out").isEmpty)
        #expect(writes("cat > /tmp/x <<'EOF'\nbody\nEOF").isEmpty)
        #expect(writes("echo x | tee /dev/null").isEmpty)
        // Ephemeral wins over "can't be named": `$TMPDIR/out` is throwaway, not a denial.
        #expect(!denied("cat foo > $TMPDIR/out"))
    }

    @Test func ignoresFdAndProcessRedirects() {
        #expect(writes("make 2>&1").isEmpty)
        #expect(writes("some_cmd >&2").isEmpty)
        #expect(writes("diff <(sort a) <(sort b)").isEmpty)
        #expect(!denied("diff <(sort a) <(sort b)"))
    }

    // MARK: Build/tooling output is an artifact, not an edit — never locked

    @Test func ignoresBuildAndToolOutput() {
        #expect(writes("make > build.log").isEmpty)
        #expect(writes("swift build 2> errors.txt").isEmpty)
        #expect(writes("cargo build --release").isEmpty)
        #expect(writes("gcc -c foo.c -o foo.o").isEmpty)
        #expect(writes("node script.js > result.json").isEmpty)
        #expect(writes("npm install").isEmpty)
    }

    // MARK: Non-mutating commands

    @Test func ignoresReadAndVcsCommands() {
        #expect(writes("git commit -m 'msg'").isEmpty)
        #expect(writes("git status").isEmpty)
        #expect(writes("ls -la").isEmpty)
        #expect(writes("cat README.md").isEmpty)
        #expect(writes("rm stale.txt").isEmpty)  // destructive, but RiskClassifier's business
    }

    // MARK: Chaining / prefixes / `cd`

    @Test func inspectsEverySegmentAndStripsPrefixes() {
        #expect(writes("ls; echo x > tracked.txt") == ["tracked.txt"])
        #expect(writes("sudo tee etc/hosts") == ["etc/hosts"])
        #expect(writes("FOO=1 BAR=2 sed -i 's/a/b/' file") == ["file"])
        #expect(writes("cd Sources && swift build").isEmpty)
    }

    /// A `cd` moves the directory a later segment's relative target resolves against; locking a
    /// bare `main.swift` when the command meant `Sources/main.swift` would guard the wrong file.
    @Test func followsCDWhenResolvingRelativeTargets() {
        #expect(writes("cd Sources && sed -i 's/a/b/' main.swift") == ["Sources/main.swift"])
        #expect(writes("cd Sources && cd .. && echo x > top.txt") == ["top.txt"])
        #expect(writes("cd a/b && cd ../c && echo x > f.txt") == ["a/c/f.txt"])
        #expect(writes("cd /abs/dir && echo x > f.txt") == ["/abs/dir/f.txt"])
    }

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

    /// `patch` with an explicit operand names its target, so it is lockable like any other write —
    /// only the implicit form (target inside the diff) is refused.
    @Test func allowsPatchWithAnExplicitOperand() {
        #expect(writes("patch src/main.swift < changes.diff") == ["src/main.swift"])
        #expect(!denied("patch src/main.swift < changes.diff"))
    }

    @Test func reasonExplainsWhyItCannotBeLocked() {
        let reason = WorktreeMutationGuard.denialReason(command: "patch -p1 < changes.diff")
        #expect(reason?.contains("patch") == true)
        #expect(reason?.contains("locked") == true)
    }

    // MARK: `apply_patch` run from the shell
    //
    // The bypass this whole section exists for: a Codex session denied on the `apply_patch` *tool*
    // re-ran the identical envelope as a shell command, and the guard — which modeled only
    // redirection and in-place editors — read it as writing nothing, so it ran unlocked. hydrashell
    // can't backstop that either: codex applies the envelope internally, spawning no process at
    // all, so there is no `redirect` event to claim afterwards.

    @Test func namesTheFilesAShellApplyPatchWrites() {
        let patch = """
            apply_patch <<'EOF'
            *** Begin Patch
            *** Update File: Sources/Foo.swift
            @@
            -old
            +new
            *** End Patch
            EOF
            """
        #expect(writes(patch) == ["Sources/Foo.swift"])
        #expect(!denied(patch))
    }

    @Test func readsEveryOperationInAShellPatchEnvelope() {
        let patch = """
            apply_patch <<'EOF'
            *** Begin Patch
            *** Add File: a.txt
            *** Delete File: b.txt
            *** Move to: c.txt
            *** End Patch
            EOF
            """
        #expect(writes(patch) == ["a.txt", "b.txt", "c.txt"])
    }

    /// The envelope's paths are relative to the directory the command runs in, like any other
    /// target — and the patch body is a heredoc, so nothing inside it parses as shell.
    @Test func resolvesShellPatchPathsAgainstTheCurrentDirectory() {
        let patch = """
            cd Sources && apply_patch <<'EOF'
            *** Begin Patch
            *** Update File: Foo.swift
            +echo pwned > leaked.txt
            *** End Patch
            EOF
            """
        #expect(writes(patch) == ["Sources/Foo.swift"])
    }

    /// An envelope Nucleic can't see (piped in, or read from a file) names no paths to lock.
    @Test func deniesAShellApplyPatchWhoseEnvelopeIsHidden() {
        #expect(denied("apply_patch < patch.txt"))
        #expect(writes("apply_patch < patch.txt").isEmpty)
    }

    // MARK: Copy / move / link

    @Test func namesCopyAndMoveDestinations() {
        #expect(writes("cp /tmp/new.swift Sources/Foo.swift") == ["Sources/Foo.swift"])
        #expect(writes("mv /tmp/new.swift Sources/Foo.swift") == ["Sources/Foo.swift"])
        #expect(writes("mv Sources/Old.swift Sources/New.swift") == ["Sources/New.swift"])
        #expect(writes("install -m 644 /tmp/new.swift Sources/Foo.swift") == ["Sources/Foo.swift"])
        #expect(writes("ln -sf /tmp/other Sources/Foo.swift") == ["Sources/Foo.swift"])
        #expect(writes("rsync /tmp/one.txt Sources/one.txt") == ["Sources/one.txt"])
    }

    /// A destination *directory* still names the file that lands in it — `dir/basename(source)` —
    /// so a copy into one locks rather than being refused.
    @Test func namesFilesCopiedIntoADirectory() {
        #expect(writes("cp a.swift Sources/") == ["Sources/a.swift"])
        #expect(writes("cp a.swift b.swift Sources") == ["Sources/a.swift", "Sources/b.swift"])
        #expect(writes("cp -t Sources a.swift b.swift") == ["Sources/a.swift", "Sources/b.swift"])
    }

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

    /// A diff applied by git puts its targets inside the patch, exactly as `patch` does.
    @Test func deniesAppliedDiffsAndStashedContent() {
        #expect(denied("git apply /tmp/patch.diff"))
        #expect(denied("git am /tmp/mail.patch"))
        #expect(denied("git stash pop"))
        #expect(!denied("git apply --check /tmp/patch.diff"))  // inspection writes nothing
        #expect(!denied("git stash"))
    }

    @Test func namesRestoredPathsAndLeavesBranchOpsAlone() {
        #expect(writes("git checkout -- Sources/Foo.swift") == ["Sources/Foo.swift"])
        #expect(writes("git checkout HEAD~1 Sources/Foo.swift") == ["Sources/Foo.swift"])
        #expect(writes("git restore Sources/Foo.swift") == ["Sources/Foo.swift"])
        #expect(writes("git restore --staged Sources/Foo.swift").isEmpty)  // index only
        #expect(writes("git checkout dev").isEmpty)
        #expect(writes("git checkout -b feature/x").isEmpty)
        // A pathspec naming a set rather than a file can't be locked.
        #expect(denied("git restore ."))
        #expect(denied("git checkout -- Sources/*.swift"))
    }

    // MARK: Inline interpreter programs

    @Test func namesFilesAnInlineProgramWrites() {
        #expect(writes(#"python3 -c "open('Sources/Foo.swift','w').write('x')""#) == ["Sources/Foo.swift"])
        #expect(writes(#"node -e "require('fs').writeFileSync('Sources/Foo.swift','x')""#) == ["Sources/Foo.swift"])
        #expect(writes(#"ruby -e "File.write('notes.md', 'x')""#) == ["notes.md"])
        #expect(writes(#"perl -e "open(FH, '>', 'out.txt'); print FH 'x';""#) == ["out.txt"])
        #expect(writes(#"python3 -c "from pathlib import Path; Path('Sources/Foo.swift').write_text('x')""#)
            == ["Sources/Foo.swift"])
        #expect(writes(#"python3 -c "import shutil; shutil.copy('/tmp/a', 'Sources/Foo.swift')""#)
            == ["Sources/Foo.swift"])
    }

    /// A program read from stdin is just as visible as one passed with `-c`.
    @Test func readsAnInlineProgramFromAHeredoc() {
        let command = """
            python3 - <<'PY'
            open('Sources/Foo.swift','w').write('x')
            PY
            """
        #expect(writes(command) == ["Sources/Foo.swift"])
    }

    /// The overwhelming majority of one-liners read, compute, or print. None of them are edits,
    /// and dragging them into the lock system would be the same mistake as locking `make`'s output.
    @Test func leavesReadOnlyInlineProgramsAlone() {
        #expect(writes(#"python3 -c "print(1+1)""#).isEmpty)
        #expect(writes(#"python3 -c "import json; d=json.load(open('in.json')); print(d)""#).isEmpty)
        #expect(writes(#"python3 -c "open('a.txt').read()""#).isEmpty)
        #expect(writes(#"node -e "console.log(42)""#).isEmpty)
        #expect(writes(#"node -e "require('fs').readFileSync('a.txt')""#).isEmpty)
        #expect(!denied(#"python3 -c "print(1+1)""#))
        // A program in a *file* isn't visible at all, and is ordinary tooling far more often than
        // it is an edit — same posture as `bash script.sh`.
        #expect(writes("python3 build.py").isEmpty)
        #expect(writes("python3 -m pytest tests").isEmpty)
    }

    /// A program that writes through a path it builds at runtime can't be locked — the same rule
    /// `echo … > $OUT` gets. Scratch destinations stay exempt.
    @Test func deniesInlineWritesToAnUnreadableTarget() {
        #expect(denied(#"python3 -c "open(dest,'w').write(x)""#))
        #expect(!denied(#"python3 -c "open('/tmp/scratch.txt','w').write('x')""#))
        #expect(writes(#"python3 -c "open('/tmp/scratch.txt','w').write('x')""#).isEmpty)
    }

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

    @Test func lockableWritesResolveAgainstTheWorkdir() {
        let paths = WorktreeMutationGuard.lockableWrites(
            command: "cd Sources && echo x > main.swift", workdir: "/w/repo")
        #expect(paths == ["/w/repo/Sources/main.swift"])
    }

    /// A write outside the worktree isn't a worktree mutation, so the lock system doesn't claim it
    /// (the risk classifier and the approval prompt still see the command).
    @Test func lockableWritesDropTargetsOutsideTheWorktree() {
        #expect(WorktreeMutationGuard.lockableWrites(command: "sudo tee /etc/hosts", workdir: "/w/repo").isEmpty)
        #expect(WorktreeMutationGuard.lockableWrites(command: "echo x > ../sibling.txt", workdir: "/w/repo").isEmpty)
        #expect(WorktreeMutationGuard.lockableWrites(command: "echo x > /w/repo/in.txt", workdir: "/w/repo")
            == ["/w/repo/in.txt"])
    }

    @Test func lockableWritesFallBackToTheWrittenTargetWithoutAWorkdir() {
        #expect(WorktreeMutationGuard.lockableWrites(command: "echo x > a/b.txt", workdir: nil) == ["a/b.txt"])
    }
}
