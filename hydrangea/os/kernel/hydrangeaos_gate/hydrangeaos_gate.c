// SPDX-License-Identifier: GPL-2.0
/*
 * hydrangeaos_gate — a small built-in LSM that reports a session's activity and
 * enforces Nucleic's file locks below user space.
 *
 * See docs/HYDRANGEAOS_KERNEL_GATE.md. The design in one paragraph: vminitd (the
 * VM's PID 1) registers the per-exec cgroup of each session as a "subject" and
 * pushes a rule table projected from the host's HydrangeaLockManager. The module
 * hooks exec, file open/truncate, the path operations, socket connect and mount;
 * it attributes each operation to a session by walking the acting task's cgroup
 * to a registered subject, reports the activity into a bounded ring at
 * /sys/kernel/security/hydrangeaos_gate/events, and — for an enforce rule whose
 * holder is some other session — denies a write immediately with EPERM. It never
 * blocks or waits: the fair waiter queue stays in the host. With no subjects and
 * no rules loaded, every hook is a fast no-op and everything is allowed.
 *
 * Only PID 1 in the initial pid namespace may read events or write the rule and
 * subject tables (the securityfs nodes are also root-owned 0600). On a host OS,
 * where PID 1 is systemd rather than the gate's client, the boot parameter
 * hydrangeaos_gate.writer=<cgroup> admits one more writer: a task in that
 * init-namespace cgroup v2 subtree that also holds CAP_MAC_ADMIN in the initial
 * user namespace (hg_caller_may_write). Without the parameter the rule is
 * PID-1-only.
 */

#define pr_fmt(fmt) "hydrangeaos_gate: " fmt

#include <linux/binfmts.h>
#include <linux/capability.h>
#include <linux/cgroup.h>
#include <linux/dcache.h>
#include <linux/fs.h>
#include <linux/in.h>
#include <linux/in6.h>
#include <linux/kernel.h>
#include <linux/lsm_hooks.h>
#include <linux/mount.h>
#include <linux/net.h>
#include <linux/path.h>
#include <linux/pid_namespace.h>
#include <linux/poll.h>
#include <linux/sched.h>
#include <linux/security.h>
#include <linux/slab.h>
#include <linux/spinlock.h>
#include <linux/string.h>
#include <linux/uaccess.h>
#include <linux/unaligned.h>
#include <linux/wait.h>
#include <net/sock.h>
#include <uapi/linux/lsm.h>

/* ------------------------------------------------------------------ ABI --- */

/* Event record drained by PID 1 from the events file. Fixed size: the reader
 * pulls whole records. Keep this layout in lockstep with the host decoder
 * (see os/kernel/hydrangeaos_gate/README.md). */
#define HG_EVENT_PATH 256
struct hg_event_rec {
	__u64 seq;	   /* monotonic, never reused; gaps mean the host lost nothing */
	__u64 subject_id;  /* host-assigned session handle from the subjects table */
	__u64 cgroup_id;   /* the matched subject cgroup (init-ns cgroup id) */
	__u64 dropped;	   /* total ring drops so far — a jump means events were lost */
	__u32 pid;	   /* acting task's init-ns tgid */
	__u16 type;	   /* HG_EV_* */
	__u16 action;	   /* HG_ACT_* */
	__u32 aux;	   /* write: HG_OP_*; connect: port (host byte order) */
	__u32 path_len;	   /* bytes of path used (NUL-terminated, truncated) */
	char comm[16];
	char path[HG_EVENT_PATH];
} __packed;

enum {
	HG_EV_EXEC = 1,
	HG_EV_WRITE = 2,
	HG_EV_READ = 3,
	HG_EV_CONNECT = 4,
	HG_EV_MOUNT = 5,
};

enum {
	HG_ACT_OBSERVED = 0,   /* activity report, allowed */
	HG_ACT_WOULD_DENY = 1, /* observe mode: an enforce rule would have denied */
	HG_ACT_DENIED = 2,     /* enforce mode: denied with EPERM */
	HG_ACT_REPORTED = 3,   /* credential-path read reported */
};

enum {
	HG_OP_OPEN_W = 1,
	HG_OP_TRUNCATE = 2,
	HG_OP_CREATE = 3,
	HG_OP_UNLINK = 4,
	HG_OP_RMDIR = 5,
	HG_OP_SYMLINK = 6,
	HG_OP_LINK = 7,
	HG_OP_RENAME = 8,
};

/* Rule mask bits and actions. */
#define HG_MASK_R 0x1
#define HG_MASK_W 0x2
#define HG_ACTION_REPORT 0
#define HG_ACTION_ENFORCE 1

/* Rule-table write: header then `count` variable-length records.
 *   header:  __le32 magic=HG_RULES_MAGIC, __le32 version=1, __le32 count, __le32 resv
 *   record:  __le64 subject_id (0 = any), u8 mask, u8 action, __le16 path_len,
 *            char path[path_len]   (not NUL-terminated on the wire)
 * A write replaces the whole table atomically. */
#define HG_RULES_MAGIC 0x54474748u /* "HGGT" */

/* Subjects write: header then records until end-of-buffer.
 *   header:  __le32 magic=HG_SUBJ_MAGIC, __le32 version=1
 *   record:  __le32 op (HG_SUBJ_*), __le32 resv, __le64 cgroup_id, __le64 subject_id */
#define HG_SUBJ_MAGIC 0x42534748u /* "HGSB" */
enum { HG_SUBJ_ADD = 0, HG_SUBJ_DEL = 1, HG_SUBJ_CLEAR = 2 };

/* --------------------------------------------------------------- state --- */

