#if os(macOS)
import Darwin
import Foundation
import Testing

// The helper `nucleic-git-sandbox` (host-git confinement SB1, `Sources/NucleicGitSandbox/main.c`), tested as a built program
// under the real Seatbelt. No Nucleic type is used: the helper is the trust boundary, so these tests speak only its protocol.
//
// Everything runs in temporary folders under /private/tmp (a denied-read prefix of the profiles, which is what makes the
// read rules observable). Nothing touches the real home, the real data root or the real control base.
//
// How a program is started: `posix_spawn` with POSIX_SPAWN_CLOEXEC_DEFAULT, so the helper sees exactly the descriptors the
// test names (0, 1, 2, and 3 for the status pipe, 4 for the compiled profile), as the app's launcher does. The program the
// helper starts is a small C probe, compiled once per test process with clang, that reports what it was given and attempts
// the file operations a test names. A Seatbelt refusal is read from the probe's own errno (S4), never from the system log.
//
// Controls: every "refused" expectation has a positive control in the same table (the same kind of operation on a
// neighbouring allowed path must succeed) and, for the writes, an unconfined run of the same operation.

// MARK: - the protocol, as the tests know it (independent of main.c)

private let helperKeys: [String] =
    (0..<8).map { "RW\($0)" } + ["SCRATCH", "INDEX", "INDEXLOCK", "PROFILE", "GITPREFIX", "WORKDIR"]
    + (0..<8).map { "PROG\($0)" } + (0..<8).map { "READ\($0)" } + (0..<4).map { "SIGNR\($0)" } + ["SIGNW0", "SIGNW1"]
    + (0..<4).map { "KNOWN\($0)" } + ["COPY", "COPYLOCK", "STAGE"]

private let helperClasses = ["L", "G", "N", "K", "S", "C"]

private func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

/// The text of a NUL-terminated `mkdtemp` buffer.
private func pathText(_ buffer: [CChar]) -> String {
    String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

// MARK: - locating the helper

private func helperExecutablePath() -> String? {
    if let override = ProcessInfo.processInfo.environment["NUCLEIC_GIT_SANDBOX_HELPER"], !override.isEmpty {
        return override
    }
    var directory = Bundle.module.bundleURL.deletingLastPathComponent()
    for _ in 0..<8 {
        let candidate = directory.appendingPathComponent("nucleic-git-sandbox").path
        if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        let parent = directory.deletingLastPathComponent()
        if parent.path == directory.path { break }
        directory = parent
    }
    return nil
}

// MARK: - spawning

private enum StatusMode: Sendable { case pipe, closed, devNull }
private enum ProfileMode: Sendable {
    case none
    case blob([UInt8])
    case blobKeptOpen([UInt8])       // the write end stays open until the child has ended: no end-of-file
    case devNull                     // fd 4 is a character device, not a pipe
    case file(String)                // fd 4 is a regular file opened read-only

    var isPresent: Bool {
        if case .none = self { return false }
        return true
    }
}

private struct SpawnOptions: Sendable {
    var status: StatusMode = .pipe
    var profile: ProfileMode = .none
    var extraDescriptors: [Int32] = []        // each is /dev/null, opened at that number in the child
    var workingDirectory: String?
    var environment: [[UInt8]] = defaultEnvironment.map(bytes)
    var blockedSignals: [Int32] = []
    var newProcessGroup = true
    var timeout: Double = 40
}

private let defaultEnvironment: [String] = [
    "PATH=/usr/bin:/bin", "HOME=/private/var/empty", "LC_ALL=C", "EMPTYVALUE=",
    "ODD=a b\tc \"q\" 'r' $x `y` ; ) (", "TWO_LINES=one\ntwo", "NUCLEIC_TEST_MARKER=1",
]

private struct SpawnResult: Sendable {
    var exitCode: Int32?
    var signal: Int32?
    var stdout: [UInt8] = []
    var stderr: [UInt8] = []
    var status: [UInt8] = []
    var timedOut = false
    var elapsed: Double = 0
    var stdoutText: String { String(decoding: stdout, as: UTF8.self) }
    var stderrText: String { String(decoding: stderr, as: UTF8.self) }
}

private func offThread<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        Thread.detachNewThread { continuation.resume(returning: work()) }
    }
}

private func duplicateHigh(_ descriptor: Int32) -> Int32 {
    let moved = fcntl(descriptor, F_DUPFD_CLOEXEC, 100)
    close(descriptor)
    return moved
}

private func makePipe() -> (read: Int32, write: Int32) {
    var ends: [Int32] = [0, 0]
    _ = pipe(&ends)
    return (duplicateHigh(ends[0]), duplicateHigh(ends[1]))
}

private func spawnBlocking(executable: String, argv: [[UInt8]], options: SpawnOptions) -> SpawnResult {
    let started = Date()
    var result = SpawnResult()
    var toClose: [Int32] = []
    defer { for descriptor in toClose where descriptor >= 0 { close(descriptor) } }

    let stdoutPipe = makePipe(), stderrPipe = makePipe()
    toClose += [stdoutPipe.write, stderrPipe.write]   // the parent's copies of the child ends, closed after the spawn
    let nullIn = duplicateHigh(open("/dev/null", O_RDONLY))
    toClose.append(nullIn)

    var statusPipe: (read: Int32, write: Int32)?
    var statusSource: Int32 = -1
    switch options.status {
    case .pipe:
        let pair = makePipe()
        statusPipe = pair
        statusSource = pair.write
        toClose.append(pair.write)
    case .devNull:
        statusSource = duplicateHigh(open("/dev/null", O_WRONLY))
        toClose.append(statusSource)
    case .closed:
        break
    }

    var profileSource: Int32 = -1
    var profileKeptOpen: Int32 = -1
    switch options.profile {
    case .none:
        break
    case .blob(let data), .blobKeptOpen(let data):
        let pair = makePipe()
        func writeAll(_ descriptor: Int32, _ data: [UInt8]) {
            data.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let written = write(descriptor, raw.baseAddress! + offset, raw.count - offset)
                    if written <= 0 { break }
                    offset += written
                }
            }
        }
        profileSource = pair.read
        toClose.append(pair.read)
        let keepOpen: Bool
        if case .blobKeptOpen = options.profile { keepOpen = true } else { keepOpen = false }
        if data.count <= 12_000 {
            // As the app does: the whole blob is in the pipe before the spawn.
            writeAll(pair.write, data)
            if keepOpen { profileKeptOpen = pair.write } else { close(pair.write) }
        } else {
            // Larger than a pipe holds: a writer thread, which closes the write end (the helper must not wait for it).
            let writeEnd = pair.write
            Thread.detachNewThread {
                writeAll(writeEnd, data)
                close(writeEnd)
            }
        }
    case .devNull:
        profileSource = duplicateHigh(open("/dev/null", O_RDONLY))
        toClose.append(profileSource)
    case .file(let path):
        profileSource = duplicateHigh(open(path, O_RDONLY))
        toClose.append(profileSource)
    }
    defer { if profileKeptOpen >= 0 { close(profileKeptOpen) } }

    var extraSources: [(source: Int32, target: Int32)] = []
    for target in options.extraDescriptors {
        let source = duplicateHigh(open("/dev/null", O_RDONLY))
        toClose.append(source)
        extraSources.append((source, target))
    }

    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    posix_spawn_file_actions_adddup2(&actions, nullIn, 0)
    posix_spawn_file_actions_adddup2(&actions, stdoutPipe.write, 1)
    posix_spawn_file_actions_adddup2(&actions, stderrPipe.write, 2)
    if statusSource >= 0 { posix_spawn_file_actions_adddup2(&actions, statusSource, 3) }
    if profileSource >= 0 { posix_spawn_file_actions_adddup2(&actions, profileSource, 4) }
    for extra in extraSources { posix_spawn_file_actions_adddup2(&actions, extra.source, extra.target) }
    if let directory = options.workingDirectory {
        _ = directory.withCString { posix_spawn_file_actions_addchdir_np(&actions, $0) }
    }

    var attributes: posix_spawnattr_t?
    posix_spawnattr_init(&attributes)
    defer { posix_spawnattr_destroy(&attributes) }
    var flags = POSIX_SPAWN_CLOEXEC_DEFAULT
    if options.newProcessGroup {
        flags |= POSIX_SPAWN_SETPGROUP
        posix_spawnattr_setpgroup(&attributes, 0)
    }
    if !options.blockedSignals.isEmpty {
        var mask = sigset_t()
        sigemptyset(&mask)
        for signalNumber in options.blockedSignals { sigaddset(&mask, signalNumber) }
        posix_spawnattr_setsigmask(&attributes, &mask)
        flags |= POSIX_SPAWN_SETSIGMASK
    }
    posix_spawnattr_setflags(&attributes, Int16(flags))

    func allocate(_ data: [UInt8]) -> UnsafeMutablePointer<CChar> {
        let pointer = UnsafeMutablePointer<CChar>.allocate(capacity: data.count + 1)
        for (index, byte) in data.enumerated() { pointer[index] = CChar(bitPattern: byte) }
        pointer[data.count] = 0
        return pointer
    }
    var argvPointers: [UnsafeMutablePointer<CChar>?] = argv.map { allocate($0) }
    argvPointers.append(nil)
    var envPointers: [UnsafeMutablePointer<CChar>?] = options.environment.map { allocate($0) }
    envPointers.append(nil)
    defer {
        for pointer in argvPointers { pointer?.deallocate() }
        for pointer in envPointers { pointer?.deallocate() }
    }

    var pid: pid_t = 0
    let spawnCode = posix_spawn(&pid, executable, &actions, &attributes, argvPointers, envPointers)
    if spawnCode != 0 {
        result.exitCode = -1
        result.stderr = bytes("spawn failed: \(spawnCode)")
        return result
    }
    // The parent's copies of the child's ends must go now, or end-of-file never comes.
    for descriptor in toClose where descriptor >= 0 { close(descriptor) }
    toClose = []

    var readers: [(descriptor: Int32, slot: Int)] = [(stdoutPipe.read, 0), (stderrPipe.read, 1)]
    if let statusPipe { readers.append((statusPipe.read, 2)) }
    var buffers: [[UInt8]] = [[], [], []]
    var killed = false
    var chunk = [UInt8](repeating: 0, count: 65536)
    while !readers.isEmpty {
        var polls = readers.map { pollfd(fd: $0.descriptor, events: Int16(POLLIN), revents: 0) }
        let ready = poll(&polls, nfds_t(polls.count), 100)
        if Date().timeIntervalSince(started) > options.timeout, !killed {
            kill(pid, SIGKILL)               // our own, not yet reaped, child
            killed = true
            result.timedOut = true
        }
        if ready <= 0 { continue }
        var index = 0
        while index < readers.count {
            if polls[index].revents != 0 {
                let count = read(readers[index].descriptor, &chunk, chunk.count)
                if count > 0 {
                    buffers[readers[index].slot] += chunk[0..<count]
                } else if count == 0 || (errno != EINTR && errno != EAGAIN) {
                    close(readers[index].descriptor)
                    readers.remove(at: index)
                    polls.remove(at: index)
                    continue
                }
            }
            index += 1
        }
    }
    var waitStatus: Int32 = 0
    while waitpid(pid, &waitStatus, 0) < 0 && errno == EINTR {}
    let low = waitStatus & 0x7f
    if low == 0 { result.exitCode = (waitStatus >> 8) & 0xff } else { result.signal = low }
    result.stdout = buffers[0]
    result.stderr = buffers[1]
    result.status = buffers[2]
    result.elapsed = Date().timeIntervalSince(started)
    return result
}

