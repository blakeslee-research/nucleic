#!/usr/bin/env python3
"""Summarise the TLS record layer of what the forwarder relayed (edge -tap output) and search it for a marker.

usage: tap_records.py MARKER FILE...   (files named NNNNN-<sni>.c2g / .g2c)
For each file: record counts by content type and the first record's type. Content type 22 is handshake, 23 is
application_data, 20 is change_cipher_spec, 21 is alert. In TLS 1.3 everything after ServerHello travels as type 23,
so a forwarder that sees only 22 (ClientHello, ServerHello) followed by 23 sees no certificate and no plaintext."""
import sys, collections

marker = sys.argv[1].encode()
names = {20: "change_cipher_spec", 21: "alert", 22: "handshake", 23: "application_data"}
total = collections.Counter()
hits = 0
for path in sys.argv[2:]:
    b = open(path, "rb").read()
    if marker in b:
        hits += 1
        print(f"MARKER FOUND in {path}")
    i, c, first = 0, collections.Counter(), None
    while i + 5 <= len(b):
        t, n = b[i], int.from_bytes(b[i + 3:i + 5], "big")
        if first is None:
            first = t
        c[t] += 1
        i += 5 + n
    leftover = len(b) - i
    for t, k in c.items():
        total[(path.rsplit(".", 1)[-1], names.get(t, t))] += k
    print(f"{path.split('/')[-1]:34s} bytes={len(b):6d} first={names.get(first, first)} records="
          + ", ".join(f"{names.get(t, t)}:{k}" for t, k in sorted(c.items())) + (f" (partial tail {leftover}B)" if leftover else ""))
print("--- totals by direction and content type")
for (d, t), k in sorted(total.items()):
    print(f"  {d} {t:18s} {k}")
print(f"files containing the plaintext marker: {hits} of {len(sys.argv) - 2}")
