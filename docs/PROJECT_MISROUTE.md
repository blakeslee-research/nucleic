# PROJECT_MISROUTE — catching a prompt that was typed in the wrong project

> **Status:** v1 implemented, 2026-08-08. Detection core, arbiter seam, all four backend tool
> gates, store state, the restart action, the composer card and the Settings toggle are in place,
> with unit coverage in `Tests/NucleicCoreTests/ProjectMisrouteTests.swift`. The Settings toggle
> ships **default-on**. This document is the self-contained specification. Sibling of
> docs/CONTEXT_SWITCH.md, whose app-originated-offer → in-composer card → accept → continue shape
> this feature copies, and docs/LOCKING.md §4, whose tool-gate placement rules it obeys. Product
> decisions in §0.1 were confirmed with the maintainer on 2026-08-07/08 and are fixed; everything
> else is design.

---

## 0. Summary and goals

Nucleic keeps many projects open at once, and a chat is always started *inside* one of them.
Nothing noticed when the prompt you typed belonged to a different project. The agent simply
started working in whichever worktree it was handed: it read files that weren't there, designed
an approach against the wrong tree, and in the worst case edited it. The user found out after
the damage, and recovering meant retyping the prompt in the right place and cleaning up a junk
worktree and branch.

The strongest tell is already observable and needs no classifier: **the agent reaches for a file
that belongs to another registered Nucleic project.** A second high-confidence signal is a file
path in the prompt that is anchored in exactly one other project's knowledge graph and not this
one. Both are low-noise signals that can fire before any edit lands.

**Project Misroute** closes that gap:

1. **Detect** — every tool gate hands the paths a call names to the store, which asks whether any
   of them fall inside another non-archived project's roots. The gate also extracts file-looking
   paths from the user's messages and compares relative paths with each project's knowledge-graph
   anchors.
2. **Pause** — the call is held in the gate (a blocking wait, not an interrupt) until the user
   answers the card, and every other tool call the chat makes meanwhile waits on the same answer.
   Because the check runs on reads too, and ahead of the always-rule cache and auto-approve, the
   pause lands before the first edit.
3. **Offer** — an inline card in the composer's glass reveal slot: *"This chat is running in
   Alpha, but the agent went looking in Beta"*, with the offending path, **Restart in Beta** and
   **Stay here**. **Stay here** releases the held call and the turn simply continues.
4. **Restart** — on accept, a new chat opens in the correct project carrying the user's own
   messages verbatim; the misrouted chat is discarded once the new one exists.

### 0.1 Confirmed product decisions (fixed)

| Decision | Choice |
| --- | --- |
| Trigger | Cross-project file access, or a prompt path uniquely anchored in one other project's knowledge graph. No project-name heuristic or agent self-report. |
| Halt | Hold the offending tool call (and any sibling call) on the card. **Stay here** lets it run; **Restart** denies it and interrupts the run. Must fire before any edit. |
| Prompt carried over | **All user messages, verbatim, in order.** Agent replies and tool output are excluded — they were produced against the wrong repo and would seed the new agent with false claims. |
| Misrouted chat | Discarded (session + worktree + branch) *after* the restart succeeds. |
| Uncommitted edits | The card offers **Bring my uncommitted changes over**; when chosen the diff is carried into the new worktree, *then* the old chat is discarded. Otherwise discarded outright. |
| Rollout | Settings toggle, default **on**. The card is always dismissible, and mutable per chat. |

---

## 1. Detection core — `Sources/NucleicCore/ProjectMisroute.swift`

Pure and store-free, so the rules that decide whether to halt a chat are testable as rules.

- `ProjectMisrouteMatch` — `targetProjectID`, `targetProjectName`, `targetRoot`, `evidencePath`.
- `ProjectMisrouteScope.match(paths:ownRoots:candidates:)`:
  - Absolute paths only. A relative path resolves inside this chat's own worktree, so it is never
    evidence of anything.
  - Containment is by **path component**, not string prefix: `/a/foobar` does not match root
    `/a/foo`.
  - Own roots are checked first, so a project checked out *inside* another project's tree is not
    a misroute merely because the outer one contains it.
  - Candidate roots are tried longest-first, so nested projects resolve to the innermost.
  - The first offending path in the call becomes `evidencePath`.
