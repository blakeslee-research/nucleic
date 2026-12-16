// nucleic-git-sandbox: starts git (or any program) under the macOS Seatbelt sandbox, then gets out of the way.
//
// Part of host-git confinement (SB1). Darwin only: the root Package.swift lists this target in `darwinOnlyTargets`, so no other
// platform compiles it. A C program on purpose: no Swift runtime, because start-up cost is the point (about 0.2 ms to apply a
// compiled profile). It links libSystem and nothing else; `libsandbox.1.dylib` is `dlopen`ed.
//
// THE PRIVATE CALLS LIVE ONLY HERE. Nothing in `<sandbox.h>` of the SDK declares `sandbox_init_with_parameters`, nor any of the six
// `libsandbox` functions below (measured on macOS 27.2: both ways need private symbols). They are Apple-private and may change; the
// start-up self-test of the app (module `HydrangeaHostSafety`) proves, before any call relies on this program, that a write outside
// the allowed folders is really refused, and a failure there makes the project unavailable. Never "unprotected".
//
// PROTOCOL 1 (the only one):
//   apply:    nucleic-git-sandbox 1 <CLASS>[+] <43 x KEY=VALUE> -- <absolute executable> <arguments...>
//   compile:  nucleic-git-sandbox 1 compile <CLASS> <43 x KEY=VALUE>
//   CLASS     L (local), G (signing), N (network), K (a config copy), S (init, staged), C (clone, staged).
//   +         apply only, written right after the class letter (`L+`): "a compiled profile is on descriptor 4". Without it
//             descriptor 4 is never read (fix round 1, review R1-L2: a pipe that merely happens to be on 4 is not rules).
//   KEYS      RW0..RW7 SCRATCH INDEX INDEXLOCK PROFILE GITPREFIX WORKDIR PROG0..PROG7 READ0..READ7 SIGNR0..SIGNR3 SIGNW0 SIGNW1
//             KNOWN0..KNOWN3 COPY COPYLOCK STAGE: 43, each exactly once, in any order. Every class takes the same 43.
//   VALUE     an absolute path of 1 to 1024 bytes; no byte '\n'; no empty, "." or ".." component (so no "//", no trailing '/',
//             and not "/" alone). It reaches Seatbelt only as DATA, through `(param "KEY")`: never spliced into a rule text.
//   apply     Applies the profile of the class to THIS process, then `execv`s the program with argv[0] = the program path and
//             the environment, working directory, signal mask and dispositions, process group, umask and limits exactly as the
//             helper received them. How the profile is applied:
//               way b: ONLY when the class carries `+`: descriptor 4, when it is a pipe holding a profile compiled earlier by
//                      `compile` (1 to 16384 bytes, ended by end-of-file): that blob is applied as it is. A compiled profile has
//                      every value baked in: the 43 values on the command line are then checked but not used ("the blob wins").
//               way a: otherwise (no `+`, no pipe on 4, a blob over 16 KiB, no end-of-file within 2 s, a missing private
//                      symbol, a refused blob): the profile text of the class is compiled and applied by this process from the
//                      43 values.
//             Never "no sandbox": when neither way applies, the program is not started.
//   compile   Compiles the profile of the class with the 43 values and writes the blob to standard output (no other output).
//
// DESCRIPTORS. Descriptor 3 is the STATUS PIPE (a FIFO, write end), required in apply mode, optional in compile mode; descriptor 4
// is the optional profile pipe (read end), read only when the class carries `+`. Before `execv` both get FD_CLOEXEC (whether or
// not they were read), so the program inherits neither; this program opens no other descriptor that survives. Descriptors
// above 4 are not touched: they are whatever the caller chose to pass.
//
// FAILURE. Any error before the sandbox is applied means the program is NOT started. The helper then writes ONE byte to
// descriptor 3 (when that is a FIFO), one fixed line to stderr (no path, no value, no errno text) and exits with the same code:
//   64 usage (wrong version, mode, class, key, count, "--", relative program; fd 3 not a FIFO in apply mode: then no byte)
//   65 parameter (an empty, relative, too long, newline-holding or non-normalised value)
//   71 the profile could not be compiled or applied
//   72 `execv` failed (the sandbox is applied by then)
// The caller decides "the helper failed" ONLY from that byte: exit codes and stderr can also come from git. On success nothing is
// written to descriptor 3 and it closes at `execv`. Compile mode reports by exit code (and the byte, when 3 is a FIFO).
//
// Not done here, on purpose: no PATH search, no shell, no chdir, no setenv, no signal or process-group change, no output of
// anything the caller passed. Not guarded here: the caller (the app) is trusted to pass the compiled blob it made and to realpath
// its values; this program only treats the DATA as hostile, not the choice of profile. The environment is passed on as it is:
// an ad-hoc signed (development) build of this program honours `DYLD_*` variables, a release build with the hardened runtime
// does not; the caller must not put `DYLD_*` into the environment of a confined call (review note N3).

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

