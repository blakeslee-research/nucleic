#!/usr/bin/env python3
"""Summarise spike runs.

  analyze.py summary ROOT                 markdown table: one row per run directory
  analyze.py latency ROOT PREFIX [PHASE]  median / p90 over runs named PREFIX-<n>
                                          (PHASE = cold | resume | halt; default: inferred)
  analyze.py collect ROOT OUTDIR          copy compact evidence for every run into OUTDIR
                                          (stream_event lines dropped, secrets scrubbed)
"""
import glob, json, math, os, re, shutil, statistics, sys


def load_events(path):
    out = []
    if not os.path.exists(path):
        return out
    for l in open(path):
        try:
            w = json.loads(l)
            o = json.loads(w["line"])
            o["_t"] = w["t"]
            out.append(o)
        except Exception:
            pass
    return out


def phase_of(run):
    for p in ("resume", "cold", "halt"):
        if os.path.exists(os.path.join(run, p + ".timing.json")):
            return p
    return None


def tools_of(events):
    names = []
    for o in events:
        if o.get("type") == "assistant":
            for b in (o.get("message", {}).get("content") or []):
                if isinstance(b, dict) and b.get("type") == "tool_use":
                    names.append(b.get("name"))
    return names


def summary(root):
    rows = []
    for run in sorted(glob.glob(os.path.join(root, "runs", "*"))):
        ph = phase_of(run)
        if not ph:
            continue
        ev = load_events(os.path.join(run, ph + ".events.jsonl"))
        tim = json.load(open(os.path.join(run, ph + ".timing.json")))
        res = next((o for o in ev if o.get("type") == "result"), {})
        err = ""
        ep = os.path.join(run, ph + ".events.jsonl.stderr")
        if os.path.exists(ep):
            err = open(ep, errors="replace").read().strip().splitlines()[:1]
            err = err[0][:90] if err else ""
        wd = os.path.join(run, "work-after-resume" if ph == "resume" else "work-at-halt")
        b = os.path.join(wd, "b.txt")
        rows.append((os.path.basename(run), ph, tim.get("returncode"),
                     res.get("terminal_reason") or res.get("stop_reason") or "-",
                     ">".join(tools_of(ev)) or "-",
                     "yes" if os.path.exists(b) else "no",
                     ((res.get("result") or "")[:40].replace("\n", " ") or "-"),
                     err or "-"))
    print("| run | phase | rc | terminal/stop reason | tool calls issued | b.txt | result text | stderr |")
    print("|---|---|---|---|---|---|---|---|")
    for r in rows:
        print("| " + " | ".join(str(x) for x in r) + " |")
    for run in sorted(glob.glob(os.path.join(root, "runs", "*"))):
        hops = sorted(glob.glob(os.path.join(run, "hop*.timing.json")),
                      key=lambda p: int(re.findall(r"hop(\d+)", p)[0]))
        if not hops:
            continue
        print(f"\nStep loop `{os.path.basename(run)}` (one tool call per --resume hop):\n")
        print("| hop | rc | terminal reason | deferred tool | first_block_start (s) | exit (s) |")
        print("|---|---|---|---|---|---|")
        for tp in hops:
            ph = os.path.basename(tp)[: -len(".timing.json")]
            t = json.load(open(tp))
            res = next((o for o in load_events(os.path.join(run, ph + ".events.jsonl"))
                        if o.get("type") == "result"), {})
            print(f"| {ph[3:]} | {t.get('returncode')} | {res.get('terminal_reason')} | "
                  f"{(res.get('deferred_tool_use') or {}).get('name', '-')} | "
                  f"{t.get('first_block_start', '-')} | {t.get('exit')} |")


def pct(xs, p):
    xs = sorted(xs)
    if not xs:
        return float("nan")
    k = (len(xs) - 1) * p
    lo, hi = math.floor(k), math.ceil(k)
    return xs[lo] + (xs[hi] - xs[lo]) * (k - lo)


def latency(root, prefix, phase=None):
    runs = sorted(glob.glob(os.path.join(root, "runs", prefix + "-*")))
    metrics = ["first_line", "first_block_start", "first_delta", "first_assistant",
               "first_text_delta", "first_tool_use_start", "first_tool_use", "result", "exit"]
    data = {m: [] for m in metrics}
    retries = 0
    n = 0
    for run in runs:
        ph = phase or phase_of(run)
        tp = os.path.join(run, ph + ".timing.json")
        if not os.path.exists(tp):
            continue
        t = json.load(open(tp))
        if t.get("returncode") != 0:
            continue
        n += 1
        retries += int(open(os.path.join(run, ph + ".retries")).read().strip() or 0) \
            if os.path.exists(os.path.join(run, ph + ".retries")) else 0
        for m in metrics:
            if t.get(m) is not None:
                data[m].append(t[m])
    print(f"### {prefix} (n={n}, 429-retries={retries}), seconds since spawn\n")
    print("| marker | n | median | p90 | min | max |")
    print("|---|---|---|---|---|---|")
    for m in metrics:
        xs = data[m]
        if xs:
            print(f"| {m} | {len(xs)} | {statistics.median(xs):.3f} | {pct(xs, .9):.3f} | {min(xs):.3f} | {max(xs):.3f} |")


