//! Guest inode-cap watcher.
//!
//! Apple's virtio-fs device keeps one *host* file open for every file or directory the guest has
//! cached from a shared directory, and releases it only when the guest forgets the inode. A guest
//! with plenty of memory never forgets, so ten guests building on the shared worktree filled the
//! Mac's file table (kern.maxfiles 245,760) from 58% to 100% in 60 s, and Virtualization trapped
//! the app on the next vsock dial. Host-driven relief needs a vsock connection exactly when
//! connections are failing, so the cap is also enforced here, inside the guest, with no host
//! round trip: once a second the watcher reads the allocated-inode count and, above the cap,
//! writes `2` to `/proc/sys/vm/drop_caches` (dentries and inodes only — never `3`, which would
//! also throw away the page cache).
//!
//! Cap sources, first match wins:
//!  1. kernel command line `hydrangeaos.inode_cap=<n>` (read once at start);
//!  2. the file `/run/hydrangeaos/inode-cap` (re-read every tick, so the host can retune a live
//!     guest by writing it through the agent);
//!  3. [`DEFAULT_CAP`].
//!
//! A cap of 0 disables the watcher (the thread idles and keeps re-reading the cap source, so a
//! later non-zero value switches it on).
//!
//! The default of 16,384 inodes per guest is sized for the host table: virtio-fs holds roughly one
//! host descriptor per cached inode, so ten guests each at the cap hold ~164k descriptors and
//! leave ~80k of the 245,760-entry table for the host and everything else. The 1 s sampling
//! period bounds the overshoot to what a guest can cache in a second (observed 77k-200k inodes a
//! minute, so ~1.3k-3.3k per second). The host's own relief (`guestInodeReliefScript`) reads the
//! same cap file and keeps its separate 8,192 forced-relief floor.
//!
//! The policy ([`decide`], [`record_drop`], [`note_sample`]) is a pure function of
//! `(cap, count, now, state)` and is unit tested; [`spawn`] only does I/O and never panics PID 1.

use std::fs;
use std::io::Write;
use std::time::{Duration, Instant};

pub const DEFAULT_CAP: u64 = 16_384;
pub const CMDLINE_KEY: &str = "hydrangeaos.inode_cap";
pub const CAP_FILE: &str = "/run/hydrangeaos/inode-cap";
pub const INODE_NR: &str = "/proc/sys/fs/inode-nr";
pub const DROP_CACHES: &str = "/proc/sys/vm/drop_caches";
pub const CMDLINE: &str = "/proc/cmdline";

/// Sampling period.
pub const POLL: Duration = Duration::from_secs(1);
/// Minimum time between drops in normal operation.
pub const COOLDOWN: Duration = Duration::from_secs(5);
/// Absolute minimum between drops, whatever else says. A drop is a synchronous kernel walk of the
/// inode and dentry lists; back-to-back drops would spend the guest's CPU for no further gain.
pub const FLOOR: Duration = Duration::from_secs(2);
/// Cooldown after a drop that left more than half the cap behind: the inodes are pinned (open
/// files, mounts), so dropping again soon would only burn CPU.
pub const BACKOFF: Duration = Duration::from_secs(10);

/// What the watcher remembers between samples. `now` everywhere is a monotonic offset from the
/// watcher's start, so the policy has no clock of its own.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct State {
    /// When the last drop finished; `None` before the first.
    pub last_drop: Option<Duration>,
    /// Cooldown that applies after the last drop (`COOLDOWN` or `BACKOFF`).
    pub cooldown: Duration,
    /// The still-above-half-the-cap warning has been logged since the last effective drop.
    pub warned: bool,
}