// NOT declared by the SDK (F0-10): exported by libsystem_sandbox, part of libSystem. Weak, so that a macOS without it gives status 71
// from `fail` below rather than a dyld abort (which would leave no byte). `sandbox_free_error` is public (<sandbox.h>).
extern int sandbox_init_with_parameters(const char *profile, uint64_t flags, const char *const parameters[], char **errorbuf)
    __attribute__((weak_import));
extern void sandbox_free_error(char *errorbuf) __attribute__((weak_import));

// ---------------------------------------------------------------------------------------------------------------------------
// The six class texts. Copied from the measured prototype of task F0 (`h4-tools/hostgit-f0-sb/{L,G,N,K,S,C}.sb`, every line),
// with these differences, and no other (checked with a diff against the files; see fix round 1's report):
//   1. one line at the end of every class: the working directory as a read literal (F0-8; R9);
//   2. fix round 1 (R1-H1): after it, one more last line in every class: the root entries themselves can be neither created nor
//      removed (`SB_ROOT_ENTRIES`);
//   3. fix round 1 (review note N2): every `file-read-data` rule also names `file-read-xattr` (the read deny of L, G, K, S and
//      every read allowance), so extended attributes are as readable as the data and no more.
// ---------------------------------------------------------------------------------------------------------------------------
#define SB_HEAD \
    "(version 1)\n" \
    "(allow default)                         ; mach, network, sysctl, process: as today; the profile is about files (ST \xC2\xA7" "3.4)\n" \
    "(deny file-write* file-link)\n"

#define SB_WRITE_ROOTS \
    "(allow file-write* file-link\n" \
    "  (subpath (param \"RW0\")) (subpath (param \"RW1\")) (subpath (param \"RW2\")) (subpath (param \"RW3\"))\n" \
    "  (subpath (param \"RW4\")) (subpath (param \"RW5\")) (subpath (param \"RW6\")) (subpath (param \"RW7\"))\n" \
    "  (subpath (param \"SCRATCH\"))\n" \
    "  (literal (param \"INDEX\")) (literal (param \"INDEXLOCK\"))\n" \
    "  (literal \"/dev/null\") (literal \"/dev/dtracehelper\"))\n"

// Fix round 1 (N2): extended attributes are denied and allowed exactly where the data is (F0 denied the data only).
#define SB_READ_DENY \
    "(deny file-read-data file-read-xattr\n" \
    "  (subpath \"/Users\") (subpath \"/Volumes\") (subpath \"/private/var/folders\") (subpath \"/private/tmp\")\n" \
    "  (subpath \"/private/var/root\") (subpath \"/Library/Keychains\"))\n"