enum { HG_MODE_OFF = 0, HG_MODE_OBSERVE = 1, HG_MODE_ENFORCE = 2 };
static atomic_t hg_mode = ATOMIC_INIT(HG_MODE_OFF);

#define HG_PATH_MAX 4096
#define HG_MAX_RULES 4096

struct hg_rule {
	u64 subject_id;
	u8 mask;
	u8 action;
	u16 path_len;
	char path[HG_PATH_MAX];
};

/* Subjects: cgroup_id -> subject_id. Small, low churn, read on the hot path. */
struct hg_subject {
	struct hlist_node node;
	u64 cgroup_id;
	u64 subject_id;
};

#define HG_SUBJ_BITS 8
static DEFINE_HASHTABLE(hg_subjects, HG_SUBJ_BITS);
static atomic_t hg_nr_subjects = ATOMIC_INIT(0);

/* Watched roots: absolute path prefixes (the session's worktree + git-dir
 * mounts, registered by PID 1) under which a session's ordinary writes are
 * reported. Enforcement is NOT root-scoped — an enforce rule denies wherever it
 * matches — so this only bounds the volume of plain "observed write" rows; a
 * denial (or would-deny) is always emitted regardless of roots. In production
 * vminitd registers the virtiofs worktree/git mountpoints (and a scratch
 * container's copies of them); this replaces an earlier hardcoded virtiofs
 * superblock check, so the host names the exact mounts and tests need no
 * virtiofs. */
#define HG_MAX_ROOTS 64
struct hg_root {
	u16 len;
	char path[HG_PATH_MAX];
};

/* One lock guards the subjects hashtable, the rule table and the roots table.
 * Held only briefly (a cgroup-ancestor walk plus a scan of a handful of rules);
 * never across a sleeping allocation — path strings are built before it is
 * taken. */
static DEFINE_SPINLOCK(hg_lock);
static struct hg_rule *hg_rules; /* array, hg_nr_rules valid entries */
static u32 hg_nr_rules;
/* How many entries of hg_rules report reads (action REPORT, mask R): the only
 * rules hg_read_reported() can match. Set under hg_lock with every table swap;
 * read without it so a read-only open with none can return before it allocates. */
static atomic_t hg_nr_read_rules = ATOMIC_INIT(0);
static struct hg_root *hg_roots; /* array, hg_nr_roots valid entries */
static u32 hg_nr_roots;

/* Event ring, its own lock + waitqueue so emitting never contends with policy.
 * 16384 records of 320 bytes = 5 MiB, more than kmalloc can hand out in one
 * piece (4 MiB), so hg_init allocates it with kvcalloc. One slot stays empty. */
#define HG_RING_CAP 16384
static_assert(HG_RING_CAP && (HG_RING_CAP & (HG_RING_CAP - 1)) == 0,
	      "HG_RING_CAP must be a power of two (index masks)");
static struct hg_event_rec *hg_ring;
static u32 hg_ring_head, hg_ring_tail; /* [tail, head) occupied; cap is power-of-two */
static u64 hg_ring_seq;
static u64 hg_ring_dropped;
static DEFINE_SPINLOCK(hg_ring_lock);
static DECLARE_WAIT_QUEUE_HEAD(hg_ring_wait);

static struct dentry *hg_dir; /* securityfs root for this module */

/* ---------------------------------------------------------- path match --- */

/*
 * Componentwise overlap, byte-identical in behavior to NucleicCore's
 * Conflict.pathsOverlap (Sources/NucleicCore/Conflict.swift) so the kernel and
 * host never disagree about what a lock covers. Treats runs of '/' as one
 * separator; two paths overlap when one's component sequence is a prefix of the
 * other's. Both arguments are NUL-terminated.
 */
static bool hg_paths_overlap(const char *a, const char *b)
{
	if (!*a || !*b)
		return false;
	for (;;) {
		while (*a == '/')
			a++;
		while (*b == '/')
			b++;
		if (!*a || !*b) /* one side exhausted ⇒ prefix ⇒ overlap */
			return true;
		for (;;) {
			bool a_boundary = (*a == '\0' || *a == '/');
			bool b_boundary = (*b == '\0' || *b == '/');
			if (a_boundary || b_boundary) {
				if (a_boundary != b_boundary)
					return false;
				break;
			}
			if (*a != *b)
				return false;
			a++;
			b++;
		}
	}
}

/* --------------------------------------------------------------- ring ---- */

static void hg_emit(u64 subject_id, u64 cgroup_id, u16 type, u16 action,
		    u32 aux, const char *path)
{
	struct hg_event_rec *rec;
	unsigned long flags;
	size_t n;

	spin_lock_irqsave(&hg_ring_lock, flags);
	if (((hg_ring_head + 1) & (HG_RING_CAP - 1)) == hg_ring_tail) {
		/* Full: drop the oldest so the newest always lands, and count it. */
		hg_ring_tail = (hg_ring_tail + 1) & (HG_RING_CAP - 1);
		hg_ring_dropped++;
	}
	rec = &hg_ring[hg_ring_head];
	memset(rec, 0, sizeof(*rec));
	rec->seq = ++hg_ring_seq;
	rec->subject_id = subject_id;
	rec->cgroup_id = cgroup_id;
	rec->dropped = hg_ring_dropped;
	rec->pid = task_tgid_nr(current);
	rec->type = type;
	rec->action = action;
	rec->aux = aux;
	memcpy(rec->comm, current->comm, sizeof(rec->comm));
	if (path) {
		n = strnlen(path, HG_EVENT_PATH - 1);
		memcpy(rec->path, path, n);
		rec->path[n] = '\0';
		rec->path_len = n;
	}
	hg_ring_head = (hg_ring_head + 1) & (HG_RING_CAP - 1);
	spin_unlock_irqrestore(&hg_ring_lock, flags);
	wake_up_interruptible(&hg_ring_wait);
}

