//! nash-observe — the observation layer for nash (docs/NASH.md §4–§6).
//!
//! Implements the allow-all [`brush_core::gate::Gate`], the shell-batch event
//! model, near-live batching (200 events / 500 ms / exit), and the transport
//! chain: HTTP over a unix socket (`NUCLEIC_SHELL_SOCKET`), then HTTP over TCP
//! (`NUCLEIC_SHELL_HOOK_URL`), then a JSONL disk spool (`NUCLEIC_SHELL_SPOOL`).
//!
//! Failure doctrine (docs/NASH.md §5.5): nothing in this crate may affect a
//! command's outcome. Hook bodies are panic-caught, the event channel drops
//! (with a `dropped` counter) rather than blocks, and transport is
//! fire-and-forget with short timeouts and spool fallback.

use std::collections::HashMap;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc;
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde::Serialize;

const FLUSH_MAX_EVENTS: usize = 200;
const FLUSH_MAX_AGE: Duration = Duration::from_millis(500);
const CHANNEL_BOUND: usize = 4096;
/// How long a command must have been running before nash announces it as still in flight
/// (docs/NASH.md §5.1). Everything shorter is reported once, on exit: a shell that emitted a
/// start event for every `echo` would double the exec traffic to say "running" about commands
/// that were already over before the batch carrying it was flushed.
const ANNOUNCE_AFTER: Duration = Duration::from_millis(400);
/// How often the flusher re-checks for a command that has crossed `ANNOUNCE_AFTER`. Only ticks
/// while an un-announced command is actually in flight; an idle shell parks as it always did.
const ANNOUNCE_TICK: Duration = Duration::from_millis(250);
const IO_TIMEOUT: Duration = Duration::from_millis(1500);
const EXIT_FLUSH_TIMEOUT: Duration = Duration::from_millis(2000);
/// Per-redirection / per-cmdsub preview cap in bytes (docs/NASH.md §5.4).
const PREVIEW_CAP: usize = 64 * 1024;

// ---------------------------------------------------------------------------
// Event model (docs/NASH.md §6.1)
// ---------------------------------------------------------------------------

#[derive(Serialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
enum Event {
    /// A command that has been running longer than [`ANNOUNCE_AFTER`] and has not returned
    /// (docs/NASH.md §5.1). Emitted at most once per command, from the flusher's sweep rather
    /// than the gate, so a short command costs no extra event. `token` is the gate token the
    /// matching [`Event::Exec`] carries, which is what lets a host retire the in-flight row
    /// instead of showing the command twice.
    #[serde(rename = "exec-start", rename_all = "camelCase")]
    ExecStart {
        seq: u64,
        ts: u64,
        token: u64,
        /// How long the command had *already* been running when this went out. A host that showed
        /// elapsed time from the moment it heard about the command would under-report it by the
        /// announce threshold plus however long the batch sat in the flusher; this is what lets
        /// the row count from when the command actually started.
        elapsed_ms: u64,
        argv: Vec<String>,
        cwd: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        pipeline: Option<PipelineRef>,
    },
    #[serde(rename = "exec", rename_all = "camelCase")]
    Exec {
        seq: u64,
        ts: u64,
        /// The gate token this command ran under — the join key for the `exec-start` that may
        /// have announced it (see [`Event::ExecStart`]). Always present; a command that returned
        /// before `ANNOUNCE_AFTER` simply has no start event to join.
        token: u64,
        argv: Vec<String>,
        cwd: String,
        exit_code: i32,
        duration_ms: u64,
        /// Present only for a command running as a stage of `a | b | c`; omitted
        /// otherwise so a standalone command's event keeps its old shape.
        #[serde(skip_serializing_if = "Option::is_none")]
        pipeline: Option<PipelineRef>,
    },
    #[serde(rename = "cd", rename_all = "camelCase")]
    Cd { seq: u64, ts: u64, from: String, to: String },
    #[serde(rename = "export", rename_all = "camelCase")]
    Export {
        seq: u64,
        ts: u64,
        op: String,
        names: Vec<String>,
    },
    #[serde(rename = "fallback", rename_all = "camelCase")]
    Fallback {
        seq: u64,
        ts: u64,
        reason: String,
        input: String,
    },
    #[serde(rename = "redirect", rename_all = "camelCase")]
    Redirect {
        seq: u64,
        ts: u64,
        cmd_seq: u64,
        op: String,
        fd: u32,
        target: Option<String>,
        bytes: u64,
        truncated: bool,
        hash: String,
        preview_b64: String,
    },
    #[serde(rename = "cmdsub", rename_all = "camelCase")]
    Cmdsub {
        seq: u64,
        ts: u64,
        bytes: u64,
        truncated: bool,
        hash: String,
        preview_b64: String,
    },
    #[serde(rename = "pipe", rename_all = "camelCase")]
    Pipe {
        seq: u64,
        ts: u64,
        pipeline_id: u64,
        from_index: u64,
        to_index: u64,
        /// The commands either side of this link, as written — brush-core renders them from the
        /// AST at spawn, so they name a compound stage correctly and arrive with the very first
        /// link rather than waiting on the stages to exit.
        from_text: String,
        to_text: String,
        bytes: u64,
        truncated: bool,
        hash: String,
        preview_b64: String,
    },
    #[serde(rename = "dropped", rename_all = "camelCase")]
    Dropped { seq: u64, ts: u64, count: u64 },
    /// An operator lever nash was asked to act on (docs/NASH.md §4.3). `action` is
    /// `ignored` for a lever that arrived through the environment — the channel the
    /// observed process controls, which nash refuses — and `honored` for one the
    /// trusted policy file set. Either way it becomes a feed row, so a shell going
    /// dark is a visible event rather than an absence of events.
    #[serde(rename = "policy", rename_all = "camelCase")]
    Policy {
        seq: u64,
        ts: u64,
        lever: String,
        value: String,
        action: String,
        note: String,
    },
}

