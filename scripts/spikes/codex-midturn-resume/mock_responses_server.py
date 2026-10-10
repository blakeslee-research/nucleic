#!/usr/bin/env python3
"""Scripted stand-in for the OpenAI Responses API, for the F4 Codex resume spike.

It exists so the *mechanics* of `codex exec resume` / `codex app-server thread/resume` can be
measured with no credentials. It is NOT a model: it replays a fixed three-step tool script keyed
on how many `function_call_output` items the request's history already holds. Every request is
logged (JSONL) so the spike can show exactly what Codex sent after a resume.

Scripted task (history contains a user message with `SPIKE-TASK dir=<D>`; `dir=.` = relative paths):
  0 outputs -> call: cat D/a.txt
  1 output  -> call: tr a-z A-Z < D/a.txt > D/b.txt
  2 outputs -> call: cat D/b.txt
  3+        -> final assistant text "DONE: ..."
Any other history -> a one-line text reply ("pong").

Usage: mock_responses_server.py --port 8089 --log /tmp/mock.jsonl [--token-delay-ms 0] [--full]
"""
import argparse, json, re, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ARGS = None
LOCK = threading.Lock()
SEQ = [0]
OUTPUT_TYPES = ("function_call_output", "custom_tool_call_output", "local_shell_call_output")


def user_texts(items):
    out = []
    for it in items:
        if it.get("type") == "message" and it.get("role") == "user":
            for c in it.get("content") or []:
                if isinstance(c, dict) and c.get("type") in ("input_text", "text"):
                    out.append(c.get("text", ""))
    return out


def pick_shell_tool(tools):
    """(name, argument-builder) for whichever shell-ish function tool this Codex build offers."""
    for t in tools or []:
        name = t.get("name") or (t.get("function") or {}).get("name")
        params = t.get("parameters") or (t.get("function") or {}).get("parameters") or {}
        props = (params or {}).get("properties") or {}
        if name in ("shell_command", "shell", "exec_command") and t.get("type") in ("function", None):
            if "cmd" in props:
                return name, lambda c: {"cmd": c}
            if (props.get("command") or {}).get("type") == "array":
                return name, lambda c: {"command": ["bash", "-lc", c]}
            return name, lambda c: {"command": c}
    return None, None


def decide(body):
    items = body.get("input") or []
    n_out = sum(1 for it in items if it.get("type") in OUTPUT_TYPES)
    task_dir = None
    for t in user_texts(items):
        m = re.search(r"SPIKE-TASK dir=(\S+)", t)
        if m:
            task_dir = m.group(1)
    if not task_dir:
        return {"kind": "text", "text": "pong"}
    name, build = pick_shell_tool(body.get("tools"))
    if name is None:
        return {"kind": "text", "text": "MOCK-ERROR: no shell tool offered"}
    if task_dir == ".":
        # Relative mode: commands run in whatever cwd Codex gives the tool, so a resume on a host with
        # a different absolute path shows which cwd actually won (step 1 prints it).
        steps = ["echo CWD=$(pwd) && cat a.txt", "echo CWD=$(pwd) && tr a-z A-Z < a.txt > b.txt", "cat b.txt"]
    else:
        steps = [
            f"cat {task_dir}/a.txt",
            f"tr a-z A-Z < {task_dir}/a.txt > {task_dir}/b.txt",
            f"cat {task_dir}/b.txt",
        ]
    if n_out < len(steps):
        return {"kind": "call", "name": name, "args": build(steps[n_out]), "step": n_out + 1}
    return {"kind": "text", "text": f"DONE: step-count={n_out}"}


