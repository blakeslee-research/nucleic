#!/usr/bin/env python3
"""Driver for `codex exec --json` for the F4 Codex resume spike. Python stdlib only.

Subcommands (all print one JSON object on stdout; the raw event stream goes to --events):

  pause    Run `codex exec --json <prompt>` and halt it right after a step boundary.
  resume   Run `codex exec --json resume <thread> [prompt]` and time the events.
  fresh    Run a cold `codex exec --json <prompt>` to completion and time the events.

Timestamps are CLOCK_MONOTONIC milliseconds relative to just before the process is spawned.
"""
import argparse, glob, json, os, signal, subprocess, sys, time


def now_ms():
    return time.monotonic() * 1000.0


def codex_argv(a, tail):
    argv = [a.codex, "exec"] + tail
    return argv


def build_env(a):
    env = dict(os.environ)
    env["CODEX_HOME"] = a.codex_home
    return env


def find_rollout(codex_home, thread_id):
    hits = glob.glob(os.path.join(codex_home, "sessions", "**", f"rollout-*{thread_id}*.jsonl"), recursive=True)
    return hits[0] if hits else None


def rollout_summary(path):
    """Compact view of what a rollout file holds (used to show what survived the halt)."""
    if not path or not os.path.exists(path):
        return {"path": path, "exists": False}
    rows = []
    with open(path, "rb") as f:
        data = f.read()
    torn = not data.endswith(b"\n") and len(data) > 0
    for line in data.decode("utf-8", "replace").splitlines():
        try:
            o = json.loads(line)
        except Exception:
            rows.append("<unparseable>")
            continue
        p = o.get("payload") or {}
        rows.append(f"{o.get('type')}:{p.get('type') or p.get('role') or ''}")
    return {"path": path, "exists": True, "lines": len(rows), "torn_last_line": torn,
            "tail": rows[-6:], "n_function_call": sum(r == "response_item:function_call" for r in rows),
            "n_function_call_output": sum(r == "response_item:function_call_output" for r in rows),
            "has_task_complete": any(r == "event_msg:task_complete" for r in rows),
            "has_final_message": any(r == "response_item:message" for r in rows[-3:])}


def spawn(a, argv):
    return subprocess.Popen(argv, cwd=a.cwd, env=build_env(a), stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)


def read_prompt(a):
    if a.prompt_file:
        return open(a.prompt_file).read().strip()
    return a.prompt


def stream(proc, t0, events_path, on_event):
    """Read stdout lines, record (t_ms, parsed), call on_event(t_ms, obj) until it returns True."""
    out = open(events_path, "w") if events_path else None
    seen = []
    for raw in proc.stdout:
        t = now_ms() - t0
        line = raw.decode("utf-8", "replace").rstrip("\n")
        try:
            obj = json.loads(line)
        except Exception:
            obj = {"type": "<non-json>", "raw": line}
        seen.append((t, obj))
        if out:
            out.write(json.dumps({"t_ms": round(t, 1), "event": obj}) + "\n")
            out.flush()
        if on_event(t, obj):
            break
    if out:
        out.close()
    return seen


def is_tool_completed(obj):
    return obj.get("type") == "item.completed" and (obj.get("item") or {}).get("type") in (
        "command_execution", "file_change", "mcp_tool_call")


def is_tool_started(obj):
    return obj.get("type") == "item.started" and (obj.get("item") or {}).get("type") in (
        "command_execution", "file_change", "mcp_tool_call")


def is_agent_message(obj):
    return obj.get("type") == "item.completed" and (obj.get("item") or {}).get("type") == "agent_message"


def first(seen, pred):
    for t, o in seen:
        if pred(o):
            return round(t, 1)
    return None


def finish(proc, grace=15):
    try:
        proc.wait(timeout=grace)
    except subprocess.TimeoutExpired:
        os.killpg(proc.pid, signal.SIGKILL)
        proc.wait()
    err = proc.stderr.read().decode("utf-8", "replace") if proc.stderr else ""
    return proc.returncode, err


def thread_of(seen):
    for _, o in seen:
        if o.get("type") == "thread.started":
            return o.get("thread_id")
    return None


def count_rollout_outputs(path):
    """Complete lines in the rollout that are function_call_output response items."""
    try:
        with open(path, "rb") as f:
            data = f.read()
    except OSError:
        return 0
    n = 0
    for line in data.split(b"\n")[:-1]:  # the last element is an incomplete line (or empty)
        if b'"function_call_output"' in line and b'"response_item"' in line:
            n += 1
    return n


