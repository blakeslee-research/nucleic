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
#include <pthread.h>
#include <sched.h>
#include <signal.h>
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

/* ---- OPT-0.3: events reader, read-open fast path, ring size ------------- */

static uint64_t mono_ms(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static void on_sigusr1(int sig) { (void)sig; }

/* Only PID 1 may open events, so concurrent readers are threads of the harness
 * (tgid 1). A reader blocks in read(2) on the empty ring; stop_readers() ends a
 * blocked read with SIGUSR1 (handler without SA_RESTART => EINTR). */
#define MAX_READERS 128
struct reader {
	pthread_t th;
	int fd;
	int one_shot;
	volatile long got;
	volatile int started, done;
	volatile pid_t tid;
};
static struct reader readers[MAX_READERS];
static volatile int readers_stop;

static void *reader_main(void *arg)
{
	struct reader *r = arg;
	struct hg_event e;

	r->tid = (pid_t)syscall(SYS_gettid);
	r->started = 1;
	while (!readers_stop) {
		ssize_t n = read(r->fd, &e, sizeof(e));
		if (n == (ssize_t)sizeof(e)) {
			__sync_fetch_and_add(&r->got, 1);
			if (r->one_shot)
				break;
		} else if (n < 0 && errno != EINTR) {
			break;
		}
	}
	r->done = 1;
	return NULL;
}

static int start_readers(int n, int one_shot)
{
	pthread_attr_t attr;
	int started = 0;

	readers_stop = 0;
	pthread_attr_init(&attr);
	pthread_attr_setstacksize(&attr, 64 * 1024);
	for (int i = 0; i < n && i < MAX_READERS; i++) {
		struct reader *r = &readers[i];
		memset((void *)r, 0, sizeof(*r));
		r->one_shot = one_shot;
		r->fd = open(GATE "/events", O_RDONLY); /* blocking */
		if (r->fd < 0) { r->done = 1; continue; }
		if (pthread_create(&r->th, &attr, reader_main, r)) {
			close(r->fd);
			r->fd = -1;
			r->done = 1;
			continue;
		}
		started++;
	}
	pthread_attr_destroy(&attr);
	return started;
}

/* Returns how many readers did not end within 5 s. */
static int stop_readers(int n)
{
	int left = 0;

	readers_stop = 1;
	for (int i = 0; i < n && i < MAX_READERS; i++) {
		struct reader *r = &readers[i];
		uint64_t until = mono_ms() + 5000;

		if (r->fd < 0)
			continue;
		while (!r->done && mono_ms() < until) {
			pthread_kill(r->th, SIGUSR1);
			usleep(5000);
		}
		if (r->done) {
			pthread_join(r->th, NULL);
			close(r->fd);
		} else {
			left++;
		}
	}
	return left;
}

/* How many more hg_events_read frames the deepest blocked reader has in its
 * kernel stack (/proc/1/task/<tid>/stack) than the shallowest: 0 when every
 * reader sleeps in its own read loop, more when a lost race made a reader call
 * hg_events_read again. -1 when no stack could be read (the probe is blind). */
static int readers_nesting_excess(int n)
{
	int deepest = 0, shallowest = 1 << 30;

	for (int i = 0; i < n && i < MAX_READERS; i++) {
		char path[64], buf[4096];
		int fd, depth = 0;
		ssize_t r;

		snprintf(path, sizeof(path), "/proc/1/task/%d/stack", (int)readers[i].tid);
		fd = open(path, O_RDONLY);
		if (fd < 0)
			continue;
		r = read(fd, buf, sizeof(buf) - 1);
		close(fd);
		if (r <= 0)
			continue;
		buf[r] = '\0';
		for (char *p = buf; (p = strstr(p, "hg_events_read")); p++)
			depth++;
		if (depth == 0)
			continue;
		if (depth > deepest)
			deepest = depth;
		if (depth < shallowest)
			shallowest = depth;
	}
	return deepest ? deepest - shallowest : -1;
}

static long readers_total(int n)
{
	long t = 0;
	for (int i = 0; i < n && i < MAX_READERS; i++)
		t += readers[i].got;
	return t;
}

/* Drain the ring without keeping the records; note what came out. */
struct ring_stats {
	long n, gaps;
	uint64_t first_seq, last_seq, first_dropped, last_dropped;
};
static void drain_stats(struct ring_stats *s)
{
	struct hg_event e;
	uint64_t prev = 0;
	int fd = open(GATE "/events", O_RDONLY | O_NONBLOCK);

	memset(s, 0, sizeof(*s));
	if (fd < 0) { perror("open events"); return; }
	while (read(fd, &e, sizeof(e)) == (ssize_t)sizeof(e)) {
		if (!s->n) {
			s->first_seq = e.seq;
			s->first_dropped = e.dropped;
		} else if (e.seq != prev + 1) {
			s->gaps++;
		}
		prev = e.seq;
		s->last_seq = e.seq;
		s->last_dropped = e.dropped;
		s->n++;
	}
	close(fd);
}

/* Child bodies driven by these two globals (set before the fork). */
static long child_opens;
static int child_gap_us;

static void child_open_w_loop(void) /* one WRITE event per open */
{
	for (long i = 0; i < child_opens; i++) {
		int fd = open(SHARE "/burst.txt", O_WRONLY | O_CREAT, 0644);
		if (fd >= 0) close(fd);
		if (child_gap_us) usleep(child_gap_us);
	}
	_exit(0);
}
static void child_open_r_loop(void) /* read-only opens of an ordinary file */
{
	for (long i = 0; i < child_opens; i++) {
		int fd = open(SHARE "/burst.txt", O_RDONLY);
		if (fd >= 0) close(fd);
	}
	_exit(0);
}
static void child_open_cred_loop(void) /* read-only opens of /creds/token */
{
	for (long i = 0; i < child_opens; i++) {
		int fd = open("/creds/token", O_RDONLY);
		if (fd >= 0) close(fd);
	}
	_exit(0);
}

/* Cost of a read-only open, timed in the child and sent back over a pipe. The
 * gate has no counter for its own allocations, so this is a measurement the
 * report quotes, not an assertion (a timing check would be flaky under load). */
static int timing_pipe[2];
static void child_time_open_loop(void)
{
	struct timespec a, b;
	long long ns;

	clock_gettime(CLOCK_MONOTONIC, &a);
	for (long i = 0; i < child_opens; i++) {
		int fd = open(SHARE "/burst.txt", O_RDONLY);
		if (fd >= 0) close(fd);
	}
	clock_gettime(CLOCK_MONOTONIC, &b);
	ns = (long long)(b.tv_sec - a.tv_sec) * 1000000000LL + (b.tv_nsec - a.tv_nsec);
	if (write(timing_pipe[1], &ns, sizeof(ns)) < 0) {}
	_exit(0);
}
static long long time_opens(const char *cg)
{
	long long ns = -1;

	if (pipe(timing_pipe))
		return -1;
	wait_rc(run_child(cg, child_time_open_loop));
	if (read(timing_pipe[0], &ns, sizeof(ns)) != (ssize_t)sizeof(ns))
		ns = -1;
	close(timing_pipe[0]);
	close(timing_pipe[1]);
	return ns;
}
static long long median(long long *v, int n)
{
	for (int i = 1; i < n; i++)
		for (int j = i; j > 0 && v[j - 1] > v[j]; j--) {
			long long t = v[j]; v[j] = v[j - 1]; v[j - 1] = t;
		}
	return v[n / 2];
}

/* A rules write that the kernel must refuse: the header promises two records
 * and carries one. */
static int rules_set_truncated(void)
{
	uint8_t b[16 + 12 + 12];
	uint32_t magic = 0x54474748u, ver = 1, cnt = 2, resv = 0;
	uint64_t sid = 0;
	uint16_t plen = 12;

	memset(b, 0, sizeof(b));
	memcpy(b, &magic, 4); memcpy(b + 4, &ver, 4);
	memcpy(b + 8, &cnt, 4); memcpy(b + 12, &resv, 4);
	memcpy(b + 16, &sid, 8); b[24] = 0x1; b[25] = 0;
	memcpy(b + 26, &plen, 2); memcpy(b + 28, "/creds/token", 12);
	return write_all(GATE "/rules", b, sizeof(b));
}

static int read_events_of(uint64_t sid)
{
	struct hg_event ev[512];
	int n = drain(ev, 512);
	return n < 0 ? -1 : count(ev, n, EV_READ, sid, NULL, -1);
}

static void opt03_suite(uint64_t cg1, uint64_t cg2)
{
	struct sigaction sa;
	struct ring_stats st;
	struct hg_event ev[512];
	uint64_t d0, base_seq;
	long total;
	int n, left, nesting, e;
	enum { NR = 96, BURST = 10000, OVERFLOW = 20000 };

	memset(&sa, 0, sizeof(sa));
	sa.sa_handler = on_sigusr1; /* no SA_RESTART: a blocked read must see EINTR */
	sigaction(SIGUSR1, &sa, NULL);

	subj_clear();
	subj_add(cg1, 1001);
	subj_add(cg2, 1002);
	set_mode("observe");
	roots_set(SHARE "\n");
	rules_set(NULL, 0);
	drain_stats(&st);
	printf("opt03: begin\n");

	/* ---- item 1: events read loops, it does not recurse ---------------- */
	/* Two readers block on the empty ring; two events later each has one. */
	ok(start_readers(2, 1) == 2, "events-two-readers-start");
	usleep(200000);
	ok(readers[0].got == 0 && readers[1].got == 0,
	   "events-readers-block-on-empty-ring");
	child_opens = 6; child_gap_us = 20000;
	wait_rc(run_child("/cg/s1", child_open_w_loop));
	for (uint64_t until = mono_ms() + 5000; mono_ms() < until &&
	     !(readers[0].got >= 1 && readers[1].got >= 1);)
		usleep(5000);
	ok(readers[0].got >= 1 && readers[1].got >= 1,
	   "events-two-readers-both-wake");
	ok(stop_readers(2) == 0, "events-two-readers-stop");
	drain_stats(&st);

	/* Many blocked readers, one record per event: every event wakes them all,
	 * one wins and the rest find the ring empty again. Each lost race was one
	 * more nested call (about 400 bytes of the 16 KiB kernel stack) before the
	 * read loop replaced the recursion. */
	ok(start_readers(NR, 0) == NR, "events-stolen-wakeups-readers-start");
	usleep(300000);
	child_opens = 2000; child_gap_us = 2000;
	{
		pid_t producer = run_child("/cg/s1", child_open_w_loop);
		int status = 0, e;

		/* look at the readers' kernel stacks while the events flow */
		nesting = -1;
		do {
			usleep(100000);
			e = readers_nesting_excess(NR);
			if (e > nesting)
				nesting = e;
		} while (waitpid(producer, &status, WNOHANG) == 0);
	}
	usleep(300000);
	e = readers_nesting_excess(NR);
	if (e > nesting)
		nesting = e;
	left = stop_readers(NR);
	drain_stats(&st);
	total = readers_total(NR) + st.n;
	printf("opt03: stolen-wakeups readers=%d received=%ld left-in-ring=%ld nesting-excess=%d\n",
	       NR, readers_total(NR), st.n, nesting);
	ok(left == 0, "events-stolen-wakeups-readers-survive");
	/* 0 = no blocked reader is deeper than the others (-1 would be a blind
	 * probe); a lost race that nests the read call shows as 1 or more */
	ok(nesting == 0, "events-reader-does-not-nest-on-lost-race");
	ok(total >= 2000 && st.last_dropped == 0,
	   "events-stolen-wakeups-no-record-lost");

	/* ---- item 2: read opens when no rule reports reads ----------------- */
	rules_set(NULL, 0);
	drain_stats(&st);
	child_opens = 10000;
	wait_rc(run_child("/cg/s1", child_open_r_loop));
	wait_rc(run_child("/cg/s1", child_open_cred_loop));
	n = drain(ev, 512);
	ok(n == 0, "read-open-no-read-rules-no-events");

	struct rule credr = { 0, 0x1, 0, "/creds/token" };
	ok(rules_set(&credr, 1) == 0, "read-rule-load-one");
	drain_stats(&st);
	child_opens = 5;
	wait_rc(run_child("/cg/s1", child_open_cred_loop));
	ok(read_events_of(1001) == 5, "read-open-with-read-rule-reported");
	wait_rc(run_child("/cg/s1", child_open_r_loop));
	ok(read_events_of(1001) == 0, "read-open-other-path-not-reported");

	/* a refused table write leaves the loaded table, and so the counter */
	ok(rules_set_truncated() != 0, "read-rule-bad-write-refused");
	wait_rc(run_child("/cg/s1", child_open_cred_loop));
	ok(read_events_of(1001) == 5, "read-rule-bad-write-keeps-table");

	/* a table with no read-reporting rule: enforce-R and report-W do not
	 * report reads */
	struct rule noread[] = {
		{ 0, 0x1, 1, "/creds/token" },      /* R, enforce */
		{ 0, 0x2, 0, "/creds/token" },      /* W, report */
	};
	ok(rules_set(noread, 2) == 0, "read-rule-load-none-reporting");
	wait_rc(run_child("/cg/s1", child_open_cred_loop));
	ok(read_events_of(1001) == 0, "read-rule-enforce-or-write-not-reported");

	/* a subject-scoped read rule: reported for its subject only */
	struct rule scoped = { 1002, 0x1, 0, "/creds/token" };
	ok(rules_set(&scoped, 1) == 0, "read-rule-load-scoped");
	wait_rc(run_child("/cg/s1", child_open_cred_loop));
	ok(read_events_of(1001) == 0, "read-rule-scoped-other-subject-silent");
	wait_rc(run_child("/cg/s2", child_open_cred_loop));
	ok(read_events_of(1002) == 5, "read-rule-scoped-own-subject-reported");

	/* 1 -> 0 -> 1: the counter follows each replacement */
	ok(rules_set(NULL, 0) == 0, "read-rule-clear");
	wait_rc(run_child("/cg/s2", child_open_cred_loop));
	ok(read_events_of(1002) == 0, "read-rule-cleared-stops-reporting");
	ok(rules_set(&credr, 1) == 0, "read-rule-reload");
	wait_rc(run_child("/cg/s2", child_open_cred_loop));
	ok(read_events_of(1002) == 5, "read-rule-reloaded-reports-again");

	/* write opens are still decided when no read rule is loaded */
	set_mode("enforce");
	struct rule lockonly = { 1002, 0x2, 1, SHARE "/locked.txt" };
	ok(rules_set(&lockonly, 1) == 0, "write-rule-load-without-read-rule");
	drain_stats(&st);
	ok(wait_rc(run_child("/cg/s1", child_write_locked)) == 13,
	   "write-open-decided-without-read-rules");
	n = drain(ev, 512);
	ok(count(ev, n, EV_WRITE, 1001, "locked.txt", ACT_DENIED) == 1,
	   "write-open-denied-event-without-read-rules");
	set_mode("observe");
	rules_set(NULL, 0);

	/* What a registered session's read-only open costs with no read rule
	 * loaded, against an unregistered process's (median of 7, interleaved). */
	{
		long long reg[7], unreg[7];

		child_opens = 50000;
		for (int i = 0; i < 7; i++) {
			reg[i] = time_opens("/cg/s1");
			unreg[i] = time_opens(NULL);
		}
		printf("opt03: read-open registered=%lld ns/open unregistered=%lld ns/open (no read rule)\n",
		       median(reg, 7) / child_opens, median(unreg, 7) / child_opens);
	}

	/* ---- item 4: the ring holds a 10,000-event burst -------------------- */
	drain_stats(&st);
	child_opens = 1; child_gap_us = 0;
	wait_rc(run_child("/cg/s1", child_open_w_loop));
	drain_stats(&st);
	d0 = st.last_dropped;
	base_seq = st.last_seq;
	ok(st.n >= 1, "ring-marker-event-seen");
	child_opens = BURST;
	wait_rc(run_child("/cg/s1", child_open_w_loop));
	drain_stats(&st);
	printf("opt03: burst=%d read=%ld dropped=%llu\n", BURST, st.n,
	       (unsigned long long)(st.last_dropped - d0));
	ok(st.n >= BURST && st.last_dropped == d0, "ring-burst-10000-events-no-drops");
	ok(st.gaps == 0, "ring-burst-records-contiguous");

	/* past capacity: oldest are dropped, every record is either read or
	 * counted, and the newest are kept */
	base_seq = st.last_seq;
	d0 = st.last_dropped;
	child_opens = OVERFLOW;
	wait_rc(run_child("/cg/s1", child_open_w_loop));
	drain_stats(&st);
	printf("opt03: overflow=%d read=%ld dropped=%llu\n", OVERFLOW, st.n,
	       (unsigned long long)(st.last_dropped - d0));
	ok(st.last_seq - base_seq >= OVERFLOW &&
	   (uint64_t)st.n + (st.last_dropped - d0) == st.last_seq - base_seq,
	   "ring-overflow-every-record-read-or-counted");
	ok(st.gaps == 0, "ring-overflow-keeps-newest-contiguous");

	set_mode("off");
	printf("opt03: end\n");
}

/* ---- OPT-0.3.3: a datagram socket's connect is labelled udp ------------- */
/* Children connect without a listener (no network device in the VM): the
 * gate's socket_connect hook runs before the protocol's connect, so the
 * event exists whatever connect() returns. */
static void child_udp4_connect(void)
{
	int s = socket(AF_INET, SOCK_DGRAM, 0);
	struct sockaddr_in a = {0};
	a.sin_family = AF_INET;
	a.sin_port = htons(53);
	inet_pton(AF_INET, "10.0.0.9", &a.sin_addr);
	if (s < 0) _exit(70);
	connect(s, (struct sockaddr *)&a, sizeof(a));
	close(s);
	_exit(0);
}
static void child_udp6_connect(void)
{
	int s = socket(AF_INET6, SOCK_DGRAM, 0);
	struct sockaddr_in6 a = {0};
	a.sin6_family = AF_INET6;
	a.sin6_port = htons(53);
	inet_pton(AF_INET6, "fd00::9", &a.sin6_addr);
	if (s < 0) _exit(70);
	connect(s, (struct sockaddr *)&a, sizeof(a));
	close(s);
	_exit(0);
}
static void child_tcp6_connect(void)
{
	int s = socket(AF_INET6, SOCK_STREAM, 0);
	struct sockaddr_in6 a = {0};
	a.sin6_family = AF_INET6;
	a.sin6_port = htons(443);
	inet_pton(AF_INET6, "fd00::9", &a.sin6_addr);
	if (s < 0) _exit(70);
	connect(s, (struct sockaddr *)&a, sizeof(a));
	close(s);
	_exit(0);
}
/* sendto on an unconnected datagram socket never calls connect. */
static void child_udp4_sendto_only(void)
{
	int s = socket(AF_INET, SOCK_DGRAM, 0);
	struct sockaddr_in a = {0};
	a.sin_family = AF_INET;
	a.sin_port = htons(53);
	inet_pton(AF_INET, "10.0.0.9", &a.sin_addr);
	if (s < 0) _exit(70);
	sendto(s, "x", 1, 0, (struct sockaddr *)&a, sizeof(a));
	close(s);
	_exit(0);
}
static void child_raw_connect(void)
{
	int s = socket(AF_INET, SOCK_RAW, IPPROTO_UDP);
	struct sockaddr_in a = {0};
	a.sin_family = AF_INET;
	inet_pton(AF_INET, "10.0.0.9", &a.sin_addr);
	if (s < 0) _exit(71);
	connect(s, (struct sockaddr *)&a, sizeof(a));
	close(s);
	_exit(0);
}

/* The unprivileged ICMP "ping" socket is SOCK_DGRAM but not UDP: its connect
 * keeps the label it had before the udp labels existed. The sysctl's default
 * range (1 0) admits no group, so the child opens it up first; exit 72 means
 * the kernel still refuses the socket (reported as info, not a failure). */
static void open_ping_group_range(void)
{
	int fd = open("/proc/sys/net/ipv4/ping_group_range", O_WRONLY);
	if (fd >= 0) {
		if (write(fd, "0 2147483647", 12) < 0) { /* refused: the socket call says so */ }
		close(fd);
	}
}
static void child_ping4_connect(void)
{
	int s;
	struct sockaddr_in a = {0};
	open_ping_group_range();
	s = socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP);
	if (s < 0) _exit(72);
	a.sin_family = AF_INET;
	inet_pton(AF_INET, "10.0.0.9", &a.sin_addr);
	connect(s, (struct sockaddr *)&a, sizeof(a));
	close(s);
	_exit(0);
}
static void child_ping6_connect(void)
{
	int s;
	struct sockaddr_in6 a = {0};
	open_ping_group_range();
	s = socket(AF_INET6, SOCK_DGRAM, IPPROTO_ICMPV6);
	if (s < 0) _exit(72);
	a.sin6_family = AF_INET6;
	inet_pton(AF_INET6, "fd00::9", &a.sin6_addr);
	connect(s, (struct sockaddr *)&a, sizeof(a));
	close(s);
	_exit(0);
}
static void child_udplite4_connect(void)
{
	int s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDPLITE);
	struct sockaddr_in a = {0};
	if (s < 0) _exit(72); /* UDP-Lite not built into this kernel */
	a.sin_family = AF_INET;
	a.sin_port = htons(53);
	inet_pton(AF_INET, "10.0.0.9", &a.sin_addr);
	connect(s, (struct sockaddr *)&a, sizeof(a));
	close(s);
	_exit(0);
}
/* A connect whose address is shorter than the family field reaches the hook
 * with whatever the kernel's stack held: length 0 copies nothing at all, and
 * length 1 copies half of the family. The address bytes below are an
 * AF_INET family, so a hook that read it anyway would print af=2 (or
 * garbage); the correct record names no family. */
