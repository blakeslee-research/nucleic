#!/usr/bin/env python3
# Vault V0 spike: does a same-user AT-SPI client see the characters of a password being typed or set?
# Listens for text-changed / caret / keyboard events for N seconds and prints what each carries
# (role of the source, event type, and whether the payload equals a known test secret or is masked).
#   event_listen.py <seconds> <known-secret>
import sys

import gi

gi.require_version("Atspi", "2.0")
from gi.repository import GLib, Atspi  # noqa: E402

secs = int(sys.argv[1])
secret = sys.argv[2]
seen = []


def on_event(ev):
    try:
        role = ev.source.get_role_name()
    except Exception:  # noqa: BLE001
        role = "?"
    data = ev.any_data if isinstance(ev.any_data, str) else None
    verdict = None
    if data:
        verdict = "SECRET-CHAR" if data in secret and not set(data) <= set("•●") else (
            "masked" if set(data) <= set("•●*") else "other")
    seen.append((ev.type, role, verdict))


listener = Atspi.EventListener.new(on_event)
for t in ("object:text-changed", "object:text-caret-moved", "object:text-selection-changed", "window:activate"):
    listener.register(t)


def on_key(ev, *_):
    seen.append(("key", ev.event_string, ev.id))
    return False


try:
    kl = Atspi.DeviceListener.new(on_key)
    mask = Atspi.KeyListenerSyncType.NOSYNC
    Atspi.register_keystroke_listener(kl, None, 0, Atspi.KeyEventType.PRESSED, mask)
    print("keystroke listener registered")
except Exception as e:  # noqa: BLE001
    print("keystroke listener failed:", e)

GLib.timeout_add_seconds(secs, lambda: (Atspi.event_quit(), False)[1])
Atspi.event_main()
from collections import Counter  # noqa: E402

for k, n in Counter(seen).most_common(40):
    print(n, k)
