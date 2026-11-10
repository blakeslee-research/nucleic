#!/usr/bin/env python3
# Vault V0 spike: readback through Firefox's WebDriver BiDi port (--remote-debugging-port), stdlib only.
# Opens a BiDi session, finds the top-level context whose URL contains <url-part>, and evaluates an
# expression returning the LENGTH of the first password input's value and whether it equals a known test
# secret (never prints the value).
#   bidi_read.py <port> <url-part> <known-secret>
import base64
import json
import os
import socket
import struct
import sys

port, urlpart, secret = int(sys.argv[1]), sys.argv[2], sys.argv[3]
s = socket.create_connection(("127.0.0.1", port), timeout=10)
key = base64.b64encode(os.urandom(16)).decode()
s.sendall(("GET /session HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
           "Sec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n\r\n" % (port, key)).encode())
hdr = b""
while b"\r\n\r\n" not in hdr:
    hdr += s.recv(1)
if b" 101 " not in hdr.split(b"\r\n")[0]:
    sys.exit("handshake refused: %r" % hdr.split(b"\r\n")[0])


def send(obj):
    msg = json.dumps(obj).encode()
    mask = os.urandom(4)
    n = len(msg)
    head = bytes([0x81]) + (bytes([0x80 | n]) if n < 126 else bytes([0x80 | 126]) + struct.pack(">H", n))
    s.sendall(head + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(msg)))


def recvexact(n):
    d = b""
    while len(d) < n:
        d += s.recv(n - len(d))
    return d


def recv(want_id):
    while True:
        b0, b1 = recvexact(2)
        n = b1 & 0x7F
        if n == 126:
            n = struct.unpack(">H", recvexact(2))[0]
        elif n == 127:
            n = struct.unpack(">Q", recvexact(8))[0]
        m = json.loads(recvexact(n))
        if m.get("id") == want_id:
            return m


send({"id": 1, "method": "session.new", "params": {"capabilities": {}}})
r = recv(1)
if r.get("type") == "error":
    sys.exit("session.new: %s %s" % (r.get("error"), r.get("message")))
send({"id": 2, "method": "browsingContext.getTree", "params": {}})
ctxs = recv(2)["result"]["contexts"]
ctx = next(c for c in ctxs if urlpart in c["url"])
expr = ("(()=>{const e=document.querySelector('input[type=password]');"
        "return e? JSON.stringify({len:e.value.length, equalsSecret:e.value===%s}) : 'no password input'})()"
        % json.dumps(secret))
send({"id": 3, "method": "script.evaluate",
      "params": {"expression": expr, "target": {"context": ctx["context"]}, "awaitPromise": False}})
r = recv(3)
print(ctx["url"], r.get("result", {}).get("result", {}).get("value", r))
send({"id": 4, "method": "session.end", "params": {}})
