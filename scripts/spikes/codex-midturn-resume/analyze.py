#!/usr/bin/env python3
"""Analysis helpers for the F4 Codex resume spike. Python stdlib only.

  truncate   Cut a rollout file after a given record (optionally leaving a torn last line).
  mock       Summarize a slice of the mock server's request log.
  verdict    Combine a driver result with a mock slice into one classified record.
  table      Aggregate a results directory into the markdown tables used by the report.
"""
import argparse, glob, json, math, os, statistics, sys


def load_lines(path):
    return [json.loads(l) for l in open(path) if l.strip()]


def cmd_truncate(a):
    raw = open(a.rollout, "rb").read().split(b"\n")
    keep, seen = [], 0
    for line in raw:
        if not line:
            continue
        keep.append(line)
        if a.after_record in line.decode("utf-8", "replace") and b'"response_item"' in line:
            seen += 1
            if seen == a.nth:
                break
    out = b"\n".join(keep) + b"\n"
    if a.torn:
        out += b'{"timestamp":"2026-01-01T00:00:00.000Z","type":"response_item","payload":{"type":"mess'
    open(a.rollout, "wb").write(out)
    print(json.dumps({"kept_lines": len(keep), "torn": a.torn}))


def cmd_rewrite_sqlite(a):
    """Re-point threads.rollout_path at a different CODEX_HOME (state_5.sqlite stores absolute paths)."""
    import sqlite3
    c = sqlite3.connect(a.db)
    n = c.execute("UPDATE threads SET rollout_path = REPLACE(rollout_path, ?, ?)", (a.old, a.new)).rowcount
    c.commit()
    c.close()
    print(json.dumps({"rewritten_rows": n}))


def _norm_input(items, drop_output_text=False):
    out = []
    for it in items:
        it = {k: v for k, v in it.items() if k not in ("call_id", "id")}
        if drop_output_text and it.get("type") == "function_call_output":
            it["output"] = "<tool output text>"   # Chunk ID / wall time differ between two executions
        out.append(it)
    return out


def cmd_diff_requests(a):
    """Compare two logged request bodies (mock run with --full): is the post-resume request the same
    model input an uninterrupted loop would have sent?"""
    rows = {r["seq"]: r for r in load_lines(a.log) if "body" in r}
    ra, rb = rows[a.a_seq]["body"], rows[a.b_seq]["body"]
    keys = sorted(set(ra) | set(rb))
    differing = [k for k in keys if k != "input" and ra.get(k) != rb.get(k)]
    ia, ib = _norm_input(ra.get("input") or []), _norm_input(rb.get("input") or [])
    first_diff = next((i for i, (x, y) in enumerate(zip(ia, ib)) if x != y), None)
    na, nb = _norm_input(ra.get("input") or [], True), _norm_input(rb.get("input") or [], True)
    print(json.dumps({
        "a_seq": a.a_seq, "b_seq": a.b_seq, "input_len": [len(ia), len(ib)],
        "input_equal_modulo_ids": ia == ib,
        "input_equal_modulo_ids_and_tool_output_text": na == nb,
        "first_differing_input_index": first_diff,
        "first_differing_items": None if first_diff is None else [str(ia[first_diff])[:300], str(ib[first_diff])[:300]],
        "other_top_level_keys_differing": {k: [str(ra.get(k))[:80], str(rb.get(k))[:80]] for k in differing}}))


def mock_slice(path, start):
    rows = load_lines(path) if os.path.exists(path) else []
    return rows[start:]


def summarize_mock(rows):
    return {
        "n_requests": len(rows),
        "requests": [{"seq": r["seq"], "n_input": r["n_input"], "last_item_type": r["last_item_type"],
                      "n_tool_outputs": r["n_tool_outputs"],
                      "tail_types": r["input_types"][-3:],
                      "after_last_output": r.get("after_last_output", []),
                      "user_texts": [t[:60] for t in r["user_texts"]],
                      "outputs": r.get("outputs", []), "decision": (r["decision"].get("kind"), r["decision"].get("step"))}
                     for r in rows]}


def cmd_mock(a):
    print(json.dumps(summarize_mock(mock_slice(a.log, a.start))))


