#!/usr/bin/env python3
"""Pressure harness for the control-socket / token-proxy Unix transport (A2).

Gathers evidence before anyone changes a capacity constant: it drives controlled load against a
Unix socket and classifies every outcome the way ControlSocketTelemetry does, so a ramp's numbers
line up with the app's own counters.

  python3 -I scripts/diagnostics/proxy-pressure-harness.py --self-test
  python3 -I scripts/diagnostics/proxy-pressure-harness.py --fixture ramp --max-clients 64
  python3 -I scripts/diagnostics/proxy-pressure-harness.py --socket /path/to.sock --scenario idle

Scenarios (all bounded in clients, duration and bytes):
  ramp      open clients in steps, send one tiny request each, record the outcome mix and latency
  slow      clients that trickle the request head one byte at a time (header-deadline pressure)
  idle      clients that connect and send nothing (connection-slot and idle-deadline pressure)
  lowfd     a child process with a small RLIMIT_NOFILE connects until EMFILE (real fd exhaustion)

Targets: by default a disposable in-process fixture server (a bounded-admission HTTP responder on a
temporary Unix socket, like the real server's admission shape but with no product code in it).
`--socket` points the same scenarios at an existing listener instead; the harness only ever
connects, writes one bodyless GET, and closes. It never sends a
credential, a body or an authorization header, and it never reads more than MAX_READ bytes.

Stdlib only. Output is one JSON document on stdout (schema 1).
"""

import argparse
import errno
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time

SCHEMA = 1
MAX_READ = 4096
MAX_CLIENTS_CAP = 512
MAX_SECONDS_CAP = 60.0
BOUNDS_MS = [1, 5, 10, 50, 100, 500, 1000, 5000, 15000, 30000]
REQUEST = b"GET /pressure-probe HTTP/1.1\r\nHost: probe\r\nConnection: close\r\n\r\n"

# Outcome names mirror ControlSocketFailureKind.
OK = "ok"
UNIX_CONNECT_FAILURE = "unix-connect-failure"
ADMISSION_REJECTION = "admission-rejection"
REQUEST_TIMEOUT = "request-timeout"
PEER_EOF = "peer-eof"
PEER_RESET = "peer-reset"
UPSTREAM_HTTP_FAILURE = "upstream-http-failure"
FD_EXHAUSTION = "fd-exhaustion"
OTHER = "other"


def now():
    return time.monotonic()


class Histogram:
    """Fixed-bucket latency histogram; the last slot is the overflow."""

    def __init__(self):
        self.counts = [0] * (len(BOUNDS_MS) + 1)
        self.samples = 0
        self.max_ms = 0.0

    def add(self, ms):
        self.samples += 1
        self.max_ms = max(self.max_ms, ms)
        for i, bound in enumerate(BOUNDS_MS):
            if ms <= bound:
                self.counts[i] += 1
                return
        self.counts[-1] += 1

    def to_json(self):
        return {"bounds_ms": BOUNDS_MS, "counts": self.counts, "samples": self.samples,
                "max_ms": round(self.max_ms, 3)}


class Tally:
    """Thread-safe bounded outcome counters: closed key set, errno table capped."""

    ERRNO_CAP = 16

    def __init__(self):
        self.lock = threading.Lock()
        self.outcomes = {}
        self.errnos = {}
        self.latency = Histogram()

    def record(self, outcome, ms, err=None):
        with self.lock:
            self.outcomes[outcome] = self.outcomes.get(outcome, 0) + 1
            self.latency.add(ms)
            if err is not None:
                key = errno.errorcode.get(err, str(err))
                if key not in self.errnos and len(self.errnos) >= self.ERRNO_CAP:
                    key = "overflow"
                self.errnos[key] = self.errnos.get(key, 0) + 1

    def to_json(self):
        with self.lock:
            return {"outcomes": dict(sorted(self.outcomes.items())),
                    "errnos": dict(sorted(self.errnos.items())),
                    "latency": self.latency.to_json()}


def classify_exception(exc):
    """Sorts a client-side socket error into an outcome and its errno."""
    err = getattr(exc, "errno", None)
    if isinstance(exc, socket.timeout):
        return REQUEST_TIMEOUT, None
    if err in (errno.EMFILE, errno.ENFILE):
        return FD_EXHAUSTION, err
    if err in (errno.ECONNRESET, errno.EPIPE):
        return PEER_RESET, err
    if err in (errno.ENOENT, errno.ECONNREFUSED, errno.EAGAIN, errno.ETIMEDOUT):
        return UNIX_CONNECT_FAILURE, err
    return OTHER, err


def classify_status(status):
    if status == 200:
        return OK
    if status in (429, 503):
        return ADMISSION_REJECTION
    if status in (502, 504):
        return UPSTREAM_HTTP_FAILURE
    return OTHER