/// The pipeline stage an exec event belongs to (docs/NASH.md §5.1). `id` is the same
/// counter the `pipe` events carry, so the host can name the commands either side of
/// a link instead of showing bare stage indices.
#[derive(Serialize, Clone, Copy)]
#[serde(rename_all = "camelCase")]
struct PipelineRef {
    id: u64,
    index: u64,
    len: u64,
}

impl From<brush_core::gate::PipelineSlot> for PipelineRef {
    fn from(slot: brush_core::gate::PipelineSlot) -> Self {
        Self {
            id: slot.id,
            index: slot.index as u64,
            len: slot.len as u64,
        }
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Batch<'a> {
    #[serde(rename = "type")]
    batch_type: &'static str,
    source: &'static str,
    session_id: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    environment_kind: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    environment_id: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    environment_label: Option<&'a str>,
    shell_id: &'a str,
    parent_shell: Option<&'a str>,
    events: &'a [Event],
}

// ---------------------------------------------------------------------------
// Config
// ---------------------------------------------------------------------------

struct Config {
    socket: Option<PathBuf>,
    hook_url: Option<HookUrl>,
    token: Option<String>,
    session_id: Option<String>,
    environment_kind: Option<String>,
    environment_id: Option<String>,
    environment_label: Option<String>,
    spool: Option<PathBuf>,
}

struct HookUrl {
    host: String,
    port: u16,
    path: String,
}

fn parse_hook_url(url: &str) -> Option<HookUrl> {
    let rest = url.strip_prefix("http://")?;
    let (authority, path) = match rest.find('/') {
        Some(idx) => (&rest[..idx], rest[idx..].to_string()),
        None => (rest, "/shell-event".to_string()),
    };
    let (host, port) = match authority.rsplit_once(':') {
        Some((h, p)) => (h.to_string(), p.parse().ok()?),
        None => (authority.to_string(), 80),
    };
    Some(HookUrl { host, port, path })
}

impl Config {
    /// Read transport config from the environment.
    ///
    /// `require_observation` comes from the trusted policy file (docs/NASH.md §4.3) and
    /// closes the quietest bypass there was: `NUCLEIC_SHELL_CAPTURE=off`, or simply
    /// `env -u NUCLEIC_SHELL_HOOK_URL …`, used to leave nash running as an ordinary
    /// shell that reported nothing — no fallback event, no trace, from a process that
    /// merely rewrote its own environment. Under the policy, `off` from the environment
    /// is refused and a missing transport falls back to `fallback_spool`, which the
    /// host's spool drain already collects. An operator who genuinely wants a surface
    /// silent turns the policy's `require_observation` off (or omits the file) rather
    /// than setting a variable the agent could have set for them.
    fn from_env(require_observation: bool, fallback_spool: &Path) -> Option<Self> {
        if std::env::var("NUCLEIC_SHELL_CAPTURE").as_deref() == Ok("off") && !require_observation {
            return None;
        }
        let socket = std::env::var_os("NUCLEIC_SHELL_SOCKET").map(PathBuf::from);
        let hook_url = std::env::var("NUCLEIC_SHELL_HOOK_URL")
            .ok()
            .and_then(|u| parse_hook_url(&u));
        let mut spool = std::env::var_os("NUCLEIC_SHELL_SPOOL").map(PathBuf::from);
        if socket.is_none() && hook_url.is_none() && spool.is_none() {
            if !require_observation {
                return None;
            }
            spool = Some(fallback_spool.to_path_buf());
        }
        Some(Self {
            socket,
            hook_url,
            token: std::env::var("NUCLEIC_HOOK_TOKEN").ok(),
            session_id: std::env::var("NUCLEIC_SESSION_ID").ok(),
            environment_kind: std::env::var("NUCLEIC_SHELL_ENVIRONMENT_KIND").ok(),
            environment_id: std::env::var("NUCLEIC_SHELL_ENVIRONMENT_ID").ok(),
            environment_label: std::env::var("NUCLEIC_SHELL_ENVIRONMENT_LABEL").ok(),
            spool,
        })
    }
}

// ---------------------------------------------------------------------------
// Observer state
// ---------------------------------------------------------------------------

enum Msg {
    Event(Event),
    FlushSync(mpsc::SyncSender<()>),
    /// A command just started, so the flusher must re-arm its timeout for the in-flight sweep
    /// (§5.1). Without it the thread stays parked on its idle wait — a shell whose only activity
    /// is one long command sends nothing to wake it, which is exactly the case being announced.
    /// Carries nothing and is never batched: a nudge, not an event.
    Wake,
}

struct PendingExec {
    argv: Vec<String>,
    cwd: PathBuf,
    started: Instant,
    redirects: Vec<brush_core::gate::RedirectRecord>,
    pipeline: Option<brush_core::gate::PipelineSlot>,
    /// Whether an [`Event::ExecStart`] has already gone out for this command. The sweep sets it
    /// so a command that outlives many ticks is announced exactly once.
    announced: bool,
}

struct Observer {
    tx: mpsc::SyncSender<Msg>,
    next_token: AtomicU64,
    next_seq: AtomicU64,
    dropped: AtomicU64,
    pending: Mutex<HashMap<u64, PendingExec>>,
}

static OBSERVER: OnceLock<Observer> = OnceLock::new();

impl Observer {
    fn seq(&self) -> u64 {
        self.next_seq.fetch_add(1, Ordering::Relaxed)
    }