#define SB_READ_ALLOW \
    "(allow file-read-data file-read-xattr\n" \
    "  (subpath (param \"RW0\")) (subpath (param \"RW1\")) (subpath (param \"RW2\")) (subpath (param \"RW3\"))\n" \
    "  (subpath (param \"RW4\")) (subpath (param \"RW5\")) (subpath (param \"RW6\")) (subpath (param \"RW7\"))\n" \
    "  (subpath (param \"SCRATCH\")) (subpath (param \"PROFILE\"))\n" \
    "  (literal (param \"INDEX\")) (literal (param \"INDEXLOCK\"))\n" \
    "  (subpath (param \"GITPREFIX\"))\n" \
    "  (subpath (param \"PROG0\")) (subpath (param \"PROG1\")) (subpath (param \"PROG2\")) (subpath (param \"PROG3\"))\n" \
    "  (subpath (param \"PROG4\")) (subpath (param \"PROG5\")) (subpath (param \"PROG6\")) (subpath (param \"PROG7\"))\n" \
    "  (literal (param \"READ0\")) (literal (param \"READ1\")) (literal (param \"READ2\")) (literal (param \"READ3\"))\n" \
    "  (literal (param \"READ4\")) (literal (param \"READ5\")) (literal (param \"READ6\")) (literal (param \"READ7\")))\n"

#define SB_KNOWN_WRITE \
    "(allow file-write* (literal (param \"KNOWN0\")) (literal (param \"KNOWN1\")) (literal (param \"KNOWN2\")) (literal (param \"KNOWN3\")))\n"

#define SB_STAGE_WRITE \
    "(allow file-write* file-link\n" \
    "  (subpath (param \"STAGE\")) (subpath (param \"SCRATCH\")) (literal \"/dev/null\"))\n"

// The added line (R9, F0-8): the folder itself only; its content is reached through a root or not at all.
#define SB_WORKDIR "(allow file-read-data file-read-xattr (literal (param \"WORKDIR\")))\n"

// Fix round 1 (review R1-H1): the LAST line of every class. The allows above grant `file-write*` on `(subpath RWn)` and
// `(subpath SCRATCH)`, and a subpath includes the folder itself: a program inside the call could rename a writable root
// away (into another writable folder) and put a link at its name, and the NEXT call's `decide`, which resolves the roots
// again, would then grant the link's target. The last matching rule wins in SBPL, so this line takes back, for the root
// entries THEMSELVES only, the two operations that change what the name refers to: creating the name (a link, a folder,
// the target of a rename) and removing it (rmdir, unlink, the source of a rename). Everything below a root stays as above.
// Not listed, on purpose: INDEX and INDEXLOCK (git replaces the index copy by renaming its lock over it; a link there is
// refused by the module's placement check), COPY and COPYLOCK (the same, class K), STAGE (init and clone create it; the
// module refuses a stage that resolves outside its staging folder), KNOWN and SIGNW (single files). A class that cannot
// write a slot at all (an unused slot is the area path; K, S and C have no RW) loses nothing by the line. A PARENT of a
// root is not covered: the module never hands the helper a root that lies inside another writable value, and refuses a
// policy root that no longer resolves to itself (measured: see the fix round's report).
#define SB_ROOT_ENTRIES \
    "(deny file-write-create file-write-unlink\n" \
    "  (literal (param \"RW0\")) (literal (param \"RW1\")) (literal (param \"RW2\")) (literal (param \"RW3\"))\n" \
    "  (literal (param \"RW4\")) (literal (param \"RW5\")) (literal (param \"RW6\")) (literal (param \"RW7\"))\n" \
    "  (literal (param \"SCRATCH\")))\n"

#define TEXT_L SB_HEAD SB_WRITE_ROOTS SB_READ_DENY SB_READ_ALLOW SB_WORKDIR SB_ROOT_ENTRIES

#define TEXT_G SB_HEAD SB_WRITE_ROOTS SB_READ_DENY SB_READ_ALLOW \
    "(allow file-read-data file-read-xattr\n" \
    "  (subpath (param \"SIGNR0\")) (subpath (param \"SIGNR1\")) (subpath (param \"SIGNR2\")) (subpath (param \"SIGNR3\")))\n" \
    "(allow file-write* (literal (param \"SIGNW0\")) (literal (param \"SIGNW1\")))\n" \
    SB_WORKDIR SB_ROOT_ENTRIES

