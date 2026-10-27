"""Unit tests for scripts/diagnostics/proxy-pressure-harness.py (A2).

Run: python3 -I scripts/tests/test_proxy_pressure_harness.py
(-I drops the script directory from sys.path, so the harness, whose file name has a dash, is loaded
by path.)
"""

import errno
import importlib.util
import os
import socket
import sys
import tempfile
import unittest

HARNESS = os.path.join(
    os.path.dirname(os.path.abspath(__file__)), "..", "diagnostics", "proxy-pressure-harness.py"
)
spec = importlib.util.spec_from_file_location("proxy_pressure_harness", HARNESS)
harness = importlib.util.module_from_spec(spec)
sys.modules["proxy_pressure_harness"] = harness
spec.loader.exec_module(harness)


class HistogramTests(unittest.TestCase):
    def test_buckets_are_fixed_and_overflow_counts(self):
        h = harness.Histogram()
        for ms in (0.5, 5, 6, 40000):
            h.add(ms)
        self.assertEqual(len(h.counts), len(harness.BOUNDS_MS) + 1)
        self.assertEqual(h.counts[0], 1)  # <= 1
        self.assertEqual(h.counts[1], 1)  # <= 5
        self.assertEqual(h.counts[2], 1)  # <= 10
        self.assertEqual(h.counts[-1], 1)  # overflow
        self.assertEqual(h.samples, 4)
        self.assertEqual(h.max_ms, 40000)


class TallyTests(unittest.TestCase):
    def test_errno_table_is_capped_with_overflow_slot(self):
        t = harness.Tally()
        codes = [c for c in range(1, 200) if c in errno.errorcode][: harness.Tally.ERRNO_CAP + 8]
        for c in codes:
            t.record(harness.OTHER, 1.0, c)
        out = t.to_json()
        self.assertLessEqual(len(out["errnos"]), harness.Tally.ERRNO_CAP + 1)
        self.assertIn("overflow", out["errnos"])
        self.assertEqual(out["outcomes"][harness.OTHER], len(codes))


class ClassifyTests(unittest.TestCase):
    def test_exception_classes(self):
        self.assertEqual(harness.classify_exception(socket.timeout())[0], harness.REQUEST_TIMEOUT)
        for code, outcome in (
            (errno.EMFILE, harness.FD_EXHAUSTION),
            (errno.ENFILE, harness.FD_EXHAUSTION),
            (errno.ECONNRESET, harness.PEER_RESET),
            (errno.EPIPE, harness.PEER_RESET),
            (errno.ENOENT, harness.UNIX_CONNECT_FAILURE),
            (errno.ECONNREFUSED, harness.UNIX_CONNECT_FAILURE),
        ):
            self.assertEqual(harness.classify_exception(OSError(code, "x"))[0], outcome, code)

    def test_status_classes(self):
        self.assertEqual(harness.classify_status(200), harness.OK)
        self.assertEqual(harness.classify_status(503), harness.ADMISSION_REJECTION)
        self.assertEqual(harness.classify_status(429), harness.ADMISSION_REJECTION)
        self.assertEqual(harness.classify_status(502), harness.UPSTREAM_HTTP_FAILURE)
        self.assertEqual(harness.classify_status(418), harness.OTHER)


class ScenarioTests(unittest.TestCase):
    def test_connect_to_missing_socket_is_unix_connect_failure(self):
        with tempfile.TemporaryDirectory() as d:
            tally = harness.Tally()
            harness.one_request(os.path.join(d, "absent.sock"), tally, 0.5)
            out = tally.to_json()
            self.assertEqual(out["outcomes"], {harness.UNIX_CONNECT_FAILURE: 1})
            self.assertIn("ENOENT", out["errnos"])

    def test_fixture_admission_rejects_past_the_cap(self):
        with tempfile.TemporaryDirectory() as d:
            fixture = harness.Fixture(d, max_connections=2, header_deadline=1.0, service_ms=300)
            fixture.start()
            try:
                tally = harness.Tally()
                harness.run_threads(
                    6,
                    lambda: harness.one_request(fixture.path, tally, 2.0),
                    harness.now() + 10,
                )
                out = tally.to_json()["outcomes"]
                self.assertEqual(sum(out.values()), 6)
                self.assertGreaterEqual(out.get(harness.OK, 0), 2)
                self.assertGreaterEqual(out.get(harness.ADMISSION_REJECTION, 0), 1)
                self.assertLessEqual(fixture.stats()["peak"], 2)
            finally:
                fixture.stop()

    def test_idle_clients_hit_the_header_deadline_as_eof(self):
        with tempfile.TemporaryDirectory() as d:
            fixture = harness.Fixture(d, max_connections=8, header_deadline=0.2)
            fixture.start()
            try:
                report = harness.scenario_idle(fixture.path, 3, 0.5)
                self.assertEqual(sum(report["outcomes"].values()), 3)
            finally:
                fixture.stop()

    def test_lowfd_child_reaches_emfile(self):
        with tempfile.TemporaryDirectory() as d:
            fixture = harness.Fixture(d, max_connections=256, header_deadline=2.0)
            fixture.start()
            try:
                result = harness.scenario_lowfd(fixture.path, 24, 200)
                self.assertTrue(result["exhausted"], result)
                self.assertLess(result["connected"], 24)
            finally:
                fixture.stop()

    def test_client_counts_are_clamped(self):
        args = harness.argparse.Namespace(
            socket=None, scenario="ramp", max_clients=10**9, steps=1, timeout=0.01,
            fd_limit=32, fixture_limit=4, service_ms=0, fixture=None,
        )
        self.assertEqual(
            harness.clamp(args.max_clients, 1, harness.MAX_CLIENTS_CAP), harness.MAX_CLIENTS_CAP
        )


class SelfTest(unittest.TestCase):
    def test_self_test_passes(self):
        self.assertEqual(harness.self_test(), 0)


if __name__ == "__main__":
    unittest.main()