def cmd_pause(a):
    """Halt after a step boundary. --halt-on picks which signal defines the boundary:
       event   the stdout `item.completed` of the Nth tool item (what the plan proposes);
       durable the moment the Nth `function_call_output` is a complete line in the rollout file."""
    import threading
    prompt = read_prompt(a)
    tail = ["--json", "--skip-git-repo-check", "-C", a.cwd] + (["-m", a.model] if a.model else []) + [prompt]
    t0 = now_ms()
    proc = spawn(a, codex_argv(a, tail))
    state = {"n": 0, "kill_t": None, "boundary": None, "tid": None, "done": False}
    sig = {"KILL": signal.SIGKILL, "INT": signal.SIGINT, "TERM": signal.SIGTERM}[a.signal]
    lock = threading.Lock()

    def halt(t, why):
        with lock:
            if state["kill_t"] is not None:
                return
            state["kill_t"] = t
            state["boundary"] = why
            try:
                os.killpg(proc.pid, sig)
            except ProcessLookupError:
                pass

    def watch_rollout():
        deadline = time.monotonic() + a.timeout
        path = None
        while not state["done"] and time.monotonic() < deadline:
            if path is None:
                path = find_rollout(a.codex_home, state["tid"])
            elif count_rollout_outputs(path) >= a.after_tool:
                halt(now_ms() - t0, f"durable-output-{a.after_tool}")
                return
            time.sleep(0.0005)

    def on_event(t, obj):
        if obj.get("type") == "thread.started" and a.halt_on == "durable":
            state["tid"] = obj.get("thread_id")
            threading.Thread(target=watch_rollout, daemon=True).start()
        if a.halt_on == "event" and is_tool_completed(obj):
            state["n"] += 1
            if state["n"] == a.after_tool:
                halt(t, (obj.get("item") or {}).get("id"))
                return True
        return False

    seen = stream(proc, t0, a.events, on_event)
    rc, err = finish(proc)
    state["done"] = True
    tid = thread_of(seen)
    rp = find_rollout(a.codex_home, tid) if tid else None
    print(json.dumps({"cmd": "pause", "thread_id": tid, "signal": a.signal, "after_tool": a.after_tool,
                      "halt_on": a.halt_on,
                      "boundary_item": state["boundary"], "halted": state["kill_t"] is not None,
                      "halt_at_ms": round(state["kill_t"], 1) if state["kill_t"] else None,
                      "exit_code": rc, "events": len(seen), "rollout": rollout_summary(rp),
                      "stderr_tail": err.strip().splitlines()[-3:]}))


def cmd_resume(a):
    prompt = read_prompt(a) if (a.prompt or a.prompt_file) else None
    tail = ["resume"]
    if a.last:
        tail.append("--last")
    if a.all:
        tail.append("--all")
    if a.thread:
        tail.append(a.thread)
    tail += ["--json", "--skip-git-repo-check"] + (["-m", a.model] if a.model else [])
    if prompt is not None:
        tail.append(prompt)
    # `-C` is a global exec option and must precede the `resume` subcommand.
    argv = [a.codex, "exec", "-C", a.cwd] + tail
    t0 = now_ms()
    proc = spawn(a, argv)
    if a.stdin_text is not None:
        pass  # stdin is /dev/null by design; stdin variants are exercised from the shell script.
    seen = stream(proc, t0, a.events, lambda t, o: False)
    rc, err = finish(proc, grace=a.timeout)
    tid = thread_of(seen)
    print(json.dumps({
        "cmd": "resume", "argv": argv[1:-1] + (["<prompt>"] if prompt is not None else []),
        "exit_code": rc, "thread_id_in_stream": tid, "n_events": len(seen),
        "t_first_event_ms": round(seen[0][0], 1) if seen else None,
        "t_thread_started_ms": first(seen, lambda o: o.get("type") == "thread.started"),
        "t_turn_started_ms": first(seen, lambda o: o.get("type") == "turn.started"),
        "t_first_tool_started_ms": first(seen, is_tool_started),
        "t_first_tool_completed_ms": first(seen, is_tool_completed),
        "t_first_agent_message_ms": first(seen, is_agent_message),
        "t_turn_completed_ms": first(seen, lambda o: o.get("type") == "turn.completed"),
        "n_tools_completed": sum(1 for _, o in seen if is_tool_completed(o)),
        "event_types": [o.get("type") + ":" + str((o.get("item") or {}).get("type", "")) for _, o in seen],
        "agent_message": next(((o.get("item") or {}).get("text") for _, o in seen if is_agent_message(o)), None),
        "errors": [o.get("message") or (o.get("item") or {}).get("message") for _, o in seen
                   if o.get("type") in ("error", "turn.failed") or (o.get("item") or {}).get("type") == "error"],
        "stderr_tail": err.strip().splitlines()[-4:]}))


def cmd_fresh(a):
    prompt = read_prompt(a)
    tail = ["--json", "--skip-git-repo-check", "-C", a.cwd] + (["-m", a.model] if a.model else []) + [prompt]
    t0 = now_ms()
    proc = spawn(a, codex_argv(a, tail))
    seen = stream(proc, t0, a.events, lambda t, o: False)
    rc, err = finish(proc, grace=a.timeout)
    print(json.dumps({
        "cmd": "fresh", "exit_code": rc, "thread_id": thread_of(seen), "n_events": len(seen),
        "t_thread_started_ms": first(seen, lambda o: o.get("type") == "thread.started"),
        "t_first_tool_started_ms": first(seen, is_tool_started),
        "t_first_agent_message_ms": first(seen, is_agent_message),
        "t_turn_completed_ms": first(seen, lambda o: o.get("type") == "turn.completed"),
        "stderr_tail": err.strip().splitlines()[-3:]}))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=["pause", "resume", "fresh"])
    ap.add_argument("--codex", default="codex")
    ap.add_argument("--codex-home", required=True)
    ap.add_argument("--cwd", required=True)
    ap.add_argument("--prompt")
    ap.add_argument("--prompt-file")
    ap.add_argument("--model")
    ap.add_argument("--events", help="write the raw event stream (with arrival times) here")
    ap.add_argument("--signal", default="KILL", choices=["KILL", "INT", "TERM"])
    ap.add_argument("--after-tool", type=int, default=1, help="halt after the Nth completed tool item")
    ap.add_argument("--halt-on", default="event", choices=["event", "durable"])
    ap.add_argument("--thread")
    ap.add_argument("--last", action="store_true")
    ap.add_argument("--all", action="store_true")
    ap.add_argument("--timeout", type=int, default=60)
    ap.add_argument("--stdin-text", default=None)
    a = ap.parse_args()
    {"pause": cmd_pause, "resume": cmd_resume, "fresh": cmd_fresh}[a.cmd](a)


if __name__ == "__main__":
    main()