    fn send(&self, event: Event) {
        match self.tx.try_send(Msg::Event(event)) {
            Ok(()) => {
                // Piggyback a dropped-counter event whenever capacity returns.
                let dropped = self.dropped.swap(0, Ordering::Relaxed);
                if dropped > 0 {
                    let _ = self.tx.try_send(Msg::Event(Event::Dropped {
                        seq: self.seq(),
                        ts: now_millis(),
                        count: dropped,
                    }));
                }
            }
            Err(_) => {
                self.dropped.fetch_add(1, Ordering::Relaxed);
            }
        }
    }
}

fn now_millis() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| u64::try_from(d.as_millis()).unwrap_or(0))
        .unwrap_or(0)
}

// --- data-flow capture helpers (docs/NASH.md §5.2–5.4) ---------------------

const B64: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

/// Standard base64 (no external crate — the transport is a hand-rolled HTTP client).
fn b64(input: &[u8]) -> String {
    let mut out = String::with_capacity(input.len().div_ceil(3) * 4);
    for chunk in input.chunks(3) {
        let b = [
            chunk[0],
            *chunk.get(1).unwrap_or(&0),
            *chunk.get(2).unwrap_or(&0),
        ];
        let n = (u32::from(b[0]) << 16) | (u32::from(b[1]) << 8) | u32::from(b[2]);
        out.push(B64[((n >> 18) & 63) as usize] as char);
        out.push(B64[((n >> 12) & 63) as usize] as char);
        out.push(if chunk.len() > 1 { B64[((n >> 6) & 63) as usize] as char } else { '=' });
        out.push(if chunk.len() > 2 { B64[(n & 63) as usize] as char } else { '=' });
    }
    out
}

/// 64-bit FNV-1a, hex — a cheap content fingerprint for the full (uncapped) data.
fn fnv1a_hex(input: &[u8]) -> String {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for &byte in input {
        h ^= u64::from(byte);
        h = h.wrapping_mul(0x0000_0100_0000_01b3);
    }
    format!("{h:016x}")
}

