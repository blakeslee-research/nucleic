//! The per-shell exec journal (docs/HYDRASHELL.md §5.7).
//!
//! Observation lives inside the shell process, and an exec event is only built when its command
//! returns, then batched for up to 500 ms. A shell that dies without running its exit flush —
//! `pkill -f` matching its own `-c` command line, `kill -KILL $PPID`, an OOM kill — took every
//! command it had not yet reported down with it, including the one that killed it. The signal
//! handler (`signals.rs`) covers the catchable deaths; this covers SIGKILL, which nothing in the
//! process can intercept.
//!
//! Each command's start (and later its exit) is appended to `<dir>/<shellId>.journal` *before* it
//! runs — one `write(2)` on the command's own path, no fsync: a killed process's writes are already
//! in the page cache, and this is not trying to survive the machine. Once the flusher has delivered
//! a command's event its lines are retired, so a live journal holds only what is in flight or not
//! yet reported. The next shell to start in the same session claims any journal whose shell is gone
//! and reports what it held, attributed to the dead shell.
//!
//! Same-uid limits apply, as everywhere in hydrashell: the agent can delete its own journal. Doing so
//! is itself a command, which this shell observes.

use std::collections::{BTreeMap, HashMap};
use std::fs::{File, OpenOptions};
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use serde::{Deserialize, Serialize};

use crate::PipelineRef;

const EXTENSION: &str = "journal";
/// Infix of a journal a starting shell has claimed for recovery: `<name>.journal.claimed-<pid>`.
const CLAIMED: &str = ".claimed-";
/// Most orphaned journals one starting shell recovers, so a pile of them cannot hold up the shell's
/// first flush (or its exit flush) for long; the rest wait for the next shell.
const MAX_RECOVER_PER_START: usize = 16;

/// The journal's first line: what a recovering shell needs to attribute the dead shell's events.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Header {
    pub pid: u32,
    pub shell_id: String,
    pub parent_shell: Option<String>,
    pub session_id: Option<String>,
    pub environment_kind: Option<String>,
    pub environment_id: Option<String>,
    pub environment_label: Option<String>,
}

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
#[serde(tag = "j")]
pub(crate) enum Line {
    #[serde(rename = "s", rename_all = "camelCase")]
    Start {
        token: u64,
        ts: u64,
        argv: Vec<String>,
        cwd: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        pipeline: Option<PipelineRef>,
    },
    #[serde(rename = "x", rename_all = "camelCase")]
    Exit { token: u64, exit_code: i32, duration_ms: u64 },
}

impl Line {
    fn token(&self) -> u64 {
        match self {
            Line::Start { token, .. } | Line::Exit { token, .. } => *token,
        }
    }
}

struct State {
    file: File,
    header: String,
    /// The serialized lines still owed to the host, by token.
    entries: BTreeMap<u64, Vec<String>>,
}

pub(crate) struct Journal {
    path: PathBuf,
    state: Mutex<State>,
}

impl Journal {
    /// Start this shell's journal in `dir`. `None` when the directory is unusable — journaling is
    /// best-effort like the rest of observation (§5.5), never a reason to fail a command.
    pub fn create(dir: &Path, header: &Header) -> Option<Self> {
        let header = serde_json::to_string(header).ok()?;
        let path = dir.join(format!("{}.{EXTENSION}", sanitize(&header_shell_id(&header)?)));
        let mut file = OpenOptions::new()
            .create_new(true)
            .append(true)
            .open(&path)
            .ok()?;
        file.write_all(format!("{header}\n").as_bytes()).ok()?;
        Some(Self {
            path,
            state: Mutex::new(State {
                file,
                header,
                entries: BTreeMap::new(),
            }),
        })
    }

    /// Append `line` — on the command's own path, so one write and nothing else.
    pub fn record(&self, line: &Line) {
        let Ok(text) = serde_json::to_string(line) else { return };
        let Ok(mut state) = self.state.lock() else { return };
        let _ = state.file.write_all(format!("{text}\n").as_bytes());
        state.entries.entry(line.token()).or_default().push(text);
    }

    /// Forget the commands whose events the host now has, rewriting the file only when that
    /// actually removed something. Runs on the flusher thread.
    pub fn retire(&self, tokens: &[u64]) {
        let Ok(mut state) = self.state.lock() else { return };
        let before = state.entries.len();
        for token in tokens {
            state.entries.remove(token);
        }
        if state.entries.len() == before {
            return;
        }
        let mut body = String::with_capacity(state.header.len() + 1);
        body.push_str(&state.header);
        body.push('\n');
        for line in state.entries.values().flatten() {
            body.push_str(line);
            body.push('\n');
        }
        // Opened for append, so after truncating, the write lands at offset 0 — and a `record`
        // racing this one waits on the lock rather than appending into the middle of it.
        if state.file.set_len(0).is_ok() {
            let _ = state.file.write_all(body.as_bytes());
        }
    }

