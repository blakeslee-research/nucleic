#!/usr/bin/env python3
"""Minimal `codex app-server` (JSON-RPC over stdio, newline-delimited) client for the F4 spike.
Python stdlib only. Mirrors the handshake Nucleic's CodexAppServerBackend uses:
initialize -> initialized -> thread/start | thread/resume -> turn/start -> notifications.

Scenarios (one JSON summary object on stdout; raw traffic to --events):

  pause    thread/start + turn/start(prompt); halt right after a step boundary.
  resume   thread/resume <id>, then --continue (none | empty-input | empty-text | text:<msg> |
           inject-then-empty ...) and record whether the SAME turn continues.
  fresh    cold spawn -> thread/start -> turn/start(prompt) -> first agent token.
  inspect  thread/resume + thread/read/turns/list only, to see how a truncated thread is presented.
"""
import argparse, glob, json, os, queue, signal, subprocess, sys, threading, time


def now_ms():
    return time.monotonic() * 1000.0


def find_rollout(codex_home, thread_id):
    hits = glob.glob(os.path.join(codex_home, "sessions", "**", f"rollout-*{thread_id}*.jsonl"), recursive=True)
    return hits[0] if hits else None


def rollout_rows(path):
    rows = []
    if not path or not os.path.exists(path):
        return rows
    data = open(path, "rb").read()
    for line in data.split(b"\n")[:-1] if not data.endswith(b"\n") else data.split(b"\n")[:-1]:
        try:
            o = json.loads(line)
        except Exception:
            rows.append("<unparseable>")
            continue
        p = o.get("payload") or {}
        rows.append(f"{o.get('type')}:{p.get('type') or p.get('role') or ''}")
    return rows


def count_outputs(path):
    try:
        data = open(path, "rb").read()
    except OSError:
        return 0
    return sum(1 for line in data.split(b"\n")[:-1]
               if b'"function_call_output"' in line and b'"response_item"' in line)


class Client:
    def __init__(self, codex, codex_home, cwd, events_path, extra_args=()):
        env = dict(os.environ)
        env["CODEX_HOME"] = codex_home
        self.t0 = now_ms()
        self.proc = subprocess.Popen([codex, *extra_args, "app-server"], cwd=cwd, env=env,
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                     start_new_session=True)
        self.next_id = 1
        self.pending = {}
        self.notes = []          # (t_ms, method, params)
        self.server_requests = []
        self.cv = threading.Condition()
        self.events = open(events_path, "w") if events_path else None
        self.stderr_lines = []
        threading.Thread(target=self._read, daemon=True).start()
        threading.Thread(target=self._read_err, daemon=True).start()

    def _log(self, direction, obj):
        if self.events:
            self.events.write(json.dumps({"t_ms": round(now_ms() - self.t0, 1), "dir": direction, "msg": obj}) + "\n")
            self.events.flush()

    def _read_err(self):
        for raw in self.proc.stderr:
            self.stderr_lines.append(raw.decode("utf-8", "replace").rstrip("\n"))

    def _read(self):
        for raw in self.proc.stdout:
            t = now_ms() - self.t0
            try:
                m = json.loads(raw)
            except Exception:
                continue
            self._log("recv", m)
            with self.cv:
                if "id" in m and ("result" in m or "error" in m) and "method" not in m:
                    self.pending[m["id"]] = (t, m)
                elif "id" in m and "method" in m:  # server -> client request (approvals etc.)
                    self.server_requests.append((t, m))
                    self.send({"id": m["id"], "result": {}})
                else:
                    self.notes.append((t, m.get("method"), m.get("params") or {}))
                self.cv.notify_all()

    def send(self, obj):
        self._log("send", obj)
        self.proc.stdin.write((json.dumps(obj) + "\n").encode())
        self.proc.stdin.flush()

    def request(self, method, params, timeout=60):
        rid = self.next_id
        self.next_id += 1
        t_send = now_ms() - self.t0
        self.send({"id": rid, "method": method, "params": params})
        deadline = time.monotonic() + timeout
        with self.cv:
            while rid not in self.pending:
                left = deadline - time.monotonic()
                if left <= 0:
                    return t_send, None, {"error": {"message": f"timeout waiting for {method}"}}
                self.cv.wait(left)
            t, m = self.pending.pop(rid)
        return t_send, t, m

    def notify(self, method, params=None):
        o = {"method": method}
        if params is not None:
            o["params"] = params
        self.send(o)

    def wait_note(self, pred, timeout=30, start=0):
        deadline = time.monotonic() + timeout
        with self.cv:
            while True:
                for i in range(start, len(self.notes)):
                    if pred(self.notes[i]):
                        return i, self.notes[i]
                left = deadline - time.monotonic()
                if left <= 0:
                    return None, None
                self.cv.wait(min(left, 0.05))

    def handshake(self):
        _, t, m = self.request("initialize", {"clientInfo": {"name": "f4-spike", "title": None, "version": "0"},
                                                "capabilities": None})
        self.notify("initialized")
        return t, m

    def kill(self, sig=signal.SIGKILL):
        try:
            os.killpg(self.proc.pid, sig)
        except ProcessLookupError:
            pass

    def close(self):
        self.kill(signal.SIGTERM)
        try:
            self.proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            self.kill(signal.SIGKILL)