#define TEXT_N SB_HEAD SB_WRITE_ROOTS SB_KNOWN_WRITE SB_WORKDIR SB_ROOT_ENTRIES

#define TEXT_K SB_HEAD \
    "(allow file-write* file-link\n" \
    "  (literal (param \"COPY\")) (literal (param \"COPYLOCK\")) (subpath (param \"SCRATCH\"))\n" \
    "  (literal \"/dev/null\"))\n" \
    SB_READ_DENY SB_READ_ALLOW SB_WORKDIR SB_ROOT_ENTRIES

#define TEXT_S SB_HEAD SB_STAGE_WRITE SB_READ_DENY SB_READ_ALLOW \
    "(allow file-read-data file-read-xattr (subpath (param \"STAGE\")))\n" \
    SB_WORKDIR SB_ROOT_ENTRIES

#define TEXT_C SB_HEAD SB_STAGE_WRITE SB_KNOWN_WRITE SB_WORKDIR SB_ROOT_ENTRIES

// ---------------------------------------------------------------------------------------------------------------------------
// Protocol constants.
// ---------------------------------------------------------------------------------------------------------------------------
#define KEY_COUNT 43
#define MAX_VALUE 1024            // bytes, without the terminating NUL
// Bytes of a compiled profile accepted on descriptor 4: the capacity of a pipe on macOS (measured by the helper suite), so the
// caller can write a whole blob before the spawn without ever blocking. Measured sizes: about 2.5 KB plus the sum of the 43
// value lengths, so 3 to 13 KB for realistic paths (the freeze's 8 KiB was too tight: a class G profile with 43 values of
// 128 bytes is 7 KB, with 256 bytes 13 KB). A larger blob is not an error: it is ignored and the profile is built here (way a).
#define MAX_BLOB 16384
#define MAX_COMPILED 1048576      // a compiled profile this large is not believable: refuse to print it
#define BLOB_WAIT_MS 2000         // how long descriptor 4 may take to deliver its blob and end-of-file
#define STATUS_FD 3
#define PROFILE_FD 4

enum { EXIT_USAGE = 64, EXIT_PARAMETER = 65, EXIT_APPLY = 71, EXIT_EXEC = 72 };

// The order is not part of the protocol (tokens may come in any order); it only indexes the values.
static const char *const KEYS[KEY_COUNT] = {
    "RW0", "RW1", "RW2", "RW3", "RW4", "RW5", "RW6", "RW7", "SCRATCH", "INDEX", "INDEXLOCK", "PROFILE", "GITPREFIX", "WORKDIR",
    "PROG0", "PROG1", "PROG2", "PROG3", "PROG4", "PROG5", "PROG6", "PROG7",
    "READ0", "READ1", "READ2", "READ3", "READ4", "READ5", "READ6", "READ7",
    "SIGNR0", "SIGNR1", "SIGNR2", "SIGNR3", "SIGNW0", "SIGNW1", "KNOWN0", "KNOWN1", "KNOWN2", "KNOWN3",
    "COPY", "COPYLOCK", "STAGE",
};

// ---------------------------------------------------------------------------------------------------------------------------
// Failure: one byte on descriptor 3 (only when it is a FIFO), one fixed line on stderr, the same code as the exit status.
// ---------------------------------------------------------------------------------------------------------------------------
static void write_all(int fd, const void *buf, size_t len) {
    const char *p = buf;
    while (len > 0) {
        ssize_t n = write(fd, p, len);
        if (n < 0) {
            if (errno == EINTR) continue;
            return;
        }
        p += n;
        len -= (size_t)n;
    }
}