/* --------------------------------------------------- subject attribution - */

/* Walk current's cgroup to the nearest registered subject. Returns true and
 * fills sid and cid when the acting task belongs to a watched session. Caller must
 * NOT hold hg_lock. */
static bool hg_subject_of_current(u64 *sid, u64 *cid)
{
	struct cgroup *cgrp;
	struct hg_subject *s;
	bool found = false;

	if (atomic_read(&hg_nr_subjects) == 0)
		return false;
	if (current->flags & PF_KTHREAD)
		return false;

	rcu_read_lock();
	spin_lock(&hg_lock);
	for (cgrp = task_dfl_cgroup(current); cgrp; cgrp = cgroup_parent(cgrp)) {
		u64 id = cgroup_id(cgrp);

		hash_for_each_possible(hg_subjects, s, node, id) {
			if (s->cgroup_id == id) {
				*sid = s->subject_id;
				*cid = id;
				found = true;
				break;
			}
		}
		if (found)
			break;
	}
	spin_unlock(&hg_lock);
	rcu_read_unlock();
	return found;
}

/* --------------------------------------------------------- policy eval --- */

/*
 * Decide a write against the rule table for subject `sid` on `path`.
 * Returns the HG_ACT_* to report; sets *deny when the caller must return EPERM.
 * An enforce W rule whose holder != sid and whose path overlaps denies
 * (fail-closed per entry); absent any such rule the write is a plain observed
 * report (fail-open by absence).
 */
static u16 hg_eval_write(u64 sid, const char *path, bool *deny)
{
	u32 i;
	bool would_deny = false;
	int mode = atomic_read(&hg_mode);

	*deny = false;
	spin_lock(&hg_lock);
	for (i = 0; i < hg_nr_rules; i++) {
		struct hg_rule *r = &hg_rules[i];

		if (r->action != HG_ACTION_ENFORCE || !(r->mask & HG_MASK_W))
			continue;
		if (r->subject_id == sid) /* this subject holds it ⇒ allowed */
			continue;
		if (hg_paths_overlap(r->path, path)) {
			would_deny = true;
			break;
		}
	}
	spin_unlock(&hg_lock);

	if (!would_deny)
		return HG_ACT_OBSERVED;
	if (mode == HG_MODE_ENFORCE) {
		*deny = true;
		return HG_ACT_DENIED;
	}
	return HG_ACT_WOULD_DENY;
}

/* True when a report R rule (credential path) covers `path` for `sid`. */
static bool hg_read_reported(u64 sid, const char *path)
{
	u32 i;
	bool hit = false;

	spin_lock(&hg_lock);
	for (i = 0; i < hg_nr_rules; i++) {
		struct hg_rule *r = &hg_rules[i];

		if (r->action != HG_ACTION_REPORT || !(r->mask & HG_MASK_R))
			continue;
		if (r->subject_id != 0 && r->subject_id != sid)
			continue;
		if (hg_paths_overlap(r->path, path)) {
			hit = true;
			break;
		}
	}
	spin_unlock(&hg_lock);
	return hit;
}

/* True when `path` is under a registered watched root. Caller must not hold
 * hg_lock. */
static bool hg_path_watched(const char *path)
{
	u32 i;
	bool hit = false;

	spin_lock(&hg_lock);
	for (i = 0; i < hg_nr_roots; i++) {
		if (hg_paths_overlap(hg_roots[i].path, path)) {
			hit = true;
			break;
		}
	}
	spin_unlock(&hg_lock);
	return hit;
}

/* Build a path string into `buf` (HG_PATH_MAX). Returns NULL on error. */
static char *hg_path_str(const struct path *p, char *buf)
{
	char *s = d_path(p, buf, HG_PATH_MAX);

	return IS_ERR(s) ? NULL : s;
}

/* Build "<dir>/<name>" for a to-be-created/removed dentry into buf. */
static char *hg_child_str(const struct path *dir, struct dentry *dentry,
			  char *buf)
{
	char *d = d_path(dir, buf, HG_PATH_MAX);
	size_t dl, nl;

	if (IS_ERR(d))
		return NULL;
	/* d points partway into buf; shift to front so we can append. */
	dl = strlen(d);
	memmove(buf, d, dl + 1);
	nl = dentry->d_name.len;
	if (dl + 1 + nl + 1 > HG_PATH_MAX)
		return buf; /* truncated dir path still matches by prefix */
	buf[dl] = '/';
	memcpy(buf + dl + 1, dentry->d_name.name, nl);
	buf[dl + 1 + nl] = '\0';
	return buf;
}

/* Decide and report a write by subject sid/cid on an already-resolved path.
 * Denials and would-denials are always emitted; a plain allowed write is
 * emitted only when the path is under a watched root (volume bound). */
static int hg_decide_write(u64 sid, u64 cid, const char *path, u32 op)
{
	bool deny;
	u16 act = hg_eval_write(sid, path, &deny);

	if (act == HG_ACT_OBSERVED) {
		if (hg_path_watched(path))
			hg_emit(sid, cid, HG_EV_WRITE, act, op, path);
		return 0;
	}
	hg_emit(sid, cid, HG_EV_WRITE, act, op, path);
	return deny ? -EPERM : 0;
}

