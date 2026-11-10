#!/usr/bin/env python3
# Vault V0 spike: compact one-line-per-field view of `vault_probe.py fields` JSON (stdin).
import json
import sys

d = json.load(sys.stdin)
a = d["app"]
print("APP", a["app"], a["toolkit"], "pid", a["pid"], a["exe"], [(w["name"], [s for s in w["states"] if s in ("active", "focused", "showing", "visible", "iconified")]) for w in a["windows"]])
for doc in d["docs"]:
    print("DOC", doc["role"], "DocURL=", doc.get("DocURL"), "name=", doc.get("name"), "attrs=", doc.get("attrs"), [s for s in doc["states"] if s in ("showing", "visible", "focused")])
for f in d["fields"]:
    if f["name"] in ("Search or enter address", "Address and search bar"):
        continue
    keep = ("focused", "editable", "enabled", "sensitive", "showing", "visible", "focusable")
    print("FIELD", repr(f["role"]), repr(f["name"]), [s for s in f["states"] if s in keep],
          "text-input-type=", f["attributes"].get("text-input-type"), "autocomplete=", f["attributes"].get("autocomplete"),
          "text=", f["text"], "docs=", f["docs"])
