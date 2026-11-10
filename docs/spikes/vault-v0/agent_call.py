#!/usr/bin/env python3
# Vault V0 spike: talk to the running nucleic-a11y-agent (guest/nucleic-a11y-agent) from inside the
# guest over vsock loopback (CID 1), so the measurement uses the real executor code path.
#
#   agent_call.py find <title>                    ax_dump, print refs + role + value of nodes whose title matches
#   agent_call.py setfocus <title> <value>        ax_dump, ax_focus then ax_set_value on the editable node <title>
#   agent_call.py set <title> <value>             ax_dump, ax_set_value only
#   agent_call.py dump                            ax_dump summary (app + truncated flag)
import json
import socket
import sys

EDITABLE = ("password text", "entry", "text")


def call(sock_file, req):
    sock_file.write((json.dumps(req) + "\n").encode())
    sock_file.flush()
    return json.loads(sock_file.readline())


def walk(n):
    yield n
    for c in n.get("children", []):
        yield from walk(c)


def main():
    s = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
    s.connect((1, 2036))
    f = s.makefile("rwb")
    d = call(f, {"op": "ax_dump"})
    if not d.get("ok"):
        print(json.dumps(d))
        return
    cmd = sys.argv[1]
    if cmd == "dump":
        print(json.dumps({"app": d["app"], "truncated": d["truncated"]}))
        return
    title = sys.argv[2]
    hits = [n for n in walk(d["tree"]) if n.get("title") == title]
    if cmd == "find":
        print(json.dumps({"app": d["app"], "hits": [{k: v for k, v in n.items() if k != "children"} for n in hits]}))
        return
    ed = [n for n in hits if n.get("role") in EDITABLE]
    if not ed:
        print(json.dumps({"error": "no editable node titled %r" % title, "app": d["app"]}))
        return
    ref = ed[0]["ref"]
    out = {"app": d["app"], "role": ed[0].get("role"), "value_in_dump": ed[0].get("value")}
    if cmd == "setfocus":
        out["focus"] = call(f, {"op": "ax_focus", "ref": ref})
    out["set"] = call(f, {"op": "ax_set_value", "ref": ref, "value": sys.argv[3]})
    d2 = call(f, {"op": "ax_dump"})
    after = [n for n in walk(d2.get("tree", {})) if n.get("title") == title and n.get("role") in EDITABLE]
    v = after[0].get("value") if after else None
    out["value_after_dump"] = None if v is None else ("PLAINTEXT" if v == sys.argv[3] else "len%d" % len(v))
    print(json.dumps(out))


if __name__ == "__main__":
    main()
