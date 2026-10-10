#!/usr/bin/env python3
"""Analyze lan-rtt.sh CSVs (F4 spike; docs/spikes/F4_TWO_MAC_PROCEDURE.md section B).

For each CSV prints RTT percentiles, jitter, loss, the longest gap between received samples,
a verdict against the B4 proposal (p99 RTT <= 5 ms over 60 s on a direct LAN/wired path, both
ends on AC), and what a 100 ms heartbeat would have seen for miss tolerances 2, 3 and 5.

Definitions (all stated so the numbers can be reproduced by hand):
  * percentile: nearest-rank, v[ceil(p/100 * n) - 1] over the received RTTs.
  * jitter: p99 of |rtt[i] - rtt[i-1]| over consecutive sequence numbers that both returned.
  * loss: sent samples with no echo within the grace window / samples sent.
  * gap: time between consecutive echo arrivals (arrival = send time + rtt). The start and the
    end of the run count as arrivals, so an outage at either end is a gap too.
  * heartbeat model: a beat is expected every H ms (--heartbeat-ms, default 100). With miss
    tolerance K the peer is declared dead once the silence exceeds (K + 1) * H, i.e. K beats
    may be missed and the next one decides. The count printed per K is the number of times
    that would have fired in the run: each one is a false takeover on a healthy link.

Pure Python 3 standard library.
"""
import argparse
import csv
import math
import sys

TOLERANCES = (2, 3, 5)


def parse(path):
    meta, rows, data_lines = {}, [], []
    with open(path, newline="") as f:
        for line in f:
            s = line.strip()
            if s.startswith("#"):
                k, _, v = s[1:].strip().partition("=")
                meta[k.strip()] = v.strip()
            elif s:
                data_lines.append(s)
    for r in csv.DictReader(data_lines):
        t = float(r["t_send_s"]) if r.get("t_send_s") else None
        v = float(r["rtt_ms"]) if r.get("rtt_ms") else None
        rows.append((int(r["seq"]), t, v))
    return meta, rows


def pct(sorted_vals, p):
    if not sorted_vals:
        return float("nan")
    k = max(1, math.ceil(p / 100.0 * len(sorted_vals)))
    return sorted_vals[k - 1]


def analyze(path, a):
    meta, rows = parse(path)
    sent = [(s, t, v) for s, t, v in rows if t is not None]
    got = [(s, t, v) for s, t, v in sent if v is not None]
    res = {"path": path, "meta": meta, "sent": len(sent), "received": len(got)}
    if not got:
        res["verdict"] = "NO DATA (no echoes received)"
        return res
    rtts = sorted(v for _, _, v in got)
    res.update(
        p50=pct(rtts, 50), p90=pct(rtts, 90), p99=pct(rtts, 99), max=rtts[-1],
        min=rtts[0], loss=100.0 * (len(sent) - len(got)) / len(sent))

    by_seq = {s: v for s, _, v in got}
    diffs = sorted(abs(v - by_seq[s - 1]) for s, v in by_seq.items() if s - 1 in by_seq)
    res["jitter_p99"] = pct(diffs, 99)
    res["jitter_max"] = diffs[-1] if diffs else float("nan")

    t_first, t_last = sent[0][1], sent[-1][1]
    arrivals = sorted(t + v / 1000.0 for _, t, v in got)
    marks = [t_first] + arrivals + [max(t_last, arrivals[-1])]
    gaps = [b - a_ for a_, b in zip(marks, marks[1:])]
    res["longest_gap_ms"] = max(gaps) * 1000.0

    # Observed span: first to last send plus one interval, compared with what was asked for.
    interval_ms = float(meta.get("interval_ms", a.heartbeat_ms))
    span = (t_last - t_first) + interval_ms / 1000.0
    res["span_s"] = span
    expected = float(meta.get("duration_s", span))
    res["expected_s"] = expected

    h = a.heartbeat_ms / 1000.0
    res["heartbeat_ms"] = a.heartbeat_ms
    res["interval_ms"] = interval_ms
    runs = [max(0, round(g / h) - 1) for g in gaps]
    res["worst_run"] = max(runs)
    res["missed_total"] = sum(runs)
    res["miss"] = {}
    for k in TOLERANCES:
        thr = (k + 1) * h
        res["miss"][k] = sum(1 for g in gaps if g > thr)
    res["run_hist"] = {n: sum(1 for r in runs if r >= n) for n in (1, 2, 3, 4, 6)}

    phase = meta.get("phase", "idle")
    caveats = []
    if span < a.min_duration - 1.0:
        verdict = "INSUFFICIENT (%.0f s observed < %.0f s required)" % (span, a.min_duration)
    elif res["p99"] <= a.threshold_ms:
        verdict = "PASS (p99 %.3f ms <= %.1f ms over %.0f s)" % (res["p99"], a.threshold_ms, span)
    else:
        verdict = "FAIL (p99 %.3f ms > %.1f ms over %.0f s)" % (res["p99"], a.threshold_ms, span)
    if phase == "load":
        verdict += " [under load: informational, B4 eligibility is judged on the idle run]"
    res["verdict"] = verdict

    if abs(interval_ms - a.heartbeat_ms) > 1e-6:
        caveats.append("probe interval %.0f ms != heartbeat model %.0f ms; heartbeat counts are an "
                       "approximation" % (interval_ms, a.heartbeat_ms))
    power = meta.get("power_source", "unknown")
    if "AC" not in power:
        caveats.append("this end was on '%s', not AC (B4 needs both ends on AC)" % power)
    medium = meta.get("medium", "unknown")
    if medium in ("loopback", "tunnel", "other", "unknown"):
        caveats.append("medium is '%s': not a direct LAN/wired measurement" % medium)
    if medium == "loopback" or str(meta.get("peer_ip", "")).startswith("127."):
        caveats.append("LOOPBACK - these numbers say nothing about a real link")
    gw = meta.get("gateway", "none")
    if gw not in ("none", "") and not gw.startswith("link#"):
        caveats.append("peer reached via gateway %s (not the same L2 segment)" % gw)
    if res["loss"] > 0:
        caveats.append("%.2f%% loss" % res["loss"])
    if int(meta.get("send_slips", "0") or 0) > 0:
        caveats.append("%s send slip(s): the prober itself stalled; treat the worst samples with "
                       "suspicion" % meta["send_slips"])
    res["caveats"] = caveats
    return res