/// Redact obvious credential shapes from a preview before it leaves the guest
/// (docs/NASH.md §5.4). Best-effort pattern masking on whitespace-delimited tokens.
fn redact(text: &str) -> String {
    text.split_inclusive(|c: char| c.is_whitespace())
        .map(|tok| {
            let (word, trailer) = match tok.char_indices().rev().find(|(_, c)| !c.is_whitespace()) {
                Some((i, c)) => tok.split_at(i + c.len_utf8()),
                None => return tok.to_string(),
            };
            if looks_secret(word) {
                format!("«redacted»{trailer}")
            } else {
                tok.to_string()
            }
        })
        .collect()
}

fn looks_secret(word: &str) -> bool {
    // `…` is trimmed alongside the quoting because brush-core appends it when it caps a pipeline
    // stage label (docs/NASH.md §5.3). Glued onto the final token with no separator, it otherwise
    // failed the charset test below and walked a truncated credential straight past the entropy
    // branch — a secret that happened to straddle the cap left the guest in the clear.
    let w = word.trim_matches(|c: char| c == '"' || c == '\'' || c == ',' || c == '…');
    // Common token prefixes (GitHub PATs, Slack, Stripe, AWS, OpenAI/Anthropic, …).
    const PREFIXES: [&str; 10] =
        ["ghp_", "gho_", "ghs_", "github_pat_", "xoxb-", "xoxp-", "sk-", "AKIA", "ASIA", "AIza"];
    if PREFIXES.iter().any(|p| w.starts_with(p)) && w.len() >= 12 {
        return true;
    }
    // Long high-entropy-ish blobs (base64/hex secrets).
    if w.len() >= 32
        && w.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '+' | '/' | '=' | '_' | '-'))
        && w.chars().any(|c| c.is_ascii_digit())
        && w.chars().any(|c| c.is_ascii_alphabetic())
    {
        return true;
    }
    false
}

/// The captured (bytes-total, capped-preview, truncated) for one redirect record.
fn read_back(record: &brush_core::gate::RedirectRecord) -> Option<(u64, Vec<u8>, bool)> {
    use brush_core::gate::RedirectReadback;
    if let Some(inline) = &record.inline {
        let full = inline.as_bytes();
        let capped = full.len().min(PREVIEW_CAP);
        return Some((full.len() as u64, full[..capped].to_vec(), full.len() > capped));
    }
    let path = record.path.as_ref()?;
    // Only read back regular files; skip /dev/null, ttys, fifos, sockets, devices.
    let meta = std::fs::metadata(path).ok()?;
    if !meta.is_file() {
        return None;
    }
    let size = meta.len();
    let (offset, total) = match record.readback {
        RedirectReadback::Append => (record.size_before, size.saturating_sub(record.size_before)),
        RedirectReadback::Truncate | RedirectReadback::Input => (0, size),
        RedirectReadback::Inline => return None,
    };
    let mut file = std::fs::File::open(path).ok()?;
    if offset > 0 {
        use std::io::Seek;
        file.seek(std::io::SeekFrom::Start(offset)).ok()?;
    }
    let want = usize::try_from(total.min(PREVIEW_CAP as u64)).unwrap_or(0);
    let mut buf = vec![0u8; want];
    let n = std::io::Read::read(&mut file, &mut buf).unwrap_or(0);
    buf.truncate(n);
    Some((total, buf, total > n as u64))
}

/// Resolve a redirection target against the directory its command ran in, so the
/// reported path is meaningful to a host that never saw that cwd. Purely lexical
/// (`.`/`..` collapsed, no symlink resolution, no filesystem access): the target of a
/// truncating write may not exist yet, and observation must never stat its way into a
/// slow or hanging path.
fn absolute_path(path: &Path, cwd: &Path) -> PathBuf {
    let joined = if path.is_absolute() {
        path.to_path_buf()
    } else {
        cwd.join(path)
    };
    let mut out = PathBuf::new();
    for component in joined.components() {
        match component {
            std::path::Component::CurDir => {}
            std::path::Component::ParentDir => {
                out.pop();
            }
            other => out.push(other.as_os_str()),
        }
    }
    out
}

/// Build a preview string (redacted, base64) from captured bytes. Binary data is
/// previewed as a hex head rather than mangled UTF-8.
fn preview_b64(data: &[u8]) -> String {
    let looks_text = std::str::from_utf8(data).is_ok();
    if looks_text {
        // SAFETY-adjacent: validated above.
        let redacted = redact(&String::from_utf8_lossy(data));
        b64(redacted.as_bytes())
    } else {
        let hex: String = data.iter().take(1024).map(|b| format!("{b:02x}")).collect();
        b64(format!("<binary> {hex}").as_bytes())
    }
}