static int is_fifo(int fd) {
    struct stat st;
    return fstat(fd, &st) == 0 && S_ISFIFO(st.st_mode);
}

static void fail(unsigned char code, const char *label) {
    if (is_fifo(STATUS_FD)) write_all(STATUS_FD, &code, 1);
    write_all(2, "nucleic-git-sandbox: ", 21);
    write_all(2, label, strlen(label));   // one of: usage parameter apply compile exec (string literals below, never caller data)
    write_all(2, "\n", 1);
    _exit(code);
}

// ---------------------------------------------------------------------------------------------------------------------------
// Values. Hostile input: nothing here trusts a caller-supplied path.
// ---------------------------------------------------------------------------------------------------------------------------
static int value_is_valid(const char *v) {
    size_t n = strnlen(v, MAX_VALUE + 1);
    if (n == 0 || n > MAX_VALUE || v[0] != '/' || n == 1) return 0;   // empty, too long, relative, or "/" alone
    for (size_t i = 0; i < n; i++)
        if (v[i] == '\n') return 0;
    // Every component non-empty and neither "." nor "..": a value is a normalised absolute path.
    size_t i = 1;
    while (i <= n) {
        size_t start = i;
        while (i < n && v[i] != '/') i++;
        size_t len = i - start;
        if (len == 0) return 0;                                          // "//" or a trailing "/"
        if (len == 1 && v[start] == '.') return 0;
        if (len == 2 && v[start] == '.' && v[start + 1] == '.') return 0;
        i++;                                                             // step over the '/'
    }
    return 1;
}

// Reads the 43 tokens `tokens[0..42]` into `values` (pointers into argv). Returns 0 when the shape is wrong (usage), 1 when fine.
static int parse_tokens(char *const *tokens, const char **values) {
    for (int i = 0; i < KEY_COUNT; i++) values[i] = NULL;
    for (int i = 0; i < KEY_COUNT; i++) {
        const char *token = tokens[i];
        const char *eq = strchr(token, '=');
        if (eq == NULL) return 0;
        size_t keyLength = (size_t)(eq - token);
        int found = -1;
        for (int j = 0; j < KEY_COUNT; j++) {
            if (strlen(KEYS[j]) == keyLength && memcmp(KEYS[j], token, keyLength) == 0) {
                found = j;
                break;
            }
        }
        if (found < 0 || values[found] != NULL) return 0;                // an unknown key or a repeated one
        values[found] = eq + 1;
    }
    return 1;   // 43 tokens, no key twice, so every key is present
}

static const char *text_for_class(const char *klass) {
    if (klass[0] == '\0' || klass[1] != '\0') return NULL;
    switch (klass[0]) {
        case 'L': return TEXT_L;
        case 'G': return TEXT_G;
        case 'N': return TEXT_N;
        case 'K': return TEXT_K;
        case 'S': return TEXT_S;
        case 'C': return TEXT_C;
        default: return NULL;
    }
}

// ---------------------------------------------------------------------------------------------------------------------------
// libsandbox (private).
// ---------------------------------------------------------------------------------------------------------------------------
// The compiled profile as `sandbox_compile_string` returns it and `sandbox_apply` takes it. The layout was found by a hex dump on
// macOS 27.2 (F0): a private ABI; `compile` below refuses anything that does not look like it.
typedef struct {
    uint32_t type;      // 0 = a compiled blob
    uint32_t pad;
    void *blob;
    size_t length;
} sb_profile;

typedef void *(*create_params_fn)(void);
typedef int (*set_param_fn)(void *params, const char *key, const char *value);
typedef sb_profile *(*compile_string_fn)(const char *text, void *params, char **error);
typedef int (*apply_fn)(sb_profile *profile);

static void *load_libsandbox(void) {
    // Absolute path, no search. `dlsym(RTLD_DEFAULT, ...)` does not find these before this `dlopen`.
    return dlopen("/usr/lib/libsandbox.1.dylib", RTLD_NOW | RTLD_LOCAL);
}