def cmd_verdict(a):
    drv = json.load(open(a.driver)) if a.driver and os.path.exists(a.driver) else {}
    rows = mock_slice(a.log, a.start)
    m = summarize_mock(rows)
    out = {"label": a.label, "driver": drv, "mock": m}
    reqs = m["requests"]
    final = drv.get("agent_text") or drv.get("agent_message") or ""
    done = "DONE" in (final or "")
    if not os.path.exists(a.log):
        # real mode: no request log, so judge from the driver's event stream alone. The report must
        # then be backed by checking the rollout for an added user message (see the doc's procedure).
        ok = done and not drv.get("resume_error") and not drv.get("turn_start_error") and drv.get("exit_code", 0) == 0
        out["verdict"] = ("CONTINUES (event stream only; confirm no user message in rollout)" if ok
                          else "FAILS_OR_NEEDS_USER_MESSAGE (see driver result)")
        out["why"] = " ".join(drv.get("stderr_tail") or [])
    elif drv.get("continue") == "none":
        out["verdict"] = ("RESUME_ONLY_NO_AUTOSTART (thread/resume alone sent no model request)"
                          if not reqs and not drv.get("autostart_after_resume") else "AUTOSTARTED_ON_RESUME")
    elif not reqs:
        stderr = " ".join(drv.get("stderr_tail") or [])
        out["verdict"] = "NEEDS_USER_MESSAGE (CLI refused: no model request sent)" if "No prompt provided" in stderr \
            else "FAILS (no model request sent)"
        out["why"] = stderr or json.dumps(drv.get("resume_error") or drv.get("turn_start_error") or "")
    else:
        first = reqs[0]
        # What the model sees AFTER the last tool result in its very first post-resume request. Anything
        # here was appended by Codex or by the caller; the tool-result history itself is unchanged.
        after = first["after_last_output"]
        aborted = [x for x in after if "<turn_aborted>" in x]
        context = [x for x in after if x.startswith("message:developer:") or "<environment_context>" in x]
        user_extra = [x for x in after if x not in aborted and x not in context]
        synth = any(o == "aborted" for o in first["outputs"])
        if not after and done:
            v = "CONTINUES_SAME_TASK_NO_USER_MESSAGE"
        elif aborted and not user_extra and done:
            v = "CONTINUES_AFTER_CODEX_INJECTED_TURN_ABORTED_MARKER"
        elif context and not aborted and not user_extra and done:
            v = "CONTINUES_NO_USER_MESSAGE_CODEX_REFRESHED_CONTEXT"
        elif done:
            v = "CONTINUES_BUT_WITH_EXTRA_USER_MESSAGE"
        else:
            v = "STARTED_BUT_DID_NOT_FINISH"
        out["verdict"] = v
        out["synthetic_aborted_output"] = synth
        out["first_request_last_item"] = first["last_item_type"]
        out["appended_after_last_output"] = after
        out["extra_user_texts"] = user_extra
    print(json.dumps(out))


def pct(vals, q):
    """Nearest-rank percentile (q in 0..100): the ceil(q/100*n)-th smallest value."""
    s = sorted(vals)
    return s[max(0, math.ceil(q / 100.0 * len(s)) - 1)]


def stats(vals):
    vals = [v for v in vals if v is not None]
    if not vals:
        return None
    return {"n": len(vals), "median": round(statistics.median(vals), 1), "p90": round(pct(vals, 90), 1),
            "min": round(min(vals), 1), "max": round(max(vals), 1)}


METRICS = [
    ("appserver_cold", "app-server: cold spawn -> `initialize` response", "t_initialized_ms"),
    ("appserver_cold", "app-server: cold spawn -> thread/start response", "t_thread_start_response_ms"),
    ("appserver_cold", "app-server: cold spawn -> first assistant token (trivial prompt)", "t_first_agent_delta_ms"),
    ("exec_cold", "exec --json: cold spawn -> thread.started", "t_thread_started_ms"),
    ("exec_cold", "exec --json: cold spawn -> first assistant message (no deltas in exec)", "t_first_agent_message_ms"),
    ("appserver_resume_p1", "app-server resume (paused after tool 1): spawn -> initialize", "t_initialized_ms"),
    ("appserver_resume_p1", "app-server resume (paused after tool 1): spawn -> thread/resume response", "t_resume_response_ms"),
    ("appserver_resume_p1", "app-server resume (paused after tool 1): spawn -> next tool call started", "t_first_tool_started_ms"),
    ("appserver_resume_p1", "app-server resume (paused after tool 1): spawn -> first assistant token (end of task)", "t_first_agent_delta_ms"),
    ("appserver_resume_p3", "app-server resume (paused after tool 3): spawn -> first assistant token", "t_first_agent_delta_ms"),
    ("exec_resume_p1", "exec resume (paused after tool 1, prompt required): spawn -> next tool call started", "t_first_tool_started_ms"),
    ("exec_resume_p1", "exec resume (paused after tool 1, prompt required): spawn -> assistant message", "t_first_agent_message_ms"),
    ("exec_resume_p3", "exec resume (paused after tool 3, prompt required): spawn -> assistant message", "t_first_agent_message_ms"),
]


