"""Vault V0 (macOS): serve site/ on 127.0.0.1:8000 and :8001 from one process, logging every request.

Usage: python3 serve2.py <site-dir> <logfile>
The log is the page-side record (report.js sends /r?...&len=N lengths only)."""
import functools
import http.server
import sys
import threading

site, log = sys.argv[1], sys.argv[2]
out = open(log, "a", buffering=1)


class H(http.server.SimpleHTTPRequestHandler):
    def log_message(self, fmt, *a):
        out.write("%s :%d %s\n" % (self.log_date_time_string(), self.server.server_address[1], fmt % a))


def run(port):
    http.server.ThreadingHTTPServer(("127.0.0.1", port), functools.partial(H, directory=site)).serve_forever()


threading.Thread(target=run, args=(8001,), daemon=True).start()
run(8000)