// Compiles `text` with the 43 values (copied, because `sandbox_set_param` keeps the pointers until the compile is done).
// Returns the profile or NULL. The result is never freed: the process ends soon.
static sb_profile *compile_profile(void *library, const char *text, const char **values) {
    create_params_fn createParams = (create_params_fn)dlsym(library, "sandbox_create_params");
    set_param_fn setParam = (set_param_fn)dlsym(library, "sandbox_set_param");
    compile_string_fn compileString = (compile_string_fn)dlsym(library, "sandbox_compile_string");
    if (!createParams || !setParam || !compileString) return NULL;
    void *params = createParams();
    if (!params) return NULL;
    for (int i = 0; i < KEY_COUNT; i++) {
        char *copy = strdup(values[i]);
        if (!copy) return NULL;
        if (setParam(params, KEYS[i], copy) != 0) return NULL;          // KEYS[i] is static; `copy` lives until exit
    }
    char *error = NULL;
    sb_profile *profile = compileString(text, params, &error);
    return profile;                                                      // the error text may hold paths: never printed
}

// ---------------------------------------------------------------------------------------------------------------------------
// Way b: the blob from descriptor 4.
// ---------------------------------------------------------------------------------------------------------------------------
static uint64_t now_ms(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000u + (uint64_t)t.tv_nsec / 1000000u;
}

// Returns the number of bytes read (1 to MAX_BLOB), or 0 when there is no usable blob: 4 is not a FIFO, it is not the read end of
// a pipe, it is empty, it holds more than MAX_BLOB bytes, or it does not end within BLOB_WAIT_MS. Never blocks past the deadline.
static size_t read_blob(unsigned char *buffer) {
    struct stat st4, st3;
    if (fstat(PROFILE_FD, &st4) != 0 || !S_ISFIFO(st4.st_mode)) return 0;
    if (fstat(STATUS_FD, &st3) == 0 && st3.st_dev == st4.st_dev && st3.st_ino == st4.st_ino) return 0;   // one pipe on both: not a blob
    uint64_t deadline = now_ms() + BLOB_WAIT_MS;
    size_t have = 0;
    for (;;) {
        uint64_t now = now_ms();
        if (now >= deadline) return 0;
        struct pollfd p = {.fd = PROFILE_FD, .events = POLLIN, .revents = 0};
        int ready = poll(&p, 1, (int)(deadline - now));
        if (ready < 0) {
            if (errno == EINTR) continue;
            return 0;
        }
        if (ready == 0) return 0;
        ssize_t n = read(PROFILE_FD, buffer + have, MAX_BLOB + 1 - have);
        if (n < 0) {
            if (errno == EINTR || errno == EAGAIN) continue;
            return 0;
        }
        if (n == 0) break;                                               // end-of-file: the writer is done
        have += (size_t)n;
        if (have > MAX_BLOB) return 0;                                   // over the bound: way a
    }
    return have;
}

// 0 = applied. Anything else = not applied (the caller falls back to way a).
static int apply_blob(unsigned char *blob, size_t length) {
    void *library = load_libsandbox();
    if (!library) return -1;
    apply_fn apply = (apply_fn)dlsym(library, "sandbox_apply");
    if (!apply) return -1;
    sb_profile profile = {.type = 0, .pad = 0, .blob = blob, .length = length};
    return apply(&profile);
}

// Way a: compile and apply in this process. 0 = applied.
static int apply_text(const char *text, const char **values) {
    if (sandbox_init_with_parameters == NULL) return -1;
    const char *params[KEY_COUNT * 2 + 1];
    for (int i = 0; i < KEY_COUNT; i++) {
        params[2 * i] = KEYS[i];
        params[2 * i + 1] = values[i];
    }
    params[KEY_COUNT * 2] = NULL;
    char *error = NULL;
    if (sandbox_init_with_parameters(text, 0, params, &error) != 0) {
        if (error && sandbox_free_error) sandbox_free_error(error);       // never printed: it can hold paths
        return -1;
    }
    return 0;
}