def thread_params(a):
    p = {"cwd": a.cwd, "approvalPolicy": "never", "sandbox": "danger-full-access"}
    if a.model:
        p["model"] = a.model
    return p


def item_type(params):
    return (params.get("item") or {}).get("type")


def is_tool_item(params):
    return item_type(params) in ("commandExecution", "fileChange", "mcpToolCall")


def summarize_turns(thread):
    """Per-turn status and item types from a thread object returned by resume/read."""
    out = []
    for t in thread.get("turns") or []:
        out.append({"id": t.get("id"), "status": t.get("status"),
                    "items": [i.get("type") for i in t.get("items") or []]})
    return out


def read_prompt(a):
    if a.prompt_file:
        return open(a.prompt_file).read().strip()
    return a.prompt


def note_summary(c, start=0):
    return [f"{round(t, 1)}ms {m}" + (f":{item_type(p)}" if m in ("item/started", "item/completed") else "")
            + (f"[{(p.get('turn') or {}).get('status')}]" if m == "turn/completed" else "")
            for t, m, p in c.notes[start:]
            if m not in ("item/agentMessage/delta", "thread/tokenUsage/updated", "account/rateLimits/updated",
                         "mcpServer/startupStatus/updated", "thread/status/changed")]


def scenario_pause(a):
    c = Client(a.codex, a.codex_home, a.cwd, a.events)
    try:
        c.handshake()
        _, _, r = c.request("thread/start", thread_params(a))
        thread = (r.get("result") or {}).get("thread") or r.get("result") or {}
        tid = thread.get("id")
        t_turn_sent, t_turn_resp, tr = c.request("turn/start", {"threadId": tid, "input": [
            {"type": "text", "text": read_prompt(a), "text_elements": []}] + []})
        halted = None
        n = 0
        rp = None
        deadline = time.monotonic() + a.timeout
        idx = 0
        while time.monotonic() < deadline and halted is None:
            if a.halt_on == "event":
                i, hit = c.wait_note(lambda x: x[1] == "item/completed" and is_tool_item(x[2]), 0.05, idx)
                if hit:
                    idx = i + 1
                    n += 1
                    if n == a.after_tool:
                        halted = ("event", hit[0], hit[2].get("item", {}).get("id"))
            else:
                rp = rp or find_rollout(a.codex_home, tid)
                if rp and count_outputs(rp) >= a.after_tool:
                    halted = ("durable", now_ms() - c.t0, None)
                else:
                    time.sleep(0.0005)
        t_halt = None
        interrupt_resp = None
        if halted:
            t_halt = halted[1]
            if a.halt_how == "kill":
                c.kill(signal.SIGKILL)
            else:  # cooperative: turn/interrupt, then let the server settle before closing it
                turn_id = (tr.get("result") or {}).get("turn", {}).get("id")
                _, _, interrupt_resp = c.request("turn/interrupt", {"threadId": tid, "turnId": turn_id}, timeout=10)
                c.wait_note(lambda x: x[1] == "turn/completed", 10)
                time.sleep(0.3)
        time.sleep(0.2)
        rp = find_rollout(a.codex_home, tid)
        rows = rollout_rows(rp)
        print(json.dumps({
            "cmd": "pause", "thread_id": tid, "halt_on": a.halt_on, "halt_how": a.halt_how,
            "after_tool": a.after_tool, "halted": bool(halted), "halt_at_ms": round(t_halt, 1) if t_halt else None,
            "interrupt_response": interrupt_resp and (interrupt_resp.get("result") or interrupt_resp.get("error")),
            "notes": note_summary(c), "rollout": {"path": rp, "lines": len(rows), "tail": rows[-6:],
                                                 "n_function_call": rows.count("response_item:function_call"),
                                                 "n_function_call_output": rows.count("response_item:function_call_output"),
                                                 "has_task_complete": "event_msg:task_complete" in rows,
                                                 "has_turn_aborted": "event_msg:turn_aborted" in rows}}))
    finally:
        c.close()


