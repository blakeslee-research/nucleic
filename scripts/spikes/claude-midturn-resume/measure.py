#!/usr/bin/env python3
"""Run one command, timestamp every stdout line, derive latency markers.

usage: measure.py --events EVENTS.jsonl --timing TIMING.json [--cwd DIR] [--stdin FILE]
                  [--halt-file PATH] [--timeout SEC] -- CMD...

EVENTS.jsonl gets one {"t": seconds-since-spawn, "line": "<raw stdout line>"} per line
(the raw stream-json line is preserved verbatim in "line"). stderr goes to EVENTS.jsonl.stderr.
TIMING.json gets the derived markers (all seconds since spawn):
  first_line (system:init), first_block_start, first_delta, first_assistant, first_text_delta,
  first_tool_use_start, first_tool_use, result, exit, returncode, halted
If --halt-file appears, the whole process group is SIGKILLed (used with the SIGSTOP variant).
"""
import argparse, json, os, signal, subprocess, threading, time


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--events", required=True)
    ap.add_argument("--timing", required=True)
    ap.add_argument("--cwd")
    ap.add_argument("--stdin", default=None, help="file fed on stdin; default /dev/null")
    ap.add_argument("--stdin-keepopen", action="store_true",
                    help="after feeding --stdin, keep the pipe open until the process exits")
    ap.add_argument("--halt-file")
    ap.add_argument("--timeout", type=float, default=180)
    ap.add_argument("cmd", nargs=argparse.REMAINDER)
    a = ap.parse_args()
    cmd = a.cmd[1:] if a.cmd and a.cmd[0] == "--" else a.cmd

    keep = a.stdin_keepopen and a.stdin
    stdin = subprocess.PIPE if keep else (open(a.stdin, "rb") if a.stdin else subprocess.DEVNULL)
    t0 = time.monotonic()
    p = subprocess.Popen(cmd, cwd=a.cwd, stdin=stdin, stdout=subprocess.PIPE,
                         stderr=open(a.events + ".stderr", "wb"), start_new_session=True)
    if keep:
        # Feed the file, then leave the pipe OPEN (like a long-lived stream-json session) until exit.
        p.stdin.write(open(a.stdin, "rb").read())
        p.stdin.flush()
    marks = {}
    halted = {"at": None}

    def watchdog():
        while p.poll() is None:
            now = time.monotonic() - t0
            if a.halt_file and os.path.exists(a.halt_file) and halted["at"] is None:
                halted["at"] = now
                time.sleep(0.5)  # let the hook finish its snapshot
                try:
                    os.killpg(p.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            if now > a.timeout:
                marks.setdefault("timeout", now)
                try:
                    os.killpg(p.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            time.sleep(0.02)

    threading.Thread(target=watchdog, daemon=True).start()
    with open(a.events, "w") as ev:
        for raw in p.stdout:
            t = time.monotonic() - t0
            line = raw.decode("utf-8", "replace").rstrip("\n")
            ev.write(json.dumps({"t": round(t, 4), "line": line}) + "\n")
            marks.setdefault("first_line", t)
            try:
                o = json.loads(line)
            except Exception:
                continue
            ty = o.get("type")
            if ty == "assistant":
                marks.setdefault("first_assistant", t)
                content = o.get("message", {}).get("content") or []
                if any(isinstance(b, dict) and b.get("type") == "tool_use" for b in content):
                    marks.setdefault("first_tool_use", t)
            elif ty == "stream_event":
                e = o.get("event", {})
                cb = e.get("content_block", {}) or {}
                if e.get("type") == "content_block_start":
                    marks.setdefault("first_block_start", t)  # first model output of any kind
                if e.get("type") == "content_block_delta":
                    marks.setdefault("first_delta", t)        # first streamed model token of any kind
                if e.get("type") == "content_block_start" and cb.get("type") == "tool_use":
                    marks.setdefault("first_tool_use_start", t)
                if e.get("type") == "content_block_delta" and (e.get("delta") or {}).get("type") == "text_delta":
                    marks.setdefault("first_text_delta", t)
            elif ty == "result":
                marks.setdefault("result", t)
    rc = p.wait()
    marks["exit"] = time.monotonic() - t0
    marks["returncode"] = rc
    marks["halted"] = halted["at"]
    json.dump({k: (round(v, 4) if isinstance(v, float) else v) for k, v in marks.items()},
              open(a.timing, "w"))


if __name__ == "__main__":
    main()