impl State {
    pub fn new() -> Self {
        State { last_drop: None, cooldown: COOLDOWN, warned: false }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Decision {
    /// Cap disabled, or nothing to do.
    Idle,
    Drop,
}

/// What [`record_drop`] asks the caller to log.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DropOutcome {
    /// First ineffective drop since the last effective one: emit the warning.
    pub warn: bool,
}

/// Should this sample trigger a drop?
///
/// Hysteresis: a drop needs the count strictly above the cap (the post-drop reading is the new
/// baseline, so a guest that fell to or below the cap must rise back above it) *and* the
/// cooldown since the last drop to have elapsed. The cooldown is [`COOLDOWN`] after a drop that
/// worked, [`BACKOFF`] after one that left more than half the cap behind, and never less than
/// [`FLOOR`].
pub fn decide(cap: u64, count: u64, now: Duration, state: &State) -> Decision {
    if cap == 0 || count <= cap {
        return Decision::Idle;
    }
    if let Some(last) = state.last_drop {
        let wait = state.cooldown.max(FLOOR);
        if now.saturating_sub(last) < wait {
            return Decision::Idle;
        }
    }
    Decision::Drop
}

/// Record a completed drop: `after` is the count read back, `now` the time it finished.
pub fn record_drop(cap: u64, after: u64, now: Duration, state: &mut State) -> DropOutcome {
    state.last_drop = Some(now);
    // "Still above 50% of the cap" without floating point: after > cap/2 (ceil) <=> 2*after > cap.
    let ineffective = after.saturating_mul(2) > cap;
    if ineffective {
        state.cooldown = BACKOFF;
        let warn = !state.warned;
        state.warned = true;
        DropOutcome { warn }
    } else {
        state.cooldown = COOLDOWN;
        state.warned = false;
        DropOutcome { warn: false }
    }
}

/// `hydrangeaos.inode_cap=<n>` from a kernel command line; the last occurrence wins (kernel
/// semantics), an unparsable value is ignored.
pub fn parse_cmdline(cmdline: &str) -> Option<u64> {
    let prefix = format!("{CMDLINE_KEY}=");
    cmdline
        .split_whitespace()
        .rev()
        .find_map(|tok| tok.strip_prefix(prefix.as_str()))
        .and_then(|v| v.parse::<u64>().ok())
}

/// First whitespace-separated field of a `/proc/sys/fs/inode-nr` style line (allocated inodes).
pub fn parse_first_field(text: &str) -> Option<u64> {
    text.split_whitespace().next()?.parse().ok()
}

/// The effective cap: cmdline, else file, else default.
pub fn resolve_cap(cmdline_cap: Option<u64>, file_cap: Option<u64>) -> u64 {
    cmdline_cap.or(file_cap).unwrap_or(DEFAULT_CAP)
}

/// Logs a message the first time it is seen and again only when it changes, so a persistent
/// failure costs one line, and a recovery re-arms it.
#[derive(Default)]
struct LogOnce {
    last: Option<String>,
}

impl LogOnce {
    fn fail(&mut self, msg: String) {
        if self.last.as_deref() != Some(msg.as_str()) {
            eprintln!("hydrangeaos-init: inode-cap: {msg}");
            self.last = Some(msg);
        }
    }
    fn ok(&mut self) {
        self.last = None;
    }
}

fn read_count(errs: &mut LogOnce) -> Option<u64> {
    match fs::read_to_string(INODE_NR) {
        Ok(text) => match parse_first_field(&text) {
            Some(n) => {
                errs.ok();
                Some(n)
            }
            None => {
                errs.fail(format!("unparsable {INODE_NR}: {:?}", text.trim()));
                None
            }
        },
        Err(err) => {
            errs.fail(format!("read {INODE_NR}: {err}"));
            None
        }
    }
}

fn drop_caches() -> std::io::Result<()> {
    let mut f = fs::OpenOptions::new().write(true).open(DROP_CACHES)?;
    f.write_all(b"2\n")
}

fn read_file_cap(errs: &mut LogOnce) -> Option<u64> {
    match fs::read_to_string(CAP_FILE) {
        Ok(text) => match parse_first_field(&text) {
            Some(n) => {
                errs.ok();
                Some(n)
            }
            None => {
                errs.fail(format!("ignoring unparsable {CAP_FILE}: {:?}", text.trim()));
                None
            }
        },
        // Absent is the normal case.
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            errs.ok();
            None
        }
        Err(err) => {
            errs.fail(format!("read {CAP_FILE}: {err}"));
            None
        }
    }
}

