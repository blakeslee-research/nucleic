# F4 Codex mid-turn resume spike: helpers

Driven by `../codex-midturn-resume.sh`; report in `docs/spikes/F4_CODEX_RESUME.md`.

| File | Purpose |
|---|---|
| `mock_responses_server.py` | Scripted stand-in for the OpenAI Responses API (mock mode). Replays a 3-tool task keyed on how many tool outputs the history holds; logs every request. Not a model. |
| `appserver_driver.py` | `codex app-server` JSON-RPC client: `pause`, `resume`, `fresh`, `inspect` scenarios. |
| `measure.py` | `codex exec --json` driver: `pause`, `resume`, `fresh`, with event arrival times. |
| `analyze.py` | Rollout truncation, request-log summaries, verdict classification, latency tables, request diff, sqlite path rewrite. |
| `config.toml` | Codex config for mock mode (custom `responses` provider at `127.0.0.1:__PORT__`). |
| `prompt.txt` | The 3-step task prompt (`__DIR__` is substituted; `.` selects relative-path mode). |

Python 3 standard library only; `jq`, `curl`, `tar` and `codex` must be on `PATH`.

Two modes (`SPIKE_MODE`):

* `mock` (default, no credentials): measures Codex's client-side resume mechanics against the scripted server.
  It cannot say how a real model reacts to the resumed history.
* `real`: same flow against the real model. Needs `SPIKE_AUTH_JSON=<path to a ChatGPT auth.json>` (or
  `OPENAI_API_KEY`). **Not run for the F4 report: credentials were not available.** Note that a ChatGPT login
  rotates its refresh token on use; copying one `auth.json` to two hosts can invalidate the other copy.
