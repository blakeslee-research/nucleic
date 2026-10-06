//! Report-then-die for the catchable fatal signals (docs/HYDRASHELL.md §5.7).
//!
//! A shell killed by `SIGTERM` (what `pkill`/`kill` send by default) or `SIGHUP` used to die with
//! up to 500 ms of finished commands still batched and every in-flight command unreported —
//! including the very command that killed it. This installs a handler that does the only
//! async-signal-safe thing it can, a one-byte `write(2)` to a self-pipe; a watcher thread wakes,
//! runs the caller's report (drain in-flight commands, flush), then restores the default
//! disposition and re-raises, so the parent still sees a death by that signal.
//!
//! `SIGINT` is deliberately left alone: brush (tokio) owns it for job control and Ctrl-C, and an
//! agent's own interrupt arrives as `SIGTERM`/`SIGKILL` anyway. `SIGKILL` is the journal's job.
//! A signal that was *ignored* when the shell started (`nohup`, a parent's `SIG_IGN`) stays ignored.

use std::sync::atomic::{AtomicI32, Ordering};

const SIGNALS: [libc::c_int; 2] = [libc::SIGTERM, libc::SIGHUP];

static PIPE_WRITE: AtomicI32 = AtomicI32::new(-1);
/// The shell's own pid. Between a `fork` and its `exec` a child still runs this handler, and must
/// not wake the *parent's* watcher through the inherited pipe — it just dies the default way.
static OWNER_PID: AtomicI32 = AtomicI32::new(0);

extern "C" fn on_signal(sig: libc::c_int) {
    // SAFETY: getpid, signal, raise and write are all async-signal-safe.
    unsafe {
        if libc::getpid() != OWNER_PID.load(Ordering::Relaxed) {
            libc::signal(sig, libc::SIG_DFL);
            libc::raise(sig);
            return;
        }
        let byte = sig as u8;
        let _ = libc::write(
            PIPE_WRITE.load(Ordering::Relaxed),
            (&byte as *const u8).cast(),
            1,
        );
    }
}

/// The conventional name of `sig`, for the `terminated` event.
pub(crate) fn name(sig: libc::c_int) -> String {
    match sig {
        libc::SIGTERM => "SIGTERM".to_string(),
        libc::SIGHUP => "SIGHUP".to_string(),
        libc::SIGKILL => "SIGKILL".to_string(),
        other => format!("signal {other}"),
    }
}

/// Install the handlers. `report` runs on the watcher thread once, for the first fatal signal;
/// the process then dies of that signal. Best-effort: any setup failure leaves the default
/// dispositions in place, exactly as before.
pub(crate) fn install(report: fn(libc::c_int)) {
    let mut fds = [0 as libc::c_int; 2];
    // SAFETY: plain FFI on a local array.
    if unsafe { libc::pipe(fds.as_mut_ptr()) } != 0 {
        return;
    }
    for fd in fds {
        // Never leak the pipe into the commands this shell runs.
        // SAFETY: fd is one we just created.
        unsafe { libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) };
    }
    let [read_fd, write_fd] = fds;
    PIPE_WRITE.store(write_fd, Ordering::Relaxed);
    // SAFETY: getpid has no preconditions.
    OWNER_PID.store(unsafe { libc::getpid() }, Ordering::Relaxed);

    let spawned = std::thread::Builder::new()
        .name("hydrashell-observe-signal".into())
        .spawn(move || {
            let mut byte = 0u8;
            loop {
                // SAFETY: reading one byte into a local.
                let n = unsafe { libc::read(read_fd, (&mut byte as *mut u8).cast(), 1) };
                if n == 1 {
                    break;
                }
                if n < 0 && std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted {
                    continue;
                }
                return; // the pipe is gone; nothing will ever arrive
            }
            let sig = libc::c_int::from(byte);
            let _ = std::panic::catch_unwind(|| report(sig));
            // SAFETY: restoring the default disposition and re-raising, so the exit status says
            // "killed by `sig`" exactly as it would have without hydrashell.
            unsafe {
                libc::signal(sig, libc::SIG_DFL);
                libc::kill(libc::getpid(), sig);
            }
        });
    if spawned.is_err() {
        return;
    }

    for sig in SIGNALS {
        // SAFETY: zeroed sigaction structs are valid inputs, and the handler is async-signal-safe.
        unsafe {
            let mut current: libc::sigaction = std::mem::zeroed();
            if libc::sigaction(sig, std::ptr::null(), &mut current) != 0
                || current.sa_sigaction != libc::SIG_DFL
            {
                continue; // ignored or already handled by someone else: leave it be
            }
            let mut action: libc::sigaction = std::mem::zeroed();
            action.sa_sigaction = on_signal as extern "C" fn(libc::c_int) as libc::sighandler_t;
            action.sa_flags = libc::SA_RESTART;
            libc::sigemptyset(&mut action.sa_mask);
            libc::sigaction(sig, &action, std::ptr::null_mut());
        }
    }
}
