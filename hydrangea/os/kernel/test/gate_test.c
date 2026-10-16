// SPDX-License-Identifier: GPL-2.0
/*
 * hydrangeaos_gate behavior suite — runs as PID 1 (init) under QEMU against the
 * locally built kernel, the way vminitd drives the gate for real. Each check is
 * named by the property it verifies (see docs/HYDRANGEAOS_KERNEL_GATE.md §7).
 *
 * The harness is init: it mounts the pseudo-filesystems, creates a cgroup per
 * "session", learns each cgroup's id (the directory's inode number on cgroup2 is
 * the kernel's cgroup id), registers it as a subject, pushes a rule table, then
 * forks children into those cgroups to do ordinary file I/O (open/write/rename/
 * unlink/exec/connect). It drains the event ring and asserts.
 *
 * The writer rule (K1, hydrangeaos_gate.writer=<cgroup>) needs a second boot:
 * when /proc/cmdline carries the parameter the harness runs only the writer
 * suite (writer_suite below); without it, the suite above plus the check that
 * every non-PID-1 caller is still rejected. run-qemu.sh boots both.
 *
 * Build: static, aarch64. No libc threads, no frills.
 */
#include <linux/capability.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <sched.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/reboot.h>
#include <sys/stat.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <unistd.h>

#define GATE "/sys/kernel/security/hydrangeaos_gate"
#define SHARE "/share" /* stands in for the virtiofs worktree share */

/* ---- event ABI (mirror of struct hg_event_rec) ---- */
#define HG_EVENT_PATH 256
struct hg_event {
	uint64_t seq, subject_id, cgroup_id, dropped;
	uint32_t pid;
	uint16_t type, action;
	uint32_t aux, path_len;
	char comm[16];
	char path[HG_EVENT_PATH];
} __attribute__((packed));
enum { EV_EXEC = 1, EV_WRITE = 2, EV_READ = 3, EV_CONNECT = 4, EV_MOUNT = 5 };
enum { ACT_OBSERVED = 0, ACT_WOULD_DENY = 1, ACT_DENIED = 2, ACT_REPORTED = 3 };

static int passes, fails;
static void ok(int cond, const char *name)
{
	printf("%s %s\n", cond ? "PASS" : "FAIL", name);
	if (cond) passes++; else fails++;
}

static int write_all(const char *path, const void *buf, size_t n)
{
	int fd = open(path, O_WRONLY);
	if (fd < 0) return -1;
	ssize_t w = write(fd, buf, n);
	close(fd);
	return (w == (ssize_t)n) ? 0 : -1;
}

static void set_mode(const char *m) { write_all(GATE "/mode", m, strlen(m)); }

/* Build the subjects-write blob: one ADD record. */
static int subj_add(uint64_t cgid, uint64_t sid)
{
	uint8_t b[8 + 24];
	uint32_t magic = 0x42534748u, ver = 1, op = 0, resv = 0;
	memcpy(b, &magic, 4); memcpy(b + 4, &ver, 4);
	memcpy(b + 8, &op, 4); memcpy(b + 12, &resv, 4);
	memcpy(b + 16, &cgid, 8); memcpy(b + 24, &sid, 8);
	return write_all(GATE "/subjects", b, sizeof(b));
}
static int subj_clear(void)
{
	uint8_t b[8 + 24];
	uint32_t magic = 0x42534748u, ver = 1, op = 2, resv = 0;
	uint64_t z = 0;
	memcpy(b, &magic, 4); memcpy(b + 4, &ver, 4);
	memcpy(b + 8, &op, 4); memcpy(b + 12, &resv, 4);
	memcpy(b + 16, &z, 8); memcpy(b + 24, &z, 8);
	return write_all(GATE "/subjects", b, sizeof(b));
}
static int roots_set(const char *newline_sep)
{
	return write_all(GATE "/roots", newline_sep, strlen(newline_sep));
}