// ---------------------------------------------------------------------------
// Gate implementation (allow-all; docs/NASH.md §4.2)
// ---------------------------------------------------------------------------

struct RecordingGate;

impl brush_core::gate::Gate for RecordingGate {
    fn on_exec(&self, ev: brush_core::gate::ExecStart) -> brush_core::gate::Verdict {
        let token = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            let obs = OBSERVER.get()?;
            let token = obs.next_token.fetch_add(1, Ordering::Relaxed);
            if let Ok(mut pending) = obs.pending.lock() {
                pending.insert(
                    token,
                    PendingExec {
                        argv: ev.argv,
                        cwd: ev.cwd,
                        started: Instant::now(),
                        redirects: ev.redirects,
                        pipeline: ev.pipeline,
                        announced: false,
                    },
                );
            }
            // Best-effort by design: a dropped nudge (full channel) costs at most a late
            // announcement, and a full channel means events are flowing anyway — which wakes the
            // flusher just the same.
            let _ = obs.tx.try_send(Msg::Wake);
            Some(token)
        }))
        .ok()
        .flatten()
        .unwrap_or(0);
        brush_core::gate::Verdict::Allow(token)
    }

    fn on_exit(&self, token: u64, ev: brush_core::gate::ExecEnd) {
        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            let Some(obs) = OBSERVER.get() else { return };
            let Some(pending) = obs.pending.lock().ok().and_then(|mut p| p.remove(&token))
            else {
                return;
            };
            let ts = now_millis();
            let cwd_str = pending.cwd.to_string_lossy().into_owned();

            // Derived, names-only state-change events (docs/NASH.md §5.3–5.4).
            match pending.argv.first().map(String::as_str) {
                Some("cd") if ev.exit_code == 0 => {
                    let to = pending
                        .argv
                        .get(1)
                        .map_or_else(|| "~".to_string(), Clone::clone);
                    obs.send(Event::Cd {
                        seq: obs.seq(),
                        ts,
                        from: cwd_str.clone(),
                        to,
                    });
                }
                Some(op @ ("export" | "declare" | "typeset" | "unset" | "readonly" | "local"))
                    if ev.exit_code == 0 =>
                {
                    let names: Vec<String> = pending
                        .argv
                        .iter()
                        .skip(1)
                        .filter(|a| !a.starts_with('-'))
                        .map(|a| a.split('=').next().unwrap_or(a).to_string())
                        .collect();
                    if !names.is_empty() {
                        obs.send(Event::Export {
                            seq: obs.seq(),
                            ts,
                            op: op.to_string(),
                            names,
                        });
                    }
                }
                _ => {}
            }

            let exec_seq = obs.seq();
            obs.send(Event::Exec {
                seq: exec_seq,
                ts,
                token,
                argv: pending.argv,
                cwd: cwd_str,
                exit_code: ev.exit_code,
                duration_ms: u64::try_from(pending.started.elapsed().as_millis()).unwrap_or(0),
                pipeline: pending.pipeline.map(PipelineRef::from),
            });

            // Data-flow read-back for this command's redirects (docs/NASH.md §5.2).
            for record in &pending.redirects {
                // The host resolves a redirect target against the session's worktree to decide
                // which file was edited (and which lock that is), so report the path absolutely:
                // `> out.txt` is only meaningful next to the directory the command ran in, and the
                // redirect event — unlike `exec` — carries no cwd of its own.
                let target = record
                    .path
                    .as_ref()
                    .map(|p| absolute_path(p, &pending.cwd).to_string_lossy().into_owned());
                let Some((total, data, truncated)) = read_back(record) else {
                    // Special file / unreadable — emit metadata only.
                    obs.send(Event::Redirect {
                        seq: obs.seq(),
                        ts,
                        cmd_seq: exec_seq,
                        op: record.op.clone(),
                        fd: record.fd,
                        target,
                        bytes: 0,
                        truncated: false,
                        hash: String::new(),
                        preview_b64: String::new(),
                    });
                    continue;
                };
                obs.send(Event::Redirect {
                    seq: obs.seq(),
                    ts,
                    cmd_seq: exec_seq,
                    op: record.op.clone(),
                    fd: record.fd,
                    target,
                    bytes: total,
                    truncated,
                    hash: fnv1a_hex(&data),
                    preview_b64: preview_b64(&data),
                });
            }
        }));
    }

    fn on_cmdsub(&self, output: &str) {
        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            let Some(obs) = OBSERVER.get() else { return };
            let full = output.as_bytes();
            let capped = full.len().min(PREVIEW_CAP);
            obs.send(Event::Cmdsub {
                seq: obs.seq(),
                ts: now_millis(),
                bytes: full.len() as u64,
                truncated: full.len() > capped,
                hash: fnv1a_hex(full),
                preview_b64: preview_b64(&full[..capped]),
            });
        }));
    }

    fn on_pipe(&self, ev: brush_core::gate::PipeEvent) {
        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            let Some(obs) = OBSERVER.get() else { return };
            let capped = ev.captured.len().min(PREVIEW_CAP);
            obs.send(Event::Pipe {
                seq: obs.seq(),
                ts: now_millis(),
                pipeline_id: ev.pipeline_id,
                from_index: ev.from_index as u64,
                to_index: ev.to_index as u64,
                // Stage text is source, so it can carry a literal credential the same way argv
                // can — every outbound string goes through the same masking (docs/NASH.md §5.4).
                from_text: redact(&ev.from_text),
                to_text: redact(&ev.to_text),
                bytes: ev.total_bytes,
                truncated: ev.truncated || ev.captured.len() > capped,
                // Hash over the captured prefix (the full stream isn't buffered).
                hash: fnv1a_hex(&ev.captured),
                preview_b64: preview_b64(&ev.captured[..capped]),
            });
        }));
    }
}