    /// Whether every recorded command has been delivered.
    pub fn is_settled(&self) -> bool {
        self.state.lock().map(|s| s.entries.is_empty()).unwrap_or(false)
    }

    /// Remove the journal of a shell that is exiting with nothing left to report. A journal still
    /// owing events is left for the next shell to recover.
    pub fn remove_if_settled(&self) {
        if self.is_settled() {
            let _ = std::fs::remove_file(&self.path);
        }
    }

    #[cfg(test)]
    pub fn path(&self) -> &Path {
        &self.path
    }
}

/// What one dead shell's journal held.
#[derive(Debug, PartialEq)]
pub(crate) struct Orphan {
    pub header: Header,
    /// Starts in token order, each with its exit if the shell got that far.
    pub commands: Vec<(Line, Option<Line>)>,
}

/// A journal claimed for recovery. Dropping it without [`Claim::release`] puts it back for a
/// later shell; [`Claim::done`] deletes it once its events are delivered.
pub(crate) struct Claim {
    claimed: PathBuf,
    original: PathBuf,
    delivered: bool,
    pub orphan: Orphan,
}

impl Claim {
    pub fn done(mut self) {
        let _ = std::fs::remove_file(&self.claimed);
        self.delivered = true;
    }

    pub fn release(self) {
        drop(self);
    }
}

impl Drop for Claim {
    fn drop(&mut self) {
        if !self.delivered {
            let _ = std::fs::rename(&self.claimed, &self.original);
        }
    }
}

/// Claim the journals in `dir` left by dead shells of `session_id`, oldest name first. A claim is
/// a rename, so two shells starting at once cannot both report the same journal. Journals of other
/// sessions are left alone: their own session's next shell reports them under its own token.
pub(crate) fn claim_orphans(
    dir: &Path,
    session_id: Option<&str>,
    own_shell_id: &str,
    alive: impl Fn(u32) -> bool,
) -> Vec<Claim> {
    let Ok(entries) = std::fs::read_dir(dir) else { return Vec::new() };
    let mut names: Vec<String> = entries
        .filter_map(|e| e.ok()?.file_name().into_string().ok())
        .collect();
    names.sort();
    let mut claims = Vec::new();
    for name in names {
        if claims.len() >= MAX_RECOVER_PER_START {
            break;
        }
        // A claim whose claimer died mid-recovery is an orphan again.
        let original_name = match name.split_once(CLAIMED) {
            Some((base, claimer)) => {
                match claimer.parse::<u32>() {
                    Ok(pid) if !alive(pid) => base.to_string(),
                    _ => continue,
                }
            }
            None => name.clone(),
        };
        if !original_name.ends_with(&format!(".{EXTENSION}")) {
            continue;
        }
        let path = dir.join(&name);
        let Some(header) = read_header(&path) else { continue };
        if header.shell_id == own_shell_id
            || header.session_id.as_deref() != session_id
            || alive(header.pid)
        {
            continue;
        }
        let original = dir.join(&original_name);
        let claimed = dir.join(format!("{original_name}{CLAIMED}{}", std::process::id()));
        if std::fs::rename(&path, &claimed).is_err() {
            continue; // someone else claimed it first, or it is not ours to move
        }
        match read_orphan(&claimed) {
            Some(orphan) => claims.push(Claim { claimed, original, delivered: false, orphan }),
            None => {
                // Unreadable after all; nothing recoverable in it.
                let _ = std::fs::remove_file(&claimed);
            }
        }
    }
    claims
}

/// Whether `pid` names a live process. `EPERM` means it exists under another uid.
pub(crate) fn pid_alive(pid: u32) -> bool {
    let Ok(pid) = libc::pid_t::try_from(pid) else { return false };
    if pid <= 0 {
        return false;
    }
    // SAFETY: signal 0 performs only the existence and permission check.
    if unsafe { libc::kill(pid, 0) } == 0 {
        return true;
    }
    std::io::Error::last_os_error().raw_os_error() == Some(libc::EPERM)
}

fn read_header(path: &Path) -> Option<Header> {
    let mut first = String::new();
    BufReader::new(File::open(path).ok()?).read_line(&mut first).ok()?;
    serde_json::from_str(first.trim_end()).ok()
}

fn read_orphan(path: &Path) -> Option<Orphan> {
    let mut lines = BufReader::new(File::open(path).ok()?).lines();
    let header: Header = serde_json::from_str(&lines.next()?.ok()?).ok()?;
    let mut starts: BTreeMap<u64, Line> = BTreeMap::new();
    let mut exits: HashMap<u64, Line> = HashMap::new();
    // A torn last line (the shell died mid-write) fails to parse and is skipped.
    for line in lines.map_while(Result::ok) {
        match serde_json::from_str::<Line>(&line) {
            Ok(start @ Line::Start { .. }) => {
                starts.entry(start.token()).or_insert(start);
            }
            Ok(exit @ Line::Exit { .. }) => {
                exits.insert(exit.token(), exit);
            }
            Err(_) => {}
        }
    }
    let commands = starts
        .into_iter()
        .map(|(token, start)| (start, exits.remove(&token)))
        .collect();
    Some(Orphan { header, commands })
}

