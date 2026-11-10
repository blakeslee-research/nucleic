# Vault V0 spike: executor paths (Linux AT-SPI and macOS Accessibility, both complete)

Measurement spike for wave V0 of [HYDRANGEA_CREDENTIAL_VAULT_PLAN](../../hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md)
(§6 V0 row, §3.5 anti-misfill checks, §3.6 tiers, §3.7 executors, owner decisions f and k). No product code. Status: both
halves complete, 2026-11-10, each run once under the owner's one-time VM exception (decision l): Linux in the session's Linux
desktop VM (sections up to Reproduce), macOS in the session's macOS VM ([macOS (Accessibility)](#macos-accessibility) onwards).
Both VMs are gone; nothing here can be re-measured. A critic pass then checked every conclusion against the tables, the
scripts and the guest agents' source, and narrowed wording where a claim went past what was measured
([Verified against source](#verified-against-source-critic-pass-2026-11-10)).

**Question:** on the Linux guest, which paths can the `nucleic.linux-guest-atspi` executor actually use to attest a browser
password field and put a secret into it, and which of the plan's §3.5/§3.7 assumptions hold?

## Verdict (Linux)

- **Attestation mostly holds.** A real `<input type=password>` is AT-SPI role `password text` in Firefox and Chromium; the CSS
  look-alike is `entry`; the show-password toggle flips the role live both ways; shadow DOM and `autocomplete=off` are transparent.
  Origin is available per frame, top and cross-origin iframe, but **under different keys**: `DocURL` in Firefox, `URI` in Chromium.
  App identity from the a11y-bus pid and `/proc/<pid>/exe` works.
- **The AT-SPI set path is dead in both browsers.** Firefox ESR 140 accepts `EditableText.SetTextContents` (and `InsertText`) and
  returns success, but nothing changes: no value, no event, not even in the chrome URL bar. Chromium 149 exposes no
  `EditableText` interface on inputs at all (`UnknownMethod`). The real `nucleic-a11y-agent` `ax_set_value` shows the same:
  `{"ok":true}` with no effect on Firefox, an error on Chromium.
- **In-guest typing works but is not process-targeted.** On GNOME/Wayland there is no `CGEventPostToPid` equivalent: `ydotool`
  (uinput, root) types into whatever the compositor has focused. After an AT-SPI `GrabFocus` it reached every test page as
  trusted input events, including the React-style controlled input. But a `GrabFocus` into a background window silently
  fails, and the keystrokes then landed in the other browser's field. A same-user AT-SPI keystroke listener also received the
  typed keys (the unmodified ones it was registered for).
- **Foreground detection is narrower than the plan says.** The frame's `active` state is reliable. `showing` + `visible` are not:
  a minimised Chromium window keeps both, with no `iconified` state, and `GrabFocus` there still marks the element `focused`.
- **Tier B profile keys are half effective.** Chromium `DeveloperToolsAvailability=2` and `RemoteDebuggingAllowed=false` block
  DevTools and the debug port (verified). Firefox `DisableDeveloperTools` blocks DevTools and `--start-debugger-server`, but
  **not** `--remote-debugging-port` (WebDriver BiDi), which read the filled password back. Neither `policies.json` nor an
  autoconfig `lockPref` closed it. This is ESR 140 on Linux; Firefox 159 on macOS does close it, and V0 cannot say whether
  the version, the platform or both make the difference.

Executor consequences are in [Conclusions for the executor](#conclusions-for-the-executor). Biggest: the Linux browser fill path
is typing, not set, so the shape of §8 items 7 and 9 changes for Linux and goes back to the owner (decision h).

## Environment

| | |
|---|---|
| Guest | hydrangeaOS 26.07 "edge" (Debian forky based), kernel `7.0.0-34-generic-hydrangeaos26.07`, arm64, 4 vCPU / 7.9 GiB |
| Desktop | GNOME Shell 50.2 / Mutter 50.2, **Wayland** session (`loginctl` Type=wayland), auto-login user `agent` (uid 501). Xwayland starts on demand; both browsers ran Wayland-native |
| AT-SPI | at-spi2-core 2.60.4, gir1.2-atspi-2.0 2.60.4, python3-gi 3.56.2; `toolkit-accessibility` was already `true` |
| Firefox | firefox-esr 140.12.0esr (Gecko), launched with `GNOME_ACCESSIBILITY=1`, fresh profile |
| Chromium | chromium 149.0.7827.196, `--force-renderer-accessibility`, fresh profile. **Needed `--no-sandbox`**: unprivileged user namespaces are denied in this guest (`credentials.cc: Check failed ... Permission denied`); Firefox logs the same (`CanCreateUserNamespace() clone() failure: EACCES`) and runs with a weaker sandbox |
| Guest agent | the base image's `/usr/local/bin/nucleic-a11y-agent` (pid 1161), running as user `agent`, the same user as the browsers. Reached from inside the guest over vsock loopback after `modprobe vsock_loopback` |
| Typing tools | ydotool 1.0.4 (`ydotoold` as root, socket `/tmp/.ydotool_socket` mode 0600), xdotool 3.20160805.1 (installed from the snapshot mirror; the hydrangeaOS apt repo had no Release file) |
| Test site | [`vault-v0/site`](vault-v0/site) served by `python3 -m http.server` on `127.0.0.1:8000` and `:8001` |

## Procedure

Kit and how to run it: [`vault-v0/README.md`](vault-v0/README.md).

1. Six pages, each with on-page readback: (a) plain password; (b) React-style controlled input (value tracker on the instance
   setter, state only from `input` events whose DOM value differs from the tracker, render loop forcing DOM back to state); (c)
   show-password toggle; (d) `type=text` masked by `-webkit-text-security: disc`; (e) form in an iframe from another origin
   (`127.0.0.1:8001` inside `localhost:8000`); (f) `autocomplete=off` and a password inside a closed shadow root.
2. **Page-side readback, not AT-SPI.** `report.js` reports every input/change/keydown/focus/blur event and any value change seen by
   a 250 ms poll (lengths only, `isTrusted`, framework state length) as a GET to the serving `http.server`. "Page received" in the
   tables means that log shows the value length (9 for the test secret) and, on (b), `state=9`.
3. Per browser and page: `vault_probe.py fields` (role, states, interfaces, attributes, Text readback verdict, enclosing documents);
   `set` (SetTextContents) via pyatspi and via the real agent (`agent_call.py`, `ax_focus` + `ax_set_value`); `focus` then
   `ydotool type`; `click "Show password"` for (c).
4. Attestation: `busctl --address=<a11y bus> list` for connection PIDs, `/proc/<pid>/exe`, window states with another app in
   front and with the window minimised (Super+H).
5. Readback: an AT-SPI event and keystroke listener during a typed fill (`event_listen.py`); Chromium remote debugging port
   (`cdp_read.py`); Firefox WebDriver BiDi (`bidi_read.py`); then the policy keys, re-testing each.

The test secret was the throwaway string `Secret123` (9 chars). The VM's `type` action was used only for URLs and
non-secret keys (tab switching, address bar), never for a field value.

## Linux desktop (AT-SPI)

### Firefox ESR 140.12.0esr

| Page | Role | Text interface on the field | SetTextContents at AT-SPI level | Page received value (set) | URL / origin from the tree | Notes |
|---|---|---|---|---|---|---|
| (a) plain | `password text` (username: `entry`) | 9 x U+25CF; empty when empty | returns `true`; agent `ax_set_value` `{"ok":true}` | **No** (no event, poll unchanged, Text still empty), focused or not, window active or not | `DocURL` = `http://localhost:8000/a-plain.html` | `InsertText` also returns `true` and does nothing. Same no-op on the chrome URL bar |
| (b) controlled | `password text` | U+25CF bullets | not run separately: no-op established on (a) | No (by (a)) | `DocURL` | typing fallback reached React-style state |
| (c) toggle | `password text`, live flip to `entry` when shown and back to `password text` | bullets while masked; **plaintext while shown** | as (a) | No (by (a)) | `DocURL` | clicking "Show password" via AT-SPI `DoAction` works for any same-user client |
| (d) look-alike | `entry` (`text-input-type=text`) | **U+25CF bullets** (Gecko exposes the rendered masking) | as (a) | No (by (a)) | `DocURL` | readability cannot tell (d) from a real password field; only the role can |
| (e) cross-origin iframe | `password text` | bullets | as (a) | No (by (a)) | **Both**: chain `frame chrome://browser/content/browser.xhtml` > `document web` `DocURL=http://localhost:8000/e-iframe.html` > `document web` `DocURL=http://127.0.0.1:8001/e-inner.html` | nearest and top document both available from the ancestor chain |
| (f) autocomplete=off + shadow DOM | both `password text` | bullets | as (a) | No (by (a)) | `DocURL` | shadow root transparent to AT-SPI; `autocomplete` is not exposed as an attribute |

Firefox also exposes **every tab's** `document web` in the tree (background tabs have `visible` but not `showing`).
Document attributes: `{'MimeType': 'text/html', 'DocURL': ...}`. Field states when idle: `editable, enabled, focusable,
sensitive, showing, visible` (+ `focused` when focused). Field attributes include `text-input-type=password|text`.

### Chromium 149.0.7827.196

| Page | Role | Text interface on the field | SetTextContents at AT-SPI level | Page received value (set) | URL / origin from the tree | Notes |
|---|---|---|---|---|---|---|
| (a) plain | `password text` (username: `entry`) | 9 x U+2022; empty when empty | **Interface absent**: field interfaces are `Accessible, Action, Collection, Component, Document, Hyperlink, Text`; agent `ax_set_value` returns `UnknownMethod: SetTextContents`; pyatspi `InsertText` returns `false` | No | **`DocURL` empty**; document attributes `{'Title', 'MimeType', 'DocType', 'URI': 'http://localhost:8000/a-plain.html'}` | `html-input-name` and `text-input-type` attributes present |
| (b) controlled | `password text` | U+2022 bullets | absent (interfaces checked on (a)) | No | `URI` | typing fallback reached React-style state |
| (c) toggle | `password text`, live flip to `entry` and back | bullets while masked; **plaintext while shown** | absent | No | `URI` | same AT-SPI `DoAction` toggle readback as Firefox |
| (d) look-alike | `entry` (`text-input-type=text`) | **U+2022 bullets** | absent | No | `URI` | as Firefox: only the role distinguishes it |
| (e) cross-origin iframe | `password text` | bullets | absent | No | **Both**: `document web` `URI=http://localhost:8000/e-iframe.html` > `internal frame` "Login frame" > `document web` `URI=http://127.0.0.1:8001/e-inner.html` | |
| (f) autocomplete=off + shadow DOM | both `password text` | bullets | absent | No | `URI` | shadow root transparent; `autocomplete` not exposed |

Chromium exposes **only the active tab's** document. Window frame name is `<page title> - Chromium`.

### Typing fallback (in-guest, after AT-SPI focus)

Session type: **Wayland** (GNOME/Mutter). `xdotool` cannot reach Wayland-native windows (`DISPLAY=:0` gives "Authorization
required"; and the browsers are not X clients), and `wtype` needs `zwp_virtual_keyboard`, which Mutter does not offer. The tool
that works is **`ydotool`**: it writes to `/dev/uinput` (root, or group `input`) through `ydotoold`, so the keystrokes enter at the
kernel input layer and go to **whatever surface the compositor has focused**. There is no process-targeted injection.

| Browser | Pages | Focus via AT-SPI `GrabFocus` | Focus verifiable before typing | Page received (log) | (b) framework state | Focus verifiable after | Notes |
|---|---|---|---|---|---|---|---|
| Firefox | (a) (b) (c) (d) (e) (f1) (f2) | `true`; element `focused` immediately | yes: element `focused` and frame `active` | yes: trusted `keydown`/`input`, `len=9` on every page; (e) inside the cross-origin iframe | `state=9` | yes: element still `focused`, Text = 9 bullets | |
| Chromium | (a) (b) (c) (d) (e) (f1) (f2) | `true`; element `focused` appears **asynchronously** (absent in the state read immediately after, present 0.3-0.5 s later) | yes, after a short wait | yes: trusted events, `len=9` on every page | `state=9` | yes | the executor must wait for the focus event, not read state once |
| Firefox in background (Chromium active) | (f1) | `true`, but the element did **not** become `focused`, window not raised | the check correctly fails | **the typed test string landed in Chromium's focused (f2) field** (its Text count went 9 to 15) | | | shows why typing must be gated on frame `active` + element `focused` |
| Chromium minimised (Firefox active) | (f1) | `true`; element **reports `focused`** though its window is minimised and not `active` | element check alone passes wrongly; frame `active` is absent | not typed (would go to Firefox) | | | element `focused` is not enough on its own |

### App and window attestation

- **Application:** AT-SPI app name `Firefox` / toolkit `Gecko`; `Chromium` / toolkit `Chromium`. The top-level child is a `frame`
  whose name is the window title (`<title> — Mozilla Firefox`, `<title> - Chromium`).
- **pid:** `Atspi.Accessible.get_process_id()` matches the a11y bus's own record (`busctl --address=unix:path=/run/user/501/at-spi/bus list`:
  `:1.7 1961 firefox-esr`, `:1.58 3706 chromium`), i.e. `GetConnectionUnixProcessID` on the bus connection. It is the browser's
  main process (the renderer is not on the bus).
- **Executable:** `/proc/<pid>/exe` readable by the same user: `/usr/lib/firefox-esr/firefox-esr`, `/usr/lib/chromium/chromium`.
- **Active window:** the frame's `active` state was correct in every case measured (only the frontmost app's frame had it; it
  moved when the other window was raised, minimised or the overview was open). Before the first click, with the GNOME overview
  showing, no browser frame was `active`.
- **Background and minimised:** a background (partly occluded) Firefox frame keeps `showing` + `visible`. A minimised Chromium
  frame keeps `showing` + `visible` and gains **no `iconified`** state. Its fields keep `showing`/`visible` and accept `GrabFocus`
  (element becomes `focused`). AT-SPI `set` is a no-op or absent anyway, so "can a background field be set" is moot in these
  browsers; "can it be typed into" is no: typing follows compositor focus.
- **Agent dump:** `ax_dump` returned the whole active app (all Firefox tabs). A `<label>` carries the same `title` as its field
  ("Password A" appears twice: `label` and `password text`), and Gecko exposes `EditableText` even on the label (pyatspi
  `SetTextContents` on the label returned `true`). Selecting by title alone picks the wrong node; select by role.

### Readback risk and policy findings

Ways another same-user process could read the filled value back, as measured:

| Path | Result | With lockdown |
|---|---|---|
| AT-SPI Text on `password text` | bullets only (count = length) in both browsers | n/a |
| AT-SPI `DoAction` on the page's own "Show password" control, then Text | **plaintext**, both browsers. Any same-user AT-SPI client can do this | no browser policy covers it; only the executor's watch (§3.5) can react, after the fact |
| AT-SPI Text on a non-password role holding the secret (e.g. the field after a toggle; `ax_dump`'s `value` reads Text on every node) | plaintext | n/a. Inference: the agent's own `ax_dump` would return the shown value to the agent, since `read_value` uses the same Text call (not run through the agent) |
| AT-SPI events during a **typed** fill (`event_listen.py`, same user) | `object:text-changed:insert` on the `password text` carried only bullets, but a **keystroke listener (`register_keystroke_listener`) received the typed keys** (`q`, `7`, `Shift_L` of `Zq7`) | no policy found; a property of GNOME's AT-SPI key forwarding |
| Chromium `--remote-debugging-port` | `cdp_read.py` read `{"len":9,"equalsSecret":true}` via `Runtime.evaluate` | `RemoteDebuggingAllowed=false`: port not opened, log `DevTools remote debugging is disallowed by the system admin.` **Blocked** |
| Chromium DevTools UI (Ctrl+Shift+I, F12) | opens | `DeveloperToolsAvailability=2`: dialog "DevTools not allowed on this page". **Blocked** |
| Chromium typed `javascript:` URL | not measured without policy | with `DeveloperToolsAvailability=2` a typed `javascript:document.title=...` did not run (title unchanged); whether that is the policy or the omnibox was not isolated |
| Firefox `--remote-debugging-port` (WebDriver BiDi) | `bidi_read.py` read `{"len":9,"equalsSecret":true}` via `script.evaluate` | **Not blocked** by `DisableDeveloperTools: true`: `WebDriver BiDi listening on ws://127.0.0.1:9223`, and the read above was taken under that policy. `policies.json` `Preferences` refuses `remote.*` ("Preference not allowed for stability reasons"); an autoconfig `lockPref("remote.active-protocols", 0)` is rejected as an invalid protocol id and the agent falls back to listening. The URL bar shows the striped "remote control" indicator |
| Firefox `--start-debugger-server 6000` | not measured without policy | with `DisableDeveloperTools`: port 6000 did not open |
| Firefox DevTools UI (Ctrl+Shift+I) | not measured without policy | with `DisableDeveloperTools`: did not open |
| Clipboard | not touched: the fill paths tried are a D-Bus call (set) and uinput key events (ydotool). No clipboard monitor was run | n/a |

Policy files used (root-owned, guest only): `/etc/chromium/policies/managed/vault-v0.json`
`{"DeveloperToolsAvailability": 2, "RemoteDebuggingAllowed": false}`; `/usr/lib/firefox-esr/distribution/policies.json`
`{"policies": {"DisableDeveloperTools": true}}`.

## Conclusions for the executor

Plan assumptions (§3.5, §3.6, §3.7, decisions f and k), Linux only:

1. **A real password input is role `password text` in both browsers: CONFIRMED** (Firefox ESR 140, Chromium 149; including
   cross-origin iframe, `autocomplete=off` and closed shadow DOM).
2. **The look-alike is not `password text`: CONFIRMED** (`entry`, `text-input-type=text`). **But "masked now" cannot catch it:**
   Text returns bullets for the CSS-masked field in both browsers. The role check (`fieldNotSecure`) is the load-bearing one;
   keep it first and never let readability substitute for it.
3. **The toggle changes the role live: CONFIRMED** in both browsers, both directions, and Text returns plaintext while shown. The
   15 s watch must poll role and readability, and since any same-user AT-SPI client can press the toggle, a standing grant on a
   Linux guest has this read-back path open even at Tier B.
4. **Fill by `SetTextContents`: REFUTED in both browsers** as measured: Firefox ESR 140 on page (a) and the URL bar (pages
   (b)-(f) inferred from (a)), Chromium 149 by its interface list on (a). Firefox returns success and does nothing (so a `true`
   reply proves nothing); Chromium has no `EditableText` on inputs. The plan's "SetTextContents reaches plain inputs but not
   controlled ones" split does not arise: it reaches neither. **CHANGED:** the Linux browser fill path is in-guest typing, with
   set kept only for toolkits (none measured; GTK apps were not tried) where a read-back length check shows the text changed. A
   read-back cannot show that a page framework accepted the value (macOS item 7).
5. **Read-back through `GetText` returns bullets or nothing: CONFIRMED** (U+25CF Firefox, U+2022 Chromium; character count equals
   the value length, so the length check in §3.5 works).
6. **Origin from the document's `DocURL` (Firefox and Chromium): CHANGED.** Firefox: `DocURL`. Chromium: `DocURL` is empty, the
   attribute is `URI`. With either key, origin is available for the top document **and** the cross-origin iframe, through the field's
   ancestor chain of `document web` nodes (nearest = frame, outermost = top). The executor must read `DocURL`, fall back to `URI`
   only for the Chromium toolkit, and refuse if neither is present.
7. **App identity from the a11y-bus unix pid, then `/proc/<pid>/exe`: CONFIRMED** (browser main process; paths
   `/usr/lib/firefox-esr/firefox-esr`, `/usr/lib/chromium/chromium`).
8. **Foreground from `StateActive` on the frame plus `Showing` + `Visible` on the element: CHANGED.** Frame `active` is reliable.
   `showing`/`visible` are not evidence of visibility (minimised and occluded windows keep them; there is no `iconified`), and
   element `focused` alone is not either (Chromium sets it inside a minimised window). Required gate: frame `active` **and**
   element `focused`, with Chromium's focus arriving asynchronously (wait for the focus event, then re-read). That gate is
   shown **necessary**, not sufficient: no browser-UI popup (the Linux counterpart of Safari's save-password sheet, macOS item
   9, where the element's own focus flag stayed true while the sheet took the keys) was run on Linux. Occlusion and off-screen
   need the compositor geometry helper or a hit-test; AT-SPI states cannot show them.
9. **In-guest typing to the attested process (decision k, `CGEventPostToPid` on macOS): CHANGED for Linux.** Wayland offers no
   per-process injection; `ydotool`/uinput types into the compositor's focus (needs root or `input` group, fits the plan's
   privileged helper). It worked on all six pages in both browsers, with trusted events and React-style state updated. But the
   fill is only as safe as the focus check, so it needs the workspace input lock plus the gate in 8 immediately before **and**
   after, with an unavoidable small race between check and keystrokes, and a clear-and-refuse if the after-check fails.
   **New risk:** a same-user AT-SPI keystroke listener received the typed keys (`event_listen.py` registered for unmodified
   events only, so it saw `q`, `7` and `Shift_L` but not the shifted `Z`; a listener for every modifier mask was not run, and
   is assumed to see the rest). On a guest where the agent can run code as the desktop user (Tier C), typing leaks the secret.
   Today's base also puts that user in group `input` (see [Verified against source](#verified-against-source-critic-pass-2026-11-10)). A Linux Tier B needs the agent unable to run a process in the desktop
   session at all, and that cannot be achieved by browser policy.
10. **xdotool as the Linux typing tool: REFUTED** on this base (Wayland-native browsers; no X authority). Use uinput (`ydotool`).
11. **Tier B keys `DeveloperToolsAvailability=2` / remote debugging off: CONFIRMED for Chromium** (`RemoteDebuggingAllowed=false`
    closes the port; DevTools UI blocked). **REFUTED for Firefox:** `DisableDeveloperTools` blocks DevTools and the debugger
    server but not `--remote-debugging-port` (WebDriver BiDi), which reads the password, and the remote prefs cannot be locked via
    `policies.json` or the autoconfig value tried. This is Firefox **ESR 140**; a current Firefox on Linux was not run, and
    Firefox 159 on macOS does close the port (version, platform or both: not isolated). On ESR 140, a Firefox Tier B on Linux
    needs launch control (no exec tool, a locked launcher or `.desktop` entry) or must be ruled out in favour of Chromium.
    Chromium here is the Debian build started with `--no-sandbox`; Google Chrome on Linux was not measured.
12. **Agent identity and isolation (§3.7 "separate system user"): not true today.** The base image's `nucleic-a11y-agent` runs as
    `agent`, the same user as the browsers and as any process the agent could spawn. That is V6 work, noted here because items 3
    and 9 depend on it. The plan puts only the key under a separate user; the AT-SPI client itself has to be on the session's
    a11y bus, which today means running as `agent`. The base's `agent` also has passwordless `sudo` (source, below), so this
    base is Tier C whatever the agent's user.
13. **Base-image note for V6:** unprivileged user namespaces are denied in this guest, so Chromium needs `--no-sandbox` and Firefox
    runs with a reduced sandbox. That weakens the browser itself on the base any Linux tier would use.
14. **TOTP `autocomplete=one-time-code` visible only to DOM-capable executors: CONFIRMED.** Neither browser exposes `autocomplete`
    through AT-SPI.
15. **§8 items 7 and 9 keep their shape: NO for Linux.** The executor contract and guest-agent protocol need: a typing fill op in
    the guest agent (behind the privileged helper, not the host `type` action), the `DocURL`/`URI` origin read, the active+focused
    gate with async focus, and no trust in `SetTextContents`' return value. Per decision h this goes back to the owner.

## Could not measure

- **Any browser where AT-SPI set works**, so the "set reaches plain but not controlled inputs" comparison could not be made on
  Linux. GTK apps (not browsers) were not tested.
- **Per-page SetTextContents in Firefox for (b)-(f):** not repeated after it was a no-op on (a) and the chrome URL bar. Chromium's
  interface list was checked on (a) and the method was absent.
- **Hit-test / occlusion:** AT-SPI on Wayland gives no global window origin (see `docs/M_A11Y_RESULTS.md`); the geometry helper was
  not exercised here.
- **Baselines for Firefox debugger server, Firefox DevTools UI and Chromium `javascript:` URLs without policy:** only the
  with-policy state was observed for those three.
- **Other ways to disable Firefox's remote agent** (other pref values, a build without it, enterprise launcher): one autoconfig
  value was tried; it failed.
- **Clipboard:** reasoned from the fill path, not monitored.
- **Chromium with its sandbox:** could not launch without `--no-sandbox` on this base.
- **Other browsers and sessions:** Google Chrome, a current (non-ESR) Firefox, an X11 session and amd64 were not measured;
  only Firefox ESR 140 and Chromium 149 on Wayland/GNOME, arm64. Vue forms were not run (only page (b)'s React-style emulation).
- **Browser UI taking the keys mid-type** (a save-password doorhanger or similar, the Linux counterpart of Safari's sheet), so
  whether the active + focused gate is sufficient is unknown.
- **A keystroke listener registered for every modifier mask**, the input method (IBus) path, and a non-US keyboard layout under
  `ydotool`.
- **Browser password-manager policies** (off or on) and any Linux Tier B base: none exists, and the plan defines Tier B only
  for macOS (decision g).

## Reproduce

See [`vault-v0/README.md`](vault-v0/README.md). Outline, inside the guest as root: copy `vault-v0` to `/tmp/vault`, start both
`http.server`s from `site/`, run the browsers as `agent` with the session env (`XDG_RUNTIME_DIR=/run/user/501`,
`DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/501/bus`, `WAYLAND_DISPLAY=wayland-0`), `apt-get install ydotool`, start `ydotoold`,
`modprobe vsock_loopback` for `agent_call.py`, then the probe commands per page. Policy files as listed above.

## macOS (Accessibility)

Measured on 2026-11-10 in the session's macOS VM under the same one-time exception (decision l): booted once, one command at a
time, then suspended and killed. Kit: [`vault-v0/mac`](vault-v0/mac/README.md), test pages unchanged from
[`vault-v0/site`](vault-v0/site).

**Question:** on the macOS guest, which paths can the `nucleic.macos-guest-ax` executor use to attest a browser password field
and put a secret into it, which of §3.5/§3.7's assumptions hold, and which Tier B keys close the same-user read-back paths?

### Verdict (macOS)

- **Attestation holds in all three browsers.** A real password input is `AXTextField` / `AXSecureTextField` in Safari, Chrome and
  Firefox, including in a cross-origin iframe, with `autocomplete=off` and inside a closed shadow root. The look-alike is
  `AXTextField` with no subrole. `AXURL` is on every `AXWebArea`, so origin is available for **both** the top document and
  the cross-origin iframe from the field's ancestor chain. pid, bundle ID, executable path and a valid code signature all come
  straight from the pid.
- **`AXUIElementSetAttributeValue` works, with differences between browsers.** Chrome and Firefox: the call succeeds and the page
  gets trusted `input` events (Chrome adds `change`), so the React-style controlled input takes the value. Safari: on a password
  field the DOM value changes but **no `input` event fires**, so the controlled input reverts. On a plain text field an unfocused
  set returns `success` and does nothing. Safari needs the typing path.
- **`CGEventPostToPid` typing works in all three**, with trusted events, and the controlled input updates. It is aimed at a
  process, not at a field: keys go to the target app's focused element **even when that app is in the background**, and in
  Safari they went into Safari's own "Save Password?" sheet three times while the attested field still reported
  `AXFocused=true`. The gate has to compare the app's `AXFocusedUIElement` with the attested element; the element's own
  `AXFocused` is not enough.
- **The show-password toggle is visible to the watch.** In Safari and Chrome the same element loses its subrole and its AXValue
  becomes plaintext. In Firefox the element is **destroyed and recreated** on every flip. Any process with Accessibility,
  including the guest agent the model drives, can press the page's toggle and read the value. Once the field is shown, so does
  a screenshot.
- **Tier B keys work when forced as managed preferences, and a non-admin user cannot undo them.** Safari
  `AllowJavaScriptFromAppleEvents=false` (with the Develop menu hidden), Chrome `DeveloperToolsAvailability=2` (which also blocks
  Apple Events JavaScript) and `RemoteDebuggingAllowed=false` (Chrome for Testing 156, domain `com.google.ChromeForTesting`), and
  Firefox 159 `DisableDeveloperTools` (which, unlike ESR 140 on Linux, also closes the WebDriver BiDi port; version versus
  platform not isolated). With the key unset, the Chrome and Firefox debug ports read the value, and Safari and Chrome Apple
  Events JavaScript read it once a same-user process turned it on. The DevTools UIs and `javascript:` URLs were seen only with
  the key set.
- **Two defects in today's agent matter for V5.** The shipped agent's `ax_dump` picks the frontmost app from
  `NSWorkspace.frontmostApplication`, which went stale: with Firefox frontmost it dumped Safari twice, and after Safari was
  restarted it dumped the dead old Safari pid. It also returns no URL, bundle ID, pid, DOM identifier or window state. The cause
  is in the source (see [Verified against source](#verified-against-source-critic-pass-2026-11-10)).

### Environment (macOS)

| | |
|---|---|
| Guest | macOS 27.0 (26A428), arm64. SIP **enabled**. Not MDM- or DEP-enrolled; one user configuration profile present (`com.apple.ManagedSettings…`) |
| User | auto-login `agent` (uid 501), **admin**, passwordless `sudo` |
| Browsers | Safari as shipped with 27.0 (version string not captured; executable under `/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app`). Google Chrome for Testing 156.0.8078.73 (preinstalled; bundle `com.google.chrome.for.testing`, valid signature, **no team ID**), fresh profile. Firefox 159.0.1 (installed from mozilla.org for this run; `org.mozilla.firefox`, team `43AQ936H96`, valid), fresh profile |
| Guest agent | `/Applications/HydrangeaVMAgent.app` (pid 570), running as `agent`. Every `mac_vm_exec` command is its child (`hydrashell`) |
| TCC | **None added for the probe.** Processes started through `mac_vm_exec` inherit the agent's grants: `AXIsProcessTrusted`, `CGPreflightPostEventAccess` and `CGPreflightListenEventAccess` all `true`. Apple Events from that context time out (`-1712`) with no visible consent prompt. From Terminal, a TCC Automation prompt appeared once per target app ("Terminal wants access to control …"), and I clicked **Allow** through computer use |
| Probe | [`mac/axprobe.swift`](vault-v0/mac/axprobe.swift) compiled in the guest with `swiftc` (Xcode present). It reads AX attributes from the app element down; `set` / `focus` / `type` (`CGEventPostToPid`, US key codes, 8 ms between events) / `press` / `watch` / `listen` (listen-only session event tap) / `pref` (`CFPreferencesAppValueIsForced`) |
| Test site | same six pages, served from one process ([`mac/serve2.py`](vault-v0/mac/serve2.py)) on `127.0.0.1:8000` and `:8001`; "page received" comes from `report.js`'s request log (lengths only) |

The test secret was `Secret123` (9 chars), plus a 20-char `Zq7Secret123Abc456xy` for timing. The VM's `type` action was used only
for URLs, shell commands and non-secret keys.

### Safari (macOS 27.0)

| Page | Role / subrole | AXValue (filled) | AX set result | Page received the set value | URL from the tree | Notes |
|---|---|---|---|---|---|---|
| (a) plain | `AXTextField` / `AXSecureTextField`; username `AXTextField` | 9 x U+2022; `""` when empty; `AXNumberOfCharacters` = length | `success`, focused or not | **value only**: the poll saw `len=9`, but **no `input`/`change` event** | `AXWebArea` `AXURL=http://localhost:8000/a-plain.html` | username: unfocused set `success` and **no effect**; focused set gives trusted `input` |
| (b) controlled | `AXSecureTextField` | bullets, then `""` again | `success` | **No**: the DOM briefly had `len=9`, then the render loop restored `state=0` | `AXURL` | needs typing |
| (c) toggle | `AXSecureTextField`; **subrole drops to none while shown, same element** | bullets; **plaintext while shown** | `success` | value only, no event | `AXURL` | see masked-state findings |
| (d) look-alike | `AXTextField`, no subrole; `AXDOMClassList=fake` | **plaintext `Secret123`** | `success` (focused) | yes, trusted `input` (it is a plain text field) | `AXURL` | readability also catches it in Safari |
| (e) cross-origin iframe | `AXSecureTextField` | bullets | `success` | value only, no event | **both**: `AXWebArea localhost:8000/e-iframe.html` > `AXWebArea 127.0.0.1:8001/e-inner.html` | |
| (f) autocomplete=off + closed shadow | both `AXSecureTextField` (`AXDOMIdentifier` `pw`, `pw2`) | bullets | `success` | value only, no event | `AXURL` | `autocomplete` not exposed |

The address bar is an `AXTextField` "smart search field" with **no `AXWebArea` ancestor**. A "Save Password?" sheet, with its own
plain `AXTextField`, appears after navigating away from a page whose password field holds a value. It showed the first
character of the saved password in clear (`S••••••••`).

### Chrome for Testing 156.0.8078.73

| Page | Role / subrole | AXValue (filled) | AX set result | Page received the set value | URL from the tree | Notes |
|---|---|---|---|---|---|---|
| (a) plain | `AXTextField` / `AXSecureTextField`; username `AXTextField` | 9 x U+2022 | `success`, **unfocused, focused and with Chrome in the background** | **yes**: trusted `input` + `change`, `len=9` | `AXURL` | omnibox is `AXTextField` "Address and search bar", `AXDOMClassList=OmniboxViewViews`, no `AXWebArea` ancestor |
| (b) controlled | `AXSecureTextField` | bullets | `success` | **yes, `state=9`**; one more typed key gave `len=10 state=10` (survives) | `AXURL` | |
| (c) toggle | `AXSecureTextField`; subrole drops while shown, same element | bullets; **plaintext while shown** | `success` | yes | `AXURL` | |
| (d) look-alike | `AXTextField`, no subrole; `AXDOMClassList=fake` | **plaintext** | `success` | yes | `AXURL` | |
| (e) cross-origin iframe | `AXSecureTextField` | bullets | `success` | yes, inside the iframe | **both** web areas | |
| (f) autocomplete=off + closed shadow | both `AXSecureTextField` | bullets | `success` | yes (F1 and F2) | `AXURL` | |

Chrome exposed its web tree to the probe, which sets `AXManualAccessibility` and `AXEnhancedUserInterface` on the app element
on every call, as an assistive app would. Whether Chrome needs those set was not isolated.

### Firefox 159.0.1

| Page | Role / subrole | AXValue (filled) | AX set result | Page received the set value | URL from the tree | Notes |
|---|---|---|---|---|---|---|
| (a) plain | `AXTextField` / `AXSecureTextField` | 9 x U+2022 | `success`; the set also **moves focus** (page saw `focus`) | **yes**: trusted `input` | `AXURL` | URL bar is `AXComboBox` (`AXDOMIdentifier=urlbar-input`), no `AXWebArea` ancestor |
| (b) controlled | `AXSecureTextField` | bullets | `success` | **yes, `state=9`** | `AXURL` | |
| (c) toggle | `AXSecureTextField`; **the element is replaced on every flip** | bullets; plaintext on the replacement while shown | `success` | yes | `AXURL` | see masked-state findings |
| (d) look-alike | `AXTextField`, no subrole; `AXDOMClassList` not exposed | **bullets** (Gecko exposes the CSS masking, as on Linux) | `success` | yes | `AXURL` | **readability cannot catch it**; only the subrole does |
| (e) cross-origin iframe | `AXSecureTextField` | bullets | `success` | yes, inside the iframe | **both** web areas | |
| (f) autocomplete=off + closed shadow | both `AXSecureTextField` | bullets | `success` | yes | `AXURL` | |

**Common to all three:** `AXFocused` is readable and settable; `AXDOMIdentifier` is exposed (`AXDOMClassList` only in Safari and
Chrome); `input type` and `autocomplete` were not found under the attribute names the probe queried (`AXInputType`,
`AXDOMInputType`, `AXAutocompleteValue`; the full attribute-name list was not enumerated); the window's `AXMain` and `AXMinimized` are reliable,
while the window's own `AXFocused` read `false` throughout; `AXUIElementIsAttributeSettable(kAXValue)` is `true` on every web
field, so the shipped `ax_set_value`'s settable check never routes a web field to the typing fallback.

**The shipped agent (`ax_dump`, Safari only, see the defect above):** each node carries `role`, `subrole`, `title`, `value`,
`focused`, `enabled` (only when false), `frame` and `actions`. `AXWebArea` nodes have no URL, and the reply names the app by
title only (no bundle ID or pid). A filled secure field's `value` is `•••••••••`. A label appears as an `AXStaticText` with the
field's title next to the field, so selecting by title must also check the role, as on Linux.

### Typing fallback (in-guest `CGEventPostToPid`, after AX focus)

| Browser | Pages typed | Focus via `AXFocused=true` | Gate before typing | Page received | (b) framework state | Gate after | Notes |
|---|---|---|---|---|---|---|---|
| Safari | (a) (b) (c) (d) (e) (f2) | `success`, element and app focus immediate | element `AXFocused`, app `AXFocusedUIElement` == element, frontmost, hit-test at centre == element | trusted `keydown` + `input` per character, `len=9` | `state=9` | same, all true | 9 chars 0.47-0.64 s; **20 chars 1.27 s** (8 ms between events, untuned) |
| Chrome | (a) username, (b), (c) | immediate | same | trusted events | `state=9` | same | no async focus lag (unlike Chromium on Linux) at 0 s and 0.5 s |
| Firefox | (b), (c) | immediate | same | trusted events | `state=9` | same | |
| Safari with its "Save Password?" sheet open | (c), (a) | `success`; element reports **`AXFocused=true`**; hit-test `self`; frontmost `true` | **only** app `AXFocusedUIElement` differed (`other(AXTextField)`) | **the secret went into the sheet's plain username field** (seen 3 times; field read `Secret123Secret123`) | | same mismatch | the per-element check alone passes wrongly |
| Background app (Finder frontmost), field already focused, no AX focus call | Safari (a), Firefox (c) | (none) | frontmost `false` | **delivered** (`len` +3 in both) | | | the OS does not gate `CGEventPostToPid` on foreground |
| Background Chrome, AX focus then type | (c) | `success`; Chrome **stayed in the background** | frontmost `false` | **delivered** (`len=12`) | | | AX set into a background Chrome also delivered |
| Background Chrome, no AX focus | (c) | (none) | app focused element was the checkbox | not into the field | | | keys follow the app's focus |
| Minimised Safari window | (a) | `success`; **the window was de-minimised and raised** (`AXMinimized` true→false, `AXMain` false→true) | passed after the focus call | delivered | | | focusing restores the window: check foreground **before** focusing |
| Chrome partly covered by Firefox | (a) | `success` | hit-test returned **Firefox's `AXWebArea`** (occluded) | (typed for the listener test; page got it) | | | hit-test catches occlusion |

**Permissions for the posting process:** Accessibility (for AX) and Post Event access (`kTCCServicePostEvent`). Input
Monitoring should not be needed to post (Apple's API splits PostEvent from ListenEvent), but V0 did not isolate it: the probe
inherited ListenEvent access too. A listener needs it.

**Frontmost in the probe's own readings:** `axprobe` reads frontmost from `NSWorkspace.frontmostApplication`
(`mac/axprobe.swift:166, 189`) in a command-line process that never runs its run loop, the same mechanism that went stale in
the agent. Only the first reading in each probe invocation is a fresh value; the "gate after" frontmost readings in the
table above are not independent evidence. The `AXFocused`, `AXFocusedUIElement`, hit-test, `AXMain` and `AXMinimized`
readings are fresh AX calls. AX focus activated the app in one case (Safari, while its sheet was
up) and not in others (Chrome, Firefox, Safari without the sheet).

### Masked-state findings (show-password and re-identification)

| Browser | Show-password (AX press on the page's checkbox) | Back to masked | Re-identification |
|---|---|---|---|
| Safari | **same element** (`CFEqual`, same `CFHash`): subrole `AXSecureTextField` → none, AXValue bullets → **plaintext**, frame and `AXDOMIdentifier` unchanged | subrole and bullets return | `CFHash`, frame and `AXDOMIdentifier` were stable across repeated reads within a page load; hashes change on reload |
| Chrome | same as Safari | same | same |
| Firefox | **the attested element dies**: reading its role fails; a new element (new hash, same `AXDOMIdentifier` and frame) has no subrole and plaintext AXValue | another new element, `AXSecureTextField`, bullets | the old handle never recovers |

So the 15 s watch can detect the flip in all three if it (1) treats `kAXErrorInvalidUIElement` on the attested element as a
trip, (2) re-resolves by top `AXURL` + nearest `AXURL` + `AXDOMIdentifier` + frame on every tick and checks subrole and
readability on what it finds, and (3) on Firefox's (d)-style fields relies on the subrole, because AXValue shows bullets.

### Read-back and lockdown (same-user paths)

Lockdown keys were written as root-owned plists in `/Library/Managed Preferences/` (no configuration profile), then
`killall cfprefsd`. `CFPreferencesAppValueIsForced` reported `true` for every key. Plain `sudo defaults write "/Library/Managed
Preferences/<domain>"` created **no file** (silently); copying a plist in worked.

| Mechanism | Works by default (fresh profile) | After a same-user process turns it on | Blocked by (forced) | Undoable by a non-admin |
|---|---|---|---|---|
| AXValue on a secure field | no: bullets, length only | n/a | n/a | n/a |
| AX press on the page's "Show password", then AXValue (or `ax_dump`'s `value`) | **yes, plaintext**, all three; needs only Accessibility, which the guest agent (and so the model, through `ax_press`) has | n/a | **no key covers it**; only the executor's watch reacts, after the fact | n/a |
| Screenshot after the page's toggle | **yes**: the screenshot showed `Secret123` in clear | n/a | none; blanking keyed on `AXSecureTextField` misses a shown field | n/a |
| Listen-only session event tap during a `CGEventPostToPid` fill | **no**: 0 keyDown events seen in Chrome's password and username fields | n/a | Secure Event Input was on (`IsSecureEventInputEnabled=true`, holder not identified); a clean control without it was not obtained | n/a |
| Pasteboard | not touched: `NSPasteboard.changeCount` 0 before and after a typed Chrome fill; AX set and `CGEventPostToPid` do not use it | n/a | n/a | n/a |
| Safari `do JavaScript` (Apple Events) | no: "You must enable 'Allow JavaScript from Apple Events'" | **yes, `9.0`**: `defaults write` into Safari's container (`AllowJavaScriptFromAppleEvents`, `IncludeDevelopMenu`, `WebKitDeveloperExtrasEnabledPreferenceKey` = true) from the exec context, no password prompt, plus the Automation prompt clicked via computer use | `com.apple.Safari` `AllowJavaScriptFromAppleEvents=false` (forced): **blocked**, same error, with the container pref still true. `IncludeDevelopMenu=false`: Develop menu gone | **No** (see the last row) |
| Chrome `execute javascript` (Apple Events) | no: "Executing JavaScript through AppleScript is turned off" | **yes, `9`**: `browser.allow_javascript_apple_events=true` written into the profile's `Preferences` while Chrome was closed | `DeveloperToolsAvailability=2`: **blocked** ("DevTools are not allowed for this URL"), with the profile pref still true. No dedicated Apple Events policy exists in this build (checked the framework's strings) | No |
| Chrome `--remote-debugging-port` | **yes**: `cdp_read.py` read `{"len":9,"equalsSecret":true}` | n/a (a launch flag) | `RemoteDebuggingAllowed=false`: **port not opened**. Only in domain **`com.google.ChromeForTesting`**: the bundle ID's domain `com.google.chrome.for.testing` (and `com.google.Chrome`) left `chrome://policy` at "No policies set" | No |
| Chrome DevTools UI (Cmd+Opt+I) | not measured without policy | n/a | `DeveloperToolsAvailability=2`: dialog "DevTools not allowed on this page". **Blocked** | No |
| Chrome typed `javascript:` URL | not measured without policy | n/a | with the policy, `document.title=…` did not run; policy vs omnibox not isolated | No |
| Firefox `--remote-debugging-port` (WebDriver BiDi) | **yes**: `bidi_read.py` read `{"len":9,"equalsSecret":true}` | n/a | `org.mozilla.firefox` `EnterprisePoliciesEnabled=true` + `DisableDeveloperTools=true`: **port not listening, connection refused**. Firefox 159's policy code locks `remote.policy.disabled` ("Covers Marionette and the Remote Agent"); ESR 140 on Linux did not close it | No |
| Firefox DevTools UI | not measured without policy | n/a | `DisableDeveloperTools`: did not open | No |
| TCC Automation consent | exec-context Apple Events (System Events, Chrome) time out with no visible prompt | Terminal: one prompt per target app, **clicked Allow by computer use** | not a barrier against a computer-use agent unless the requesting apps are blocked (plan: Terminal, Script Editor, `osascript`) or Automation is pre-denied by PPPC (not tested) | — |
| Undoing the keys | — | — | — | **No.** A new non-admin user (`vaulttest`, created with `sysadminctl`): `rm` and `touch` in `/Library/Managed Preferences` → Permission denied; a user-level `defaults write com.google.ChromeForTesting RemoteDebuggingAllowed -bool true` leaves the value `0`, still forced; `sudo` asks for a password. The admin `agent` user also cannot `rm` without `sudo`, but has passwordless `sudo`, so today's base is Tier C |

## Conclusions for the executor (macOS)

Plan assumptions (§3.5, §3.6, §3.7, decisions f, g and k), macOS only:

1. **A real password input is subrole `AXSecureTextField`: CONFIRMED** in Safari, Chrome 156 and Firefox 159, including a
   cross-origin iframe, `autocomplete=off` and a closed shadow root.
2. **The look-alike is refused as not secure: CONFIRMED** (`AXTextField`, no subrole, in all three). "Masked now" catches it in
   Safari and Chrome (plaintext AXValue) but **not in Firefox** (bullets, as on Linux), so the subrole check is the load-bearing
   one on both platforms.
3. **The toggle flips the subrole: CONFIRMED** in Safari and Chrome (same element). **CHANGED for Firefox:** the element is
   replaced on each flip. The watch must treat an invalidated attested element as a trip and re-resolve by URL chain +
   `AXDOMIdentifier` + frame. The same-element check (§3.5) then trips correctly at re-verify.
4. **AXValue of a secure field is empty or bullets with the right length: CONFIRMED** (U+2022; `AXNumberOfCharacters` = length).
5. **Origin from `AXURL` on `AXWebArea`, top and frame both: CONFIRMED** in all three: nearest = innermost `AXWebArea` ancestor,
   top = outermost. Browser address bars have no `AXWebArea` ancestor, so "no web-area ancestor" must refuse a web-origin fill.
6. **App identity from pid → bundle ID → code signature: CONFIRMED, with requirement details.** `AXUIElementGetPid`,
   `NSRunningApplication.bundleIdentifier`, `SecCodeCopyGuestWithAttributes` + `SecCodeCheckValidity` all work (validity only:
   the probe passed no requirement, so no designated requirement was evaluated; the requirements below are inferred from the
   team and identifier fields read). Safari is an
   Apple platform binary with no team ID, run from the App cryptex path, so its requirement must be an Apple anchor plus
   identifier, not a team ID. Firefox's team is `43AQ936H96`. Chrome for Testing has no team ID and must be refused; Google
   Chrome itself was not available to record.
7. **Fill by `AXUIElementSetAttributeValue`, falling back to typing "when a web form ignores it": CHANGED.** Chrome (for Testing
   156) and Firefox 159: set works and fires trusted `input` (no key events), and page (b)'s React-style emulation took the value;
   real React, Vue and pages that listen for key events were not run. Safari: set on a secure field changes the DOM without an
   `input` event, and on a plain field it silently does nothing unless the field is focused. The executor **cannot see** whether a
   framework took the value (AX read-back shows bullets of the right length either way, unless a render loop reverts it). So the
   fill mode must be chosen up front per attested app, not detected: AX set for Chrome and Firefox, which is also
   element-targeted and so cannot land in another element (it does reach a background window, item 9, so the gate still
   applies), and typing for Safari. A `success` return proves nothing.
8. **In-guest `CGEventPostToPid` typing (decision k): CONFIRMED** in all three: trusted events, controlled state updated, about
   60 ms per character untuned (Safari, 20 chars in 1.27 s). Coverage was partial: Safari (a)-(f), Chrome (a) username, (b)
   and (c), Firefox (b) and (c). It needs Accessibility and Post Event access. Input Monitoring should not be needed, but V0
   did not isolate it (the probe inherited ListenEvent access).
9. **"Aimed at the attested process" makes it safe against background apps: REFUTED.** `CGEventPostToPid` delivered to Safari,
   Chrome and Firefox while each was in the background; AX set also reached a background Chrome. The frontmost check is
   **needed**, and not sufficient on its own. The gate, immediately before **and** after (ideally per keystroke, one AX call
   each): app frontmost from a fresh query, window `AXMain` and not `AXMinimized`, the app's `AXFocusedUIElement` `CFEqual` to
   the attested element, and the hit-test at the element's centre returning it. **The element's own `AXFocused` is not
   evidence:** it stayed `true` while Safari's "Save Password?" sheet took the keys three times.
10. **Focus can be verified immediately before and after: CONFIRMED.** It was synchronous in all three, with no async lag of the
    kind Chromium shows on Linux.
11. **Focusing as a step (§3.7 "after focusing the element"): CHANGED.** Setting `AXFocused` de-minimised and raised a minimised
    Safari window and once activated Safari. The executor must check foreground **before** focusing and refuse rather than let
    the focus call bring a background or minimised window forward.
12. **Hit-test at the centre (`notVisible`): CONFIRMED** for occlusion by another app's window (returned Firefox's web area over
    Chrome). It did not catch Safari's sheet, which did not cover the field; the focused-element comparison in 9 catches that.
13. **Browser UI can take the keys mid-fill: NEW.** Safari's password-save sheet is a plain text field in the same process that
    appears after a filled page navigates, and it showed the saved password's first character in clear (`S••••••••`), so a
    screenshot or `ax_dump` taken while it is up leaks one character. Tier B should turn off the browsers' own password
    managers (Safari `AutoFillPasswords=false` was forced in this run, but whether it suppressed the sheet is not recorded; the
    Chrome and Firefox equivalents were not tested), and the per-keystroke focus check covers the rest.
14. **Keystroke and clipboard leaks: no leak seen, but not shown better than Linux.** One same-user listen-only session event
    tap saw none of the keystrokes posted into Chrome's fields. Secure Event Input was on at the time (holder not identified)
    and no control without it was obtained, so V0 cannot say whether `CGEventPostToPid` bypasses session taps or Secure Event
    Input hid them. Other tap points (`CGEventTapCreateForPid` on the browser, an annotated-session tap) and Safari and Firefox
    were not tried. The pasteboard change count did not move during a typed Chrome fill; AX set was reasoned, not monitored.
15. **TOTP `autocomplete=one-time-code` visible only to DOM-capable executors: CONFIRMED** (not found through AX under the
    attribute names the probe queried; the full name list was not enumerated, unlike Linux's attribute dump).
16. **The guest agent's view (§3.7 "`ax_dump` gains `bundleID` and `url`"): CHANGED, more is needed.** Today's dump has no URL,
    bundle ID, pid, `AXDOMIdentifier` or window state. Its frontmost source (`NSWorkspace.frontmostApplication` in a long-running
    process) is **stale**: it dumped Safari while Firefox was frontmost, then a dead pid (cause confirmed in source, see
    [Verified against source](#verified-against-source-critic-pass-2026-11-10)). The executor must read frontmost
    fresh (for example the system-wide `AXFocusedApplication`, the app's `AXFrontmost`, or NSWorkspace with a pumped run loop),
    and the agent's dump has the same bug to fix.
17. **Tier B keys (§3.6) on the macOS base: CONFIRMED, with delivery details.** Forced managed preferences close Safari Apple
    Events JavaScript and hide the Develop menu, close Chrome's DevTools, Apple Events JavaScript and debug port (Chrome for
    Testing 156 under `com.google.ChromeForTesting`), and close Firefox 159's DevTools and BiDi port. A non-admin user could not
    remove or override them (tried: `rm` and `touch` in the directory, one user-level `defaults write`). **CHANGED:** Chrome's
    policy domain must be the product's (`com.google.Chrome` for Google Chrome, per Google's documentation, not measured here;
    Chrome for Testing reads `com.google.ChromeForTesting`, not its bundle ID), so a second Chrome-family app under another
    domain would run unlocked. Only code-requirement-attested browsers may
    be fill targets. Ship the keys as a configuration profile, not dropped files: `defaults write` into that directory silently
    does nothing, and dropped files are outside mdmclient's control.
18. **Residual Tier B read-back (R2): CONFIRMED open.** The page's own show-password control, pressed through `ax_press` (the
    model's normal tool) or a click, makes the value readable through `ax_dump`'s `value` and visible in a screenshot. Measured
    with the probe's `AXPress` and `AXValue` read and a screenshot; the agent's `ax_press` and `ax_dump` make the same calls
    (source, below) but were not run on the shown field. No browser key covers it. A 15 s watch only shortens the window; see
    the plan changes below.
19. **Agent isolation (§3.7 "the agent cannot read the helper's memory or files" on Tier B): consistent, Tier C today.**
    Processes started through `mac_vm_exec` inherit the guest agent's Accessibility, Post Event and Listen Event grants. The user
    is an admin with passwordless `sudo`, so it can rewrite every key above. Nothing here contradicts the plan's Tier B design
    (no exec tool, non-admin user).
20. **§8 items 7 and 9 keep their shape: NO for macOS either** (additive changes, listed below). With Linux's item 15 this goes
    back to the owner under decision h.

## What this changes in the plan (both platforms)

- **§8 item 7 (executor contract).**
  - *Fill mode is per platform and app, decided at attestation, never inferred from a return code.* macOS Chrome and Firefox:
    AX set, followed by read-back (measured on Chrome for Testing 156 and Firefox 159). macOS Safari: in-guest
    `CGEventPostToPid`. Linux Firefox and Chromium: in-guest typing via uinput (`SetTextContents` is dead in Firefox ESR 140 and
    Chromium 149; other versions not run). The receipt names the mode used.
  - *The foreground gate is defined per platform and checked before focusing, before typing and after typing.* On macOS it is
    checked per keystroke: fresh frontmost, window main and not minimised, app focused element == attested element, centre
    hit-test == element (the per-keystroke cost was not measured). On Linux: frame `active` + element `focused`, waiting for
    Chromium's async focus, with an unavoidable race because uinput follows compositor focus; shown necessary, not sufficient
    (no browser-UI popup case was run on Linux).
  - *Watch semantics:* an invalidated element is a trip (Firefox replaces the element on macOS). Re-resolve every tick by URL
    chain + DOM identifier + frame, check role or subrole and readability, and run until navigation, not only 15 s.
  - *Origin attestation fields:* macOS `AXURL` of the nearest and outermost `AXWebArea`. Linux `DocURL` (Firefox) or `URI`
    (Chromium) of the nearest and outermost `document web`. Refuse when there is no web-area ancestor (address bars).
  - *Code identity:* Safari by Apple anchor + identifier (cryptex path), Firefox by team `43AQ936H96`, Google Chrome by Google's
    team (to record on a real Chrome). Chrome for Testing and other Chromium builds are refused. Linux: root-owned exe paths
    (V0 read the paths; their ownership was not checked, and Linux has no code signature to check).
  - The conformance suite (`HydrangeaVaultExecutorConformance`) gains: the Safari save-password sheet, a background target, a
    minimised window, the Firefox element replacement, the CSS look-alike reading as bullets, and a page whose framework ignores
    an event-less set.
- **§8 item 9 (guest agent protocols).**
  - `NucleicVMAgent`: `vault_attest`, `vault_fill`, `vault_watch` as planned. `ax_dump` gains `bundleID` **and** `pid`, `url` on
    every web area, `domId`, and window `main`/`minimized`.
  - The frontmost source is fixed (stale `NSWorkspace` today).
  - **Value redaction:** `ax_dump` must never return the `value` of an element the executor filled (by fingerprint) for the
    lifetime of that page, because the model can press the page's reveal toggle with `ax_press`. Screenshot blanking keys on the
    same fingerprint, not on `AXSecureTextField`, which disappears when the field is shown.
  - `nucleic-a11y-agent`: a typing fill op behind the privileged uinput helper, the `DocURL`/`URI` read, and the
    active+focused gate. Its dump needs the same redaction.
- **V5 (macOS executor).** Fill-mode table by bundle ID; per-keystroke focus gate; Safari's sheet handling; Firefox element
  replacement in the watch; fresh frontmost; agent value redaction. About +1 d over the 6 d estimate for the redaction and gate
  work (estimate, not measured).
- **V5b (Tier B base).** Keys worth shipping. All were reported forced here; effect was verified for each except
  `WebKitDeveloperExtrasEnabledPreferenceKey` and `AutoFillPasswords` (effect not recorded), and the Chrome keys were verified
  on Chrome for Testing under `com.google.ChromeForTesting`, not under `com.google.Chrome`:
  - Safari: `AllowJavaScriptFromAppleEvents=false`, `IncludeDevelopMenu=false`, `WebKitDeveloperExtrasEnabledPreferenceKey=false`,
    `AutoFillPasswords=false`.
  - Chrome (domain `com.google.Chrome`): `DeveloperToolsAvailability=2`, which also kills Apple Events JavaScript, and
    `RemoteDebuggingAllowed=false`.
  - Firefox: `EnterprisePoliciesEnabled=true` + `DisableDeveloperTools=true`, which closes BiDi on 159.
  - Add, untested: the Chrome and Firefox password-manager-off policies, and PPPC to pre-deny Automation.
  - Deliver all of it as a configuration profile, with the non-admin user.

  Read-back paths that stay open on Tier B:
  - The page's reveal toggle through AX or click, then `ax_dump` or a screenshot. Only the redaction above and the watch reduce it.
  - Any Chromium-family app whose policy domain the profile does not cover. Restrict fill targets by code requirement.
  - The TCC Automation prompt, which the model can click, if any scripting host is reachable.
  - Safari's save-password sheet, which shows the first character in clear while it is up.
  - Not tried, so not known to be closed: the browsers' saved-password views (Passwords app, `chrome://password-manager`) if a
    browser saved the secret, `safaridriver`/remote automation, extension installs, app blocking of Terminal, Script Editor and
    `osascript`, and the other R2 paths (print to PDF, crash reporter).
- **V6 (Linux executor).** As the Linux conclusions say: typing through the uinput helper, the `DocURL`/`URI` origin read, the
  active+focused gate, and the keystroke-listener exposure (macOS's one tap saw nothing, but with Secure Event Input on, so
  that is not shown to be a platform difference). New from macOS: Firefox 159's `DisableDeveloperTools` closes the BiDi port,
  so a current (non-ESR) Firefox may fix the Linux Tier B gap that ESR 140 left open. Re-test the Linux Firefox version before
  ruling Firefox out. The same goes for AX set: it works in Firefox 159 on macOS and is a no-op in ESR 140 on Linux, and V0
  cannot say whether version or platform (AX versus AT-SPI) explains it. Today's Linux base gives `agent` passwordless `sudo`
  and group `input`, so it is Tier C as built (source, below).

## Could not measure (macOS)

- **Google Chrome itself** (only Chrome for Testing was on the base): its team ID, its `com.google.Chrome` policy domain and its
  AX defaults were not recorded.
- **The shipped agent's `ax_set_value` / `ax_press` against Chrome and Firefox:** its stale frontmost made `ax_dump` return
  Safari or a dead pid, so refs for those browsers could not be obtained. The agent's dump contents were checked on Safari only.
- **A clean keystroke-tap control** without Secure Event Input, and which process held it.
- **No-policy baselines** for Chrome's DevTools UI and `javascript:` URLs, Firefox's DevTools UI and Safari's Web Inspector (only
  the locked state was seen; Web Inspector was not tried).
- **Vue forms** (only the React-style emulation on page (b)); hidden apps (Cmd+H), other Spaces and full-screen windows.
- **A real configuration profile, PPPC Automation pre-deny, and whether dropped managed-preference files survive an mdmclient
  refresh.** Chrome and Firefox password-manager-off policies were not tried.
- **Typing coverage:** Firefox was typed into on (b) and (c) only, and Chrome on (a) username, (b) and (c). Safari covered
  (a)-(f).
- **Safari's version string** (lost to a command that hung; see the kit README).
- **The rest of §3.6's lockdown:** app blocking for Terminal, Script Editor and `osascript`, extension-install blocking, a
  `javascript:` URL key, `safaridriver`/remote automation, and whether `AutoFillPasswords=false` and
  `WebKitDeveloperExtrasEnabledPreferenceKey=false` had any effect.
- **The R2 red-team pass** the plan asks for (§9): saved-password views, print to PDF, crash reporter.
- **A designated-requirement check** (only `SecCodeCheckValidity` without a requirement), **Input Monitoring isolation** (the
  probe inherited ListenEvent), the cost of a per-keystroke gate, other event-tap points (`CGEventTapCreateForPid`), pages
  that listen for key events rather than `input`, and a non-US keyboard layout.
- **A fresh frontmost after focusing or typing** inside one probe run (see the note under the typing table).
- **The agent's own `ax_press` and `ax_dump` on a shown password field:** inferred from the source, not run.

## Verified against source (critic pass, 2026-11-10)

Read from this worktree's source, not measured. Line numbers are as of this commit.

- **macOS `ax_dump` frontmost (the stale-Safari defect).** `opAXDump` takes `NSWorkspace.shared.frontmostApplication` when the
  request has no `pid` (`guest/NucleicVMAgent/Sources/NucleicVMAgent/Ops+AX.swift:37-41`). It runs on a per-connection thread
  (`AgentListener.swift:43`), while the main thread is parked in `dispatchMain()` (`main.swift:54`), which services the main
  queue but never runs the main run loop. AppKit updates `NSWorkspace`/`NSRunningApplication` state from the main run loop
  (Apple documents this for `runningApplications`), so the value read is whatever was cached, and a terminated app's object keeps
  its old pid. That matches both observations (Safari dumped while Firefox was in front; then a dead Safari pid). The host
  never passes `pid` (`hydrangea/Sources/HydrangeaWorkspacesDarwin/MacOSBase/VZWorkspaceEngine+ComputerAgent.swift:142`),
  although the agent accepts one. A fresh query is the system-wide element's `AXFocusedApplication`
  (`AXUIElementCreateSystemWide` + `kAXFocusedApplicationAttribute`, then `AXUIElementGetPid`), cross-checked against
  `AXFrontmost` on the app element; or run the main run loop and read `NSWorkspace` there, rejecting `isTerminated`.
- **macOS `ax_set_value`, `ax_press`, `ax_dump` value.** `ax_press` maps to `ax_action`, which calls
  `AXUIElementPerformAction(kAXPress)` (`Ops+AX.swift:82-86`), the probe's `press` call. `ax_dump`'s `value` is `AXValue`
  verbatim, truncated at 250 characters, with no secure-field handling (`Ops+AX.swift:156, 208-226`). `ax_set_value` only
  routes to typing when `AXValue` is not settable (`Ops+AX.swift:113-118`), which V0 found never happens on web fields. The
  agent's `type` and `key` ops post to the HID tap (`Ops+Input.swift:108-109, 132-134`), not `CGEventPostToPid`.
- **Linux `ax_set_value` (the `{"ok":true}` no-op).** `op_set_value` calls `org.a11y.atspi.EditableText.SetTextContents`
  (`guest/nucleic-a11y-agent/src/main.rs:101-104, 542-564`). It does not consult `GetInterfaces` first, so the "not editable
  text" branch (`main.rs:556`) only fires if building the local proxy fails, and Chromium's missing interface surfaces as
  `setting the value failed: … UnknownMethod` (`main.rs:562`). On success it discards the returned boolean (`Ok(_)`,
  `main.rs:561`) and does no read-back, so Firefox's no-op returns `{"ok":true}`.
- **What `ax_dump` returns today.** macOS (`Ops+AX.swift:56-59, 150-187`): top level `app` (localized name only), `tree`,
  `truncated`; per node `ref`, `role`, `subrole`, `title`, `value`, `enabled` (only when false), `focused` (only when true),
  `frame`, `actions`, `children`, `childrenOmitted`. Linux (`main.rs:162-243, 477`): the same minus `subrole`. Neither returns
  bundle ID or exe, pid, a per-web-area URL (no `AXURL`; no `Document` interface read on Linux), DOM id or attributes
  (`text-input-type`), window main/minimised or `active`/`showing` states, a frontmost flag, or any redaction of secure or
  executor-filled values. Linux picks the app by the geometry helper's focused-window title with a substring match
  (`main.rs:408-409`), else the first app whose window is `active`, else the **first application** (`main.rs:335-337, 353`).
- **Which user the Linux agent runs as.** A systemd **user** unit (`guest/nucleic-a11y-agent/systemd/nucleic-a11y-agent.service`),
  globally enabled under `graphical-session.target.wants` (`hydrangea/os/packages/nucleic-a11y-agent/stage.sh:18-21`), so it
  runs as the session user. GDM auto-logs in as `agent`
  (`hydrangea/os/packages/hydrangeaos-desktop-config/postinst:27-28`), created uid 501 (`postinst:10-11`), added to groups
  `video`, `input`, `render` and `sudo` (`postinst:13-14`), with `agent ALL=(ALL) NOPASSWD:ALL`
  (`hydrangeaos-desktop-config/files/etc/sudoers.d/hydrangeaos-agent:3`). This matches the observed `agent`. Group `input`
  normally grants read access to `/dev/input/event*` (the udev rule is not in this repo), which would expose uinput-typed keys
  to any `agent` process without AT-SPI; passwordless `sudo` makes that moot on this base anyway.
