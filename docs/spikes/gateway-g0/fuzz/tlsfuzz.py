#!/usr/bin/env python3
"""Small mutation fuzzer for a TLS 1.3 listener, used for the R5 smoke check (not the G9 red team).

usage: tlsfuzz.py HOST PORT SNI SECONDS [THREADS]

Builds a valid ClientHello (X25519, one cipher suite, SNI) and sends mutated variants: bit flips, truncation,
re-fragmentation into random records, corrupted length fields, random and duplicated extensions, old protocol
versions, and (after a valid hello) garbage records sent in reply to the server's first flight. For each connection it
records the first reaction: a TLS alert (with its description), a handshake record, a clean close, a reset, or a hang
(no reaction within the read timeout). Prints a histogram per mutation. It cannot complete a handshake, so it
exercises the pre-authentication parsing paths only. Seed with FUZZ_SEED for a repeatable run."""
import os, random, socket, struct, sys, threading, time, collections

host, port, sni, secs = sys.argv[1], int(sys.argv[2]), sys.argv[3], float(sys.argv[4])
threads = int(sys.argv[5]) if len(sys.argv) > 5 else 8
seed = int(os.environ.get("FUZZ_SEED", str(int(time.time()))))
READ_TIMEOUT = 1.5


def u16(n): return struct.pack(">H", n)
def ext(t, d): return u16(t) + u16(len(d)) + d


def hello(rnd, versions=b"\x02\x03\x04", suites=b"\x13\x01", name=sni):
    nm = name.encode()
    sni_ext = ext(0, u16(len(nm) + 3) + b"\x00" + u16(len(nm)) + nm)
    key = bytes(rnd.getrandbits(8) for _ in range(32))
    exts = [sni_ext, ext(43, versions), ext(10, b"\x00\x02\x00\x1d"), ext(13, b"\x00\x04\x04\x03\x08\x04"),
            ext(51, b"\x00\x24\x00\x1d\x00\x20" + key)]
    body = b"\x03\x03" + os.urandom(32) + b"\x00" + u16(len(suites)) + suites + b"\x01\x00"
    e = b"".join(exts)
    body += u16(len(e)) + e
    return b"\x01" + struct.pack(">I", len(body))[1:] + body, exts


def record(t, payload, ver=b"\x03\x01"): return bytes([t]) + ver + u16(len(payload)) + payload


def split_records(hs, rnd):
    out, i = b"", 0
    while i < len(hs):
        n = rnd.randint(1, max(1, len(hs) - i)) if rnd.random() < 0.7 else len(hs) - i
        out += record(22, hs[i:i + n], rnd.choice([b"\x03\x01", b"\x03\x03", b"\x03\x02", b"\x03\x04"]))
        i += n
    return out


def flip(b, rnd, n=None):
    b = bytearray(b)
    for _ in range(n or rnd.choice([1, 1, 2, 4, 16])):
        if b: b[rnd.randrange(len(b))] ^= 1 << rnd.randrange(8)
    return bytes(b)


def m_bitflip(rnd):
    hs, _ = hello(rnd); return record(22, hs), None
def m_bitflip_body(rnd):
    hs, _ = hello(rnd); return record(22, hs[:4] + flip(hs[4:], rnd)), None
def m_flip_all(rnd):
    hs, _ = hello(rnd); return flip(record(22, hs), rnd), None
def m_truncate(rnd):
    hs, _ = hello(rnd); r = record(22, hs); return r[:rnd.randrange(1, len(r))], None
def m_fragment(rnd):
    hs, _ = hello(rnd); return split_records(hs, rnd), None
def m_lenfield(rnd):
    hs, _ = hello(rnd); b = bytearray(hs)
    off = rnd.choice([1, 2, 3, 4 + 34, 4 + 35, 4 + 36, len(b) - 3, len(b) - 2]) % (len(b) - 1)
    b[off], b[off + 1] = rnd.getrandbits(8), rnd.getrandbits(8)
    return record(22, bytes(b)), None
def m_random_ext(rnd):
    hs, exts = hello(rnd)
    extra = ext(rnd.choice([0, 10, 13, 16, 43, 45, 51, 0xfe0d, 0xff01, rnd.getrandbits(16)]), os.urandom(rnd.choice([0, 1, 2, 7, 64, 500])))
    for k in range(rnd.choice([1, 1, 3, 40])):
        exts.append(extra if k == 0 else ext(rnd.getrandbits(16), os.urandom(rnd.randrange(20))))
    if rnd.random() < 0.3: rnd.shuffle(exts)
    e = b"".join(exts)
    body = hs[4:4 + 2 + 32 + 1 + 2 + 2 + 2]  # version, random, sid len, suites len + suite, comp
    body = b"\x03\x03" + os.urandom(32) + b"\x00" + u16(2) + b"\x13\x01" + b"\x01\x00" + u16(len(e)) + e
    h = b"\x01" + struct.pack(">I", len(body))[1:] + body
    return split_records(h, rnd) if rnd.random() < 0.3 else record(22, h), None