def cmd_table(a):
    lines = ["| Metric | n | median ms | p90 ms | min | max |", "|---|---|---|---|---|---|"]
    for group, label, field in METRICS:
        vals = []
        for d in a.results:   # several --results dirs are pooled into one population
            for f in sorted(glob.glob(os.path.join(d, f"lat-{group}-*.json"))):
                try:
                    vals.append(json.load(open(f)).get(field))
                except Exception:
                    pass
        st = stats(vals)
        if st:
            lines.append(f"| {label} | {st['n']} | {st['median']} | {st['p90']} | {st['min']} | {st['max']} |")
        else:
            lines.append(f"| {label} | 0 | - | - | - | - |")
    print("\n".join(lines))


def cmd_verdicts(a):
    lines = ["| Variant | Verdict | First model request after resume | Notes |", "|---|---|---|---|"]
    for f in sorted(glob.glob(os.path.join(a.results, "v-*.json"))):
        if f.endswith(".drv.json"):
            continue
        try:
            v = json.load(open(f))
        except Exception:
            continue
        reqs = (v.get("mock") or {}).get("requests") or []
        first = reqs[0] if reqs else None
        drv = v.get("driver") or {}
        shape = (f"n_input={first['n_input']}, last={first['last_item_type']}, tool_outputs={first['n_tool_outputs']}"
                 if first else "none sent")
        notes = []
        if v.get("synthetic_aborted_output"):
            notes.append('orphaned call got synthetic output "aborted"')
        if v.get("appended_after_last_output"):
            notes.append("appended after last result: " + " | ".join(t[:55] for t in v["appended_after_last_output"]))
        if drv.get("turns_after_resume"):
            notes.append("last turn status after resume: " + str((drv["turns_after_resume"] or [{}])[-1].get("status")))
        if drv.get("resume_error"):
            notes.append("resume error: " + str(drv["resume_error"])[:70])
        if drv.get("turn_start_error"):
            notes.append("turn/start error: " + str(drv["turn_start_error"])[:70])
        if v.get("why"):
            notes.append(str(v["why"])[:70])
        lines.append(f"| {v['label']} | {v['verdict']} | {shape} | {'; '.join(notes)} |")
    print("\n".join(lines))


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    vs = sub.add_parser("verdicts")
    vs.add_argument("--results", required=True)
    dr = sub.add_parser("diff-requests")
    dr.add_argument("--log", required=True)
    dr.add_argument("--a-seq", type=int, required=True)
    dr.add_argument("--b-seq", type=int, required=True)
    rs = sub.add_parser("rewrite-sqlite")
    rs.add_argument("--db", required=True)
    rs.add_argument("--old", required=True)
    rs.add_argument("--new", required=True)
    t = sub.add_parser("truncate")
    t.add_argument("--rollout", required=True)
    t.add_argument("--after-record", default='"function_call_output"')
    t.add_argument("--nth", type=int, default=1)
    t.add_argument("--torn", action="store_true")
    m = sub.add_parser("mock")
    m.add_argument("--log", required=True)
    m.add_argument("--start", type=int, default=0)
    v = sub.add_parser("verdict")
    v.add_argument("--label", required=True)
    v.add_argument("--driver")
    v.add_argument("--log", required=True)
    v.add_argument("--start", type=int, default=0)
    tb = sub.add_parser("table")
    tb.add_argument("--results", required=True, action="append")
    a = ap.parse_args()
    {"truncate": cmd_truncate, "mock": cmd_mock, "verdict": cmd_verdict, "table": cmd_table,
     "verdicts": cmd_verdicts, "rewrite-sqlite": cmd_rewrite_sqlite,
     "diff-requests": cmd_diff_requests}[a.cmd](a)


if __name__ == "__main__":
    main()