/* Build a rules-write blob from an array of rules. */
struct rule { uint64_t sid; uint8_t mask; uint8_t action; const char *path; };
static int rules_set(const struct rule *rs, uint32_t n)
{
	uint8_t buf[8192];
	size_t off = 0;
	uint32_t magic = 0x54474748u, ver = 1, resv = 0;
	memcpy(buf + off, &magic, 4); off += 4;
	memcpy(buf + off, &ver, 4); off += 4;
	memcpy(buf + off, &n, 4); off += 4;
	memcpy(buf + off, &resv, 4); off += 4;
	for (uint32_t i = 0; i < n; i++) {
		uint16_t plen = strlen(rs[i].path);
		memcpy(buf + off, &rs[i].sid, 8); off += 8;
		buf[off++] = rs[i].mask;
		buf[off++] = rs[i].action;
		memcpy(buf + off, &plen, 2); off += 2;
		memcpy(buf + off, rs[i].path, plen); off += plen;
	}
	return write_all(GATE "/rules", buf, off);
}

/* Drain all currently-available events (non-blocking). */
static int drain(struct hg_event *out, int max)
{
	int fd = open(GATE "/events", O_RDONLY | O_NONBLOCK);
	int n = 0;
	if (fd < 0) { perror("open events"); return -1; }
	while (n < max) {
		ssize_t r = read(fd, &out[n], sizeof(out[n]));
		if (r == sizeof(out[n])) { n++; continue; }
		break;
	}
	close(fd);
	return n;
}

/* Count events matching (type, subject) and optionally a path substring. */
static int count(struct hg_event *e, int n, int type, uint64_t sid,
		 const char *needle, int action)
{
	int c = 0;
	for (int i = 0; i < n; i++) {
		if (e[i].type != type) continue;
		if (sid && e[i].subject_id != sid) continue;
		if (action >= 0 && e[i].action != action) continue;
		if (needle && !strstr(e[i].path, needle)) continue;
		c++;
	}
	return c;
}

static uint64_t cgroup_id_of(const char *dir)
{
	struct stat st;
	if (stat(dir, &st)) { perror("stat cgroup"); return 0; }
	return st.st_ino; /* cgroup2 dir inode number == kernel cgroup id */
}

/* Move self into cgroup, then run fn; used in the forked child. */
static void join_cgroup(const char *dir)
{
	char p[256], pid[16];
	snprintf(p, sizeof(p), "%s/cgroup.procs", dir);
	int len = snprintf(pid, sizeof(pid), "%d", getpid());
	int fd = open(p, O_WRONLY);
	if (fd >= 0) { if (write(fd, pid, len) < 0) _exit(70); close(fd); }
}

/* A child action: join `dir` cgroup (if non-NULL) then perform an op. */
static pid_t run_child(const char *dir, void (*fn)(void))
{
	pid_t pid = fork();
	if (pid == 0) {
		if (dir) join_cgroup(dir);
		fn();
		_exit(0);
	}
	return pid;
}
static int wait_rc(pid_t pid)
{
	int st = 0;
	waitpid(pid, &st, 0);
	return WIFEXITED(st) ? WEXITSTATUS(st) : -1;
}

/* child bodies ---------------------------------------------------------- */
static void child_write_locked(void)
{
	int fd = open(SHARE "/locked.txt", O_WRONLY | O_CREAT, 0644);
	if (fd < 0) _exit(13); /* EPERM here when denied at open */
	ssize_t w = write(fd, "x", 1);
	close(fd);
	_exit(w == 1 ? 0 : 14);
}
static void child_write_free(void)
{
	int fd = open(SHARE "/free.txt", O_WRONLY | O_CREAT, 0644);
	if (fd < 0) _exit(13);
	write(fd, "y", 1);
	close(fd);
	_exit(0);
}
static void child_read_cred(void)
{
	int fd = open("/creds/token", O_RDONLY);
	if (fd >= 0) { char b[4]; if (read(fd, b, 1) < 0) {} close(fd); }
	_exit(0);
}
static void child_exec(void)
{
	execl("/bin/true_prog", "true_prog", (char *)NULL);
	_exit(99);
}
static void child_connect(void)
{
	int s = socket(AF_INET, SOCK_STREAM, 0);
	struct sockaddr_in a = {0};
	a.sin_family = AF_INET;
	a.sin_port = htons(443);
	inet_pton(AF_INET, "10.0.0.9", &a.sin_addr);
	connect(s, (struct sockaddr *)&a, sizeof(a)); /* no listener: ECONNREFUSED, fine */
	close(s);
	_exit(0);
}
static void child_rename_over_locked(void)
{
	int fd = open(SHARE "/tmp_src", O_WRONLY | O_CREAT, 0644);
	if (fd >= 0) { write(fd, "z", 1); close(fd); }
	int rc = rename(SHARE "/tmp_src", SHARE "/locked.txt");
	_exit(rc == 0 ? 0 : 13);
}

