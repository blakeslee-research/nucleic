#!/usr/bin/env python3
# Vault V0 spike: readback through Chromium's remote debugging port, stdlib only (no websocket lib in the guest).
# Finds the first page target on 127.0.0.1:<port> and evaluates an expression returning the LENGTH of the
# first password input's value and whether it equals a known test secret (never prints the value).
#   cdp_read.py <port> <known-secret>
import base64
import json
import os
import socket
import struct
import sys
import urllib.request

port, secret = int(sys.argv[1]), sys.argv[2]
targets = json.load(urllib.request.urlopen("http://127.0.0.1:%d/json/list" % port, timeout=3))
page = next(t for t in targets if t.get("type") == "page")
ws = page["webSocketDebuggerUrl"]
path = ws.split(str(port), 1)[1]
s = socket.create_connection(("127.0.0.1", port), timeout=5)
key = base64.b64encode(os.urandom(16)).decode()
s.sendall(("GET %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
           "Sec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n\r\n" % (path, port, key)).encode())
hdr = b""
while b"\r\n\r\n" not in hdr:
    hdr += s.recv(1)
expr = ("(()=>{const e=document.querySelector('input[type=password]');"
        "return e? JSON.stringify({len:e.value.length, equalsSecret:e.value===%s}) : 'no password input'})()"
        % json.dumps(secret))
msg = json.dumps({"id": 1, "method": "Runtime.evaluate", "params": {"expression": expr}}).encode()
mask = os.urandom(4)
frame = bytes([0x81]) + (bytes([0x80 | len(msg)]) if len(msg) < 126 else bytes([0x80 | 126]) + struct.pack(">H", len(msg)))
s.sendall(frame + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(msg)))
b0, b1 = s.recv(2)
n = b1 & 0x7F
if n == 126:
    n = struct.unpack(">H", s.recv(2))[0]
elif n == 127:
    n = struct.unpack(">Q", s.recv(8))[0]
data = b""
while len(data) < n:
    data += s.recv(n - len(data))
print(page["url"], json.loads(data)["result"]["result"].get("value"))
