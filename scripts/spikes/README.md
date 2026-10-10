# Validation spikes

Scripts for the F4 validation spikes in
[HYDRANGEA_PLATFORM_PLAN](../../hydrangea/docs/HYDRANGEA_PLATFORM_PLAN.md) (which extend
AGENT_EVACUATION E0). Each spike answers a question the platform plan depends on, so it is a
measurement script, not product code: nothing here ships in the app.

## Convention

- **A spike is a script plus a procedure.** The script lives here; if a person has to run it, the
  procedure lives in `docs/spikes/` and names every command and what to paste back.
- **Results go to `docs/spikes/`.** The filled-in write-up is `docs/spikes/<SPIKE>_RESULTS.md`
  (for example `F4_TWO_MAC_RESULTS.md`), and raw output (CSVs, exported logs, `pmset` excerpts)
  goes under `docs/spikes/results/<spike>/`. Scripts default to writing there, so a run leaves its
  evidence in the place the write-up links to.
- **Raw files stay out of chat; tables go in.** Paste the summary tables, attach or commit the raw
  files.
- **Localhost runs only prove the script works.** Numbers measured on loopback or in a VM are
  never recorded as results.
- Scripts are bash 3.2 compatible (macOS `/bin/bash`) and use only tools that ship with macOS or
  the Command Line Tools, so they run on a Mac that has never built the app.

## Index

| Script | Spike | Question | Procedure | Results |
|---|---|---|---|---|
| [`lan-rtt.sh`](lan-rtt.sh) | F4: LAN RTT and jitter | What do RTT, jitter and loss look like between two Macs on Wi-Fi, wired, and under load? Sets B4's sub-second detection thresholds. | [F4_TWO_MAC_PROCEDURE.md](../../docs/spikes/F4_TWO_MAC_PROCEDURE.md) section (b) | `docs/spikes/results/lan-rtt/*.csv` |
| [`lan-rtt-analyze.py`](lan-rtt-analyze.py) | F4: LAN RTT and jitter | Reads `lan-rtt.sh` CSVs; prints p50/p90/p99/max RTT, jitter, loss, longest gap, the verdict against the B4 proposal (p99 ≤ 5 ms over 60 s) and the false declarations a 100 ms heartbeat would produce at miss tolerances 2, 3 and 5. Pure Python 3. | same | printed; `--md` makes table rows for the results template |
| [`claude-midturn-resume.sh`](claude-midturn-resume.sh) (helpers in `claude-midturn-resume/`) | F4: mid-turn resume, Claude | Does a session paused right after a tool result continue the same turn via `claude --resume` on another host without a user prompt? Answer: yes, via a `PreToolUse` hook returning `permissionDecision: "defer"`. Decides the Claude adapter path in A4/A5. | [claude-midturn-resume/README.md](claude-midturn-resume/README.md) | [F4_CLAUDE_RESUME.md](../../docs/spikes/F4_CLAUDE_RESUME.md) |
| [`codex-midturn-resume.sh`](codex-midturn-resume.sh) (helpers in `codex-midturn-resume/`) | F4: mid-turn resume, Codex | The same question for a Codex thread resume, driven through the app-server protocol against a mock model server (real-model run pending credentials). | [codex-midturn-resume/README.md](codex-midturn-resume/README.md) | [F4_CODEX_RESUME.md](../../docs/spikes/F4_CODEX_RESUME.md) |

The two-Mac spike also has parts that are not scripts: the live transfer, the bulk hand-off and the
AGENT_EVACUATION UNVERIFIED items are manual and are all in
[F4_TWO_MAC_PROCEDURE.md](../../docs/spikes/F4_TWO_MAC_PROCEDURE.md).

## Adding a spike

1. Put the script in `scripts/spikes/` with a header comment that says what it measures and why
   this method (and any root or tool requirement).
2. If a person must run it, write `docs/spikes/<NAME>_PROCEDURE.md` with every command and the
   exact output to paste back, and a results template.
3. Make it write raw output under `docs/spikes/results/<name>/`.
4. Test it against localhost or a VM before handing it over, say so in the procedure, and say that
   the localhost numbers mean nothing.
5. Add a row to the table above.