/* ---- writer rule (K1) -------------------------------------------------- */

/* Control-plane probe: try every gated operation once. Each success sets a
 * bit; any failure other than EPERM sets PROBE_ODD, so "rejected" means
 * EPERM and nothing else. Run in a forked child. */
enum {
	PROBE_EVENTS_OPEN = 1 << 0,
	PROBE_SUBJECTS_W = 1 << 1,
	PROBE_RULES_W = 1 << 2,
	PROBE_ROOTS_W = 1 << 3,
	PROBE_MODE_W = 1 << 4,
	PROBE_RULES_R = 1 << 5,
	PROBE_SUBJECTS_R = 1 << 6,
	PROBE_ALL = 0x7f,
	PROBE_ODD = 0x80,
};
static int probe_rc;
static void probe_note(int okay, int bit)
{
	if (okay)
		probe_rc |= bit;
	else if (errno != EPERM)
		probe_rc |= PROBE_ODD;
}
static void probe_read(const char *path, int bit)
{
	char b[64];
	int fd = open(path, O_RDONLY | O_NONBLOCK);
	ssize_t r = fd < 0 ? -1 : read(fd, b, sizeof(b));
	int saved = errno;
	if (fd >= 0) close(fd);
	errno = saved;
	probe_note(r >= 0, bit);
}
static void child_probe(void)
{
	char mode[16] = "off";
	int fd;

	probe_rc = 0;
	fd = open(GATE "/events", O_RDONLY | O_NONBLOCK);
	probe_note(fd >= 0, PROBE_EVENTS_OPEN);
	if (fd >= 0) close(fd);

	/* add then drop a binding for a cgroup id no task has */
	errno = 0;
	probe_note(subj_add(0x7fffffffffffull, 7) == 0, PROBE_SUBJECTS_W);
	struct rule r = { 0, 0x1, 0, "/creds/token" };
	errno = 0;
	probe_note(rules_set(&r, 1) == 0, PROBE_RULES_W);
	errno = 0;
	probe_note(roots_set(SHARE "\n") == 0, PROBE_ROOTS_W);

	/* write back whatever mode is current (mode is world-readable) */
	fd = open(GATE "/mode", O_RDONLY);
	if (fd >= 0) {
		ssize_t n = read(fd, mode, sizeof(mode) - 1);
		mode[n > 0 ? n : 0] = '\0';
		close(fd);
	}
	errno = 0;
	probe_note(write_all(GATE "/mode", mode, strlen(mode)) == 0, PROBE_MODE_W);

	probe_read(GATE "/rules", PROBE_RULES_R);
	probe_read(GATE "/subjects", PROBE_SUBJECTS_R);
	_exit(probe_rc);
}

/* The same probe after dropping CAP_MAC_ADMIN from every set. The task stays
 * uid 0 with every other capability, so the 0600 nodes still open by DAC and
 * the capability is the only difference from child_probe. */
static void child_probe_no_mac_admin(void)
{
	struct __user_cap_header_struct h = { _LINUX_CAPABILITY_VERSION_3, 0 };
	struct __user_cap_data_struct d[2];
	uint32_t bit = 1u << (CAP_MAC_ADMIN - 32);

	if (syscall(SYS_capget, &h, d)) _exit(PROBE_ODD | 1);
	d[1].effective &= ~bit;
	d[1].permitted &= ~bit;
	d[1].inheritable &= ~bit;
	if (syscall(SYS_capset, &h, d)) _exit(PROBE_ODD | 2);
	child_probe();
}

