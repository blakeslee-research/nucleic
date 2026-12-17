// The operating system's SQLite, for HydrangeaCore on Linux (glibc and the static musl build).
// Darwin does not use this module: HydrangeaCore imports the SDK's `SQLite3` there.
//
// BUILD DEPENDENCY: this header and `libsqlite3` come from `libsqlite3-dev` (Debian, Ubuntu) or the
// distribution's equivalent; on the static musl build, from the SDK sysroot that
// scripts/build-nucleicd-linux.sh fills. Without them the build stops at the next line with
// "'sqlite3.h' file not found".
//
// One SQLite copy per process: the system library, never a private amalgamation. The embedding app
// already links the system libsqlite3 through GRDB, and two copies in one process would collide on
// the `sqlite3_*` symbols and on POSIX advisory locks if both ever opened one file.
#include <sqlite3.h>