fn run() {
    let start = Instant::now();
    let cmdline_cap = fs::read_to_string(CMDLINE).ok().and_then(|c| parse_cmdline(&c));
    let mut state = State::new();
    let (mut count_errs, mut drop_errs, mut cap_errs) =
        (LogOnce::default(), LogOnce::default(), LogOnce::default());
    let mut announced: Option<u64> = None;

    loop {
        let cap = resolve_cap(cmdline_cap, read_file_cap(&mut cap_errs));
        if announced != Some(cap) {
            let source = if cmdline_cap.is_some() { "cmdline" } else { "file/default" };
            if cap == 0 {
                eprintln!("hydrangeaos-init: inode-cap: disabled (cap 0, from {source})");
            } else {
                eprintln!("hydrangeaos-init: inode-cap: watching, cap {cap} (from {source})");
            }
            announced = Some(cap);
        }

        if cap > 0 {
            if let Some(before) = read_count(&mut count_errs) {
                if decide(cap, before, start.elapsed(), &state) == Decision::Drop {
                    match drop_caches() {
                        Ok(()) => {
                            drop_errs.ok();
                            let after = read_count(&mut count_errs).unwrap_or(before);
                            let outcome = record_drop(cap, after, start.elapsed(), &mut state);
                            eprintln!(
                                "hydrangeaos-init: inode-cap: dropped {before} -> {after} (cap {cap})"
                            );
                            if outcome.warn {
                                eprintln!(
                                    "hydrangeaos-init: inode-cap: warning: {after} inodes remain after drop, above half the cap {cap}; backing off to {}s",
                                    BACKOFF.as_secs()
                                );
                            }
                        }
                        Err(err) => {
                            drop_errs.fail(format!("write {DROP_CACHES}: {err}"));
                            // Count the failed attempt so the retry honours the cooldown.
                            state.last_drop = Some(start.elapsed());
                        }
                    }
                }
            }
        }
        std::thread::sleep(POLL);
    }
}

