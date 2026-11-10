# Vault V0 kit: macOS half

Throwaway measurement code for the macOS section of [VAULT_V0_RESULTS.md](../../VAULT_V0_RESULTS.md). This is not product
code. The test pages are the shared [`../site`](../site); the readback helpers `../cdp_read.py` and `../bidi_read.py` are
reused unchanged.

| File | Purpose |
|---|---|
| `axprobe.swift` | AX probe and fill driver: `apps`, `fields <pid> [--chain]`, `set`, `focus`, `type` (`CGEventPostToPid`), `press`, `watch` (re-identification across a show-password flip), `texts` (page indicators), `listen` (listen-only session event tap), `secureinput`, `pbcount`, `pref` (`CFPreferencesAppValueIsForced`), `trusted`. Build in the guest: `swiftc -O -o /tmp/vault/axprobe axprobe.swift` |
| `serve2.py` | serves `site/` on `127.0.0.1:8000` and `:8001` from one process, logging `report.js`'s `/r?…` length reports |
| `run_page.sh` | one browser, one page, one fill mode (`set`, `focusset`, `type`): opens the page, probes the fields, fills, then prints the page indicators and the request log |
| `osa_read.sh` | Apple Events JavaScript readback (Chrome `execute javascript`, Safari `do JavaScript`), lengths only. Run it **from Terminal**: Apple Events from the `mac_vm_exec` context time out without a consent prompt |

## Running it (macOS guest)

```sh
mkdir -p /tmp/vault && cp -R docs/spikes/vault-v0/site /tmp/vault/
swiftc -O -o /tmp/vault/axprobe docs/spikes/vault-v0/mac/axprobe.swift
# Start the server with mac_vm_exec long_running: true. A plain `nohup … &` inside an ordinary mac_vm_exec
# command keeps that command from returning (it hung for the 30 min limit and the servers died with it).
python3 docs/spikes/vault-v0/mac/serve2.py /tmp/vault/site /tmp/vault/req.log
sh docs/spikes/vault-v0/mac/run_page.sh Safari Safari a-plain.html "Password A" focusset
sh docs/spikes/vault-v0/mac/run_page.sh "Google Chrome for Testing" "Google Chrome for Testing" b-controlled.html "Password B" set
sh docs/spikes/vault-v0/mac/run_page.sh Firefox firefox c-toggle.html "Password C" type
```

The probe needs Accessibility and Post Event access; processes started through `mac_vm_exec` inherit both from
`HydrangeaVMAgent`. The lockdown plists used are listed in the results file. Dropping a plist into `/Library/Managed
Preferences/` works, but `sudo defaults write` to that path silently creates nothing. Chrome for Testing reads policy only
from `com.google.ChromeForTesting`.