fn header_shell_id(header_json: &str) -> Option<String> {
    serde_json::from_str::<Header>(header_json).ok().map(|h| h.shell_id)
}

/// Shell ids are `<hex>-<hex>`; anything else is not allowed to steer the file name.
fn sanitize(id: &str) -> String {
    id.chars()
        .map(|c| if c.is_ascii_alphanumeric() || c == '-' { c } else { '_' })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("hydrashell-journal-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn header(pid: u32, shell: &str, session: &str) -> Header {
        Header {
            pid,
            shell_id: shell.to_string(),
            parent_shell: None,
            session_id: Some(session.to_string()),
            environment_kind: Some("agent".to_string()),
            environment_id: None,
            environment_label: None,
        }
    }

    fn start(token: u64, cmd: &str) -> Line {
        Line::Start {
            token,
            ts: 1,
            argv: vec![cmd.to_string()],
            cwd: "/w".to_string(),
            pipeline: None,
        }
    }

    /// A delivered command leaves the journal; one still owed stays, with its exit if it had one.
    #[test]
    fn retire_keeps_only_what_is_owed() {
        let dir = scratch("retire");
        let journal = Journal::create(&dir, &header(1, "a-1", "s")).unwrap();
        journal.record(&start(1, "true"));
        journal.record(&Line::Exit { token: 1, exit_code: 0, duration_ms: 2 });
        journal.record(&start(2, "curl"));
        journal.record(&Line::Exit { token: 2, exit_code: 0, duration_ms: 9 });
        journal.record(&start(3, "pkill"));
        journal.retire(&[1]);
        assert!(!journal.is_settled());

        let orphan = read_orphan(journal.path()).unwrap();
        assert_eq!(orphan.commands.len(), 2);
        assert_eq!(orphan.commands[0].0, start(2, "curl"));
        assert_eq!(
            orphan.commands[0].1,
            Some(Line::Exit { token: 2, exit_code: 0, duration_ms: 9 })
        );
        assert_eq!(orphan.commands[1], (start(3, "pkill"), None));

        journal.retire(&[2, 3]);
        assert!(journal.is_settled());
        journal.remove_if_settled();
        assert!(!journal.path().exists());
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Only a dead shell of the same session is claimed; a claim is exclusive, and releasing it
    /// puts the journal back for a later shell.
    #[test]
    fn claims_only_dead_shells_of_this_session() {
        let dir = scratch("claim");
        for (pid, shell, session) in [(10, "a-10", "s"), (11, "a-11", "s"), (12, "a-12", "other")] {
            let journal = Journal::create(&dir, &header(pid, shell, session)).unwrap();
            journal.record(&start(1, "sleep"));
        }
        // Shell 11 is still running; so are we, which is what makes our claim exclusive.
        let alive = |pid: u32| pid == 11 || pid == std::process::id();
        let claims = claim_orphans(&dir, Some("s"), "me-1", alive);
        assert_eq!(claims.len(), 1);
        assert_eq!(claims[0].orphan.header.shell_id, "a-10");
        assert_eq!(claims[0].orphan.commands, vec![(start(1, "sleep"), None)]);
        // Claimed by a live process (us), so no one else can take it meanwhile.
        assert!(claim_orphans(&dir, Some("s"), "me-2", alive).is_empty());

        claims.into_iter().for_each(Claim::release);
        let again = claim_orphans(&dir, Some("s"), "me-3", alive);
        assert_eq!(again.len(), 1);
        again.into_iter().for_each(Claim::done);
        assert!(claim_orphans(&dir, Some("s"), "me-4", alive).is_empty());
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// A shell killed mid-write leaves a torn last line, which is skipped rather than fatal.
    #[test]
    fn torn_last_line_is_skipped() {
        let dir = scratch("torn");
        let journal = Journal::create(&dir, &header(20, "a-20", "s")).unwrap();
        journal.record(&start(1, "ls"));
        let path = journal.path().to_path_buf();
        drop(journal);
        let mut f = OpenOptions::new().append(true).open(&path).unwrap();
        f.write_all(b"{\"j\":\"s\",\"token\":2,\"ar").unwrap();
        let orphan = read_orphan(&path).unwrap();
        assert_eq!(orphan.commands, vec![(start(1, "ls"), None)]);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn this_process_is_alive() {
        assert!(pid_alive(std::process::id()));
        assert!(!pid_alive(0));
    }
}