def one_request(path, tally, timeout, send=REQUEST, trickle=False, hold=False):
    """One client: connect, optionally trickle/hold, read the status line, classify, record."""
    started = now()
    sock = None
    try:
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(timeout)
        try:
            sock.connect(path)
        except OSError as exc:
            if isinstance(exc, socket.timeout):
                outcome, err = UNIX_CONNECT_FAILURE, errno.ETIMEDOUT
            else:
                outcome, err = classify_exception(exc)
                if outcome != FD_EXHAUSTION:
                    outcome = UNIX_CONNECT_FAILURE
            tally.record(outcome, (now() - started) * 1000, err)
            return
        if hold:
            time.sleep(timeout)
        if trickle:
            for byte in send:
                sock.sendall(bytes([byte]))
                time.sleep(max(timeout / (len(send) + 1), 0.001))
        else:
            sock.sendall(send)
        data = sock.recv(MAX_READ)
        if not data:
            tally.record(PEER_EOF, (now() - started) * 1000)
            return
        try:
            status = int(data.split(b" ", 2)[1])
        except (IndexError, ValueError):
            tally.record(OTHER, (now() - started) * 1000)
            return
        tally.record(classify_status(status), (now() - started) * 1000)
    except OSError as exc:
        outcome, err = classify_exception(exc)
        tally.record(outcome, (now() - started) * 1000, err)
    finally:
        if sock is not None:
            try:
                sock.close()
            except OSError:
                pass


# MARK: Fixture

class Fixture:
    """A disposable bounded-admission Unix HTTP responder.

    Admission is deliberately the same shape as the real server's (a connection cap answered with
    503 and a close) but the numbers are the fixture's own; this proves the harness and gives a
    reference mix, it does not measure the product's limits.
    """

    def __init__(self, directory, max_connections=32, header_deadline=1.0, service_ms=0):
        self.path = os.path.join(directory, "fixture.sock")
        self.max_connections = max_connections
        self.header_deadline = header_deadline
        self.service_ms = service_ms
        self.active = 0
        self.peak = 0
        self.rejected = 0
        self.lock = threading.Lock()
        self.stopping = threading.Event()
        self.listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.listener.bind(self.path)
        self.listener.listen(128)
        self.listener.settimeout(0.1)
        self.thread = threading.Thread(target=self._accept_loop, daemon=True)

    def start(self):
        self.thread.start()
        return self

    def stop(self):
        self.stopping.set()
        self.thread.join(timeout=2)
        try:
            self.listener.close()
        finally:
            try:
                os.unlink(self.path)
            except OSError:
                pass

    def stats(self):
        with self.lock:
            return {"active": self.active, "peak": self.peak, "rejected": self.rejected,
                    "max_connections": self.max_connections}

    def _accept_loop(self):
        while not self.stopping.is_set():
            try:
                conn, _ = self.listener.accept()
            except socket.timeout:
                continue
            except OSError:
                return
            with self.lock:
                admitted = self.active < self.max_connections
                if admitted:
                    self.active += 1
                    self.peak = max(self.peak, self.active)
                else:
                    self.rejected += 1
            if not admitted:
                try:
                    conn.sendall(b"HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\n"
                                 b"Connection: close\r\n\r\n")
                except OSError:
                    pass
                conn.close()
                continue
            threading.Thread(target=self._serve, args=(conn,), daemon=True).start()

    def _serve(self, conn):
        try:
            conn.settimeout(self.header_deadline)
            buf = b""
            while b"\r\n\r\n" not in buf and len(buf) < MAX_READ:
                chunk = conn.recv(256)
                if not chunk:
                    return
                buf += chunk
            if self.service_ms:
                time.sleep(self.service_ms / 1000)
            conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
        except (OSError, socket.timeout):
            pass
        finally:
            conn.close()
            with self.lock:
                self.active -= 1


# MARK: Scenarios

def run_threads(count, target, deadline):
    threads = [threading.Thread(target=target, daemon=True) for _ in range(count)]
    for t in threads:
        t.start()
    for t in threads:
        t.join(timeout=max(deadline - now(), 0.1))