/* Write-class hook on a resolvable struct path (file or target path). */
static int hg_check_write_path(const struct path *p, u32 op)
{
	u64 sid, cid;
	char *buf, *path;
	int ret = 0;

	if (atomic_read(&hg_mode) == HG_MODE_OFF)
		return 0;
	if (!hg_subject_of_current(&sid, &cid))
		return 0;
	buf = kmalloc(HG_PATH_MAX, GFP_KERNEL);
	if (!buf)
		return 0; /* fail-open on allocation miss */
	path = hg_path_str(p, buf);
	if (path)
		ret = hg_decide_write(sid, cid, path, op);
	kfree(buf);
	return ret;
}

/* Write-class hook on a to-be-created/removed dir-relative dentry. */
static int hg_check_write_child(const struct path *dir, struct dentry *dentry,
				u32 op)
{
	u64 sid, cid;
	char *buf, *path;
	int ret = 0;

	if (atomic_read(&hg_mode) == HG_MODE_OFF)
		return 0;
	if (!hg_subject_of_current(&sid, &cid))
		return 0;
	buf = kmalloc(HG_PATH_MAX, GFP_KERNEL);
	if (!buf)
		return 0;
	path = hg_child_str(dir, dentry, buf);
	if (path)
		ret = hg_decide_write(sid, cid, path, op);
	kfree(buf);
	return ret;
}

/* ---------------------------------------------------------- LSM hooks ---- */

static int hg_bprm_check_security(struct linux_binprm *bprm)
{
	u64 sid, cid;

	if (atomic_read(&hg_mode) == HG_MODE_OFF)
		return 0;
	if (!hg_subject_of_current(&sid, &cid))
		return 0;
	hg_emit(sid, cid, HG_EV_EXEC, HG_ACT_OBSERVED, 0,
		bprm->filename ? bprm->filename : "");
	return 0; /* exec is never denied */
}

static int hg_file_open(struct file *file)
{
	char *buf, *path;
	u64 sid, cid;
	int ret = 0;

	if (atomic_read(&hg_mode) == HG_MODE_OFF)
		return 0;
	/* A read-only open is only ever reported by a read rule; with none loaded
	 * there is nothing to decide, so skip the subject walk, the path buffer
	 * and the locks. Write opens are always decided. */
	if (!(file->f_mode & FMODE_WRITE) && !atomic_read(&hg_nr_read_rules))
		return 0;
	if (!hg_subject_of_current(&sid, &cid))
		return 0;

	buf = kmalloc(HG_PATH_MAX, GFP_KERNEL);
	if (!buf)
		return 0; /* fail-open: never block work on an allocation miss */
	path = hg_path_str(&file->f_path, buf);
	if (!path)
		goto out;

	if (file->f_mode & FMODE_WRITE)
		ret = hg_decide_write(sid, cid, path, HG_OP_OPEN_W);
	else if (file->f_mode & FMODE_READ)
		if (hg_read_reported(sid, path))
			hg_emit(sid, cid, HG_EV_READ, HG_ACT_REPORTED, 0, path);
out:
	kfree(buf);
	return ret;
}

static int hg_file_truncate(struct file *file)
{
	return hg_check_write_path(&file->f_path, HG_OP_TRUNCATE);
}

static int hg_path_truncate(const struct path *path)
{
	return hg_check_write_path(path, HG_OP_TRUNCATE);
}

static int hg_path_unlink(const struct path *dir, struct dentry *dentry)
{
	return hg_check_write_child(dir, dentry, HG_OP_UNLINK);
}

static int hg_path_rmdir(const struct path *dir, struct dentry *dentry)
{
	return hg_check_write_child(dir, dentry, HG_OP_RMDIR);
}

static int hg_path_mkdir(const struct path *dir, struct dentry *dentry,
			 umode_t mode)
{
	return hg_check_write_child(dir, dentry, HG_OP_CREATE);
}

static int hg_path_mknod(const struct path *dir, struct dentry *dentry,
			 umode_t mode, unsigned int dev)
{
	return hg_check_write_child(dir, dentry, HG_OP_CREATE);
}

static int hg_path_symlink(const struct path *dir, struct dentry *dentry,
			   const char *old_name)
{
	return hg_check_write_child(dir, dentry, HG_OP_SYMLINK);
}

static int hg_path_link(struct dentry *old_dentry, const struct path *new_dir,
			struct dentry *new_dentry)
{
	return hg_check_write_child(new_dir, new_dentry, HG_OP_LINK);
}

static int hg_path_rename(const struct path *old_dir,
			  struct dentry *old_dentry,
			  const struct path *new_dir,
			  struct dentry *new_dentry, unsigned int flags)
{
	int ret;

	/* Check the destination first — the rename-over-a-locked-file dodge —
	 * then the source. Either being a non-holder write denies. */
	ret = hg_check_write_child(new_dir, new_dentry, HG_OP_RENAME);
	if (ret)
		return ret;
	return hg_check_write_child(old_dir, old_dentry, HG_OP_RENAME);
}