SCRUB = re.compile(r"(Bearer\s+\S+|sk-ant-\S+|\"(?:accessToken|refreshToken|authorization|x-api-key)\"\s*:\s*\"[^\"]*\")", re.I)


# Runs whose verbatim stream-json (stream_event deltas dropped), hook log and transcripts are kept.
# Every other run keeps only timing + its result line + stderr, to stay under ~300 KB.
KEY_RUNS = {
    "h-postcontinue-false", "h-postkill", "h-posthold-flushed", "h-predefer2", "h-prekill2",
    "r-D2-empty", "r-D2-stdin-sj",
    "r-D2-diffnew-rewrite", "r-S1-empty", "r-S1-stdin-sj", "r-S1-newprompt",
    "qn-p-dropresult", "s-loop", "h-parallel", "r-parallel",
    "h-sj-closed", "h-sj-open", "r-sj-closed-closed", "r-sj-open-open",
}
# The subset of KEY_RUNS whose session transcripts are kept as well (they are the large files).
TRANSCRIPT_RUNS = {"h-postcontinue-false", "h-posthold-flushed", "h-predefer2", "h-prekill2",
                   "h-postkill", "s-loop"}


def collect(root, outdir):
    os.makedirs(outdir, exist_ok=True)
    for run in sorted(glob.glob(os.path.join(root, "runs", "*"))):
        name = os.path.basename(run)
        timings = sorted(glob.glob(os.path.join(run, "*.timing.json")))
        if not timings:
            continue
        full = name in KEY_RUNS
        dst = os.path.join(outdir, name)
        os.makedirs(dst, exist_ok=True)
        for tp in timings:
            ph = os.path.basename(tp)[: -len(".timing.json")]
            ep = os.path.join(run, ph + ".events.jsonl")
            shutil.copy(tp, dst)
            for extra in (ph + ".events.jsonl.stderr", ph + ".retries"):
                p = os.path.join(run, extra)
                if os.path.exists(p) and os.path.getsize(p):
                    shutil.copy(p, dst)
            if full:
                with open(os.path.join(dst, ph + ".events.nostream.jsonl"), "w") as f:
                    for l in open(ep):
                        try:
                            o = json.loads(json.loads(l)["line"])
                        except Exception:
                            o = {}
                        if o.get("type") == "stream_event":
                            continue
                        f.write(SCRUB.sub("<scrubbed>", l))
        if not full:
            continue
        for extra in ("session_id", "allow.txt"):
            p = os.path.join(run, extra)
            if os.path.exists(p):
                shutil.copy(p, dst)
        hl = os.path.join(run, "state", "hooks.log")
        if os.path.exists(hl):
            shutil.copy(hl, dst)
        if name not in TRANSCRIPT_RUNS:
            continue
        # transcripts: host A at halt, host B after resume (last hop for s-loop)
        for cfg, tag in (("cfgA-final", "transcript-at-halt"), ("cfgB", "transcript-after-resume")):
            for t in glob.glob(os.path.join(run, cfg, "projects", "*", "*.jsonl"))[:1]:
                with open(os.path.join(dst, tag + ".jsonl"), "w") as f:
                    for l in open(t):
                        if len(l) > 3000:
                            # bulky context attachments (skill/tool listings...): keep identity, drop body
                            try:
                                o = json.loads(l)
                                a = o.get("attachment") or {}
                                if o.get("type") == "attachment":
                                    l = json.dumps({"type": "attachment", "uuid": o.get("uuid"),
                                                    "parentUuid": o.get("parentUuid"),
                                                    "attachment": {"type": a.get("type")},
                                                    "_trimmed_bytes": len(l)}) + "\n"
                            except Exception:
                                pass
                        f.write(SCRUB.sub("<scrubbed>", l))


if __name__ == "__main__":
    cmd = sys.argv[1]
    if cmd == "summary":
        summary(sys.argv[2])
    elif cmd == "latency":
        latency(sys.argv[2], sys.argv[3], sys.argv[4] if len(sys.argv) > 4 else None)
    elif cmd == "collect":
        collect(sys.argv[2], sys.argv[3])
    else:
        sys.exit(__doc__)