def scenario_ramp(path, max_clients, steps, timeout, pause):
    steps = max(1, steps)
    report = []
    for step in range(1, steps + 1):
        clients = max(1, max_clients * step // steps)
        tally = Tally()
        started = now()
        run_threads(clients, lambda: one_request(path, tally, timeout), now() + timeout + 5)
        entry = tally.to_json()
        entry.update({"clients": clients, "wall_ms": round((now() - started) * 1000, 1)})
        report.append(entry)
        time.sleep(pause)
    return {"steps": report}


def scenario_slow(path, clients, timeout):
    tally = Tally()
    run_threads(clients, lambda: one_request(path, tally, timeout, trickle=True),
                now() + timeout * 3 + 5)
    return tally.to_json()


def scenario_idle(path, clients, timeout):
    tally = Tally()
    run_threads(clients, lambda: one_request(path, tally, timeout, send=b"", hold=True),
                now() + timeout * 3 + 5)
    return tally.to_json()


LOWFD_CHILD = r"""
import errno, json, resource, socket, sys
path, limit, attempts = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
resource.setrlimit(resource.RLIMIT_NOFILE, (limit, limit))
held, failures = [], {}
for _ in range(attempts):
    try:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.connect(path)
        held.append(s)
    except OSError as exc:
        key = errno.errorcode.get(exc.errno, str(exc.errno))
        failures[key] = failures.get(key, 0) + 1
        break
print(json.dumps({"connected": len(held), "limit": limit, "failures": failures}))
"""


def scenario_lowfd(path, limit, attempts):
    """A child with a small RLIMIT_NOFILE connects until the kernel says EMFILE (real exhaustion)."""
    proc = subprocess.run(
        [sys.executable, "-I", "-c", LOWFD_CHILD, path, str(limit), str(attempts)],
        capture_output=True, text=True, timeout=30)
    if proc.returncode != 0:
        return {"error": "child-failed", "returncode": proc.returncode,
                "stderr": proc.stderr[-200:]}
    result = json.loads(proc.stdout)
    result["exhausted"] = "EMFILE" in result["failures"] or "ENFILE" in result["failures"]
    return result


# MARK: Driver

def clamp(value, low, high):
    return max(low, min(high, value))


def run(args):
    max_clients = clamp(args.max_clients, 1, MAX_CLIENTS_CAP)
    timeout = clamp(args.timeout, 0.05, MAX_SECONDS_CAP)
    scenarios = ["ramp", "slow", "idle", "lowfd"] if args.scenario == "all" else [args.scenario]
    tmp = None
    fixture = None
    path = args.socket
    try:
        if path is None:
            tmp = tempfile.mkdtemp(prefix="pressure-")
            fixture = Fixture(tmp, max_connections=args.fixture_limit,
                              header_deadline=timeout, service_ms=args.service_ms).start()
            path = fixture.path
        report = {"schema": SCHEMA, "target": "fixture" if fixture else "socket",
                  "max_clients": max_clients, "timeout_s": timeout, "scenarios": {}}
        for name in scenarios:
            if name == "ramp":
                report["scenarios"][name] = scenario_ramp(
                    path, max_clients, args.steps, timeout, pause=min(timeout / 4, 0.25))
            elif name == "slow":
                report["scenarios"][name] = scenario_slow(path, min(max_clients, 16), timeout)
            elif name == "idle":
                report["scenarios"][name] = scenario_idle(path, min(max_clients, 64), timeout)
            elif name == "lowfd":
                report["scenarios"][name] = scenario_lowfd(path, args.fd_limit, max_clients + 64)
        if fixture:
            report["fixture"] = fixture.stats()
        return report
    finally:
        if fixture:
            fixture.stop()
        if tmp:
            try:
                os.rmdir(tmp)
            except OSError:
                pass


def self_test():
    """Exercises every scenario against a tiny fixture and asserts the outcome shape."""
    args = argparse.Namespace(
        socket=None, scenario="all", max_clients=24, steps=3, timeout=0.4, fd_limit=24,
        fixture_limit=8, service_ms=300, fixture=None)
    report = run(args)
    ramp = report["scenarios"]["ramp"]["steps"]
    assert len(ramp) == 3, ramp
    last = ramp[-1]["outcomes"]
    assert sum(last.values()) == ramp[-1]["clients"], last
    assert last.get(OK, 0) >= 1, last
    assert last.get(ADMISSION_REJECTION, 0) >= 1, ("fixture limit 8 < 24 clients", last)
    assert report["fixture"]["peak"] <= 8, report["fixture"]
    assert sum(report["scenarios"]["slow"]["outcomes"].values()) == 16
    assert sum(report["scenarios"]["idle"]["outcomes"].values()) == 24
    lowfd = report["scenarios"]["lowfd"]
    assert lowfd.get("exhausted") is True, lowfd
    assert lowfd["connected"] < 24, lowfd
    # Bounded: histogram shape is fixed whatever the load.
    assert len(report["scenarios"]["slow"]["latency"]["counts"]) == len(BOUNDS_MS) + 1
    json.dumps(report)
    print("self-test ok")
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("--socket", help="existing Unix socket to probe instead of the fixture")
    parser.add_argument("--fixture", choices=["ramp"], help="alias: run the ramp on the fixture")
    parser.add_argument("--scenario", choices=["ramp", "slow", "idle", "lowfd", "all"],
                        default="ramp")
    parser.add_argument("--max-clients", type=int, default=64)
    parser.add_argument("--steps", type=int, default=4)
    parser.add_argument("--timeout", type=float, default=2.0, help="per-client seconds")
    parser.add_argument("--fd-limit", type=int, default=32, help="RLIMIT_NOFILE for the lowfd child")
    parser.add_argument("--fixture-limit", type=int, default=32, help="fixture connection cap")
    parser.add_argument("--service-ms", type=int, default=0, help="fixture per-request hold")
    args = parser.parse_args(argv)
    if args.self_test:
        return self_test()
    if args.fixture == "ramp":
        args.scenario = "ramp"
    json.dump(run(args), sys.stdout, indent=2, sort_keys=True)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