static int hg_socket_connect(struct socket *sock, struct sockaddr *address,
			     int addrlen)
{
	u64 sid, cid;
	char buf[64];
	u32 port = 0;
	/* A UDP (or UDP-Lite) socket's connect only fixes the peer: label it
	 * udp, not tcp. The label follows the socket's PROTOCOL, not just its
	 * type: SOCK_DGRAM is also the unprivileged ICMP "ping" socket. Every
	 * other socket (stream, raw, seqpacket, ping) keeps the tcp label it
	 * has always had; the label is a spelling, never a verdict. */
	const char *proto =
		(sock && sock->type == SOCK_DGRAM && sock->sk &&
		 (sock->sk->sk_protocol == IPPROTO_UDP ||
		  sock->sk->sk_protocol == IPPROTO_UDPLITE)) ? "udp" : "tcp";

	if (atomic_read(&hg_mode) == HG_MODE_OFF)
		return 0;
	if (!hg_subject_of_current(&sid, &cid))
		return 0;

	buf[0] = '\0';
	if (!address || addrlen < (int)offsetofend(struct sockaddr, sa_family)) {
		/* connect(fd, p, 0) reaches the hook with an uninitialised
		 * sockaddr_storage, and a 1-byte address has no family field
		 * at all: do not read one out of kernel stack. Fixed text,
		 * nothing taken from the buffer. */
		scnprintf(buf, sizeof(buf), "af=?");
	} else if (address->sa_family == AF_INET &&
		   addrlen >= sizeof(struct sockaddr_in)) {
		struct sockaddr_in *in = (struct sockaddr_in *)address;

		port = ntohs(in->sin_port);
		scnprintf(buf, sizeof(buf), "%s4 %pI4:%u", proto, &in->sin_addr,
			  port);
	} else if (address->sa_family == AF_INET6 &&
		   addrlen >= sizeof(struct sockaddr_in6)) {
		struct sockaddr_in6 *in6 = (struct sockaddr_in6 *)address;

		port = ntohs(in6->sin6_port);
		scnprintf(buf, sizeof(buf), "%s6 [%pI6c]:%u", proto,
			  &in6->sin6_addr, port);
	} else if (address->sa_family == AF_UNIX) {
		scnprintf(buf, sizeof(buf), "unix");
	} else {
		scnprintf(buf, sizeof(buf), "af=%u", address->sa_family);
	}
	hg_emit(sid, cid, HG_EV_CONNECT, HG_ACT_OBSERVED, port, buf);
	return 0; /* connections are reported, never denied in v1 */
}

static int hg_sb_mount(const char *dev_name, const struct path *path,
		       const char *type, unsigned long flags, void *data)
{
	u64 sid, cid;
	char *buf, *p;

	if (atomic_read(&hg_mode) == HG_MODE_OFF)
		return 0;
	if (!hg_subject_of_current(&sid, &cid))
		return 0;
	buf = kmalloc(HG_PATH_MAX, GFP_KERNEL);
	if (!buf)
		return 0;
	p = hg_path_str(path, buf);
	hg_emit(sid, cid, HG_EV_MOUNT, HG_ACT_OBSERVED, (u32)flags,
		p ? p : (type ? type : ""));
	kfree(buf);
	return 0; /* mounts are reported, never denied in v1 */
}

static struct security_hook_list hg_hooks[] __ro_after_init = {
	LSM_HOOK_INIT(bprm_check_security, hg_bprm_check_security),
	LSM_HOOK_INIT(file_open, hg_file_open),
	LSM_HOOK_INIT(file_truncate, hg_file_truncate),
	LSM_HOOK_INIT(path_truncate, hg_path_truncate),
	LSM_HOOK_INIT(path_unlink, hg_path_unlink),
	LSM_HOOK_INIT(path_rmdir, hg_path_rmdir),
	LSM_HOOK_INIT(path_mkdir, hg_path_mkdir),
	LSM_HOOK_INIT(path_mknod, hg_path_mknod),
	LSM_HOOK_INIT(path_symlink, hg_path_symlink),
	LSM_HOOK_INIT(path_link, hg_path_link),
	LSM_HOOK_INIT(path_rename, hg_path_rename),
	LSM_HOOK_INIT(socket_connect, hg_socket_connect),
	LSM_HOOK_INIT(sb_mount, hg_sb_mount),
};

/* --------------------------------------------------------- securityfs ---- */

static bool hg_caller_is_init(void)
{
	/* The init *process*: tgid 1 in the initial pid namespace. tgid (not pid)
	 * so any thread of a multithreaded vminitd qualifies, while a forked child
	 * helper (a distinct tgid) does not. */
	return task_active_pid_ns(current) == &init_pid_ns &&
	       task_tgid_nr(current) == 1;
}

/*
 * The host-OS writer (hydrangeaos_gate.writer=<cgroup path>). Parsed once at
 * boot and read-only after init, so only a reboot with a new cmdline changes
 * it. hg_writer_len == 0 means the parameter was absent (or rejected) and the
 * control plane is PID-1-only.
 */
#define HG_WRITER_MAX 256
static char hg_writer[HG_WRITER_MAX] __ro_after_init;
static size_t hg_writer_len __ro_after_init;

/* True when current's default-hierarchy cgroup, as a path in the *initial*
 * cgroup namespace, is the writer cgroup or below it (componentwise, so
 * "/a/bc" is not under "/a/b"). The init namespace, not the caller's, so a
 * task in a nested cgroup namespace cannot spell its way in. Fail-closed on
 * any error: the control plane is not a hot path. */
static bool hg_current_in_writer_cgroup(void)
{
	struct cgroup *cgrp;
	bool in = false;
	char *buf;
	int n;

	buf = kmalloc(PATH_MAX, GFP_KERNEL);
	if (!buf)
		return false;
	rcu_read_lock();
	cgrp = task_dfl_cgroup(current);
	if (!cgroup_tryget(cgrp))
		cgrp = NULL;
	rcu_read_unlock();
	if (!cgrp)
		goto out;
	n = cgroup_path_ns(cgrp, buf, PATH_MAX, &init_cgroup_ns);
	cgroup_put(cgrp);
	if (n > 0 && n < PATH_MAX && (size_t)n >= hg_writer_len &&
	    !memcmp(buf, hg_writer, hg_writer_len) &&
	    (buf[hg_writer_len] == '\0' || buf[hg_writer_len] == '/'))
		in = true;
out:
	kfree(buf);
	return in;
}