- `ProjectMisrouteMessageScope` extracts path-looking references from user messages, strips source
  locations such as `:42:7`, and compares them with repo-relative knowledge anchors. A match must
  be absent from the current project's graph and owned by exactly one other graph; shared paths,
  conflicting references, URLs and `..` paths fail open.
- `ProjectMisrouteAlert` — the card's model: `sessionID`, `fromProjectID`/`fromProjectName`,
  `match`, `carriedPrompt`, `canCarryChanges`, `phase` (`.offered` / `.restarting` / `.failed`).
- `ProjectMisrouteThrottle` — in-memory per-session "already fired" and "muted" sets, the twin of
  `ContextSwitchThrottle`, with `removeSession(_:)` for teardown.
- `ProjectMisroutePrompt.carried(userMessages:)` — one message is returned **byte-identically**
  (literally "copy the original prompt"); several are joined in order under `---` separators
  beneath a one-line note. Never includes agent text.
- `ProjectMisroutePrompt.denial(match:)` — the text the blocked model reads. It names the project
  and the path and explicitly forbids retrying that or any other outside path, so the agent
  doesn't spend the rest of the turn probing for a way in.

### Path extraction (reuse, not reinvention)

- `RiskClassifier.referencedPaths(toolName:input:)` — `editedPaths` plus the read-class tools
  (`Read`/`NotebookRead` → `file_path`/`notebook_path`; `Glob`/`Grep`/`LS` → `path`). This is what
  makes "halt before any edit" possible; by the time an edit-class call arrives it is too late.
- `WorktreeMutationGuard.namedPaths(command:workdir:)` — every absolute path a shell command
  names, reading or writing, filtered through the existing `isNameable`/`isEphemeral` helpers so
  `/tmp` and shell noise don't trigger. Bash is deliberately absent from `referencedPaths`: a
  command's paths come from the shell parse, not from guessing at an argument name.

Sandboxed sessions bind-mount the worktree at the same absolute path inside the container, so
container paths compare against host roots with no translation.

## 2. Seam — `ConflictCoordinator` / `ConflictArbiter`

Every backend already holds a `ConflictCoordinator`, so one method covers all four engines.

- `ConflictCoordinator.checkProjectScope(sessionID:paths:)` and its `(sessionID:command:workdir:)`
  overload, which runs the shell parse for the caller.
- `ConflictArbiter.projectMisrouteTarget(sessionID:paths:)`, implemented by `AppStore`, with a
  **fail-open** default returning `nil` — a coordination gap must never block an agent.

## 3. Gates — halting before the edit

The check runs in each backend's tool gate **before** the file locks, the always-rule cache and
auto-approve, so neither a standing "allow always" rule nor Auto mode can route a whole turn into
the wrong repo:

- `Claude/ClaudeCodeBackend.swift` — `handleApprovalCall`, via `projectMisrouteMatch(_:)`.
- `Codex/CodexToolGate.swift` — the shared `PreToolUse` gate (`misrouteTarget`). A patch's
  declared paths are resolved with **no root bound**, since the path that lands outside the
  worktree is exactly the one arbitration drops.
- `Codex/CodexAppServerBackend.swift` — `handleReviewApproval`, for parity.
- `Grok/GrokBuildBackend.swift` and `Grok/GrokACPBackend.swift`.

The store raises the card and then suspends the gate on it (`projectMisrouteHolds`). While the
hold is up, every tool call from that chat parks on the same answer, so a parallel read can't slip
past the one-shot throttle. **Stay here** resumes them all with "proceed" (the arbiter returns nil);
**Restart** resumes them with the match, which the gate turns into a denial carrying
`ProjectMisroutePrompt.denial(match:)`. The store never interrupts from inside the gate — a gate
awaiting its own session's interrupt would deadlock — only `restartInCorrectProject` does, after
releasing the hold. A call the backend abandons (Stop, a closed hook connection, Codex's 14-minute
hook deadline) is refused on its own; `runFinished` and `deleteSession` drop the hold.

## 4. Store — `AppStore`