// ---------------------------------------------------------------------------------------------------------------------------
// Modes.
// ---------------------------------------------------------------------------------------------------------------------------
static int run_compile(int argc, char **argv) {
    // argv: name 1 compile CLASS <43 tokens>
    if (argc != 4 + KEY_COUNT) fail(EXIT_USAGE, "usage");
    const char *text = text_for_class(argv[3]);
    if (!text) fail(EXIT_USAGE, "usage");
    const char *values[KEY_COUNT];
    if (!parse_tokens(&argv[4], values)) fail(EXIT_USAGE, "usage");
    for (int i = 0; i < KEY_COUNT; i++)
        if (!value_is_valid(values[i])) fail(EXIT_PARAMETER, "parameter");

    void *library = load_libsandbox();
    if (!library) fail(EXIT_APPLY, "compile");
    sb_profile *profile = compile_profile(library, text, values);
    if (!profile || profile->type != 0 || profile->blob == NULL || profile->length == 0 || profile->length > MAX_COMPILED)
        fail(EXIT_APPLY, "compile");
    write_all(1, profile->blob, profile->length);
    return 0;
}

static int run_apply(int argc, char **argv) {
    // argv: name 1 CLASS[+] <43 tokens> -- program [arguments...]
    if (!is_fifo(STATUS_FD)) fail(EXIT_USAGE, "usage");                  // no FIFO there: fail() writes no byte
    const int dashes = 3 + KEY_COUNT;
    if (argc < dashes + 2) fail(EXIT_USAGE, "usage");
    // The class letter, and whether the caller announces a compiled profile on descriptor 4 (`L+`): exactly one letter, then
    // nothing or exactly one '+'.
    char klass[2] = {argv[2][0], '\0'};
    int announced = 0;
    if (argv[2][0] != '\0' && argv[2][1] == '+' && argv[2][2] == '\0') announced = 1;
    else if (argv[2][0] == '\0' || argv[2][1] != '\0') fail(EXIT_USAGE, "usage");
    const char *text = text_for_class(klass);
    if (!text) fail(EXIT_USAGE, "usage");
    const char *values[KEY_COUNT];
    if (!parse_tokens(&argv[3], values)) fail(EXIT_USAGE, "usage");
    if (strcmp(argv[dashes], "--") != 0) fail(EXIT_USAGE, "usage");
    char *program = argv[dashes + 1];
    if (program[0] != '/') fail(EXIT_USAGE, "usage");                    // absolute only: no PATH search, ever
    for (int i = 0; i < KEY_COUNT; i++)
        if (!value_is_valid(values[i])) fail(EXIT_PARAMETER, "parameter");

    // Way b (only when announced), then way a. Never neither.
    int applied = 0;
    if (announced) {
        unsigned char blob[MAX_BLOB + 1];
        size_t length = read_blob(blob);
        if (length > 0 && apply_blob(blob, length) == 0) applied = 1;
    }
    if (!applied && apply_text(text, values) != 0) fail(EXIT_APPLY, "apply");

    // The program inherits neither descriptor. A failing `execv` leaves 3 open, so the byte can still be written.
    (void)fcntl(STATUS_FD, F_SETFD, FD_CLOEXEC);
    (void)fcntl(PROFILE_FD, F_SETFD, FD_CLOEXEC);                        // fails harmlessly when 4 is not open
    execv(program, &argv[dashes + 1]);                                   // argv[0] of the program = the absolute path
    fail(EXIT_EXEC, "exec");
    return EXIT_EXEC;
}

int main(int argc, char **argv) {
    if (argc < 3 || strcmp(argv[1], "1") != 0) fail(EXIT_USAGE, "usage");
    if (strcmp(argv[2], "compile") == 0) return run_compile(argc, argv);
    return run_apply(argc, argv);
}