/* A child that writes a two-rule table, so PID 1 can read the count back and
 * see that an admitted writer's write really replaced the table. */
static void child_write_two_rules(void)
{
	struct rule rs[] = {
		{ 0, 0x1, 0, "/creds/token" },
		{ 9, 0x2, 1, SHARE "/writer-held" },
	};
	_exit(rules_set(rs, 2) == 0 ? 0 : 1);
}

static int read_count(const char *path)
{
	char b[32] = {0};
	int fd = open(path, O_RDONLY);
	if (fd < 0) return -1;
	ssize_t n = read(fd, b, sizeof(b) - 1);
	close(fd);
	return n > 0 ? atoi(b) : -1;
}

/* hydrangeaos_gate.writer=<path> from /proc/cmdline into out; 0 when absent. */
static int writer_param(char *out, size_t n)
{
	char cmd[1024] = {0};
	int fd = open("/proc/cmdline", O_RDONLY);
	if (fd < 0) return 0;
	ssize_t r = read(fd, cmd, sizeof(cmd) - 1);
	close(fd);
	if (r <= 0) return 0;
	const char *key = "hydrangeaos_gate.writer=";
	char *p = strstr(cmd, key);
	if (!p) return 0;
	p += strlen(key);
	size_t l = strcspn(p, " \n");
	while (l > 1 && p[l - 1] == '/') l--; /* the kernel trims these too */
	if (l == 0 || l >= n) return 0;
	memcpy(out, p, l);
	out[l] = '\0';
	return 1;
}

static void mkdir_p(const char *path)
{
	char p[512];
	snprintf(p, sizeof(p), "%s", path);
	for (char *s = p + 1; *s; s++) {
		if (*s != '/') continue;
		*s = '\0';
		mkdir(p, 0755);
		*s = '/';
	}
	mkdir(p, 0755);
}

static int probe_in(const char *cg, void (*fn)(void))
{
	return wait_rc(run_child(cg, fn));
}

/* Booted with hydrangeaos_gate.writer=<writer>. The cgroup2 mount at /cg is
 * the init cgroup namespace's hierarchy, so /cg<writer> is that cgroup. */
static void writer_suite(const char *writer)
{
	char wcg[300], sub[320], twin[320];
	int rc;

	snprintf(wcg, sizeof(wcg), "/cg%s", writer);
	snprintf(sub, sizeof(sub), "%s/sub", wcg);
	snprintf(twin, sizeof(twin), "%sx", wcg); /* shares the prefix, not the subtree */
	mkdir_p(sub);
	mkdir_p(twin);
	printf("writer=%s\n", writer);

	/* PID 1 keeps its rights when a writer cgroup is configured. */
	ok(subj_clear() == 0, "writer-set-pid1-still-writes");

	/* (1) a non-PID-1 writer in the named cgroup with CAP_MAC_ADMIN succeeds */
	rc = probe_in(wcg, child_probe);
	printf("probe writer-cgroup+cap rc=0x%x\n", rc);
	ok(rc == PROBE_ALL, "writer-in-cgroup-with-cap-succeeds");
	rc = probe_in(sub, child_probe);
	printf("probe writer-subcgroup+cap rc=0x%x\n", rc);
	ok(rc == PROBE_ALL, "writer-below-cgroup-with-cap-succeeds");
	ok(probe_in(wcg, child_write_two_rules) == 0 &&
	   read_count(GATE "/rules") == 2, "writer-rule-write-takes-effect");

	/* (2) the same writer without the capability is rejected with EPERM */
	rc = probe_in(wcg, child_probe_no_mac_admin);
	printf("probe writer-cgroup-nocap rc=0x%x\n", rc);
	ok(rc == 0, "writer-without-cap-rejected-eperm");

	/* (3) a writer outside the cgroup is rejected with EPERM */
	rc = probe_in(twin, child_probe);
	printf("probe prefix-twin+cap rc=0x%x\n", rc);
	ok(rc == 0, "writer-prefix-twin-cgroup-rejected-eperm");
	rc = probe_in(NULL, child_probe);
	printf("probe root-cgroup+cap rc=0x%x\n", rc);
	ok(rc == 0, "writer-outside-cgroup-rejected-eperm");
}