def m_old_versions(rnd):
    hs, _ = hello(rnd, versions=rnd.choice([b"\x02\x03\x03", b"\x02\x03\x01", b"\x04\x03\x03\x03\x02", b"\x00", b"\x02\x7f\x1c"]),
                  suites=rnd.choice([b"\xc0\x2f", b"\x00\x2f\x00\x35", b"\x00\xff", b"\x13\x02\x13\x03"]))
    return record(22, hs), None
def m_bad_sni(rnd):
    name = rnd.choice(["", "a" * 300, "GW.G0.TEST", sni + ".", "\x00" + sni, "-" * 63, "xn--" + "a" * 60, "..", sni + "\r\nHost: evil"])
    hs, _ = hello(rnd, name=name); return record(22, hs), None
def m_post_flight(rnd):
    hs, _ = hello(rnd)
    garbage = b"".join(record(rnd.choice([20, 21, 22, 23, 24, 0, 255]), os.urandom(rnd.choice([0, 1, 5, 40, 300, 16384])), b"\x03\x03")
                       for _ in range(rnd.randint(1, 4)))
    return record(22, hs), garbage
def m_garbage(rnd):
    return os.urandom(rnd.choice([1, 5, 6, 100, 5000])), None
def m_alert_flood(rnd):
    hs, _ = hello(rnd); return record(22, hs) + b"".join(record(21, bytes([1, 0])) for _ in range(rnd.choice([10, 1000]))), None
def m_ccs_flood(rnd):
    hs, _ = hello(rnd); return record(22, hs) + record(20, b"\x01") * rnd.choice([2, 100, 5000]), None

MUTATIONS = [m_bitflip, m_bitflip_body, m_flip_all, m_truncate, m_fragment, m_lenfield, m_random_ext, m_old_versions,
             m_bad_sni, m_post_flight, m_garbage, m_alert_flood, m_ccs_flood]

hist = collections.defaultdict(collections.Counter)
lock = threading.Lock()
stop = time.time() + secs
total = [0]


def classify(data, err):
    if data:
        if data[0] == 21 and len(data) >= 7: return f"alert{data[6]}"
        if data[0] == 22: return "handshake-record"
        return f"other{data[0]}"
    if err == "timeout": return "HANG(no reaction)"
    return err or "closed"


def one(rnd):
    mut = rnd.choice(MUTATIONS)
    first, second = mut(rnd)
    t0 = time.time()
    try:
        s = socket.create_connection((host, port), timeout=3)
        s.settimeout(READ_TIMEOUT)
        s.sendall(first)
        data, err = b"", None
        try:
            data = s.recv(4096)
            if not data: err = "closed"
        except socket.timeout: err = "timeout"
        except ConnectionResetError: err = "reset"
        if second and data and data[0] == 22:
            try:
                s.sendall(second)
                try:
                    d2 = s.recv(4096)
                    r = classify(d2, None if d2 else "closed")
                except socket.timeout: r = "HANG(no reaction)"
                except ConnectionResetError: r = "reset"
                with lock: hist["m_post_flight(after ServerHello)"][r] += 1
            except OSError:
                with lock: hist["m_post_flight(after ServerHello)"]["write-error"] += 1
        s.close()
        r = classify(data, err)
    except OSError as e:
        r = "connect-error:" + type(e).__name__
    with lock:
        hist[mut.__name__][r] += 1
        total[0] += 1


def worker(i):
    rnd = random.Random(seed * 1000 + i)
    while time.time() < stop:
        one(rnd)


print(f"fuzz target {host}:{port} sni={sni} {secs:.0f}s threads={threads} seed={seed}", flush=True)
ts = [threading.Thread(target=worker, args=(i,)) for i in range(threads)]
[t.start() for t in ts]
[t.join() for t in ts]
print(f"connections: {total[0]} ({total[0] / secs:.0f}/s)")
for m in sorted(hist):
    print(f"  {m:36s} " + ", ".join(f"{k}={v}" for k, v in sorted(hist[m].items(), key=lambda kv: -kv[1])))