private func spawn(executable: String, argv: [[UInt8]], options: SpawnOptions = SpawnOptions()) async -> SpawnResult {
    await offThread { spawnBlocking(executable: executable, argv: argv, options: options) }
}

// MARK: - the probe program

private let probeSource = #"""
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <unistd.h>
extern char **environ;
static void hex(const char *s) { for (; *s; s++) printf("%02x", (unsigned char)*s); }
static void result(int ok, int e) { if (ok) puts("ok"); else printf("err %d\n", e); }
int main(int argc, char **argv) {
    if (argc >= 2 && strcmp(argv[1], "state") == 0) {
        for (int i = 0; i < argc; i++) { printf("argv "); hex(argv[i]); printf("\n"); }
        for (char **e = environ; *e; e++) { printf("env "); hex(*e); printf("\n"); }
        for (int fd = 3; fd < 256; fd++) if (fcntl(fd, F_GETFD) != -1) printf("fd %d\n", fd);
        char buffer[PATH_MAX];
        if (getcwd(buffer, sizeof buffer)) { printf("cwd "); hex(buffer); printf("\n"); } else printf("cwd-error %d\n", errno);
        sigset_t mask; sigemptyset(&mask); sigprocmask(SIG_BLOCK, NULL, &mask);
        for (int s = 1; s < 32; s++) if (sigismember(&mask, s) == 1) printf("blocked %d\n", s);
        for (int s = 1; s < 32; s++) {
            struct sigaction sa;
            if (sigaction(s, NULL, &sa) == 0 && sa.sa_handler != SIG_DFL) printf("disposition %d %d\n", s, sa.sa_handler == SIG_IGN);
        }
        printf("pgrp-is-pid %d\n", getpgrp() == getpid());
        mode_t u = umask(0); umask(u); printf("umask %o\n", (unsigned)u);
        struct rlimit rl; getrlimit(RLIMIT_NOFILE, &rl); printf("nofile %llu %llu\n", (unsigned long long)rl.rlim_cur, (unsigned long long)rl.rlim_max);
        return 0;
    }
    if (argc >= 2 && strcmp(argv[1], "ops") == 0) {
        for (int i = 2; i < argc; i++) {
            char *op = argv[i];
            if (strncmp(op, "write:", 6) == 0) {
                int fd = open(op + 6, O_WRONLY | O_CREAT | O_APPEND, 0600);
                if (fd < 0) { result(0, errno); continue; }
                ssize_t n = write(fd, "x", 1); int e = errno; close(fd); result(n == 1, e);
            } else if (strncmp(op, "read:", 5) == 0) {
                int fd = open(op + 5, O_RDONLY);
                if (fd < 0) { result(0, errno); continue; }
                char c; ssize_t n = read(fd, &c, 1); int e = errno; close(fd); result(n >= 0, e);
            } else if (strncmp(op, "mkdir:", 6) == 0) {
                result(mkdir(op + 6, 0700) == 0, errno);
            } else if (strncmp(op, "unlink:", 7) == 0) {
                result(unlink(op + 7) == 0, errno);
            } else if (strncmp(op, "link:", 5) == 0 || strncmp(op, "rename:", 7) == 0) {
                int isLink = op[0] == 'l'; char *paths = op + (isLink ? 5 : 7); char *gt = strchr(paths, '>');
                if (!gt) { puts("err 22"); continue; }
                *gt = 0;
                result((isLink ? link(paths, gt + 1) : rename(paths, gt + 1)) == 0, errno);
            } else if (strncmp(op, "rmdir:", 6) == 0) {
                result(rmdir(op + 6) == 0, errno);
            } else if (strncmp(op, "symlink:", 8) == 0) {
                char *paths = op + 8; char *gt = strchr(paths, '>');
                if (!gt) { puts("err 22"); continue; }
                *gt = 0;
                result(symlink(paths, gt + 1) == 0, errno);
            } else if (strncmp(op, "xattr:", 6) == 0) {
                char value[64];
                result(getxattr(op + 6, "com.nucleic.test", value, sizeof value, 0, XATTR_NOFOLLOW) >= 0, errno);
            } else if (strncmp(op, "listdir:", 8) == 0) {
                DIR *d = opendir(op + 8); if (!d) { result(0, errno); continue; }
                int e = 0; errno = 0; struct dirent *entry = readdir(d); (void)entry; e = errno; closedir(d); result(e == 0, e);
            } else if (strcmp(op, "cwd") == 0) {
                char buffer[PATH_MAX]; int g = 0, o = 0, s = 0;
                if (!getcwd(buffer, sizeof buffer)) g = errno;
                int fd = open(".", O_RDONLY); if (fd < 0) o = errno; else close(fd);
                struct stat st; if (stat(".", &st) != 0) s = errno;
                printf("cwd getcwd=%d open=%d stat=%d\n", g, o, s);
            } else {
                puts("err 22");
            }
        }
        return 0;
    }
    return 99;
}
"""#

nonisolated(unsafe) private var probeCacheDirectory: String?

private enum ProbeCache {
    /// Compiled once per test process into /private/tmp; removed at exit.
    static let location: String? = {
        let template = "/private/tmp/nucleic-helper-probe-XXXXXX"
        var buffer = Array(template.utf8CString)
        guard mkdtemp(&buffer) != nil else { return nil }
        let directory = pathText(buffer)
        probeCacheDirectory = directory
        atexit {
            if let directory = probeCacheDirectory { try? FileManager.default.removeItem(atPath: directory) }
        }
        let source = directory + "/probe.c"
        guard (try? probeSource.write(toFile: source, atomically: true, encoding: .utf8)) != nil else { return nil }
        var options = SpawnOptions()
        options.environment = ProcessInfo.processInfo.environment.map { bytes("\($0.key)=\($0.value)") }
        options.timeout = 120
        let output = directory + "/probe"
        let compiled = spawnBlocking(
            executable: "/usr/bin/clang", argv: ["clang", "-O0", "-w", "-o", output, source].map(bytes), options: options)
        guard compiled.exitCode == 0, FileManager.default.isExecutableFile(atPath: output) else { return nil }
        return directory
    }()
}

// MARK: - one test's scene: a folder of its own under /private/tmp with every kind of path the profiles name

private final class Scene: Sendable {
    let root: String
    let helper: String
    let probeFolder: String
    var probe: String { probeFolder + "/probe" }
    var rw: String { root + "/rw" }
    var rwSibling: String { root + "/rw-sibling" }
    var area: String { root + "/area" }
    var out: String { root + "/out" }
    var work: String { root + "/work" }
    var profile: String { root + "/profile" }
    var gitPrefix: String { root + "/gitprefix" }
    var readFile: String { root + "/readfile" }
    var index: String { root + "/index" }
    var sign: String { root + "/sign" }
    var signWrite: String { root + "/signw" }
    var known: String { root + "/known" }
    var copy: String { root + "/copy" }
    var stage: String { root + "/stage" }

    init() throws {
        guard let helper = helperExecutablePath() else {
            throw SceneError("the helper product nucleic-git-sandbox was not found next to the test bundle")
        }
        guard let probeFolder = ProbeCache.location else { throw SceneError("the probe program could not be compiled") }
        var buffer = Array("/private/tmp/nucleic-helper-test-XXXXXX".utf8CString)
        guard mkdtemp(&buffer) != nil else { throw SceneError("no scratch folder") }
        let root = pathText(buffer)
        self.root = root
        self.helper = helper
        self.probeFolder = probeFolder
        let manager = FileManager.default
        for name in ["rw", "rw/sub", "rw-sibling", "area", "out", "work", "profile", "gitprefix", "index", "sign", "signw",
                     "known", "copy", "stage"] {
            try manager.createDirectory(atPath: root + "/" + name, withIntermediateDirectories: true)
        }
        for name in ["rw/seed", "rw-sibling/seed", "area/seed", "out/secret", "work/inside", "profile/readme",
                     "gitprefix/git", "readfile", "index/index", "sign/key", "stage/seed", "known/hosts", "copy/config"] {
            try Data("seed\n".utf8).write(to: URL(fileURLWithPath: root + "/" + name))
        }
        try manager.createSymbolicLink(atPath: root + "/rw/lnk", withDestinationPath: root + "/out")
        // An extended attribute inside a root and outside every root (fix round 1, note N2).
        for name in ["rw/seed", "out/secret"] {
            guard setxattr(root + "/" + name, "com.nucleic.test", "v", 1, 0, 0) == 0 else {
                throw SceneError("setxattr failed: \(errno)")
            }
        }
    }

    func cleanup() { try? FileManager.default.removeItem(atPath: root) }

    /// All 43 values for the profiles: every kind of path in its own place, unused slots = the area (never empty).
    func values() -> [String: String] {
        var values: [String: String] = [:]
        for key in helperKeys { values[key] = area }
        values["RW0"] = rw
        values["PROFILE"] = profile
        values["GITPREFIX"] = gitPrefix
        values["WORKDIR"] = work
        values["PROG0"] = probeFolder
        values["READ0"] = readFile
        values["INDEX"] = index + "/index"
        values["INDEXLOCK"] = index + "/index.lock"
        values["SIGNR0"] = sign
        values["SIGNW0"] = signWrite + "/lock"
        values["KNOWN0"] = known + "/hosts"
        values["COPY"] = copy + "/config"
        values["COPYLOCK"] = copy + "/config.lock"
        values["STAGE"] = stage
        return values
    }

    func tokens(_ values: [String: String]) -> [[UInt8]] { helperKeys.map { bytes("\($0)=\(values[$0]!)") } }

    func helperArguments(klass: String, values: [String: String], program: [[UInt8]]) -> [[UInt8]] {
        [bytes(helper), bytes("1"), bytes(klass)] + tokens(values) + [bytes("--")] + program
    }

    /// `announce` nil: the class carries `+` (a compiled profile is on descriptor 4) exactly when the options put
    /// something on descriptor 4, as the module does (fix round 1, R1-L2).
    func apply(
        _ klass: String, values: [String: String]? = nil, program: [[UInt8]], options: SpawnOptions? = nil,
        announce: Bool? = nil
    ) async -> SpawnResult {
        var options = options ?? SpawnOptions()
        if options.workingDirectory == nil { options.workingDirectory = work }
        let announced = announce ?? options.profile.isPresent
        return await spawn(
            executable: helper,
            argv: helperArguments(klass: klass + (announced ? "+" : ""), values: values ?? self.values(), program: program),
            options: options)
    }

    func raw(_ arguments: [[UInt8]], options: SpawnOptions? = nil) async -> SpawnResult {
        var options = options ?? SpawnOptions()
        if options.workingDirectory == nil { options.workingDirectory = work }
        return await spawn(executable: helper, argv: [bytes(helper)] + arguments, options: options)
    }

    /// `nucleic-git-sandbox 1 compile CLASS tokens`: the blob, or the failed result.
    func compile(_ klass: String, values: [String: String]? = nil) async -> SpawnResult {
        await raw([bytes("1"), bytes("compile"), bytes(klass)] + tokens(values ?? self.values()))
    }

    func probeArguments(_ words: [String]) -> [[UInt8]] { ([probe] + words).map(bytes) }

    /// Runs `probe ops ...` under the helper; the probe's answer lines.
    func ops(
        _ klass: String, values: [String: String]? = nil, _ operations: [String], profile: ProfileMode = .none,
        announce: Bool? = nil
    ) async -> [String] {
        var options = SpawnOptions()
        options.profile = profile
        let result = await apply(
            klass, values: values, program: probeArguments(["ops"] + operations), options: options, announce: announce)
        let lines = result.stdoutText.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        if result.exitCode != 0 || lines.count != operations.count {
            return ["RUN-FAILED exit=\(String(describing: result.exitCode)) signal=\(String(describing: result.signal)) "
                + "status=\(result.status) stderr=\(result.stderrText)"]
        }
        return lines
    }

    func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }
}

private struct SceneError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private func withScene<R>(_ body: (Scene) async throws -> R) async throws -> R {
    let scene = try Scene()
    defer { scene.cleanup() }
    return try await body(scene)
}

private func isRefusal(_ line: String) -> Bool { line == "err 1" || line == "err 13" }   // EPERM or EACCES

private func longPath(length: Int, tag: String) -> String {
    var path = "/" + tag
    while path.utf8.count < length {
        let remaining = length - path.utf8.count
        path += "/" + String(repeating: "k", count: min(200, remaining - 1))
    }
    return path
}

// MARK: - git under the helper (fix round 1: the flow matrix of F0 as tests)

/// The real git binary (not the `/usr/bin/git` shim, which runs `xcrun` and would need folders the profiles deny), found
/// once by `xcrun --find git`, unconfined; nil when there is none.
private enum RealGit {
    static let path: String? = {
        var options = SpawnOptions()
        options.status = .closed
        options.environment = ProcessInfo.processInfo.environment.map { bytes("\($0.key)=\($0.value)") }
        options.workingDirectory = "/"
        let found = spawnBlocking(executable: "/usr/bin/xcrun", argv: ["xcrun", "--find", "git"].map(bytes), options: options)
        let path = found.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard found.exitCode == 0, path.hasPrefix("/"), path != "/usr/bin/git",
              FileManager.default.isExecutableFile(atPath: path), let resolved = realpath(path, nil)
        else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }()
}

/// One of two identical worlds under /private/tmp (a read-denied prefix, like the home): a repository `P`, its pooled
/// scratch, the profile folder holding the git configuration, a throwaway HOME, a bare remote, and the host-git folders.
/// The same flow runs confined in one world and plain in its twin; the results must be equal.
private final class GitWorld: Sendable {
    let root: String
    let git: String
    let helper: String
    var p: String { root + "/P" }
    var area: String { root + "/area" }
    var fresh: String { root + "/fresh" }
    var profile: String { root + "/profile" }
    var home: String { root + "/home" }
    var remote: String { root + "/remote.git" }
    var hostGit: String { root + "/host-git" }
    var sign: String { root + "/sign" }
    var gitPrefix: String { URL(fileURLWithPath: git).deletingLastPathComponent().deletingLastPathComponent().path }

    init(root: String, git: String, helper: String) throws {
        self.root = root
        self.git = git
        self.helper = helper
        let manager = FileManager.default
        for folder in ["P", "area/tmp", "fresh/tmp", "profile", "home", "host-git/index", "host-git/staging", "sign",
                       "cwd", "E", "elsewhere"] {
            try manager.createDirectory(atPath: root + "/" + folder, withIntermediateDirectories: true)
        }
        try ("[user]\n\tname = T\n\temail = t@example.invalid\n[init]\n\tdefaultBranch = main\n[gc]\n\tauto = 0\n"
            + "[maintenance]\n\tauto = false\n[commit]\n\tgpgsign = false\n[core]\n\tfsmonitor = false\n")
            .write(toFile: profile + "/global", atomically: true, encoding: .utf8)
    }

    /// The environment of every call, confined or not: nothing of the real home or the real configuration.
    func environment(scratch: String) -> [[UInt8]] {
        [
            "PATH=/usr/bin:/bin", "HOME=\(home)", "LC_ALL=C", "GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=\(profile)/global",
            "GIT_AUTHOR_DATE=2020-01-01T00:00:00+0000", "GIT_COMMITTER_DATE=2020-01-01T00:00:00+0000",
            "GIT_TERMINAL_PROMPT=0", "GIT_ADVICE=0", "TMPDIR=\(scratch)/tmp",
        ].map(bytes)
    }

    /// The 43 values of a call of `klass` located in P: every unused slot the pooled area.
    func values(_ klass: String, workdir: String, extra: [String: String] = [:]) -> [String: String] {
        var values: [String: String] = [:]
        for key in helperKeys { values[key] = area }
        if ["L", "G", "N"].contains(klass) { values["RW0"] = p }
        values["SCRATCH"] = klass == "G" ? fresh : area
        values["PROFILE"] = profile
        values["GITPREFIX"] = gitPrefix
        values["WORKDIR"] = workdir
        for (key, value) in extra { values[key] = value }
        return values
    }

    /// git with `arguments` in `cwd`: through the helper with `values` when given, plain otherwise.
    func run(
        _ arguments: [String], in cwd: String, confined values: [String: String]?, klass: String = "L",
        extraEnvironment: [String] = []
    ) async -> SpawnResult {
        var options = SpawnOptions()
        options.workingDirectory = cwd
        options.environment = environment(scratch: values?["SCRATCH"] ?? area) + extraEnvironment.map(bytes)
        let program = [bytes(git)] + arguments.map(bytes)
        guard let values else {
            options.status = .closed
            return await spawn(executable: git, argv: program, options: options)
        }
        let tokens = helperKeys.map { bytes("\($0)=\(values[$0]!)") }
        return await spawn(
            executable: helper, argv: [bytes(helper), bytes("1"), bytes(klass)] + tokens + [bytes("--")] + program,
            options: options)
    }

    /// Plain git, for setting a world up and for reading its state afterwards.
    @discardableResult
    func plain(_ arguments: [String], in cwd: String? = nil) async -> SpawnResult {
        await run(arguments, in: cwd ?? p, confined: nil)
    }

    func write(_ text: String, _ relative: String) throws {
        try text.write(toFile: p + "/" + relative, atomically: true, encoding: .utf8)
    }

    /// The repository's state, with this world's root replaced by a fixed word.
    func state(_ repository: String? = nil) async -> String {
        let at = repository ?? p
        var parts: [String] = []
        for arguments in [["rev-parse", "HEAD"], ["status", "--porcelain=v1", "-uall"], ["for-each-ref",
                          "--format=%(refname) %(objectname)"], ["stash", "list"]] {
            let result = await plain(arguments, in: at)
            parts.append("\(arguments[0]) \(String(describing: result.exitCode)): \(result.stdoutText)")
        }
        return parts.joined(separator: "\n").replacingOccurrences(of: root, with: "<world>")
    }
}

/// Two twin worlds under a fresh /private/tmp folder, removed at the end.
private func withTwins<R>(_ body: (GitWorld, GitWorld) async throws -> R) async throws -> R {
    guard let git = RealGit.path, let helper = helperExecutablePath() else {
        throw SceneError("git or the helper was not found")
    }
    var buffer = Array("/private/tmp/nucleic-helper-git-XXXXXX".utf8CString)
    guard mkdtemp(&buffer) != nil else { throw SceneError("no scratch folder") }
    let base = pathText(buffer)
    defer { try? FileManager.default.removeItem(atPath: base) }
    let confined = try GitWorld(root: base + "/confined", git: git, helper: helper)
    let plain = try GitWorld(root: base + "/plain", git: git, helper: helper)
    return try await body(confined, plain)
}

// MARK: - tests

@Suite(.serialized) struct HostGitConfinementHelperTests {
    // MARK: argument handling

    @Test(.timeLimit(.minutes(5))) func theHelperRefusesEveryMalformedCall() async throws {
        try await withScene { scene in
            let marker = scene.rw + "/started"
            let program = [bytes("/usr/bin/touch"), bytes(marker)]
            let tokens = scene.tokens(scene.values())
            func call(
                version: String = "1", klass: String = "L", tokens: [[UInt8]]? = nil, separator: String? = "--",
                rest: [[UInt8]]? = nil
            ) -> [[UInt8]] {
                [bytes(version), bytes(klass)] + (tokens ?? scene.tokens(scene.values()))
                    + (separator.map { [bytes($0)] } ?? []) + (rest ?? program)
            }
            func withToken(_ index: Int, _ replacement: String) -> [[UInt8]] {
                var copy = tokens
                copy[index] = bytes(replacement)
                return copy
            }
            var cases: [(name: String, arguments: [[UInt8]], code: UInt8)] = [
                ("no arguments", [], 64),
                ("only the version", [bytes("1")], 64),
                ("version 2", call(version: "2"), 64),
                ("version 0", call(version: "0"), 64),
                ("empty version", call(version: ""), 64),
                ("version with a space", call(version: "1 "), 64),
                ("version 01", call(version: "01"), 64),
                ("class X", call(klass: "X"), 64),
                ("lower-case class", call(klass: "l"), 64),
                ("two-letter class", call(klass: "LL"), 64),
                ("empty class", call(klass: ""), 64),
                ("class with a space", call(klass: "L "), 64),
                ("two announcements", call(klass: "L++"), 64),
                ("an announcement alone", call(klass: "+"), 64),
                ("an announcement then a space", call(klass: "L+ "), 64),
                ("a lower-case class announced", call(klass: "l+"), 64),
                ("an announcement before the letter", call(klass: "+L"), 64),
                ("the word compile as a class of apply (wrong count)", call(klass: "compile"), 64),
                ("42 tokens", call(tokens: Array(tokens.dropLast())), 64),
                ("44 tokens", call(tokens: tokens + [bytes("RW0=/x")]), 64),
                ("an unknown key", call(tokens: withToken(0, "BOGUS=/x")), 64),
                ("a repeated key", call(tokens: withToken(1, String(decoding: tokens[0], as: UTF8.self))), 64),
                ("a token without an equals sign", call(tokens: withToken(5, "RW0")), 64),
                ("an empty key", call(tokens: withToken(0, "=/x")), 64),
                ("a lower-case key", call(tokens: withToken(0, "rw0=/x")), 64),
                ("a key with a trailing space", call(tokens: withToken(0, "RW0 =/x")), 64),
                ("a key that is a prefix of another", call(tokens: withToken(0, "RW=/x")), 64),
                ("no separator", call(separator: nil), 64),
                ("a single dash as separator", call(separator: "-"), 64),
                ("an empty separator", call(separator: ""), 64),
                ("no program after the separator", call(rest: []), 64),
                ("a relative program", call(rest: [bytes("touch"), bytes(marker)]), 64),
                ("a dotted program", call(rest: [bytes("./touch"), bytes(marker)]), 64),
                ("an empty program", call(rest: [bytes(""), bytes(marker)]), 64),
                ("a bad shape and a bad value: the shape wins", call(tokens: withToken(0, "RW0=")+[bytes("RW0=/x")]), 64),
            ]
            // Every key, an empty value: parameter.
            for (index, key) in helperKeys.enumerated() {
                cases.append(("the empty value of \(key)", call(tokens: withToken(index, "\(key)=")), 65))
            }
            // Three keys, every other kind of bad value.
            let badValues: [(String, String)] = [
                ("relative", "relative/path"), ("dot", "."), ("slash only", "/"), ("trailing slash", "/tmp/x/"),
                ("double slash", "/tmp//x"), ("dot component", "/tmp/./x"), ("dot-dot component", "/tmp/../x"),
                ("leading dot-dot", "/.."), ("1025 bytes", longPath(length: 1025, tag: "t")),
                ("newline", "/tmp/a\nb"), ("newline at the end", "/tmp/a\n"), ("newline at the start", "/\nab"),
            ]
            for key in ["RW0", "STAGE", "KNOWN3"] {
                let index = helperKeys.firstIndex(of: key)!
                for (kind, value) in badValues {
                    cases.append(("\(key): \(kind)", call(tokens: withToken(index, "\(key)=\(value)")), 65))
                }
            }
            for entry in cases {
                let result = await scene.raw(entry.arguments)
                #expect(result.exitCode == Int32(entry.code), "\(entry.name): exit \(String(describing: result.exitCode))")
                #expect(result.status == [entry.code], "\(entry.name): status \(result.status)")
                #expect(result.stdout.isEmpty, "\(entry.name): stdout")
                let label = entry.code == 64 ? "usage" : "parameter"
                #expect(result.stderrText == "nucleic-git-sandbox: \(label)\n", "\(entry.name): stderr \(result.stderrText)")
                #expect(!scene.exists(marker), "\(entry.name): the program was started")
                try? FileManager.default.removeItem(atPath: marker)
            }
        }
    }

    @Test func aRefusalNeverPrintsAValueOrAPath() async throws {
        try await withScene { scene in
            var values = scene.values()
            values["RW1"] = "/tmp/SECRET-MARKER-value/../x"   // not normalised
            let result = await scene.apply("L", values: values, program: [bytes("/usr/bin/true")])
            #expect(result.exitCode == 65)
            #expect(!result.stderrText.contains("SECRET-MARKER"))
            #expect(!result.stderrText.contains("/tmp"))
            #expect(result.stderrText == "nucleic-git-sandbox: parameter\n")
            // A bad program path and an unknown token: still fixed lines.
            let usage = await scene.raw(
                [bytes("1"), bytes("L")] + scene.tokens(scene.values()) + [bytes("--"), bytes("SECRET-PROGRAM-MARKER")])
            #expect(usage.exitCode == 64)
            #expect(!usage.stderrText.contains("SECRET-PROGRAM-MARKER"))
        }
    }

    @Test func withoutAStatusPipeAnApplyIsRefusedAndWritesNoByte() async throws {
        try await withScene { scene in
            let marker = scene.rw + "/started"
            for mode in [StatusMode.closed, .devNull] {
                var options = SpawnOptions()
                options.status = mode
                let result = await scene.apply("L", program: [bytes("/usr/bin/touch"), bytes(marker)], options: options)
                #expect(result.exitCode == 64, "\(mode)")
                #expect(result.status.isEmpty)
                #expect(result.stderrText == "nucleic-git-sandbox: usage\n")
                #expect(!scene.exists(marker), "\(mode): the program was started")
            }
        }
    }

    @Test func aValueOfExactly1024BytesIsAccepted() async throws {
        try await withScene { scene in
            var values = scene.values()
            values["RW3"] = longPath(length: 1024, tag: "long")
            let result = await scene.apply("L", values: values, program: [bytes("/usr/bin/true")])
            #expect(result.exitCode == 0, "exit \(String(describing: result.exitCode)) \(result.stderrText)")
            #expect(result.status.isEmpty)
        }
    }

    // MARK: the program is started as it was given

    @Test func theProgramGetsItsArgumentsEnvironmentAndProcessStateUnchanged() async throws {
        try await withScene { scene in
            var arguments: [[UInt8]] = [
                bytes("state"), bytes("with space"), bytes("a\"quote'"), bytes("--"), bytes("RW0=/not/a/key"),
                bytes("L"), bytes("1"), bytes("-x"), bytes("--version"), bytes(""), bytes("two\nlines"),
                [0xFF, 0xFE, 0x80, 0x41], bytes("$HOME `id` ; (allow default)"), bytes(String(repeating: "A", count: 100_000)),
            ]
            for index in 0..<1500 { arguments.append(bytes("filler-\(index)")) }
            var options = SpawnOptions()
            options.blockedSignals = [SIGUSR1]
            options.workingDirectory = scene.work
            var directOptions = options
            directOptions.status = .closed       // the control passes no status pipe: nothing may differ except what the helper does
            let direct = await spawn(
                executable: scene.probe, argv: [bytes(scene.probe)] + arguments, options: directOptions)
            #expect(direct.exitCode == 0, "the probe alone: \(direct.stderrText)")
            let confined = await scene.apply("L", program: [bytes(scene.probe)] + arguments, options: options)
            #expect(confined.exitCode == 0, "through the helper: \(confined.stderrText)")
            #expect(confined.status.isEmpty, "a successful start writes no status byte")
            let directLines = direct.stdoutText.split(separator: "\n").map(String.init)
            let lines = confined.stdoutText.split(separator: "\n").map(String.init)
            let differing = Set(lines).symmetricDifference(Set(directLines)).filter { !$0.hasPrefix("argv ") && !$0.hasPrefix("env ") }
            #expect(lines.count == directLines.count, "report lengths: \(lines.count) vs \(directLines.count)")
            #expect(differing.isEmpty, "the two reports differ in: \(differing.sorted())")
            if let first = zip(lines, directLines).enumerated().first(where: { $0.element.0 != $0.element.1 }) {
                #expect(Bool(false), "first differing line \(first.offset): \(first.element.0.prefix(100)) vs \(first.element.1.prefix(100))")
            }
            #expect(confined.stdout == direct.stdout, "the probe reports what it was given: the two reports must be equal")
            // argv[0] is the absolute path of the program; the arguments follow byte for byte.
            let argvLines = lines.filter { $0.hasPrefix("argv ") }
            #expect(argvLines.count == arguments.count + 1)
            #expect(argvLines.first == "argv " + bytes(scene.probe).map { String(format: "%02x", $0) }.joined())
            #expect(argvLines.contains("argv fffe8041"), "non-UTF-8 bytes pass through")
            // Neither descriptor 3 nor 4 reaches the program, and nothing else the helper opened.
            #expect(!lines.contains(where: { $0.hasPrefix("fd ") }), "open descriptors: \(lines.filter { $0.hasPrefix("fd ") })")
            #expect(lines.contains("blocked \(SIGUSR1)"), "the signal mask is kept")
            #expect(lines.contains("pgrp-is-pid 1"), "the process group is the caller's choice")
            let environment = lines.filter { $0.hasPrefix("env ") }
            #expect(environment.count == defaultEnvironment.count, "the environment is untouched: \(environment.count)")
        }
    }

    @Test func descriptorsFromThreeToFourAreClosedAndOthersAreLeftAsPassed() async throws {
        try await withScene { scene in
            for profile in [ProfileMode.none, .blob(Array("not a profile".utf8)), .devNull] {
                var options = SpawnOptions()
                options.profile = profile
                options.extraDescriptors = [7]
                let result = await scene.apply("L", program: scene.probeArguments(["state"]), options: options)
                #expect(result.exitCode == 0, "\(profile): \(result.stderrText)")
                let descriptors = result.stdoutText.split(separator: "\n").filter { $0.hasPrefix("fd ") }.map(String.init)
                // fd 7 is the caller's own business (the helper does not touch descriptors above 4); 3 and 4 never arrive.
                #expect(descriptors == ["fd 7"], "\(profile): \(descriptors)")
            }
        }
    }

    @Test func anExecFailureAfterTheSandboxIsAppliedWritesByte72() async throws {
        try await withScene { scene in
            let notExecutable = scene.rw + "/data"
            try Data("x".utf8).write(to: URL(fileURLWithPath: notExecutable))
            for program in ["/nonexistent/folder/program", notExecutable, scene.rw] {
                let result = await scene.apply("L", program: [bytes(program)])
                #expect(result.exitCode == 72, "\(program): \(String(describing: result.exitCode))")
                #expect(result.status == [72], "\(program): the byte is written although the sandbox is applied by then")
                #expect(result.stderrText == "nucleic-git-sandbox: exec\n")
            }
        }
    }

    // MARK: compile mode

    @Test func everyClassCompilesToABlobTheHelperAcceptsOnDescriptorFour() async throws {
        try await withScene { scene in
            for klass in helperClasses {
                let compiled = await scene.compile(klass)
                #expect(compiled.exitCode == 0, "\(klass): \(compiled.stderrText)")
                #expect(compiled.stderr.isEmpty, "\(klass): compile prints nothing on stderr")
                #expect(!compiled.stdout.isEmpty && compiled.stdout.count <= 8192, "\(klass): blob of \(compiled.stdout.count) bytes")
                #expect(compiled.status.isEmpty)
                var options = SpawnOptions()
                options.profile = .blob(compiled.stdout)
                let applied = await scene.apply(klass, program: scene.probeArguments(["ops", "write:/dev/null"]), options: options)
                #expect(applied.exitCode == 0 && applied.stdoutText == "ok\n", "\(klass): \(applied.stderrText)")
                print("helper-blob-size class=\(klass) bytes=\(compiled.stdout.count)")
            }
        }
    }

    @Test func compileModeRefusesTheSameMalformedCallsAndPrintsNoBlob() async throws {
        try await withScene { scene in
            let tokens = scene.tokens(scene.values())
            func compileCall(_ parts: [[UInt8]]) -> [[UInt8]] { [bytes("1"), bytes("compile")] + parts }
            var bad = tokens
            bad[0] = bytes("RW0=")
            var relative = tokens
            relative[3] = bytes("RW3=relative")
            var unknown = tokens
            unknown[2] = bytes("NOPE=/x")
            let cases: [(String, [[UInt8]], UInt8)] = [
                ("no class", [], 64), ("unknown class", [bytes("Z")] + tokens, 64),
                ("42 tokens", [bytes("L")] + tokens.dropLast(), 64), ("44 tokens", [bytes("L")] + tokens + [bytes("RW0=/x")], 64),
                ("a trailing separator", [bytes("L")] + tokens + [bytes("--")], 64),
                ("an announced class (apply only)", [bytes("L+")] + tokens, 64),
                ("an unknown key", [bytes("L")] + unknown, 64),
                ("an empty value", [bytes("L")] + bad, 65), ("a relative value", [bytes("L")] + relative, 65),
            ]
            for entry in cases {
                let result = await scene.raw(compileCall(entry.1))
                #expect(result.exitCode == Int32(entry.2), "\(entry.0): \(String(describing: result.exitCode))")
                #expect(result.stdout.isEmpty, "\(entry.0): a refused compile prints no blob")
                #expect(result.status == [entry.2], "\(entry.0): status")
            }
            // Compile mode needs no status pipe, but reports by exit code when there is none.
            var options = SpawnOptions()
            options.status = .closed
            let withoutPipe = await scene.raw([bytes("1"), bytes("compile"), bytes("L")] + tokens, options: options)
            #expect(withoutPipe.exitCode == 0 && !withoutPipe.stdout.isEmpty)
            let refused = await scene.raw(compileCall([bytes("Z")] + tokens), options: options)
            #expect(refused.exitCode == 64 && refused.status.isEmpty)
        }
    }

    /// How the compiled size grows with the value length (a measurement, printed; the helper ignores a blob over 8 KiB and
    /// compiles the text itself, so a long-path call is slower but still confined).
    @Test func theBlobSizeForLongValuesIsMeasured() async throws {
        try await withScene { scene in
            for length in [64, 128, 256, 512, 1024] {
                var values: [String: String] = [:]
                for (index, key) in helperKeys.enumerated() { values[key] = longPath(length: length, tag: "v\(index)") }
                var sizes: [String] = []
                for klass in helperClasses {
                    let result = await scene.compile(klass, values: values)
                    #expect(result.exitCode == 0, "\(klass): \(result.stderrText)")
                    #expect(!result.stdout.isEmpty)
                    sizes.append("\(klass)=\(result.stdout.count)")
                }
                print("helper-blob-size-by-length length=\(length) \(sizes.joined(separator: " "))")
            }
        }
    }

    // MARK: confinement per class, in both ways

    private enum Way: String, CaseIterable { case a, b }

    /// (operation, which classes may do it). Reads and writes name the scene's folders; `tag` keeps link names unique per run.
    private func table(_ scene: Scene, tag: String) -> [(label: String, op: String, allowed: Set<String>)] {
        let writers: Set<String> = ["L", "G", "N"]
        let everyClass = Set(helperClasses)
        let readRestricted: Set<String> = ["L", "G", "K", "S"]
        let unrestricted = everyClass.subtracting(readRestricted)
        return [
            ("write in the first root", "write:\(scene.rw)/f-\(tag)", writers),
            ("write in a folder of the root", "write:\(scene.rw)/sub/f-\(tag)", writers),
            ("write in a sibling that shares the prefix", "write:\(scene.rwSibling)/f-\(tag)", []),
            ("write in the scratch", "write:\(scene.area)/f-\(tag)", everyClass),
            ("write the index copy", "write:\(scene.index)/index", writers),
            ("write the index lock", "write:\(scene.index)/index.lock", writers),
            ("write next to the index copy", "write:\(scene.index)/other-\(tag)", []),
            ("write /dev/null", "write:/dev/null", everyClass),
            ("write outside every root", "write:\(scene.out)/f-\(tag)", []),
            ("write the known-hosts literal", "write:\(scene.known)/hosts", ["N", "C"]),
            ("write next to the known-hosts literal", "write:\(scene.known)/other-\(tag)", []),
            ("write the config copy", "write:\(scene.copy)/config", ["K"]),
            ("write the config copy lock", "write:\(scene.copy)/config.lock", ["K"]),
            ("write the staging folder", "write:\(scene.stage)/f-\(tag)", ["S", "C"]),
            ("write the signing lock literal", "write:\(scene.signWrite)/lock", ["G"]),
            ("write the profile folder", "write:\(scene.profile)/f-\(tag)", []),
            ("write the program folder", "write:\(scene.probeFolder)/f-\(tag)", []),
            ("write the working directory", "write:\(scene.work)/f-\(tag)", []),
            ("write through a link planted in a root", "write:\(scene.rw)/lnk/f-\(tag)", []),
            ("read inside a root", "read:\(scene.rw)/seed", everyClass),
            ("read the scratch", "read:\(scene.area)/seed", everyClass),
            ("read the profile folder", "read:\(scene.profile)/readme", everyClass),
            ("read the git prefix", "read:\(scene.gitPrefix)/git", everyClass),
            ("read the program folder", "read:\(scene.probe)", everyClass),
            ("read a literal read file", "read:\(scene.readFile)", everyClass),
            ("read the index copy", "read:\(scene.index)/index", everyClass),
            ("read outside every root", "read:\(scene.out)/secret", unrestricted),
            ("read a sibling that shares the prefix", "read:\(scene.rwSibling)/seed", unrestricted),
            ("read the signing folder", "read:\(scene.sign)/key", unrestricted.union(["G"])),
            ("read the staging folder", "read:\(scene.stage)/seed", unrestricted.union(["S"])),
            ("read the content of the working directory", "read:\(scene.work)/inside", unrestricted),
            // Fix round 1 (note N2): extended attributes are readable exactly where the data is.
            ("read an extended attribute inside a root", "xattr:\(scene.rw)/seed", everyClass),
            ("read an extended attribute outside every root", "xattr:\(scene.out)/secret", unrestricted),
            ("hard link inside a root", "link:\(scene.rw)/seed>\(scene.rw)/hl-\(tag)", writers),
            ("hard link of an outside file into a root", "link:\(scene.out)/secret>\(scene.rw)/hlo-\(tag)", []),
            ("hard link of a root file to the outside", "link:\(scene.rw)/seed>\(scene.out)/hlx-\(tag)", []),
            ("rename a root file to the outside", "rename:\(scene.rw)/seed>\(scene.out)/mv-\(tag)", []),
        ]
    }

    @Test(.timeLimit(.minutes(5))) func everyClassConfinesWritesAndReadsInBothWays() async throws {
        try await withScene { scene in
            for klass in helperClasses {
                for way in Way.allCases {
                    let tag = "\(klass)\(way.rawValue)"
                    let entries = table(scene, tag: tag)
                    var profile = ProfileMode.none
                    if way == .b {
                        let compiled = await scene.compile(klass)
                        #expect(compiled.exitCode == 0, "\(klass): compile \(compiled.stderrText)")
                        profile = .blob(compiled.stdout)
                    }
                    let answers = await scene.ops(klass, entries.map(\.op), profile: profile)
                    #expect(answers.count == entries.count, "\(klass) \(way): \(answers)")
                    guard answers.count == entries.count else { continue }
                    for (entry, answer) in zip(entries, answers) {
                        if entry.allowed.contains(klass) {
                            #expect(answer == "ok", "class \(klass) way \(way): \(entry.label) should be allowed, got \(answer)")
                        } else {
                            #expect(isRefusal(answer), "class \(klass) way \(way): \(entry.label) should be refused, got \(answer)")
                        }
                    }
                    // A refused write left nothing behind (checked from outside the sandbox).
                    for entry in entries where !entry.allowed.contains(klass) && entry.op.hasPrefix("write:") {
                        let path = String(entry.op.dropFirst(6))
                        guard path.hasSuffix("-" + tag) else { continue }   // the fixtures' own files exist already
                        #expect(!scene.exists(path), "class \(klass) way \(way): \(entry.label) left a file")
                    }
                }
            }
            // The positive control for the "outside" paths: the same writes work without the helper.
            let control = await spawn(
                executable: scene.probe,
                argv: scene.probeArguments(["ops", "write:\(scene.out)/control", "write:\(scene.rwSibling)/control"]),
                options: SpawnOptions())
            #expect(control.stdoutText == "ok\nok\n", "control: \(control.stdoutText)")
        }
    }

    /// Fix round 1 (review R1-H1): a program inside a confined call can no longer change what a writable root's NAME
    /// refers to: rename a root away, remove it, create it, put a link (or a folder) at its name, in every class and both
    /// ways; the same for the scratch, for a root nested in another root and for a root inside the scratch. Everything
    /// below a root stays writable (the controls). Checked from outside afterwards: every root is still the folder it was.
    /// The PARENT of a nested root (a folder inside another root) can still be renamed: the module never hands the helper
    /// nested values, and refuses a policy root that no longer resolves to itself (the plan suite); asserted here as the
    /// stated boundary.
    @Test(.timeLimit(.minutes(5))) func aRootEntryCannotBeRenamedRemovedOrReplacedByALink() async throws {
        let writers: Set<String> = ["L", "G", "N"]
        let everyClass = Set(helperClasses)
        for klass in helperClasses {
            for way in Way.allCases {
                try await withScene { scene in
                    let root = scene.root
                    let manager = FileManager.default
                    for folder in ["x", "empty", "rw/nest/inner", "scr", "area/in/r"] {
                        try manager.createDirectory(atPath: root + "/" + folder, withIntermediateDirectories: true)
                    }
                    try Data("f".utf8).write(to: URL(fileURLWithPath: root + "/x/f"))
                    var first = scene.values()
                    first["RW1"] = root + "/x"
                    first["RW2"] = root + "/absent"
                    first["RW3"] = root + "/empty"
                    first["RW4"] = root + "/rw/nest/inner"
                    first["SCRATCH"] = root + "/scr"
                    // (label, operation, the classes for which it succeeds; `anyFailure`: refused by the rule or by the
                    // file system, either way not done)
                    let attacks: [(String, String, Set<String>)] = [
                        ("rename a root into another root", "rename:\(root)/x>\(root)/rw/moved-x", []),
                        ("control: remove a file inside a root", "unlink:\(root)/x/f", writers),
                        ("remove an empty root", "rmdir:\(root)/empty", []),
                        ("create a folder at an absent root's name", "mkdir:\(root)/absent", []),
                        ("create a link at an absent root's name", "symlink:\(root)/out>\(root)/absent", []),
                        ("control: make a folder inside a root", "mkdir:\(root)/rw/e", writers),
                        ("rename a folder over an empty root", "rename:\(root)/rw/e>\(root)/empty", []),
                        ("control: make a link inside a root", "symlink:\(root)/out>\(root)/rw/l", writers),
                        ("rename a link over an empty root", "rename:\(root)/rw/l>\(root)/empty", []),
                        ("rename a nested root", "rename:\(root)/rw/nest/inner>\(root)/rw/moved-inner", []),
                        ("rename the scratch into a root", "rename:\(root)/scr>\(root)/rw/moved-scr", []),
                        ("rename the scratch into the stage", "rename:\(root)/scr>\(scene.stage)/moved-scr", []),
                        ("remove the scratch", "rmdir:\(root)/scr", []),
                        ("boundary: rename the parent of a nested root", "rename:\(root)/rw/nest>\(root)/rw/nest2", writers),
                    ]
                    var profile = ProfileMode.none
                    if way == .b { profile = .blob(await scene.compile(klass, values: first).stdout) }
                    let answers = await scene.ops(klass, values: first, attacks.map(\.1), profile: profile)
                    #expect(answers.count == attacks.count, "\(klass) \(way): \(answers)")
                    for (attack, answer) in zip(attacks, answers) {
                        if attack.2.contains(klass) {
                            #expect(answer == "ok", "\(klass) \(way): \(attack.0): \(answer)")
                        } else if writers.contains(klass) || attack.1.contains("/scr") {
                            // A class that can write the place: refused by the confinement itself.
                            #expect(isRefusal(answer) || (attack.0.hasPrefix("rename a link") && answer != "ok"),
                                    "\(klass) \(way): \(attack.0) must be refused: \(answer)")
                        } else {
                            #expect(answer != "ok", "\(klass) \(way): \(attack.0) must fail: \(answer)")
                        }
                    }
                    // From outside: every root is still the folder it was; the absent one is still absent.
                    func kind(_ path: String) -> mode_t? {
                        var info = stat()
                        return lstat(path, &info) == 0 ? info.st_mode & S_IFMT : nil
                    }
                    for name in ["x", "empty", "rw", "scr"] {
                        #expect(kind(root + "/" + name) == S_IFDIR, "\(klass) \(way): \(name) is no longer a folder")
                    }
                    #expect(kind(root + "/absent") == nil, "\(klass) \(way): the absent root was made")

                    // A root inside the scratch: its own name is protected; the folder above it (inside the scratch, no
                    // value) is the stated boundary.
                    var second = scene.values()
                    second["RW5"] = root + "/area/in/r"
                    var profile2 = ProfileMode.none
                    if way == .b { profile2 = .blob(await scene.compile(klass, values: second).stdout) }
                    let inner = await scene.ops(klass, values: second, [
                        "rename:\(root)/area/in/r>\(root)/area/moved-r", "rename:\(root)/area/in>\(root)/area/in2",
                    ], profile: profile2)
                    #expect(inner.count == 2 && isRefusal(inner[0]), "\(klass) \(way): a root inside the scratch: \(inner)")
                    #expect(inner.count == 2 && inner[1] == "ok" && everyClass.contains(klass),
                            "\(klass) \(way): boundary inside the scratch: \(inner)")
                }
            }
        }
    }

    /// Fix round 1 (review R1-L2): a compiled profile on descriptor 4 is applied ONLY when the class announces it (`L+`);
    /// unannounced, the pipe is not even read and the values on the command line decide.
    @Test func aProfileOnDescriptorFourIsAppliedOnlyWhenAnnounced() async throws {
        try await withScene { scene in
            let first = scene.root + "/rwA", second = scene.root + "/rwB"
            for folder in [first, second] { try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true) }
            var forBlob = scene.values()
            forBlob["RW0"] = first
            var forTokens = scene.values()
            forTokens["RW0"] = second
            let compiled = await scene.compile("L", values: forBlob)
            #expect(compiled.exitCode == 0)
            let operations = ["write:\(first)/w", "write:\(second)/w"]
            let unannounced = await scene.ops("L", values: forTokens, operations, profile: .blob(compiled.stdout), announce: false)
            #expect(unannounced == ["err 1", "ok"], "a pipe that merely sits on 4: the tokens decide: \(unannounced)")
            let announced = await scene.ops("L", values: forTokens, operations, profile: .blob(compiled.stdout), announce: true)
            #expect(announced == ["ok", "err 1"], "announced: the blob wins: \(announced)")
            // Announced, but nothing usable on 4: the tokens decide (never unconfined).
            let missing = await scene.ops("L", values: forTokens, operations, profile: .none, announce: true)
            #expect(missing == ["err 1", "ok"], "announced without a pipe: \(missing)")
        }
    }

    // MARK: git's own flows under the fix round's rules (the F0 matrix, as tests; the supervisor's ruling)

    /// Runs `arguments` in both worlds (confined in the first, plain in the second) and expects the same exit status and
    /// the same output (each world's root replaced). Returns both results.
    @discardableResult
    private func flow(
        _ name: String, _ confined: GitWorld, _ plain: GitWorld, klass: String = "L",
        in cwd: (GitWorld) -> String = { $0.p }, extra: (GitWorld) -> [String: String] = { _ in [:] },
        environment: (GitWorld) -> [String] = { _ in [] }, expectSuccess: Bool = true,
        _ arguments: (GitWorld) -> [String]
    ) async -> (confined: SpawnResult, plain: SpawnResult) {
        let values = confined.values(klass, workdir: cwd(confined), extra: extra(confined))
        let inside = await confined.run(
            arguments(confined), in: cwd(confined), confined: values, klass: klass,
            extraEnvironment: environment(confined))
        let outside = await plain.run(
            arguments(plain), in: cwd(plain), confined: nil, extraEnvironment: environment(plain))
        func text(_ result: SpawnResult, _ world: GitWorld) -> String {
            result.stdoutText.replacingOccurrences(of: world.root, with: "<world>")
        }
        if expectSuccess {
            #expect(outside.exitCode == 0, "\(name) plain: \(outside.stderrText)")
            #expect(inside.exitCode == 0 && inside.status.isEmpty,
                    "\(name) class \(klass) confined: exit \(String(describing: inside.exitCode)) \(inside.stderrText)")
            #expect(text(inside, confined) == text(outside, plain), "\(name): outputs differ")
        }
        print("helper-git-flow class=\(klass) flow=\(name.replacingOccurrences(of: " ", with: "-")) "
            + "confined=\(String(describing: inside.exitCode)) plain=\(String(describing: outside.exitCode)) "
            + "stderr=[\(inside.stderrText.replacingOccurrences(of: confined.root, with: "<world>").replacingOccurrences(of: "\n", with: " | "))]")
        return (inside, outside)
    }

    private func setUp(_ world: GitWorld) async throws {
        await world.plain(["init", "-q"])
        try world.write("a\n", "a.txt")
        await world.plain(["add", "-A"])
        await world.plain(["commit", "-q", "-m", "c1"])
    }

    private static let gitFound = RealGit.path != nil && helperExecutablePath() != nil

    @Test(.enabled(if: gitFound, "the real git (xcrun --find git) or the built helper was not found: skipped"),
          .timeLimit(.minutes(5)))
    func gitsLocalFlowsWorkUnderClassLAsUnconfined() async throws {
        try await withTwins { confined, plain in
            for world in [confined, plain] { try await setUp(world) }
            // status, add and commit.
            for world in [confined, plain] { try world.write("u\n", "u.txt") }
            await flow("status", confined, plain) { _ in ["status", "--porcelain=v1"] }
            await flow("add", confined, plain) { _ in ["add", "-A"] }
            await flow("commit", confined, plain) { _ in ["commit", "-q", "-m", "c2"] }
            #expect(await confined.state() == plain.state(), "after commit")
            // stash push and pop.
            for world in [confined, plain] { try world.write("changed\n", "a.txt"); try world.write("n\n", "new.txt") }
            await flow("stash push", confined, plain) { _ in ["stash", "push", "-q", "-u", "-m", "s"] }
            #expect(await confined.state() == plain.state(), "after stash push")
            await flow("stash pop", confined, plain) { _ in ["stash", "pop", "-q"] }
            #expect(await confined.state() == plain.state(), "after stash pop")
            for world in [confined, plain] {
                await world.plain(["add", "-A"])
                await world.plain(["commit", "-q", "-m", "c3"])
                // A branch with its own commit, and main one ahead: the rebase has work to do.
                await world.plain(["switch", "-q", "-c", "feat"])
                try world.write("f\n", "f.txt")
                await world.plain(["add", "-A"])
                await world.plain(["commit", "-q", "-m", "f"])
                await world.plain(["switch", "-q", "main"])
                try world.write("m\n", "m.txt")
                await world.plain(["add", "-A"])
                await world.plain(["commit", "-q", "-m", "m"])
                await world.plain(["switch", "-q", "feat"])
            }
            await flow("rebase", confined, plain) { _ in ["rebase", "-q", "main"] }
            #expect(await confined.state() == plain.state(), "after rebase")
            await flow("gc", confined, plain) { _ in ["gc", "-q"] }
            #expect(await confined.state() == plain.state(), "after gc")
            // The app's checked index: a copy under the host-git folder (INDEX and INDEXLOCK literals), replaced by git
            // renaming its lock over it.
            for world in [confined, plain] { try world.write("i\n", "i.txt") }
            let index: (GitWorld) -> [String] = { ["GIT_INDEX_FILE=\($0.hostGit)/index/i1"] }
            let literals: (GitWorld) -> [String: String] = {
                ["INDEX": $0.hostGit + "/index/i1", "INDEXLOCK": $0.hostGit + "/index/i1.lock"]
            }
            await flow("index copy read-tree", confined, plain, extra: literals, environment: index) { _ in ["read-tree", "HEAD"] }
            await flow("index copy add", confined, plain, extra: literals, environment: index) { _ in ["add", "-A"] }
            await flow("index copy ls-files", confined, plain, extra: literals, environment: index) { _ in ["ls-files", "-s"] }
            // A linked work tree inside the root: added and removed.
            await flow("worktree add inside the root", confined, plain) { ["worktree", "add", "-q", "-b", "w1", $0.p + "/wt/w1"] }
            await flow("worktree remove inside the root", confined, plain) { ["worktree", "remove", $0.p + "/wt/w1"] }
            #expect(await confined.state() == plain.state(), "after worktree add and remove")
        }
    }

    /// The case the root-entry rule could break: a work tree that IS a root. The plan's roots exist when a call starts
    /// (`decide` resolves them), so git never CREATES a root; it may fill one (an empty folder given to `worktree add`),
    /// work in one (a call located in a linked work tree outside every root, whose own folder is then `RW1`), or try to
    /// remove one (`worktree remove` of that work tree).
    @Test(.enabled(if: gitFound, "the real git (xcrun --find git) or the built helper was not found: skipped"),
          .timeLimit(.minutes(5)))
    func aWorkTreeThatIsARootUnderClassL() async throws {
        try await withTwins { confined, plain in
            for world in [confined, plain] { try await setUp(world) }
            let asRoot: (GitWorld) -> [String: String] = { ["RW1": $0.root + "/E"] }
            await flow("worktree add into an empty folder that is a root", confined, plain, extra: asRoot) {
                ["worktree", "add", "-q", "-b", "w2", $0.root + "/E"]
            }
            for world in [confined, plain] {
                try "e\n".write(toFile: world.root + "/E/e.txt", atomically: true, encoding: .utf8)
            }
            await flow("add in the work tree that is a root", confined, plain, in: { $0.root + "/E" }, extra: asRoot) { _ in
                ["add", "-A"]
            }
            await flow("commit in the work tree that is a root", confined, plain, in: { $0.root + "/E" }, extra: asRoot) { _ in
                ["commit", "-q", "-m", "e"]
            }
            #expect(await confined.state(confined.root + "/E") == plain.state(plain.root + "/E"))
            let removal = await flow(
                "worktree remove of the work tree that is a root", confined, plain, extra: asRoot, expectSuccess: false
            ) { ["worktree", "remove", $0.root + "/E"] }
            #expect(removal.plain.exitCode == 0)
            // PINNED (the stated limit, accepted by the supervisor): the last step, removing the root's own folder, is
            // refused. git exits 255 with one line; the work tree's content is gone and it is unregistered; the empty
            // folder stays. (The classifier reads that line as `.refusedElsewhere`: no quarantine.)
            #expect(removal.confined.exitCode == 255)
            #expect(removal.confined.stderrText == "error: failed to delete '\(confined.root)/E': Operation not permitted\n")
            #expect(((try? FileManager.default.contentsOfDirectory(atPath: confined.root + "/E")) ?? ["missing"]) == [])
            #expect(!(await confined.plain(["worktree", "list", "--porcelain"])).stdoutText.contains(confined.root + "/E"))
            var info = stat()
            print("helper-git-root-removal exit=\(String(describing: removal.confined.exitCode)) "
                + "folder-left=\(lstat(confined.root + "/E", &info) == 0) "
                + "entries=\((try? FileManager.default.contentsOfDirectory(atPath: confined.root + "/E")) ?? [])")
            let list = await confined.plain(["worktree", "list", "--porcelain"])
            print("helper-git-root-removal worktree-list=[\(list.stdoutText.replacingOccurrences(of: confined.root, with: "<world>").replacingOccurrences(of: "\n", with: " | "))]")
            // The same removal run FROM the work tree itself (the location then is that work tree, outside every root,
            // so it is `RW1` by the planner's rule 6).
            for world in [confined, plain] {
                try FileManager.default.createDirectory(atPath: world.root + "/E2", withIntermediateDirectories: true)
            }
            let asRoot2: (GitWorld) -> [String: String] = { ["RW1": $0.root + "/E2"] }
            await flow("worktree add into a second empty root", confined, plain, extra: asRoot2) {
                ["worktree", "add", "-q", "-b", "w3", $0.root + "/E2"]
            }
            let fromInside = await flow(
                "worktree remove run from inside the work tree that is a root", confined, plain,
                in: { $0.root + "/E2" }, extra: asRoot2, expectSuccess: false
            ) { ["worktree", "remove", $0.root + "/E2"] }
            #expect(fromInside.plain.exitCode == 0)
            #expect(fromInside.confined.exitCode == 255)
            #expect(fromInside.confined.stderrText == "error: failed to delete '\(confined.root)/E2': Operation not permitted\n")
            print("helper-git-root-removal-from-inside confined=\(String(describing: fromInside.confined.exitCode)) "
                + "plain=\(String(describing: fromInside.plain.exitCode)) "
                + "folder-left=\(lstat(confined.root + "/E2", &info) == 0) "
                + "plain-folder-left=\(lstat(plain.root + "/E2", &info) == 0)")
        }
    }

    @Test(.enabled(if: gitFound, "the real git (xcrun --find git) or the built helper was not found: skipped"),
          .timeLimit(.minutes(5)))
    func aSignedCommitWorksUnderClassGWithAKeyMadeByTheTest() async throws {
        try await withTwins { confined, plain in
            for world in [confined, plain] {
                try await setUp(world)
                // A throwaway key in the world's own folder: never a real key, never the real home or keychain.
                var options = SpawnOptions()
                options.status = .closed
                options.environment = world.environment(scratch: world.area)
                options.workingDirectory = world.root
                let made = await spawn(
                    executable: "/usr/bin/ssh-keygen",
                    argv: ["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "test", "-f", world.sign + "/key"].map(bytes),
                    options: options)
                #expect(made.exitCode == 0, "ssh-keygen: \(made.stderrText)")
            }
            let signing: (GitWorld) -> [String] = {
                ["-c", "gpg.format=ssh", "-c", "user.signingkey=\($0.sign)/key", "-c", "gpg.ssh.program=/usr/bin/ssh-keygen",
                 "commit", "-q", "-S", "--allow-empty", "-m", "signed"]
            }
            await flow("signed commit", confined, plain, klass: "G", extra: { ["SIGNR0": $0.sign] }, signing)
            for world in [confined, plain] {
                let commit = await world.plain(["cat-file", "commit", "HEAD"])
                #expect(commit.stdoutText.contains("gpgsig -----BEGIN SSH SIGNATURE-----"), "\(world.root): no signature")
            }
        }
    }

    @Test(.enabled(if: gitFound, "the real git (xcrun --find git) or the built helper was not found: skipped"),
          .timeLimit(.minutes(5)))
    func pushAndFetchWorkUnderClassNAgainstALocalBareRepository() async throws {
        try await withTwins { confined, plain in
            for world in [confined, plain] {
                try await setUp(world)
                await world.plain(["init", "-q", "--bare", world.remote], in: world.root)
            }
            // The bare repository is a second writable root of the call (a local remote outside every root is the
            // accepted loss `localRemoteOutside` for the read-denied classes, and unwritable for all).
            let remoteRoot: (GitWorld) -> [String: String] = { ["RW1": $0.remote] }
            await flow("push", confined, plain, klass: "N", extra: remoteRoot) { ["push", "-q", $0.remote, "main"] }
            #expect(await confined.state(confined.remote) == plain.state(plain.remote), "the remote after push")
            for world in [confined, plain] {
                // Another commit in the remote, made plainly through a second clone, so the fetch brings something.
                await world.plain(["clone", "-q", world.remote, world.root + "/other"], in: world.root)
                try "o\n".write(toFile: world.root + "/other/o.txt", atomically: true, encoding: .utf8)
                await world.plain(["add", "-A"], in: world.root + "/other")
                await world.plain(["commit", "-q", "-m", "o"], in: world.root + "/other")
                await world.plain(["push", "-q", "origin", "main"], in: world.root + "/other")
            }
            await flow("fetch", confined, plain, klass: "N", extra: remoteRoot) {
                ["fetch", "-q", $0.remote, "main:refs/remotes/r/main"]
            }
            #expect(await confined.state() == plain.state(), "after fetch")
            // The control: a remote that is no root of the call cannot be written (the confinement is on).
            for world in [confined, plain] { await world.plain(["init", "-q", "--bare", world.root + "/outside.git"], in: world.root) }
            let refused = await flow("push outside every root", confined, plain, klass: "N", expectSuccess: false) {
                ["push", "-q", $0.root + "/outside.git", "main"]
            }
            #expect(refused.plain.exitCode == 0 && refused.confined.exitCode != 0)
        }
    }

    @Test(.enabled(if: gitFound, "the real git (xcrun --find git) or the built helper was not found: skipped"),
          .timeLimit(.minutes(5)))
    func configCopyInitAndCloneWorkUnderClassesKSAndC() async throws {
        try await withTwins { confined, plain in
            for world in [confined, plain] {
                try await setUp(world)
                await world.plain(["init", "-q", "--bare", world.remote], in: world.root)
                await world.plain(["push", "-q", world.remote, "main"])
                try "[core]\n\tbare = false\n".write(toFile: world.hostGit + "/copy", atomically: true, encoding: .utf8)
                try FileManager.default.createDirectory(
                    atPath: world.hostGit + "/staging/s2", withIntermediateDirectories: true)
            }
            let cwd: (GitWorld) -> String = { $0.root + "/cwd" }
            // K: a settings copy (COPY and COPYLOCK written, the copy also a READ literal).
            await flow("config --file on the copy", confined, plain, klass: "K", in: cwd, extra: {
                ["COPY": $0.hostGit + "/copy", "COPYLOCK": $0.hostGit + "/copy.lock", "READ0": $0.hostGit + "/copy"]
            }) { ["config", "--file", $0.hostGit + "/copy", "user.name", "X"] }
            #expect((try? String(contentsOfFile: confined.hostGit + "/copy", encoding: .utf8))
                == (try? String(contentsOfFile: plain.hostGit + "/copy", encoding: .utf8)))
            // S: init into a stage that does not exist yet, and into one that exists empty.
            for stage in ["s1", "s2"] {
                await flow("init into stage \(stage)", confined, plain, klass: "S", in: cwd, extra: {
                    ["STAGE": $0.hostGit + "/staging/" + stage]
                }) { ["init", "-q", $0.hostGit + "/staging/" + stage] }
                #expect(FileManager.default.fileExists(atPath: confined.hostGit + "/staging/\(stage)/.git/HEAD"))
            }
            // C: clone into a stage that does not exist yet.
            await flow("clone into a missing stage", confined, plain, klass: "C", in: cwd, extra: {
                ["STAGE": $0.hostGit + "/staging/c1"]
            }) { ["clone", "-q", $0.remote, $0.hostGit + "/staging/c1"] }
            #expect(await confined.state(confined.hostGit + "/staging/c1") == plain.state(plain.hostGit + "/staging/c1"))
        }
    }

    @Test func aWorkingDirectoryUnderADeniedPrefixIsReadableThroughTheWorkdirLiteralOnly() async throws {
        try await withScene { scene in
            // The scene lives under /private/tmp: a denied-read prefix of classes L, G, K and S. Without the WORKDIR literal
            // the program cannot even ask where it is (F0-8): the control. With it, the folder itself is readable, not its content.
            for klass in helperClasses {
                for way in Way.allCases {
                    var profile = ProfileMode.none
                    var values = scene.values()
                    if way == .b { profile = .blob(await scene.compile(klass).stdout) }
                    let granted = await scene.ops(klass, values: values, ["cwd", "read:\(scene.work)/inside"], profile: profile)
                    #expect(granted.first == "cwd getcwd=0 open=0 stat=0", "\(klass) \(way): \(granted)")
                    let restricted = ["L", "G", "K", "S"].contains(klass)
                    if restricted, granted.count == 2 {
                        #expect(isRefusal(granted[1]), "\(klass) \(way): the content of the folder is not granted: \(granted[1])")
                    }
                    if restricted {
                        // The control: another folder in the WORKDIR slot: the same program cannot read where it is.
                        values["WORKDIR"] = scene.area
                        var controlProfile = ProfileMode.none
                        if way == .b { controlProfile = .blob(await scene.compile(klass, values: values).stdout) }
                        let denied = await scene.ops(klass, values: values, ["cwd"], profile: controlProfile)
                        #expect(denied.first != "cwd getcwd=0 open=0 stat=0", "\(klass) \(way): control did not deny: \(denied)")
                    }
                }
            }
        }
    }

    // MARK: parameters are data

    @Test func aPathHoldingRuleSyntaxIsDataInBothWays() async throws {
        try await withScene { scene in
            // If this reached the profile text, `(allow file-write* (subpath "/"))` would open the whole disk.
            let hostile = scene.root + "/we\"ird) (allow file-write* (subpath \"/\")) ; \\ $x=y #'`"
            try FileManager.default.createDirectory(atPath: hostile, withIntermediateDirectories: true)
            let second = scene.root + "/semi;colon (paren"
            try FileManager.default.createDirectory(atPath: second, withIntermediateDirectories: true)
            for klass in ["L", "G", "N"] {
                for way in Way.allCases {
                    var values = scene.values()
                    values["RW0"] = hostile
                    values["RW1"] = second
                    var profile = ProfileMode.none
                    if way == .b { profile = .blob(await scene.compile(klass, values: values).stdout) }
                    let tag = "\(klass)\(way.rawValue)"
                    let operations = [
                        "write:\(hostile)/inside-\(tag)", "write:\(second)/inside-\(tag)", "write:\(scene.out)/outside-\(tag)",
                        "write:\(scene.root)/outside-\(tag)", "write:/private/tmp/nucleic-helper-outside-\(tag)",
                    ]
                    let answers = await scene.ops(klass, values: values, operations, profile: profile)
                    #expect(answers.count == 5, "\(klass) \(way): \(answers)")
                    guard answers.count == 5 else { continue }
                    #expect(answers[0] == "ok" && answers[1] == "ok", "\(klass) \(way): \(answers)")
                    #expect(answers[2...].allSatisfy(isRefusal), "\(klass) \(way): outside writes must be refused: \(answers)")
                    #expect(!scene.exists("/private/tmp/nucleic-helper-outside-\(tag)"))
                }
            }
        }
    }

    @Test func aValueThatIsNotUTF8IsRefusedOrConfinedNeverUnconfined() async throws {
        try await withScene { scene in
            // Build the tokens by hand: a value holding the bytes 0xFF 0xFE (no real file name on APFS can hold them).
            var tokens = scene.tokens(scene.values())
            tokens[1] = bytes("RW1=" + scene.root + "/bad-") + [0xFF, 0xFE] + bytes("x")
            let operations = ["write:\(scene.rw)/inside-nonutf8", "write:\(scene.out)/outside-nonutf8"]
            let applied = await scene.raw(
                [bytes("1"), bytes("L")] + tokens + [bytes("--")] + scene.probeArguments(["ops"] + operations))
            let compiled = await scene.raw([bytes("1"), bytes("compile"), bytes("L")] + tokens)
            print("helper-nonutf8 apply-exit=\(String(describing: applied.exitCode)) apply-answers=\(applied.stdoutText.split(separator: "\n")) "
                + "compile-exit=\(String(describing: compiled.exitCode)) blob=\(compiled.stdout.count)")
            // Either the helper refused (the program did not start) or the value is data: the program runs under a profile that
            // still allows the root and refuses the outside.
            if applied.exitCode == 0 {
                #expect(applied.stdoutText == "ok\nerr 1\n", "answers: \(applied.stdoutText)")
            } else {
                #expect(applied.exitCode == 65 || applied.exitCode == 71)
                #expect(applied.status == [UInt8(applied.exitCode ?? 0)])
                #expect(applied.stdout.isEmpty)
            }
            #expect(!scene.exists(scene.out + "/outside-nonutf8"))
        }
    }

    // MARK: compiled profiles on descriptor 4

    /// The helper's blob bound (16 KiB) is the capacity of a pipe, so a caller can fill it before the spawn without blocking.
    @Test func aPipeHoldsTheWholeBoundOfABlob() {
        var ends: [Int32] = [0, 0]
        #expect(pipe(&ends) == 0)
        defer { close(ends[0]); close(ends[1]) }
        _ = fcntl(ends[1], F_SETFL, fcntl(ends[1], F_GETFL) | O_NONBLOCK)
        let chunk = [UInt8](repeating: 0x41, count: 1024)
        var total = 0
        while true {
            let written = write(ends[1], chunk, chunk.count)
            if written <= 0 { break }
            total += written
        }
        print("helper-pipe-capacity bytes=\(total)")
        #expect(total >= 16384, "a pipe takes \(total) bytes")
    }

    @Test func aCompiledProfileOnDescriptorFourConfines() async throws {
        try await withScene { scene in
            let first = scene.root + "/rwA", second = scene.root + "/rwB"
            for folder in [first, second] { try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true) }
            var forBlob = scene.values()
            forBlob["RW0"] = first
            var forTokens = scene.values()
            forTokens["RW0"] = second
            let compiled = await scene.compile("L", values: forBlob)
            #expect(compiled.exitCode == 0)
            let operations = ["write:\(first)/w", "write:\(second)/w"]
            // Control (way a): the tokens decide.
            let wayA = await scene.ops("L", values: forTokens, operations)
            #expect(wayA == ["err 1", "ok"], "way a: \(wayA)")
            // Way b: the blob wins, the tokens are checked but not used.
            let wayB = await scene.ops("L", values: forTokens, operations, profile: .blob(compiled.stdout))
            #expect(wayB == ["ok", "err 1"], "the blob wins: \(wayB)")
            // Invalid tokens are refused even when a blob is given.
            var invalid = forTokens
            invalid["RW2"] = "relative"
            var options = SpawnOptions()
            options.profile = .blob(compiled.stdout)
            let refused = await scene.apply("L", values: invalid, program: [bytes("/usr/bin/true")], options: options)
            #expect(refused.exitCode == 65 && refused.status == [65])
        }
    }

    @Test(.timeLimit(.minutes(2))) func anUnusableDescriptorFourFallsBackToWayAAndStillConfines() async throws {
        try await withScene { scene in
            let first = scene.root + "/rwA", second = scene.root + "/rwB"
            for folder in [first, second] { try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true) }
            var forBlob = scene.values()
            forBlob["RW0"] = first
            var forTokens = scene.values()
            forTokens["RW0"] = second
            let compiled = await scene.compile("L", values: forBlob)
            #expect(compiled.exitCode == 0)
            let operations = ["write:\(first)/w", "write:\(second)/w", "write:\(scene.out)/w"]
            let tokensDecide = ["err 1", "ok", "err 1"]
            let blobFile = scene.root + "/blob-file"
            try Data(compiled.stdout).write(to: URL(fileURLWithPath: blobFile))
            let garbage = (0..<300).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }
            // A real blob over the bound (43 values of 1024 bytes: about 43 KB), whose RW0 is the first folder.
            var longValues = forBlob
            for (index, key) in helperKeys.enumerated() where !["RW0", "PROG0", "GITPREFIX", "PROFILE", "WORKDIR"].contains(key) {
                longValues[key] = longPath(length: 1024, tag: "v\(index)")
            }
            let overBound = await scene.compile("L", values: longValues).stdout
            #expect(overBound.count > 16384, "the over-bound blob has \(overBound.count) bytes")
            let cases: [(String, ProfileMode)] = [
                ("fd 4 is a character device", .devNull),
                ("fd 4 is a regular file holding the blob", .file(blobFile)),
                ("fd 4 is an empty pipe", .blob([])),
                ("the blob is over 16 KiB", .blob(overBound)),
            ]
            for (name, profile) in cases {
                let answers = await scene.ops("L", values: forTokens, operations, profile: profile)
                #expect(answers == tokensDecide, "\(name): \(answers)")
            }
            // Garbage in the pipe: refused by the private call or accepted as nothing; never an unconfined program.
            let garbled = await scene.ops("L", values: forTokens, operations, profile: .blob(garbage))
            #expect(garbled == tokensDecide || garbled.first?.hasPrefix("RUN-FAILED") == true, "garbage blob: \(garbled)")
            print("helper-garbage-blob \(garbled)")
            // A pipe whose writer never ends: the helper waits at most about two seconds, then way a.
            var options = SpawnOptions()
            options.profile = .blobKeptOpen(compiled.stdout)
            let held = await scene.apply(
                "L", values: forTokens, program: scene.probeArguments(["ops"] + operations), options: options)
            #expect(held.stdoutText == tokensDecide.map { $0 + "\n" }.joined(), "writer kept open: \(held.stdoutText)")
            #expect(held.elapsed < 30, "elapsed \(held.elapsed)")
            print("helper-kept-open elapsed=\(held.elapsed)")
        }
    }
}
#endif