def scenario_resume(a):
    c = Client(a.codex, a.codex_home, a.cwd, a.events)
    try:
        t_init, _ = c.handshake()
        params = thread_params(a)
        params["threadId"] = a.thread
        t_rs, t_rr, r = c.request("thread/resume", params)
        res = r.get("result") or {}
        thread = res.get("thread") or {}
        out = {"cmd": "resume", "continue": a.continue_with, "thread_id": a.thread,
               "t_initialized_ms": round(t_init, 1) if t_init else None,
               "t_resume_response_ms": round(t_rr, 1) if t_rr else None,
               "resume_error": r.get("error"), "resume_status": thread.get("status"),
               "turns_after_resume": summarize_turns(thread)}
        if r.get("error"):
            print(json.dumps(out)); return
        # Did resuming alone (no turn/start) cause the model to be called / the turn to continue?
        i0, hit = c.wait_note(lambda x: x[1] in ("turn/started", "item/started"), a.idle_wait)
        out["autostart_after_resume"] = bool(hit)
        start = len(c.notes)
        cw = a.continue_with
        if cw == "none":
            out["notes"] = note_summary(c)
            print(json.dumps(out)); return
        if cw.startswith("inject-"):
            # Repair an orphaned tool call before continuing, then fall through to the empty turn.
            call_id = a.inject_call_id
            _, _, ir = c.request("thread/inject_items", {"threadId": a.thread, "items": [
                {"type": "function_call_output", "call_id": call_id, "output": "aborted by host handoff"}]})
            out["inject_response"] = ir.get("result") or ir.get("error")
            cw = cw.split("-", 1)[1]
        if cw == "empty-input":
            tp = {"threadId": a.thread, "input": []}
        elif cw == "empty-text":
            tp = {"threadId": a.thread, "input": [{"type": "text", "text": "", "text_elements": []}]}
        elif cw == "whitespace-text":
            tp = {"threadId": a.thread, "input": [{"type": "text", "text": " ", "text_elements": []}]}
        elif cw.startswith("text:"):
            tp = {"threadId": a.thread, "input": [{"type": "text", "text": cw[5:], "text_elements": []}]}
        else:
            raise SystemExit(f"unknown --continue {cw}")
        if a.model:
            tp["model"] = a.model
        ts, tr_, r2 = c.request("turn/start", tp)
        t_turn_sent = ts
        out["turn_start_error"] = r2.get("error")
        out["t_turn_start_sent_ms"] = round(ts, 1)
        out["t_turn_start_response_ms"] = round(tr_, 1) if tr_ else None
        if not r2.get("error"):
            c.wait_note(lambda x: x[1] == "turn/completed", a.timeout, start)
        notes = c.notes[start:]

        def first_t(pred):
            for t, m, p in notes:
                if pred(m, p):
                    return round(t, 1)
        out["t_first_tool_started_ms"] = first_t(lambda m, p: m == "item/started" and is_tool_item(p))
        out["t_first_agent_delta_ms"] = first_t(lambda m, p: m == "item/agentMessage/delta")
        out["t_turn_completed_ms"] = first_t(lambda m, p: m == "turn/completed")
        out["n_tools_completed"] = sum(1 for t, m, p in notes if m == "item/completed" and is_tool_item(p))
        out["agent_text"] = "".join(p.get("delta", "") for t, m, p in notes if m == "item/agentMessage/delta") or None
        out["notes"] = note_summary(c, start)
        out["stderr_tail"] = c.stderr_lines[-3:]
        print(json.dumps(out))
    finally:
        c.close()