/*
 * Who may drive the control plane: the init-namespace PID 1, as always, or —
 * only when hydrangeaos_gate.writer= was given — a task in that cgroup subtree
 * that holds CAP_MAC_ADMIN in the initial user namespace. The cgroup is tested
 * first so a caller outside it never reaches the capability check (and its
 * audit record).
 */
static bool hg_caller_may_write(void)
{
	if (hg_caller_is_init())
		return true;
	if (!hg_writer_len)
		return false;
	return hg_current_in_writer_cgroup() && capable(CAP_MAC_ADMIN);
}

/* events: PID 1 reads whole hg_event_rec records out of the ring. */
static int hg_events_open(struct inode *inode, struct file *file)
{
	if (!hg_caller_may_write())
		return -EPERM;
	return 0;
}

static ssize_t hg_events_read(struct file *file, char __user *ubuf, size_t len,
			      loff_t *ppos)
{
	struct hg_event_rec rec;
	size_t done = 0;
	unsigned long flags;

	if (len < sizeof(rec))
		return -EINVAL;

retry:
	for (;;) {
		bool have;

		spin_lock_irqsave(&hg_ring_lock, flags);
		have = hg_ring_tail != hg_ring_head;
		if (have) {
			rec = hg_ring[hg_ring_tail];
			hg_ring_tail = (hg_ring_tail + 1) & (HG_RING_CAP - 1);
		}
		spin_unlock_irqrestore(&hg_ring_lock, flags);

		if (!have)
			break;
		if (copy_to_user(ubuf + done, &rec, sizeof(rec)))
			return done ? done : -EFAULT;
		done += sizeof(rec);
		if (done + sizeof(rec) > len)
			break;
	}

	if (done == 0) {
		if (file->f_flags & O_NONBLOCK)
			return -EAGAIN;
		if (wait_event_interruptible(hg_ring_wait,
					     hg_ring_tail != hg_ring_head))
			return -ERESTARTSYS;
		/* Another reader may have drained the ring between the wake-up
		 * and our lock: go round again. A call here would add a stack
		 * frame (a whole hg_event_rec) per lost race. */
		goto retry;
	}
	return done;
}

static __poll_t hg_events_poll(struct file *file, poll_table *wait)
{
	__poll_t mask = 0;
	unsigned long flags;

	poll_wait(file, &hg_ring_wait, wait);
	spin_lock_irqsave(&hg_ring_lock, flags);
	if (hg_ring_tail != hg_ring_head)
		mask |= EPOLLIN | EPOLLRDNORM;
	spin_unlock_irqrestore(&hg_ring_lock, flags);
	return mask;
}

static const struct file_operations hg_events_fops = {
	.open = hg_events_open,
	.read = hg_events_read,
	.poll = hg_events_poll,
	.llseek = noop_llseek,
};

/* rules: PID 1 writes the whole table (full replace). */
static ssize_t hg_rules_write(struct file *file, const char __user *ubuf,
			      size_t len, loff_t *ppos)
{
	void *kbuf;
	struct hg_rule *table = NULL;
	u32 magic, version, count, i, nr_read = 0;
	const u8 *p, *end;
	int ret = -EINVAL;

	if (!hg_caller_may_write())
		return -EPERM;
	if (len < 16 || len > (8u << 20))
		return -EINVAL;
	kbuf = vmemdup_user(ubuf, len);
	if (IS_ERR(kbuf))
		return PTR_ERR(kbuf);

	p = kbuf;
	end = p + len;
	magic = get_unaligned_le32(p);
	version = get_unaligned_le32(p + 4);
	count = get_unaligned_le32(p + 8);
	p += 16;
	if (magic != HG_RULES_MAGIC || version != 1 || count > HG_MAX_RULES)
		goto out;

	if (count) {
		table = kvcalloc(count, sizeof(*table), GFP_KERNEL);
		if (!table) {
			ret = -ENOMEM;
			goto out;
		}
	}
	for (i = 0; i < count; i++) {
		u64 sid;
		u8 mask, action;
		u16 plen;

		if (end - p < 12)
			goto out_free;
		sid = get_unaligned_le64(p);
		mask = p[8];
		action = p[9];
		plen = get_unaligned_le16(p + 10);
		p += 12;
		if (plen == 0 || plen >= HG_PATH_MAX || end - p < plen)
			goto out_free;
		table[i].subject_id = sid;
		table[i].mask = mask;
		table[i].action = action;
		table[i].path_len = plen;
		memcpy(table[i].path, p, plen);
		table[i].path[plen] = '\0';
		if (action == HG_ACTION_REPORT && (mask & HG_MASK_R))
			nr_read++;
		p += plen;
	}

	spin_lock(&hg_lock);
	swap(hg_rules, table);
	hg_nr_rules = count;
	atomic_set(&hg_nr_read_rules, nr_read);
	spin_unlock(&hg_lock);
	ret = len;

out_free:
	kvfree(table); /* the old table (post-swap) or the partial new one */
out:
	kvfree(kbuf);
	return ret;
}

static ssize_t hg_rules_read(struct file *file, char __user *ubuf, size_t len,
			     loff_t *ppos)
{
	char tmp[32];
	int n;

	if (!hg_caller_may_write())
		return -EPERM;
	n = scnprintf(tmp, sizeof(tmp), "%u\n", READ_ONCE(hg_nr_rules));
	return simple_read_from_buffer(ubuf, len, ppos, tmp, n);
}