// ---------------------------------------------------------------------------
// Transport
// ---------------------------------------------------------------------------

/// Set once the host rejects our token; we stop posting and spool instead.
static UNAUTHORIZED: AtomicBool = AtomicBool::new(false);

fn http_request(path: &str, token: Option<&str>, body: &[u8]) -> Vec<u8> {
    let mut req = format!(
        "POST {path} HTTP/1.1\r\nHost: nucleic\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n",
        body.len()
    );
    if let Some(token) = token {
        req.push_str(&format!("Authorization: Bearer {token}\r\n"));
    }
    req.push_str("\r\n");
    let mut bytes = req.into_bytes();
    bytes.extend_from_slice(body);
    bytes
}

fn read_status<R: Read>(mut stream: R) -> Option<u16> {
    let mut buf = [0u8; 64];
    let n = stream.read(&mut buf).ok()?;
    let text = String::from_utf8_lossy(&buf[..n]);
    let status = text.split_whitespace().nth(1)?;
    status.parse().ok()
}

fn check_status(status: Option<u16>) -> Result<(), ()> {
    match status {
        Some(code) if (200..300).contains(&code) => Ok(()),
        Some(401) => {
            UNAUTHORIZED.store(true, Ordering::Relaxed);
            Err(())
        }
        // Treat unreadable/other responses as delivered-at-best-effort: the
        // host 202s known tokens, so anything else is not retryable.
        Some(_) | None => Err(()),
    }
}

fn post_unix(socket: &Path, token: Option<&str>, body: &[u8]) -> Result<(), ()> {
    let stream = std::os::unix::net::UnixStream::connect(socket).map_err(|_| ())?;
    let _ = stream.set_write_timeout(Some(IO_TIMEOUT));
    let _ = stream.set_read_timeout(Some(IO_TIMEOUT));
    let mut stream = stream;
    stream
        .write_all(&http_request("/shell-event", token, body))
        .map_err(|_| ())?;
    check_status(read_status(&mut stream))
}

fn post_tcp(url: &HookUrl, token: Option<&str>, body: &[u8]) -> Result<(), ()> {
    let addr = (url.host.as_str(), url.port);
    let stream = std::net::TcpStream::connect_timeout(
        &std::net::ToSocketAddrs::to_socket_addrs(&addr)
            .ok()
            .and_then(|mut a| a.next())
            .ok_or(())?,
        IO_TIMEOUT,
    )
    .map_err(|_| ())?;
    let _ = stream.set_write_timeout(Some(IO_TIMEOUT));
    let _ = stream.set_read_timeout(Some(IO_TIMEOUT));
    let mut stream = stream;
    stream
        .write_all(&http_request(&url.path, token, body))
        .map_err(|_| ())?;
    check_status(read_status(&mut stream))
}

fn spool(dir: &Path, shell_id: &str, body: &[u8]) {
    let _ = std::fs::create_dir_all(dir);
    let path = dir.join(format!("{shell_id}.jsonl"));
    if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(path) {
        let _ = f.write_all(body);
        let _ = f.write_all(b"\n");
    }
}