def scenario_fresh(a):
    c = Client(a.codex, a.codex_home, a.cwd, a.events)
    try:
        t_init, _ = c.handshake()
        _, t_ts, r = c.request("thread/start", thread_params(a))
        tid = ((r.get("result") or {}).get("thread") or {}).get("id")
        ts, tr_, r2 = c.request("turn/start", {"threadId": tid, "input": [
            {"type": "text", "text": read_prompt(a), "text_elements": []}]})
        c.wait_note(lambda x: x[1] == "turn/completed", a.timeout)
        notes = c.notes

        def first_t(pred):
            for t, m, p in notes:
                if pred(m, p):
                    return round(t, 1)
        print(json.dumps({"cmd": "fresh", "thread_id": tid, "t_initialized_ms": round(t_init, 1),
                          "t_thread_start_response_ms": round(t_ts, 1), "t_turn_start_sent_ms": round(ts, 1),
                          "t_first_agent_delta_ms": first_t(lambda m, p: m == "item/agentMessage/delta"),
                          "t_turn_completed_ms": first_t(lambda m, p: m == "turn/completed"),
                          "error": r2.get("error")}))
    finally:
        c.close()


def scenario_inspect(a):
    c = Client(a.codex, a.codex_home, a.cwd, a.events)
    try:
        c.handshake()
        out = {"cmd": "inspect", "thread_id": a.thread}
        _, _, rd = c.request("thread/read", {"threadId": a.thread, "includeTurns": True})
        th = (rd.get("result") or {}).get("thread") or {}
        out["read_error"] = rd.get("error")
        out["read_status"] = th.get("status")
        out["read_turns"] = summarize_turns(th)
        params = thread_params(a)
        params["threadId"] = a.thread
        _, _, r = c.request("thread/resume", params)
        th2 = (r.get("result") or {}).get("thread") or {}
        out["resume_error"] = r.get("error")
        out["resume_status"] = th2.get("status")
        out["resume_turns"] = summarize_turns(th2)
        print(json.dumps(out))
    finally:
        c.close()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("scenario", choices=["pause", "resume", "fresh", "inspect"])
    ap.add_argument("--codex", default="codex")
    ap.add_argument("--codex-home", required=True)
    ap.add_argument("--cwd", required=True)
    ap.add_argument("--model")
    ap.add_argument("--prompt")
    ap.add_argument("--prompt-file")
    ap.add_argument("--events")
    ap.add_argument("--thread")
    ap.add_argument("--halt-on", default="durable", choices=["event", "durable"])
    ap.add_argument("--halt-how", default="kill", choices=["kill", "interrupt"])
    ap.add_argument("--after-tool", type=int, default=1)
    ap.add_argument("--continue", dest="continue_with", default="empty-input")
    ap.add_argument("--inject-call-id")
    ap.add_argument("--idle-wait", type=float, default=1.0, help="seconds to watch for an auto-started turn after resume")
    ap.add_argument("--timeout", type=int, default=60)
    a = ap.parse_args()
    {"pause": scenario_pause, "resume": scenario_resume, "fresh": scenario_fresh,
     "inspect": scenario_inspect}[a.scenario](a)


if __name__ == "__main__":
    main()
