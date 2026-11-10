# Vault V0 spike kit

Test pages and throwaway measurement scripts for [VAULT_V0_RESULTS.md](../VAULT_V0_RESULTS.md). Nothing here is
product code. The macOS half reuses `site/` unchanged.

## Test site (`site/`)

Serve the same directory on two origins so (e) is cross-origin:

```sh
cd site
python3 -m http.server 8000 --bind 127.0.0.1 &   # top documents
python3 -m http.server 8001 --bind 127.0.0.1 &   # the iframe in (e) loads http://127.0.0.1:8001/e-inner.html
```

| Page | What it is |
|---|---|
| `a-plain.html` | username `input type=text` + `input type=password` |
| `b-controlled.html` | React-style controlled input without a build step: value tracker on the instance setter, state updates only from an `input` event whose DOM value differs from the tracker, 500 ms render loop forces DOM back to state |
| `c-toggle.html` | password field plus a "Show password" checkbox that flips `type` between `password` and `text` |
| `d-lookalike.html` | `input type=text` masked with `-webkit-text-security: disc` |
| `e-iframe.html` + `e-inner.html` | top on `localhost:8000`, login form in an iframe from `127.0.0.1:8001` |
| `f-autocomplete-shadow.html` | `autocomplete=off` password, and a password inside a closed shadow root |

**Page-side readback (`report.js`).** Every `input`/`change`/`keydown`/`focus`/`blur` event, and any value change seen
by a 250 ms poll (catches sets that fire no event), updates an on-page indicator and sends
`GET /r?p=<page>&f=<field>&ev=<event>&trusted=<0|1>&len=<value.length>&state=<framework state length>&type=<input type>`
to the serving `http.server`, so the server's stderr log is the objective record of what the page saw. Only lengths
are sent, never values. Fields carry `data-field`; labels are "Username A", "Password A" ... "Password F2".

## Scripts (Linux guest; run as the desktop user with the session bus env)

| Script | Purpose |
|---|---|
| `vault_probe.py` | pyatspi (GI `Atspi`) probe: apps with pid and `/proc/pid/exe`; fields with role, states, interfaces, attributes, Text readback verdict, enclosing documents' `DocURL`/attributes; `set`, `insert`, `focus`, `click` by accessible name. Matches only editable `password text`/`entry`/`text` nodes, because a `<label>` has the same name and Gecko exposes EditableText on it |
| `summarize.py` | one line per field from `vault_probe.py fields` JSON |
| `agent_call.py` | drives the real running `nucleic-a11y-agent` over vsock loopback (CID 1, port 2036; needs `modprobe vsock_loopback`): `ax_dump`, `ax_focus`, `ax_set_value` |
| `event_listen.py` | what a same-user AT-SPI client sees during a fill: text-changed / caret events and a keystroke listener |
| `cdp_read.py` | reads a password field's length and equality to a test secret through Chromium's `--remote-debugging-port` (stdlib websocket) |
| `bidi_read.py` | the same through Firefox's WebDriver BiDi `--remote-debugging-port` |
