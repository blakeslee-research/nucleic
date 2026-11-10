#!/usr/bin/env python3
# Vault V0 spike: AT-SPI probe for the Linux half (docs/spikes/VAULT_V0_RESULTS.md).
# Runs inside the Linux guest session. Needs python3-gi + gir1.2-atspi-2.0.
#
#   vault_probe.py apps                       list desktop apps: name, pid, /proc/pid/exe, window states
#   vault_probe.py fields <app> [secret]      every text-ish field under <app>: role, name, states, text
#                                             readable through the Text interface (verdict PLAINTEXT if it
#                                             equals [secret]), enclosing documents' DocURL / attributes
#   vault_probe.py set <app> <name> <value>   EditableText.SetTextContents on the field named <name>
#   vault_probe.py insert <app> <name> <value> EditableText.InsertText at offset 0
#   vault_probe.py focus <app> <name>         Component.GrabFocus on it, then report its focused state
#   vault_probe.py click <app> <name>         Action.DoAction(0) on the element named <name>
#
# It only reports text lengths and a masked/clear verdict for field contents, not the contents.
import json
import os
import sys

import gi

gi.require_version("Atspi", "2.0")
from gi.repository import Atspi  # noqa: E402

FIELD_ROLES = {"password text", "entry", "text", "editbar", "spin button", "combo box", "search", "section", "paragraph"}


def states(acc):
    try:
        ss = acc.get_state_set()
        return sorted(Atspi.StateType(s).value_nick for s in ss.get_states())
    except Exception as e:  # noqa: BLE001
        return ["<err %s>" % e]


def ifaces(acc):
    try:
        return acc.get_interfaces()
    except Exception:  # noqa: BLE001
        return []


def doc_info(acc):
    out = {}
    try:
        out["attrs"] = dict(Atspi.Document.get_document_attributes(acc) or {})
    except Exception as e:  # noqa: BLE001
        out["attrs_err"] = str(e)
    try:
        out["DocURL"] = Atspi.Document.get_document_attribute_value(acc, "DocURL")
    except Exception as e:  # noqa: BLE001
        out["DocURL_err"] = str(e)
    try:
        out["name"] = acc.get_name()
    except Exception:  # noqa: BLE001
        pass
    try:
        out["attributes"] = dict(acc.get_attributes() or {})
    except Exception:  # noqa: BLE001
        pass
    return out


def text_of(acc, real=None):
    try:
        n = Atspi.Text.get_character_count(acc)
        t = Atspi.Text.get_text(acc, 0, n)
    except Exception as e:  # noqa: BLE001
        return {"err": str(e)}
    verdict = "empty"
    if t:
        if real and t == real:
            verdict = "PLAINTEXT"
        elif set(t) <= set("•●*·"):
            verdict = "bullets"
        else:
            verdict = "other(%r)" % t[:3]
    return {"count": n, "len": len(t), "verdict": verdict}


def walk(acc, path=(), depth=0, docs=()):
    if depth > 60:
        return
    try:
        role = acc.get_role_name()
    except Exception:  # noqa: BLE001
        return
    if role in ("document web", "document frame", "frame") and "Document" in ifaces(acc):
        docs = docs + (acc,)
    yield acc, role, docs
    try:
        n = acc.get_child_count()
    except Exception:  # noqa: BLE001
        n = 0
    for i in range(n):
        try:
            c = acc.get_child_at_index(i)
        except Exception:  # noqa: BLE001
            continue
        if c is not None:
            yield from walk(c, path + (i,), depth + 1, docs)


def find_app(name):
    d = Atspi.get_desktop(0)
    for i in range(d.get_child_count()):
        a = d.get_child_at_index(i)
        if a and name.lower() in (a.get_name() or "").lower():
            return a
    sys.exit("no app matching %r" % name)