static const struct file_operations hg_rules_fops = {
	.write = hg_rules_write,
	.read = hg_rules_read,
	.llseek = default_llseek,
};

/* subjects: PID 1 adds/removes cgroup→subject bindings. */
static ssize_t hg_subjects_write(struct file *file, const char __user *ubuf,
				 size_t len, loff_t *ppos)
{
	void *kbuf;
	const u8 *p, *end;
	u32 magic, version;
	int ret = -EINVAL;

	if (!hg_caller_may_write())
		return -EPERM;
	if (len < 8 || len > (1u << 20))
		return -EINVAL;
	kbuf = vmemdup_user(ubuf, len);
	if (IS_ERR(kbuf))
		return PTR_ERR(kbuf);

	p = kbuf;
	end = p + len;
	magic = get_unaligned_le32(p);
	version = get_unaligned_le32(p + 4);
	p += 8;
	if (magic != HG_SUBJ_MAGIC || version != 1)
		goto out;

	while (end - p >= 24) {
		u32 op = get_unaligned_le32(p);
		u64 cid = get_unaligned_le64(p + 8);
		u64 sid = get_unaligned_le64(p + 16);
		struct hg_subject *s;
		struct hlist_node *tmp;

		p += 24;
		if (op == HG_SUBJ_CLEAR) {
			u32 bkt;

			spin_lock(&hg_lock);
			hash_for_each_safe(hg_subjects, bkt, tmp, s, node) {
				hash_del(&s->node);
				kfree(s);
				atomic_dec(&hg_nr_subjects);
			}
			spin_unlock(&hg_lock);
			continue;
		}
		if (op == HG_SUBJ_DEL) {
			spin_lock(&hg_lock);
			hash_for_each_possible_safe(hg_subjects, s, tmp, node, cid) {
				if (s->cgroup_id == cid) {
					hash_del(&s->node);
					kfree(s);
					atomic_dec(&hg_nr_subjects);
				}
			}
			spin_unlock(&hg_lock);
			continue;
		}
		if (op != HG_SUBJ_ADD)
			goto out;

		s = kzalloc(sizeof(*s), GFP_KERNEL);
		if (!s) {
			ret = -ENOMEM;
			goto out;
		}
		s->cgroup_id = cid;
		s->subject_id = sid;
		spin_lock(&hg_lock);
		{
			struct hg_subject *ex;
			bool dup = false;

			hash_for_each_possible(hg_subjects, ex, node, cid) {
				if (ex->cgroup_id == cid) {
					ex->subject_id = sid; /* rebind */
					dup = true;
					break;
				}
			}
			if (dup) {
				kfree(s);
			} else {
				hash_add(hg_subjects, &s->node, cid);
				atomic_inc(&hg_nr_subjects);
			}
		}
		spin_unlock(&hg_lock);
	}
	ret = len;
out:
	kvfree(kbuf);
	return ret;
}

static ssize_t hg_subjects_read(struct file *file, char __user *ubuf,
				size_t len, loff_t *ppos)
{
	char tmp[32];
	int n;

	if (!hg_caller_may_write())
		return -EPERM;
	n = scnprintf(tmp, sizeof(tmp), "%d\n", atomic_read(&hg_nr_subjects));
	return simple_read_from_buffer(ubuf, len, ppos, tmp, n);
}

static const struct file_operations hg_subjects_fops = {
	.write = hg_subjects_write,
	.read = hg_subjects_read,
	.llseek = default_llseek,
};

/* roots: PID 1 writes the whole set (full replace) as newline-separated
 * absolute paths. A blank write clears it. */
static ssize_t hg_roots_write(struct file *file, const char __user *ubuf,
			      size_t len, loff_t *ppos)
{
	char *kbuf, *p, *line;
	struct hg_root *table = NULL;
	u32 n = 0;
	int ret = -EINVAL;

	if (!hg_caller_may_write())
		return -EPERM;
	if (len > (64u << 10))
		return -EINVAL;
	kbuf = kmalloc(len + 1, GFP_KERNEL);
	if (!kbuf)
		return -ENOMEM;
	if (copy_from_user(kbuf, ubuf, len)) {
		kfree(kbuf);
		return -EFAULT;
	}
	kbuf[len] = '\0';

	table = kvcalloc(HG_MAX_ROOTS, sizeof(*table), GFP_KERNEL);
	if (!table) {
		kfree(kbuf);
		return -ENOMEM;
	}
	p = kbuf;
	while ((line = strsep(&p, "\n")) != NULL) {
		size_t l = strlen(line);

		if (l == 0 || line[0] != '/') /* skip blanks / non-absolute */
			continue;
		if (l >= HG_PATH_MAX)
			goto out;
		if (n >= HG_MAX_ROOTS)
			goto out;
		memcpy(table[n].path, line, l);
		table[n].path[l] = '\0';
		table[n].len = l;
		n++;
	}

	spin_lock(&hg_lock);
	swap(hg_roots, table);
	hg_nr_roots = n;
	spin_unlock(&hg_lock);
	ret = len;
out:
	kvfree(table);
	kfree(kbuf);
	return ret;
}

static ssize_t hg_roots_read(struct file *file, char __user *ubuf, size_t len,
			     loff_t *ppos)
{
	char tmp[32];
	int n = scnprintf(tmp, sizeof(tmp), "%u\n", READ_ONCE(hg_nr_roots));

	return simple_read_from_buffer(ubuf, len, ppos, tmp, n);
}