fn deliver(cfg: &Config, shell_id: &str, body: &[u8]) {
    let token = cfg.token.as_deref();
    if !UNAUTHORIZED.load(Ordering::Relaxed) {
        if let Some(socket) = &cfg.socket {
            if post_unix(socket, token, body).is_ok() {
                return;
            }
        }
        if let Some(url) = &cfg.hook_url {
            if post_tcp(url, token, body).is_ok() {
                return;
            }
        }
    }
    if let Some(dir) = &cfg.spool {
        spool(dir, shell_id, body);
    }
}

// ---------------------------------------------------------------------------
// Flusher thread
// ---------------------------------------------------------------------------

/// What one sweep of the pending map found: the commands to announce as still running, and
/// whether anything is still too young to announce (which is what keeps the flusher ticking).
struct Sweep {
    announce: Vec<Event>,
    waiting: bool,
}

/// Announce every command that has been in flight longer than [`ANNOUNCE_AFTER`] without
/// returning (docs/NASH.md §5.1).
///
/// Runs on the flusher thread, never on a command's own path, so a slow or contended sweep can
/// only delay an event — never a command. Events are returned rather than sent through the
/// channel the flusher is itself draining: pushing them straight into the outgoing buffer keeps
/// a start event ahead of the exit event it belongs to (a command whose `on_exit` has already
/// removed it from the map is no longer here to announce).
fn sweep_running() -> Sweep {
    let mut sweep = Sweep { announce: Vec::new(), waiting: false };
    let Some(obs) = OBSERVER.get() else { return sweep };
    let Ok(mut pending) = obs.pending.lock() else { return sweep };
    // Oldest first, so a batch that announces several commands at once still numbers them in the
    // order they started (a `HashMap` would otherwise hand them over in an arbitrary one).
    let mut ripe: Vec<u64> = pending
        .iter()
        .filter(|(_, exec)| !exec.announced)
        .filter_map(|(token, exec)| {
            if exec.started.elapsed() >= ANNOUNCE_AFTER {
                Some(*token)
            } else {
                sweep.waiting = true;
                None
            }
        })
        .collect();
    ripe.sort_unstable();
    for token in ripe {
        let Some(exec) = pending.get_mut(&token) else { continue };
        exec.announced = true;
        sweep.announce.push(Event::ExecStart {
            seq: obs.seq(),
            ts: now_millis(),
            token,
            elapsed_ms: u64::try_from(exec.started.elapsed().as_millis()).unwrap_or(0),
            argv: exec.argv.clone(),
            cwd: exec.cwd.to_string_lossy().into_owned(),
            pipeline: exec.pipeline.map(PipelineRef::from),
        });
    }
    sweep
}