static void child_short_connects(void)
{
	struct sockaddr_in a = {0};
	int s = socket(AF_INET, SOCK_DGRAM, 0);
	if (s < 0) _exit(70);
	a.sin_family = AF_INET;
	a.sin_port = htons(53);
	inet_pton(AF_INET, "10.0.0.9", &a.sin_addr);
	connect(s, (struct sockaddr *)&a, 0);
	connect(s, (struct sockaddr *)&a, 1);
	/* a 4-byte AF_INET address is longer than the family field (the family
	 * is real, af=2) but shorter than a sockaddr_in: unchanged text */
	connect(s, (struct sockaddr *)&a, 4);
	close(s);
	_exit(0);
}

/* Events of `type` for `sid` whose path is exactly `path`. */
static int count_exact(struct hg_event *e, int n, int type, uint64_t sid,
		       const char *path, uint32_t aux)
{
	int c = 0;
	for (int i = 0; i < n; i++)
		if (e[i].type == type && e[i].subject_id == sid &&
		    e[i].aux == aux && !strcmp(e[i].path, path))
			c++;
	return c;
}

static void udp_suite(uint64_t cg1, uint64_t cg2)
{
	struct hg_event ev[512];
	int n, rc;

	subj_clear();
	subj_add(cg1, 1001);
	subj_add(cg2, 1002);
	set_mode("observe");
	roots_set(SHARE "\n");
	rules_set(NULL, 0);
	drain(ev, 512);
	printf("udp: begin\n");

	rc = wait_rc(run_child("/cg/s2", child_udp4_connect));
	n = drain(ev, 512);
	ok(rc == 0, "udp4-connect-child-ran");
	ok(count_exact(ev, n, EV_CONNECT, 1002, "udp4 10.0.0.9:53", 53) == 1,
	   "udp4-connect-labelled-udp4");
	ok(count(ev, n, EV_CONNECT, 1002, "tcp4", -1) == 0,
	   "udp4-connect-not-labelled-tcp4");

	rc = wait_rc(run_child("/cg/s2", child_udp6_connect));
	n = drain(ev, 512);
	ok(rc == 0, "udp6-connect-child-ran");
	ok(count_exact(ev, n, EV_CONNECT, 1002, "udp6 [fd00::9]:53", 53) == 1,
	   "udp6-connect-labelled-udp6");
	ok(count(ev, n, EV_CONNECT, 1002, "tcp6", -1) == 0,
	   "udp6-connect-not-labelled-tcp6");

	/* a stream socket keeps its label, both families */
	wait_rc(run_child("/cg/s2", child_connect));
	n = drain(ev, 512);
	ok(count_exact(ev, n, EV_CONNECT, 1002, "tcp4 10.0.0.9:443", 443) == 1,
	   "tcp4-connect-still-labelled-tcp4");
	rc = wait_rc(run_child("/cg/s2", child_tcp6_connect));
	n = drain(ev, 512);
	ok(rc == 0, "tcp6-connect-child-ran");
	ok(count_exact(ev, n, EV_CONNECT, 1002, "tcp6 [fd00::9]:443", 443) == 1,
	   "tcp6-connect-still-labelled-tcp6");

	/* a raw socket is neither stream nor datagram: it keeps today's label
	 * (a spelling only; the family it is joined and scoped under is the
	 * same as before this change) */
	rc = wait_rc(run_child("/cg/s2", child_raw_connect));
	n = drain(ev, 512);
	ok(rc == 0, "raw-connect-child-ran");
	ok(count(ev, n, EV_CONNECT, 1002, "tcp4 10.0.0.9", -1) == 1,
	   "raw-connect-keeps-tcp4-label");

	/* The label follows the socket's PROTOCOL: an unprivileged ICMP "ping"
	 * socket is SOCK_DGRAM too, and keeps the label it always had. */
	rc = wait_rc(run_child("/cg/s2", child_ping4_connect));
	n = drain(ev, 512);
	if (rc == 72) {
		printf("info: ping4 socket not creatable in this VM, case not run\n");
	} else {
		ok(rc == 0, "ping4-connect-child-ran");
		ok(count_exact(ev, n, EV_CONNECT, 1002, "tcp4 10.0.0.9:0", 0) == 1,
		   "ping4-connect-keeps-tcp4-label");
		ok(count(ev, n, EV_CONNECT, 1002, "udp", -1) == 0,
		   "ping4-connect-not-labelled-udp");
	}
	rc = wait_rc(run_child("/cg/s2", child_ping6_connect));
	n = drain(ev, 512);
	if (rc == 72) {
		printf("info: ping6 socket not creatable in this VM, case not run\n");
	} else {
		ok(rc == 0, "ping6-connect-child-ran");
		ok(count_exact(ev, n, EV_CONNECT, 1002, "tcp6 [fd00::9]:0", 0) == 1,
		   "ping6-connect-keeps-tcp6-label");
		ok(count(ev, n, EV_CONNECT, 1002, "udp", -1) == 0,
		   "ping6-connect-not-labelled-udp");
	}
	/* UDP-Lite is a datagram protocol the udp label covers */
	rc = wait_rc(run_child("/cg/s2", child_udplite4_connect));
	n = drain(ev, 512);
	if (rc == 72) {
		printf("info: udplite socket not creatable in this kernel, case not run\n");
	} else {
		ok(rc == 0, "udplite4-connect-child-ran");
		ok(count_exact(ev, n, EV_CONNECT, 1002, "udp4 10.0.0.9:53", 53) == 1,
		   "udplite4-connect-labelled-udp4");
	}

	/* An address shorter than the family field names no family: the text
	 * is the fixed "af=?", never a value read from uninitialised stack. */
	rc = wait_rc(run_child("/cg/s2", child_short_connects));
	n = drain(ev, 512);
	ok(rc == 0, "short-connect-child-ran");
	ok(count_exact(ev, n, EV_CONNECT, 1002, "af=?", 0) == 2,
	   "short-connect-length-0-and-1-emit-af-question-mark");
	ok(count_exact(ev, n, EV_CONNECT, 1002, "af=2", 0) == 1,
	   "short-connect-length-4-inet-still-af-2");
	ok(count(ev, n, EV_CONNECT, 1002, NULL, -1) == 3,
	   "short-connect-emits-exactly-three-records");

	/* Not asserted, printed: the gate hooks socket_connect only, so a
	 * datagram sent with sendto() and no connect() is not seen at all. */
	wait_rc(run_child("/cg/s2", child_udp4_sendto_only));
	n = drain(ev, 512);
	printf("info: udp-sendto-without-connect events=%d (the hook is socket_connect only)\n",
	       count(ev, n, EV_CONNECT, 1002, NULL, -1));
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

	/* ---- OPT-0.3: events reader, read-open fast path, ring size -------- */
	opt03_suite(cg1, cg2);

	/* ---- OPT-0.3.3: UDP connect labels --------------------------------- */
	udp_suite(cg1, cg2);

	finish();
	return 0;
}