static const struct file_operations hg_roots_fops = {
	.write = hg_roots_write,
	.read = hg_roots_read,
	.llseek = default_llseek,
};

/* mode: anyone may read; only PID 1 may set at runtime. */
static const char *hg_mode_name(int m)
{
	switch (m) {
	case HG_MODE_OBSERVE:
		return "observe";
	case HG_MODE_ENFORCE:
		return "enforce";
	default:
		return "off";
	}
}

static ssize_t hg_mode_read(struct file *file, char __user *ubuf, size_t len,
			    loff_t *ppos)
{
	char tmp[16];
	int n = scnprintf(tmp, sizeof(tmp), "%s\n",
			  hg_mode_name(atomic_read(&hg_mode)));
	return simple_read_from_buffer(ubuf, len, ppos, tmp, n);
}

static ssize_t hg_mode_write(struct file *file, const char __user *ubuf,
			     size_t len, loff_t *ppos)
{
	char tmp[16] = {};
	size_t n = min(len, sizeof(tmp) - 1);

	if (!hg_caller_may_write())
		return -EPERM;
	if (copy_from_user(tmp, ubuf, n))
		return -EFAULT;
	if (n && tmp[n - 1] == '\n')
		tmp[n - 1] = '\0';

	if (!strcmp(tmp, "off"))
		atomic_set(&hg_mode, HG_MODE_OFF);
	else if (!strcmp(tmp, "observe"))
		atomic_set(&hg_mode, HG_MODE_OBSERVE);
	else if (!strcmp(tmp, "enforce"))
		atomic_set(&hg_mode, HG_MODE_ENFORCE);
	else
		return -EINVAL;
	return len;
}

static const struct file_operations hg_mode_fops = {
	.read = hg_mode_read,
	.write = hg_mode_write,
	.llseek = default_llseek,
};

static int __init hg_securityfs_init(void)
{
	hg_dir = securityfs_create_dir("hydrangeaos_gate", NULL);
	if (IS_ERR(hg_dir)) {
		pr_warn("securityfs dir failed: %ld\n", PTR_ERR(hg_dir));
		hg_dir = NULL;
		return 0; /* non-fatal: hooks still work, just no control plane */
	}
	securityfs_create_file("events", 0400, hg_dir, NULL, &hg_events_fops);
	securityfs_create_file("rules", 0600, hg_dir, NULL, &hg_rules_fops);
	securityfs_create_file("subjects", 0600, hg_dir, NULL, &hg_subjects_fops);
	securityfs_create_file("roots", 0600, hg_dir, NULL, &hg_roots_fops);
	securityfs_create_file("mode", 0644, hg_dir, NULL, &hg_mode_fops);
	return 0;
}
fs_initcall(hg_securityfs_init);

/* ---------------------------------------------------------- init / cmd --- */

static int __init hg_setup_mode(char *str)
{
	if (!str)
		return 1;
	if (!strcmp(str, "observe"))
		atomic_set(&hg_mode, HG_MODE_OBSERVE);
	else if (!strcmp(str, "enforce"))
		atomic_set(&hg_mode, HG_MODE_ENFORCE);
	else
		atomic_set(&hg_mode, HG_MODE_OFF);
	return 1;
}
__setup("hydrangeaos_gate.mode=", hg_setup_mode);

/* A writer path must be absolute, name something below the root, and contain
 * no empty, "." or ".." component — the forms cgroup_path_ns() never produces,
 * so a value that could not match is rejected loudly instead of silently. */
static bool __init hg_writer_path_valid(const char *s, size_t len)
{
	size_t i = 1, start;

	if (len < 2 || len >= HG_WRITER_MAX || s[0] != '/')
		return false;
	while (i <= len) {
		start = i;
		while (i < len && s[i] != '/')
			i++;
		if (i == start)
			return false;
		if ((i - start == 1 && s[start] == '.') ||
		    (i - start == 2 && s[start] == '.' && s[start + 1] == '.'))
			return false;
		i++;
	}
	return true;
}

static int __init hg_setup_writer(char *str)
{
	size_t len = str ? strlen(str) : 0;

	while (len > 1 && str[len - 1] == '/')
		len--;
	if (!hg_writer_path_valid(str, len)) {
		pr_warn("ignoring invalid hydrangeaos_gate.writer=%s; control plane stays PID-1-only\n",
			str ? str : "");
		return 1;
	}
	memcpy(hg_writer, str, len);
	hg_writer[len] = '\0';
	hg_writer_len = len;
	return 1;
}
__setup("hydrangeaos_gate.writer=", hg_setup_writer);

static const struct lsm_id hg_lsmid = {
	.name = "hydrangeaos_gate",
	.id = LSM_ID_HYDRANGEAOS_GATE,
};

static int __init hg_init(void)
{
	hg_ring = kvcalloc(HG_RING_CAP, sizeof(*hg_ring), GFP_KERNEL);
	if (!hg_ring) {
		pr_err("event ring alloc failed; gate disabled\n");
		atomic_set(&hg_mode, HG_MODE_OFF);
		return 0;
	}
	security_add_hooks(hg_hooks, ARRAY_SIZE(hg_hooks), &hg_lsmid);
	pr_info("initialized (mode=%s)\n", hg_mode_name(atomic_read(&hg_mode)));
	if (hg_writer_len)
		pr_info("writer cgroup %s (with CAP_MAC_ADMIN) may drive the control plane\n",
			hg_writer);
	return 0;
}

DEFINE_LSM(hydrangeaos_gate) = {
	.name = "hydrangeaos_gate",
	.init = hg_init,
};