/* (4) no writer parameter: every non-PID-1 caller is rejected, as before K1,
 * including one in the cgroup a writer parameter would have named, with
 * CAP_MAC_ADMIN. */
static void writer_unset_check(void)
{
	int rc;

	mkdir_p("/cg/hgw");
	rc = probe_in("/cg/hgw", child_probe);
	printf("probe unset /hgw+cap rc=0x%x\n", rc);
	ok(rc == 0, "writer-unset-non-pid1-rejected-eperm");
	rc = probe_in(NULL, child_probe);
	printf("probe unset root-cgroup+cap rc=0x%x\n", rc);
	ok(rc == 0, "writer-unset-root-cgroup-rejected-eperm");
}

static void finish(void)
{
	printf("\n=== hydrangeaos_gate: %d passed, %d failed ===\n", passes, fails);
	sync();
	reboot(0x4321fedc); /* RB_POWER_OFF */
}

int main(void)
{
	mount("none", "/proc", "proc", 0, NULL);
	mount("none", "/sys", "sysfs", 0, NULL);
	if (mount("none", "/sys/kernel/security", "securityfs", 0, NULL))
		perror("mount securityfs");
	mkdir("/cg", 0755);
	if (mount("none", "/cg", "cgroup2", 0, NULL))
		perror("mount cgroup2");
	mkdir(SHARE, 0755);
	mount("none", SHARE, "tmpfs", 0, NULL); /* NOTE: real runs use virtiofs */
	mkdir("/creds", 0755);
	mount("none", "/creds", "tmpfs", 0, NULL);
	int cf = open("/creds/token", O_WRONLY | O_CREAT, 0644);
	if (cf >= 0) { if (write(cf, "secret", 6) < 0) {} close(cf); }

	char writer[256];
	if (writer_param(writer, sizeof(writer))) {
		writer_suite(writer);
		finish();
		return 0;
	}

	/* enable a controller-free leaf layout: two session cgroups */
	mkdir("/cg/s1", 0755);
	mkdir("/cg/s2", 0755);
	uint64_t cg1 = cgroup_id_of("/cg/s1");
	uint64_t cg2 = cgroup_id_of("/cg/s2");
	printf("cg1=%llu cg2=%llu\n", (unsigned long long)cg1, (unsigned long long)cg2);

	struct hg_event ev[512];
	int n;

	/* ---- PID-1 control-plane gating ------------------------------------ */
	/* subjects/rules writes are accepted from init (we are PID 1). */
	ok(subj_clear() == 0, "pid1-can-clear-subjects");
	ok(subj_add(cg1, 1001) == 0, "pid1-can-register-subject-1");
	ok(subj_add(cg2, 1002) == 0, "pid1-can-register-subject-2");

	/* A non-init child cannot write rules/subjects. */
	pid_t badp = fork();
	if (badp == 0) {
		struct rule r = { 0, 0x2, 1, SHARE "/locked.txt" };
		int rc = rules_set(&r, 1);
		_exit(rc == 0 ? 0 : 1); /* expect failure ⇒ exit 1 */
	}
	ok(wait_rc(badp) == 1, "non-pid1-rule-write-rejected");

	/* ---- observe mode: activity reporting ------------------------------ */
	set_mode("observe");
	ok(roots_set(SHARE "\n") == 0, "pid1-can-set-roots");
	struct rule cred = { 0 /*any*/, 0x1 /*R*/, 0 /*report*/, "/creds/token" };
	ok(rules_set(&cred, 1) == 0, "pid1-can-load-rules");

	drain(ev, 512); /* clear */

	/* unregistered process (init's plain child, not in s1/s2) → no events */
	pid_t p = run_child(NULL, child_write_free);
	wait_rc(p);
	n = drain(ev, 512);
	ok(count(ev, n, EV_WRITE, 0, "free.txt", -1) == 0,
	   "unregistered-process-no-events");

	/* session s1 writes a free file → exactly one WRITE event for s1 */
	p = run_child("/cg/s1", child_write_free);
	wait_rc(p);
	n = drain(ev, 512);
	ok(count(ev, n, EV_WRITE, 1001, "free.txt", -1) >= 1,
	   "session-write-reported");
	ok(count(ev, n, EV_WRITE, 1002, NULL, -1) == 0,
	   "write-attributed-to-correct-session");

	/* credential read reported for the configured path only */
	p = run_child("/cg/s1", child_read_cred);
	wait_rc(p);
	n = drain(ev, 512);
	ok(count(ev, n, EV_READ, 1001, "/creds/token", ACT_REPORTED) >= 1,
	   "credential-read-reported");

	/* connect + exec reported, attributed to the session */
	p = run_child("/cg/s2", child_connect);
	wait_rc(p);
	n = drain(ev, 512);
	ok(count(ev, n, EV_CONNECT, 1002, "10.0.0.9:443", -1) >= 1,
	   "connect-reported");

	/* a process launched by a session's CHILD is attributed to that session */
	p = run_child("/cg/s1", child_exec);
	wait_rc(p);
	n = drain(ev, 512);
	ok(count(ev, n, EV_EXEC, 1001, "true_prog", -1) >= 1,
	   "exec-attributed-through-child");

	/* ---- enforce mode: file-lock enforcement --------------------------- */
	set_mode("enforce");
	/* s2 holds a lock on /share/locked.txt (enforce W, holder=1002). */
	struct rule lockrules[] = {
		{ 0, 0x1, 0, "/creds/token" },            /* keep cred report */
		{ 1002, 0x2, 1, SHARE "/locked.txt" },    /* enforce: s2 holds */
	};
	ok(rules_set(lockrules, 2) == 0, "load-enforce-rule");
	drain(ev, 512);

	/* non-holder s1 write to the locked path → EPERM + one DENIED event */
	p = run_child("/cg/s1", child_write_locked);
	int rc1 = wait_rc(p);
	n = drain(ev, 512);
	ok(rc1 == 13, "nonholder-write-denied-eperm");
	ok(count(ev, n, EV_WRITE, 1001, "locked.txt", ACT_DENIED) == 1,
	   "denied-write-one-event");

	/* holder s2 writes the same path freely */
	p = run_child("/cg/s2", child_write_locked);
	int rc2 = wait_rc(p);
	ok(rc2 == 0, "holder-write-allowed");

	/* rename-over the locked file by a non-holder is denied too */
	p = run_child("/cg/s1", child_rename_over_locked);
	int rc3 = wait_rc(p);
	ok(rc3 == 13, "rename-over-locked-denied");

	/* a write to an unlocked path still succeeds under enforce */
	p = run_child("/cg/s1", child_write_free);
	ok(wait_rc(p) == 0, "unlocked-write-allowed-under-enforce");

	/* releasing the lock (empty rule set) lets s1 write again */
	struct rule none_[] = { { 0, 0x1, 0, "/creds/token" } };
	rules_set(none_, 1);
	p = run_child("/cg/s1", child_write_locked);
	ok(wait_rc(p) == 0, "write-allowed-after-release");

	/* ---- off mode: no events, no denials ------------------------------- */
	set_mode("off");
	struct rule relock[] = { { 1002, 0x2, 1, SHARE "/locked.txt" } };
	rules_set(relock, 1);
	drain(ev, 512);
	p = run_child("/cg/s1", child_write_locked);
	ok(wait_rc(p) == 0, "off-mode-no-enforcement");
	n = drain(ev, 512);
	ok(n == 0, "off-mode-no-events");

	/* ---- writer rule absent (K1) --------------------------------------- */
	writer_unset_check();

	finish();
	return 0;
}