Mirrors the Context Switch state exactly: `projectMisrouteAlerts: [SessionID: ProjectMisrouteAlert]`
with the published `openProjectMisroute` mirror maintained by `setProjectMisroute(_:for:)`, the
`projectMisrouteEnabled` kill switch, and teardown in `deleteSession`.

`projectMisrouteTarget(sessionID:paths:)` applies, in order: the kill switch; the per-session mute
and one-card-per-chat flag (claimed inside the gate, so racing calls can't double-raise); a
subagent bail-out (a worker's scope is its parent's problem); a `diffStat.filesChanged > 0`
bail-out, so a deliberate cross-project read in a session that is already doing real work never
nags; then `ProjectMisrouteScope.match`. Own roots are the project's checkout, its resolved trunk,
its worktree base and this chat's own worktree. Its prompt-side companion reads the current user
messages and graph anchor indexes once per distinct accumulated prompt, then re-enters this same
policy seam for a match. Graphs that do not yet exist are not created by the read-only check.

## 5. Restart — `restartInCorrectProject(_:carryChanges:)`

1. If carrying changes, capture the diff **first**, while the old worktree still exists:
   `git add -N .` then `git diff HEAD --binary`.
2. `beginPendingNewChat(in:message:)` for the instant "Preparing…" pane.
3. `startChat(in:message:title:)` — returns the new session once its worktree exists.
4. Apply the patch with `git apply --3way`. On failure the patch is **left on disk** at
   `.nucleic/carried-changes.patch` in the new worktree and a session note points at it, so
   nothing is lost to the discard that follows.
5. `deleteSession(oldID)` — worktree, branch, container, transcript and DB row.

Any failure before step 5 sets `phase = .failed`, surfaces the reason in the card, and leaves the
old chat untouched. **The misrouted chat is never discarded until the new one exists.**

`dismissProjectMisroute(_:)` ("Stay here") clears the card and releases the hold. If no hold is
left — the user pressed Stop while the card was up, or a restart failed after interrupting the run —
it resumes the chat with a hidden `ProjectMisroutePrompt.stayContinuation` turn that withdraws the
earlier stop, so "Stay here" always means the work carries on. `muteProjectMisroute(_:)` does the
same and also mutes the chat.

## 6. UI

`ProjectMisrouteBar` in `Sources/NucleicApp/SessionDetailView.swift`, rendered in
`floatingBottomCluster` between the lock cards and the approval bar, wired into
`hasComposerRevealContent` and the cluster's animation list. Unlike the Context Switch offer it is
not yielded to a permission request: the run is parked on this card, so there is no competing
blocker. The failed-restart card's button is also **Stay here**, which resumes the stopped run.

Settings: **Catch prompts meant for another project**, `ModelCatalog.projectMisrouteEnabledKey`,
default on (read with `object(forKey:)` so a missing key means enabled, not false).

## 7. Verification

Store: `Tests/NucleicCoreTests/ProjectMisrouteHoldTests.swift` — the gate blocks until Stay here,
sibling calls share the hold and a restart refuses them all, a cancelled gate is refused alone.

Unit: `Tests/NucleicCoreTests/ProjectMisrouteTests.swift` — the match rules (sibling roots, own
roots and own worktree, nested-own-inside-candidate, `/a/foobar` vs `/a/foo`, innermost candidate,
relative paths, normalization, first-offender evidence), `referencedPaths`, `namedPaths` for a
shell read, the carried-prompt passthrough and ordering, the denial text, and the throttle.

End-to-end, in the app, with two registered projects A and B:

1. Start a chat in A naming a file that only exists in B. The first read of it is held, the run
   pauses, the card names B and the path, and the transcript shows no file changes.
2. **Restart in B** opens a new chat in B whose first user bubble is the original prompt verbatim;
   the chat in A is gone, along with its worktree directory and branch.
3. **Stay here** lets the held read run and the turn continues, with the card gone; it does not
   re-fire. Pressing Stop while the card is up and then **Stay here** resumes the chat.
4. "Don't ask again for this chat" suppresses it for that session only.
5. Turning the Setting off means no card and no deny.
6. With an uncommitted edit in A, **Bring my uncommitted changes over** either applies cleanly in
   B's worktree or leaves `.nucleic/carried-changes.patch` plus a session note — and A is only
   discarded once B exists.