fn flusher(cfg: Config, shell_id: String, parent_shell: Option<String>, rx: mpsc::Receiver<Msg>) {
    let mut buf: Vec<Event> = Vec::new();
    let mut first_at: Option<Instant> = None;

    let flush = |buf: &mut Vec<Event>| {
        if buf.is_empty() {
            return;
        }
        let batch = Batch {
            batch_type: "shell-batch",
            source: "nash",
            session_id: cfg.session_id.as_deref(),
            environment_kind: cfg.environment_kind.as_deref(),
            environment_id: cfg.environment_id.as_deref(),
            environment_label: cfg.environment_label.as_deref(),
            shell_id: &shell_id,
            parent_shell: parent_shell.as_deref(),
            events: buf,
        };
        if let Ok(body) = serde_json::to_vec(&batch) {
            deliver(&cfg, &shell_id, &body);
        }
        buf.clear();
    };

    loop {
        // Commands that have outlived `ANNOUNCE_AFTER` go out with (or ahead of) whatever else
        // is buffered, so a host learns about a long build while it is still building.
        let sweep = std::panic::catch_unwind(sweep_running)
            .unwrap_or(Sweep { announce: Vec::new(), waiting: false });
        if !sweep.announce.is_empty() {
            if buf.is_empty() {
                first_at = Some(Instant::now());
            }
            buf.extend(sweep.announce);
            if buf.len() >= FLUSH_MAX_EVENTS {
                flush(&mut buf);
                first_at = None;
            }
        }

        let flush_due = match first_at {
            Some(t) => FLUSH_MAX_AGE.saturating_sub(t.elapsed()),
            None => Duration::from_secs(3600),
        };
        // Tick only while something is in flight and not yet announced. Once every running
        // command has been announced — and whenever none is — the thread parks as it always did.
        // The tick shortens the *wait*, never the flush: waking early to re-sweep must not turn
        // the locked 500 ms batching cadence into a 250 ms one for every shell running a command.
        let ticking = sweep.waiting && ANNOUNCE_TICK < flush_due;
        match rx.recv_timeout(if ticking { ANNOUNCE_TICK } else { flush_due }) {
            Ok(Msg::Event(ev)) => {
                if buf.is_empty() {
                    first_at = Some(Instant::now());
                }
                buf.push(ev);
                if buf.len() >= FLUSH_MAX_EVENTS {
                    flush(&mut buf);
                    first_at = None;
                }
            }
            Ok(Msg::FlushSync(ack)) => {
                flush(&mut buf);
                first_at = None;
                let _ = ack.send(());
            }
            // Nothing to do but go round again: the sweep at the top of the loop is the work, and
            // the timeout it computes is the point of having been woken.
            Ok(Msg::Wake) => {}
            Err(mpsc::RecvTimeoutError::Timeout) => {
                // A tick is just "go re-sweep"; the batch is not due yet.
                if !ticking {
                    flush(&mut buf);
                    first_at = None;
                }
            }
            Err(mpsc::RecvTimeoutError::Disconnected) => {
                flush(&mut buf);
                return;
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

/// Reads `NUCLEIC_SHELL_*` config from the environment; when observation is
/// configured, installs the recording gate into brush-core and starts the
/// flusher thread. Returns whether observation is active.
///
/// `require_observation` / `fallback_spool` come from the trusted policy file
/// (docs/NASH.md §4.3): with it set, an environment that says "don't observe"
/// no longer wins, because that environment belongs to the observed process.
///
/// Also threads shell lineage: reads `NUCLEIC_SHELL_PARENT` as this shell's
/// parent and re-exports it as this shell's own id for child shells.
pub fn install_from_env(require_observation: bool, fallback_spool: &Path) -> bool {
    let Some(cfg) = Config::from_env(require_observation, fallback_spool) else {
        return false;
    };

    let shell_id = format!("{:x}-{:x}", std::process::id(), now_millis());
    let parent_shell = std::env::var("NUCLEIC_SHELL_PARENT").ok();
    // SAFETY: called from `main` before any other threads exist.
    unsafe { std::env::set_var("NUCLEIC_SHELL_PARENT", &shell_id) };

    let (tx, rx) = mpsc::sync_channel(CHANNEL_BOUND);
    let observer = Observer {
        tx,
        next_token: AtomicU64::new(1),
        next_seq: AtomicU64::new(1),
        dropped: AtomicU64::new(0),
        pending: Mutex::new(HashMap::new()),
    };
    if OBSERVER.set(observer).is_err() {
        return false;
    }

    std::thread::Builder::new()
        .name("nash-observe-flush".into())
        .spawn(move || flusher(cfg, shell_id, parent_shell, rx))
        .ok();

    brush_core::gate::set_gate(Box::new(RecordingGate));
    true
}

/// Flushes any buffered events, waiting up to a short deadline. Intended for
/// the process-exit hook; a no-op when observation is not installed.
pub fn flush_sync() {
    let Some(obs) = OBSERVER.get() else { return };
    let (ack_tx, ack_rx) = mpsc::sync_channel(1);
    if obs.tx.try_send(Msg::FlushSync(ack_tx)).is_ok() {
        let _ = ack_rx.recv_timeout(EXIT_FLUSH_TIMEOUT);
    }
}

/// Records an operator-lever event (docs/NASH.md §4.3): a lever nash refused to take
/// from the environment (`action: "ignored"`) or one the trusted policy set
/// (`action: "honored"`). Not flushed here — callers that are about to `exec` away
/// call [`flush_sync`] themselves, and the ordinary path flushes at exit.
pub fn report_policy(lever: &str, value: &str, action: &str, note: &str) {
    let Some(obs) = OBSERVER.get() else { return };
    obs.send(Event::Policy {
        seq: obs.seq(),
        ts: now_millis(),
        lever: lever.to_string(),
        // Bounded like any other agent-authored string on this path: the value is
        // whatever the command line put there.
        value: value.chars().take(512).collect(),
        action: action.to_string(),
        note: note.to_string(),
    });
}

/// Records a compat-fallback event (docs/NASH.md §4.1): nash is about to
/// re-exec the real bash because it could not handle `input`.
pub fn report_fallback(reason: &str, input: &str) {
    let Some(obs) = OBSERVER.get() else { return };
    let truncated: String = input.chars().take(4096).collect();
    obs.send(Event::Fallback {
        seq: obs.seq(),
        ts: now_millis(),
        reason: reason.to_string(),
        input: truncated,
    });
    flush_sync();
}
