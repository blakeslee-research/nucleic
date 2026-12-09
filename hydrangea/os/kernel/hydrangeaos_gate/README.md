# hydrangeaos_gate — securityfs control-plane ABI

`hydrangeaos_gate` is a built-in LSM in Nucleic's sandbox guest kernel. It reports
a session's activity and enforces the host's file locks below user space. The
design rationale is in [docs/HYDRANGEAOS_KERNEL_GATE.md](../../../../docs/HYDRANGEAOS_KERNEL_GATE.md);
this file is the wire contract between the kernel and its client — **vminitd
(PID 1)** in a microVM guest, or the boot-named writer (`hydrangead`) on a
hydrangeaOS host — the G2 patch and the G3 host code decode exactly these bytes.

Everything under `/sys/kernel/security/hydrangeaos_gate/` is root-owned, and
`events`/`rules`/`subjects`/`roots` additionally reject with `EPERM` any caller
that fails the writer predicate below. `mode` is world-readable.

## Who may drive the control plane (`hg_caller_may_write`)

A caller passes when **either** holds:

1. its init-ns **tgid is 1** (the init *process*; any of its threads qualifies, a
   forked helper does not) — the only rule in a microVM guest, where vminitd is
   PID 1; **or**
2. the kernel was booted with `hydrangeaos_gate.writer=<cgroup path>` **and**
   - the caller's cgroup v2 path, as seen from the **initial** cgroup namespace,
     is that path or below it (componentwise: `/a/b/c` is under `/a/b`, `/a/bc`
     is not), **and**
   - the caller holds `CAP_MAC_ADMIN` in the initial user namespace
     (`capable(CAP_MAC_ADMIN)`).

The predicate is evaluated on every gated `open`/`read`/`write` from `current`
(not the opener's credentials), exactly as the PID-1 rule always was. The cgroup
is checked before the capability, so a caller outside it never produces a
capability audit record.

`hydrangeaos_gate.writer=` (added in C1 slice K1, for a hydrangeaOS **host** OS
where PID 1 is systemd and the client is `hydrangead`, e.g.
`hydrangeaos_gate.writer=/system.slice/hydrangead.service`):

- is parsed once at boot into read-only-after-init storage, so only a reboot with
  a new cmdline changes it (`lockdown=integrity` stays on);
- must be absolute, below `/`, shorter than 256 bytes, with no empty, `.` or `..`
  component; trailing `/` are trimmed. Anything else is ignored with a
  `hydrangeaos_gate: ignoring invalid hydrangeaos_gate.writer=…` warning and the
  control plane stays PID-1-only;
- when accepted, logs `hydrangeaos_gate: writer cgroup <path> (with CAP_MAC_ADMIN)
  may drive the control plane` after the `initialized` line.

**Absent, the behaviour is exactly the PID-1-only rule**: every microVM guest and
every kernel published before K1 keep their semantics. The record layouts below
do not change, so the G2/G3 host decoders do not either. Because the nodes stay
root-owned `0600`, an admitted writer also needs DAC access (in practice it runs
as uid 0); the capability is not a substitute for that.

## Model

- A **subject** is a session, identified to the kernel by the init-ns **cgroup
  id** of its per-exec cgroup (`/container/<id>/exec-<execID>`; the id is the
  cgroup2 directory's inode number). vminitd registers `cgroup_id → subject_id`.
  A task is attributed by walking its cgroup to the nearest registered ancestor,
  so a session's children and grandchildren attribute to it.
- A **rule** is `(subject_id, path-prefix, R/W mask, report|enforce)`. The table
  is a projection of the host's `HydrangeaLockManager`; the host rewrites it on
  every grant/release.
  - An **enforce W** rule names the lock **holder**. A write by any *other*
    subject to a path overlapping the prefix is denied with `EPERM` (and one
    event). The holder writes freely. Enforcement is not root-scoped.
  - A **report R** rule (subject_id 0 = any) names a credential path whose reads
    are reported.
- A **root** is an absolute path prefix (the worktree + git-dir mounts). A
  session's ordinary allowed writes are reported only under a root (volume
  bound). Denials and would-denials are always reported regardless of roots.
- **mode** `off|observe|enforce` (boot: `hydrangeaos_gate.mode=`). `off` = every
  hook is a no-op. `observe` = report only; an enforce rule that *would* deny is
  reported as `WOULD_DENY` but allowed. `enforce` = `WOULD_DENY` becomes a real
  `EPERM` `DENIED`.
- With no subjects and no rules loaded, everything is allowed and nothing is
  reported.

## Files

All multi-byte integers are **little-endian**.

"Writer" below means a caller that passes `hg_caller_may_write` (PID 1, or the
boot-named writer).

### `events` (read, writer, blocking + pollable)

Fixed-size records; read whole records (`len` must be ≥ one record). `O_NONBLOCK`
→ `EAGAIN` when empty; otherwise the read blocks until an event arrives. `poll`
reports `EPOLLIN`.

```c
struct hg_event_rec {          // packed
    __le64 seq;                // monotonic, never reused
    __le64 subject_id;
    __le64 cgroup_id;          // matched subject cgroup
    __le64 dropped;            // total ring drops so far; a jump ⇒ events lost
    __le32 pid;                // acting task init-ns tgid
    __le16 type;               // 1 EXEC  2 WRITE  3 READ  4 CONNECT  5 MOUNT
    __le16 action;             // 0 OBSERVED  1 WOULD_DENY  2 DENIED  3 REPORTED
    __le32 aux;                // WRITE: op (see below); CONNECT: port
    __le32 path_len;           // bytes of path (NUL-terminated, truncated)
    char   comm[16];
    char   path[256];
};                             // write op aux: 1 open-w 2 truncate 3 create
                               //   4 unlink 5 rmdir 6 symlink 7 link 8 rename
```

The ring holds up to 16383 records (16384 slots of 320 bytes, 5 MiB, allocated
once at boot); on overflow the oldest is dropped and `dropped` is bumped, so the
newest event always lands.

### `rules` (write = full replace, writer; read = count, writer)

```
header:  __le32 magic = 0x54474748 ("HGGT"), __le32 version = 1,
         __le32 count, __le32 reserved
record×count:
         __le64 subject_id   // 0 = any (report rules only)
         u8     mask         // bit0 R, bit1 W
         u8     action       // 0 report, 1 enforce
         __le16 path_len     // 1..4095
         char   path[path_len]   // not NUL-terminated on the wire
```

### `subjects` (write = incremental, writer; read = count, writer)

```
header:  __le32 magic = 0x42534748 ("HGSB"), __le32 version = 1
record×N (until end of buffer):
         __le32 op           // 0 add, 1 del, 2 clear
         __le32 reserved
         __le64 cgroup_id
         __le64 subject_id
```
`add` rebinds if the cgroup is already present; `clear` drops all.

### `roots` (write = full replace, writer; read = count, any root)

Newline-separated absolute paths (max 64, each < 4096). A blank write clears.
Non-absolute lines are ignored.

### `mode` (read anyone; write writer)

ASCII `off` / `observe` / `enforce` (trailing newline tolerated).