def app_info(a):
    pid = a.get_process_id()
    try:
        exe = os.readlink("/proc/%d/exe" % pid)
    except Exception as e:  # noqa: BLE001
        exe = "<%s>" % e
    wins = []
    for j in range(a.get_child_count()):
        w = a.get_child_at_index(j)
        if w:
            wins.append({"role": w.get_role_name(), "name": w.get_name(), "states": states(w)})
    try:
        bus = a.get_bus_name()
    except Exception:  # noqa: BLE001
        bus = None
    return {"app": a.get_name(), "toolkit": a.get_toolkit_name(), "pid": pid, "exe": exe, "bus": bus, "windows": wins}


def fields(app_name, real=None):
    a = find_app(app_name)
    out = {"app": app_info(a), "fields": [], "docs": []}
    seen_docs = set()
    for acc, role, docs in walk(a):
        if role in ("document web", "document frame"):  # no id() dedupe: GI wrappers recycle ids
            seen_docs.add(id(acc))
            out["docs"].append({"role": role, **doc_info(acc), "states": states(acc)})
        if role in ("password text", "entry") or (role == "text" and "EditableText" in ifaces(acc)):
            out["fields"].append({
                "role": role,
                "name": acc.get_name(),
                "states": states(acc),
                "ifaces": ifaces(acc),
                "attributes": dict(acc.get_attributes() or {}),
                "text": text_of(acc, real),
                "docs": [d.get_role_name() + " " + str(Atspi.Document.get_document_attribute_value(d, "DocURL")) for d in docs],
            })
    return out


def find_named(app_name, name, editable_only=True):
    # Labels carry the same accessible name as the field they label, so by default only match
    # elements that implement EditableText (the label match is a trap: see the results doc).
    a = find_app(app_name)
    for acc, role, _ in walk(a):
        try:
            # Gecko exposes EditableText even on a <label>, so filter on role + the editable state.
            if acc.get_name() == name and (
                not editable_only or (role in ("password text", "entry", "text") and "editable" in states(acc))
            ):
                return acc
        except Exception:  # noqa: BLE001
            pass
    sys.exit("no element named %r" % name)


def main():
    cmd = sys.argv[1]
    if cmd == "apps":
        d = Atspi.get_desktop(0)
        print(json.dumps([app_info(d.get_child_at_index(i)) for i in range(d.get_child_count())], indent=1))
    elif cmd == "fields":
        real = sys.argv[3] if len(sys.argv) > 3 else None
        print(json.dumps(fields(sys.argv[2], real), indent=1))
    elif cmd == "set":
        acc = find_named(sys.argv[2], sys.argv[3])
        try:
            ok = Atspi.EditableText.set_text_contents(acc, sys.argv[4])
            print(json.dumps({"set": ok, "role": acc.get_role_name(), "after": text_of(acc, sys.argv[4])}))
        except Exception as e:  # noqa: BLE001
            print(json.dumps({"set_err": str(e)}))
    elif cmd == "insert":
        # EditableText.InsertText at offset 0 (alternative to SetTextContents).
        acc = find_named(sys.argv[2], sys.argv[3])
        try:
            ok = Atspi.EditableText.insert_text(acc, 0, sys.argv[4], len(sys.argv[4]))
            print(json.dumps({"insert": ok, "role": acc.get_role_name(), "after": text_of(acc, sys.argv[4])}))
        except Exception as e:  # noqa: BLE001
            print(json.dumps({"insert_err": str(e)}))
    elif cmd == "focus":
        acc = find_named(sys.argv[2], sys.argv[3])
        try:
            ok = Atspi.Component.grab_focus(acc)
        except Exception as e:  # noqa: BLE001
            ok = "err %s" % e
        print(json.dumps({"grab_focus": ok, "states": states(acc)}))
    elif cmd == "click":
        acc = find_named(sys.argv[2], sys.argv[3], editable_only=False)
        print(json.dumps({"do_action": Atspi.Action.do_action(acc, 0)}))
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