def sse(handler, event, data):
    handler.wfile.write(f"event: {event}\ndata: {json.dumps(data)}\n\n".encode())
    handler.wfile.flush()


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def do_GET(self):  # /models etc.: an empty catalogue keeps Codex on its built-in metadata
        body = json.dumps({"models": [], "data": []}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length)
        try:
            body = json.loads(raw or b"{}")
        except Exception:
            body = {}
        if not self.path.rstrip("/").endswith("/responses"):
            self.send_response(404); self.send_header("Content-Length", "0"); self.end_headers(); return
        with LOCK:
            SEQ[0] += 1
            seq = SEQ[0]
        items = body.get("input") or []
        d = decide(body)
        last_out = max([i for i, it in enumerate(items) if it.get("type") in OUTPUT_TYPES], default=-1)
        after = []
        for it in items[last_out + 1:]:
            txt = ""
            for c in it.get("content") or []:
                if isinstance(c, dict) and c.get("text"):
                    txt = c["text"]
                    break
            after.append(f"{it.get('type')}:{it.get('role') or ''}:{txt[:70]!r}")
        entry = {
            "after_last_output": after,
            "seq": seq, "t": time.time(), "path": self.path, "model": body.get("model"),
            "n_input": len(items),
            "input_types": [f"{i.get('type')}:{i.get('role') or i.get('name') or ''}" for i in items],
            "last_item_type": items[-1].get("type") if items else None,
            "n_tool_outputs": sum(1 for i in items if i.get("type") in OUTPUT_TYPES),
            "user_texts": [t[:160] for t in user_texts(items)],
            "outputs": [str(i.get("output"))[:400] for i in items if i.get("type") in OUTPUT_TYPES],
            "decision": d,
            "previous_response_id": body.get("previous_response_id"),
            "tool_names": [t.get("name") or (t.get("function") or {}).get("name") or t.get("type")
                           for t in body.get("tools") or []],
        }
        if ARGS.full:
            entry["body"] = body
        with open(ARGS.log, "a") as f:
            f.write(json.dumps(entry) + "\n")

        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()
        rid = f"resp_{seq}"
        sse(self, "response.created", {"type": "response.created", "response": {"id": rid}})
        if d["kind"] == "call":
            item = {"type": "function_call", "call_id": f"call_{seq}", "name": d["name"],
                    "arguments": json.dumps(d["args"]), "id": f"fc_{seq}"}
            sse(self, "response.output_item.added", {"type": "response.output_item.added", "output_index": 0, "item": item})
            sse(self, "response.output_item.done", {"type": "response.output_item.done", "output_index": 0, "item": item})
        else:
            mid = f"msg_{seq}"
            added = {"type": "message", "role": "assistant", "id": mid, "content": []}
            sse(self, "response.output_item.added", {"type": "response.output_item.added", "output_index": 0, "item": added})
            if ARGS.token_delay_ms:
                time.sleep(ARGS.token_delay_ms / 1000.0)
            sse(self, "response.output_text.delta", {"type": "response.output_text.delta", "item_id": mid,
                                                      "output_index": 0, "content_index": 0, "delta": d["text"]})
            done = {"type": "message", "role": "assistant", "id": mid,
                    "content": [{"type": "output_text", "text": d["text"]}]}
            sse(self, "response.output_item.done", {"type": "response.output_item.done", "output_index": 0, "item": done})
        sse(self, "response.completed", {"type": "response.completed", "response": {
            "id": rid, "usage": {"input_tokens": 10, "input_tokens_details": None,
                                 "output_tokens": 5, "output_tokens_details": None, "total_tokens": 15}}})
        self.close_connection = True


def main():
    global ARGS
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=8089)
    ap.add_argument("--log", required=True)
    ap.add_argument("--token-delay-ms", type=int, default=0)
    ap.add_argument("--full", action="store_true", help="log full request bodies")
    ap.add_argument("--pidfile", help="write this process's pid here (shell `$!` is unreliable in some containers)")
    ARGS = ap.parse_args()
    srv = ThreadingHTTPServer(("127.0.0.1", ARGS.port), H)
    if ARGS.pidfile:
        with open(ARGS.pidfile, "w") as f:
            f.write(str(__import__("os").getpid()))
    print(f"mock responses server on 127.0.0.1:{ARGS.port}", flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