def report(r, a):
    m = r["meta"]
    print("== %s" % r["path"])
    print("   host=%s  peer=%s  medium=%s  iface=%s  phase=%s  power=%s" % (
        m.get("host", "?"), m.get("peer", "?"), m.get("medium", "?"), m.get("iface", "?"),
        m.get("phase", "?"), m.get("power_source", "?")))
    print("   link: %s" % m.get("link", "?"))
    if "received" not in r or r["received"] == 0:
        print("   sent=%d received=0\n   verdict: %s\n" % (r["sent"], r["verdict"]))
        return
    print("   samples: sent=%d received=%d loss=%.2f%%  span=%.1f s (asked %.0f s)" % (
        r["sent"], r["received"], r["loss"], r["span_s"], r["expected_s"]))
    print("   RTT ms : min=%.3f p50=%.3f p90=%.3f p99=%.3f max=%.3f" % (
        r["min"], r["p50"], r["p90"], r["p99"], r["max"]))
    print("   jitter : p99 |d rtt|=%.3f ms  max=%.3f ms" % (r["jitter_p99"], r["jitter_max"]))
    print("   longest gap between echoes: %.1f ms" % r["longest_gap_ms"])
    h = r["heartbeat_ms"]
    print("   %.0f ms heartbeat: %d missed beats total, worst run %d beats; runs >=1/2/3/4/6 beats: "
          "%d/%d/%d/%d/%d" % (h, r["missed_total"], r["worst_run"], r["run_hist"][1],
                              r["run_hist"][2], r["run_hist"][3], r["run_hist"][4],
                              r["run_hist"][6]))
    for k in TOLERANCES:
        print("     tolerate %d misses (declare dead after %.0f ms silence): %d false declaration(s)" % (
            k, (k + 1) * h, r["miss"][k]))
    if m.get("nic_ibytes_delta"):
        ib, ob = int(m["nic_ibytes_delta"]), int(m.get("nic_obytes_delta", "0"))
        print("   NIC bytes during run: in=%d out=%d  (avg in %.1f Mbit/s, out %.1f Mbit/s)" % (
            ib, ob, ib * 8 / r["span_s"] / 1e6, ob * 8 / r["span_s"] / 1e6))
    print("   verdict: %s" % r["verdict"])
    for c in r["caveats"]:
        print("   caveat : %s" % c)
    print()


def md_row(r):
    m = r["meta"]
    if not r.get("received"):
        return "| %s | %s | no data | | | | | | | | | |" % (m.get("host", "?"), m.get("phase", "?"))
    return "| %s -> %s | %s / %s | %s | %.3f | %.3f | %.3f | %.3f | %.3f | %.2f%% | %.0f ms | %d / %d / %d | %s |" % (
        m.get("host", "?"), m.get("peer", "?"), m.get("medium", "?"), m.get("phase", "?"),
        m.get("link", "?"), r["p50"], r["p90"], r["p99"], r["max"], r["jitter_p99"], r["loss"],
        r["longest_gap_ms"], r["miss"][2], r["miss"][3], r["miss"][5],
        r["verdict"].split(" ")[0])


def main():
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("csv", nargs="+", help="one or more lan-rtt.sh CSV files")
    p.add_argument("--threshold-ms", type=float, default=5.0, help="p99 RTT limit (default 5)")
    p.add_argument("--min-duration", type=float, default=60.0, help="required span, s (default 60)")
    p.add_argument("--heartbeat-ms", type=float, default=100.0, help="heartbeat model (default 100)")
    p.add_argument("--md", action="store_true",
                   help="also print a markdown table row per file for the results template")
    a = p.parse_args()
    results = []
    for path in a.csv:
        try:
            r = analyze(path, a)
        except (OSError, KeyError, ValueError) as e:
            print("== %s\n   cannot read: %s\n" % (path, e))
            continue
        results.append(r)
        report(r, a)
    if a.md and results:
        print("| route | medium / phase | link | p50 | p90 | p99 | max | jitter p99 | loss | longest gap | "
              "false decl. K=2/3/5 | verdict |")
        print("|---|---|---|---|---|---|---|---|---|---|---|---|")
        for r in results:
            print(md_row(r))
    return 0


if __name__ == "__main__":
    sys.exit(main())