/// Start the watcher. Failure to start a thread is logged and ignored.
pub fn spawn() {
    let result = std::thread::Builder::new().name("inode-cap".into()).spawn(|| {
        // Never let a bug here take PID 1 with it: restart the loop after a panic.
        loop {
            if std::panic::catch_unwind(run).is_err() {
                eprintln!("hydrangeaos-init: inode-cap: watcher panicked; restarting");
                std::thread::sleep(Duration::from_secs(5));
            }
        }
    });
    if let Err(err) = result {
        eprintln!("hydrangeaos-init: inode-cap: cannot start watcher: {err}");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn s(n: u64) -> Duration {
        Duration::from_secs(n)
    }

    #[test]
    fn idle_at_or_below_cap_and_when_disabled() {
        let st = State::new();
        assert_eq!(decide(1000, 1000, s(0), &st), Decision::Idle);
        assert_eq!(decide(1000, 10, s(1), &st), Decision::Idle);
        assert_eq!(decide(0, 1_000_000, s(2), &st), Decision::Idle);
    }

    #[test]
    fn drops_above_cap_and_respects_cooldown() {
        let mut st = State::new();
        assert_eq!(decide(1000, 1001, s(0), &st), Decision::Drop);
        record_drop(1000, 100, s(0), &mut st);
        // Above the cap again, but the 5 s cooldown has not elapsed.
        assert_eq!(decide(1000, 5000, s(1), &st), Decision::Idle);
        assert_eq!(decide(1000, 5000, s(4), &st), Decision::Idle);
        assert_eq!(decide(1000, 5000, s(5), &st), Decision::Drop);
    }

    #[test]
    fn a_drop_needs_a_rise_back_above_the_cap() {
        let mut st = State::new();
        assert_eq!(decide(1000, 2000, s(0), &st), Decision::Drop);
        record_drop(1000, 100, s(0), &mut st);
        // Cooldown long elapsed, but the count sits at or below the cap: no drop.
        assert_eq!(decide(1000, 900, s(30), &st), Decision::Idle);
        assert_eq!(decide(1000, 1000, s(31), &st), Decision::Idle);
        // Risen back above the cap: drop.
        assert_eq!(decide(1000, 1001, s(32), &st), Decision::Drop);
    }

    #[test]
    fn hard_floor_applies_even_with_a_zero_cooldown() {
        let mut st = State::new();
        record_drop(1000, 100, s(10), &mut st);
        st.cooldown = Duration::ZERO;
        assert_eq!(decide(1000, 5000, s(11), &st), Decision::Idle);
        assert_eq!(decide(1000, 5000, Duration::from_millis(11_999), &st), Decision::Idle);
        assert_eq!(decide(1000, 5000, s(12), &st), Decision::Drop);
    }

    #[test]
    fn ineffective_drop_warns_once_and_backs_off() {
        let mut st = State::new();
        // After-count 600 of cap 1000 is above 50%.
        let first = record_drop(1000, 600, s(0), &mut st);
        assert!(first.warn);
        assert_eq!(st.cooldown, BACKOFF);
        // Still above the cap the whole time: retried only after the 10 s backoff, not 5 s.
        assert_eq!(decide(1000, 1500, s(9), &st), Decision::Idle);
        assert_eq!(decide(1000, 1500, s(10), &st), Decision::Drop);
        // A second ineffective drop does not warn again.
        let second = record_drop(1000, 700, s(10), &mut st);
        assert!(!second.warn);
        // An effective drop restores the normal cooldown and re-enables the warning.
        let third = record_drop(1000, 400, s(20), &mut st);
        assert!(!third.warn);
        assert_eq!(st.cooldown, COOLDOWN);
        let fourth = record_drop(1000, 900, s(30), &mut st);
        assert!(fourth.warn);
    }

    #[test]
    fn exactly_half_the_cap_is_effective() {
        let mut st = State::new();
        assert!(!record_drop(1000, 500, s(0), &mut st).warn);
        assert_eq!(st.cooldown, COOLDOWN);
        assert!(record_drop(1000, 501, s(10), &mut st).warn);
        assert_eq!(st.cooldown, BACKOFF);
    }

    #[test]
    fn cmdline_parsing() {
        assert_eq!(parse_cmdline("console=hvc0 hydrangeaos.inode_cap=4096 quiet"), Some(4096));
        assert_eq!(parse_cmdline("hydrangeaos.inode_cap=0"), Some(0));
        assert_eq!(parse_cmdline("hydrangeaos.inode_cap=1 hydrangeaos.inode_cap=2"), Some(2));
        assert_eq!(parse_cmdline("hydrangeaos.inode_cap=abc"), None);
        assert_eq!(parse_cmdline("xhydrangeaos.inode_cap=5 other=1"), None);
        assert_eq!(parse_cmdline(""), None);
    }

    #[test]
    fn inode_nr_and_cap_file_parsing() {
        assert_eq!(parse_first_field("203956\t1234\n"), Some(203_956));
        assert_eq!(parse_first_field("16384\n"), Some(16_384));
        assert_eq!(parse_first_field("  7  8"), Some(7));
        assert_eq!(parse_first_field(""), None);
        assert_eq!(parse_first_field("nope"), None);
    }

    #[test]
    fn cap_precedence() {
        assert_eq!(resolve_cap(Some(1), Some(2)), 1);
        assert_eq!(resolve_cap(None, Some(2)), 2);
        assert_eq!(resolve_cap(None, None), DEFAULT_CAP);
        assert_eq!(resolve_cap(Some(0), Some(2)), 0);
    }
}
