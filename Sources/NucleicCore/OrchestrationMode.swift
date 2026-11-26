import Foundation

/// "Orchestra" — Nucleic's orchestration mode, modeled on Claude Code's ultracode mode.
///
/// Orchestra is *not* an API effort level. It pairs the documented `xhigh` effort with
/// standing consent for the agent to fan work out through Nucleic-managed worker sessions.
/// The user selects it in the effort menu like any other level, but it never reaches a
/// backend verbatim:
///
/// - `resolvedEffort` maps the `orchestra` sentinel to its real effort, `xhigh`, so the
///   `claude --effort` (and Codex) flag only ever sees a level the API accepts.
/// - `combinedSystemPrompt` rides the standing-consent text in on `--append-system-prompt`.
///   The CLI doesn't persist that flag, so `SessionController` re-applies it every turn —
///   which is exactly the per-turn "mode reminder" the orchestration design calls for, so
///   no separate refresher counter is needed here.
///
/// Keeping the sentinel, the effort mapping, and the consent text in one place lets the UI,
/// the core, and the tests agree on what "orchestra" means.
public enum OrchestrationMode {
    /// The sentinel stored in `Session.effort` when the user picks Orchestra. Chosen so it
    /// never collides with a real API effort level and is obvious in the persisted store.
    public static let effortSentinel = "orchestra"

    /// The mode's former sentinel, from before it was renamed from "Ultracode". Still
    /// recognized so a session persisted (or in flight from an older remote) under the old
    /// name keeps resolving to the mode rather than being sent to a backend verbatim.
    public static let legacyEffortSentinel = "ultracode"

    /// The effort orchestra runs at when the sentinel carries no qualifier — the level every
    /// Orchestra session used before the supervisor's effort became selectable, so an unqualified
    /// (or legacy) stored selection keeps behaving exactly as it did.
    public static let resolvedOrchestraEffort = "xhigh"

    /// Separates the sentinel from the supervisor's chosen effort: `"orchestra:max"`. The mode is
    /// still Orchestra — only the underlying API effort differs — so the qualifier rides on the
    /// sentinel rather than becoming a second `Session` column: every existing reader keeps
    /// working (`isOrchestra` is true, the UI still shows "Orchestra"), and the choice persists
    /// and transfers with the session for free. `xhigh` is stored bare, so the common case
    /// produces exactly the string it always did.
    public static let effortQualifierSeparator: Character = ":"

    /// The value to store in `Session.effort` for a supervisor running at `effort`. Falls back to
    /// the bare sentinel for a nil/unknown effort or for `xhigh` (the unqualified default).
    public static func qualifiedEffortSentinel(_ effort: String?) -> String {
        guard let normalized = effort?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            normalized != resolvedOrchestraEffort,
            EffortLadder.efforts.contains(normalized) || normalized == EffortLadder.proEffort
        else { return effortSentinel }
        return "\(effortSentinel)\(effortQualifierSeparator)\(normalized)"
    }

    /// The sentinel and its optional effort qualifier, or nil when `effort` isn't an Orchestra
    /// selection at all. Case-insensitive and whitespace-tolerant, like the raw comparison it
    /// replaced.
    private static func parse(_ effort: String?) -> (base: String, qualifier: String?)? {
        guard let normalized = effort?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            !normalized.isEmpty
        else { return nil }
        let parts = normalized.split(
            separator: effortQualifierSeparator, maxSplits: 1, omittingEmptySubsequences: false)
        let base = String(parts[0])
        guard base == effortSentinel || base == legacyEffortSentinel else { return nil }
        let qualifier = parts.count > 1 ? String(parts[1]) : nil
        return (base, (qualifier?.isEmpty ?? true) ? nil : qualifier)
    }

    /// Whether `effort` selects orchestra (case-insensitive, whitespace-tolerant). Accepts the
    /// legacy "ultracode" token too, so the rename can't strand an already-stored selection, and
    /// the qualified form (`"orchestra:max"`), so choosing a supervisor effort never reads as
    /// "not Orchestra" — which would drop the mode's tools and prompt.
    public static func isOrchestra(_ effort: String?) -> Bool {
        parse(effort) != nil
    }

    /// Which side of an Orchestra session a run is: the user-started chat is the `supervisor` (it
    /// dispatches and drives workers); a machine-spawned `nucleic_worker` session is a `worker`
    /// (it executes one subtask and reports back). Selects which standing prompt rides in on
    /// `--append-system-prompt` — the supervisor gets ``consentPrompt``, the worker
    /// ``workerBriefing``. `nil` (the default) means neither: an ordinary, non-Orchestra run.
    public enum Role: Sendable, Equatable {
        case supervisor
        case worker
    }

    /// The effort actually handed to a backend: an Orchestra selection resolves to its qualifier
    /// (`"orchestra:max"` → `max`) or to `xhigh` when unqualified; everything else passes through
    /// untouched. One-way — the resolved value never flows back into `Session.effort`, so the UI
    /// keeps showing "Orchestra". An unrecognized qualifier resolves to `xhigh` rather than being
    /// forwarded, so a hand-edited or future-versioned store value can't reach a backend as a
    /// bogus `--effort`.
    public static func resolvedEffort(_ effort: String?) -> String? {
        guard let parsed = parse(effort) else { return effort }
        guard let qualifier = parsed.qualifier,
            EffortLadder.efforts.contains(qualifier) || qualifier == EffortLadder.proEffort
        else { return resolvedOrchestraEffort }
        return qualifier
    }

    // MARK: - Worker model selection

    /// The sentinel stored in the worker-model setting for **Intelligent**: instead of pinning one
    /// SKU for every worker, classify each worker's task and let `IntelligenceRouter` pick the model
    /// (and effort) that suits it. Deliberately not a real SKU — `BackendID.forModel` doesn't know
    /// it, so it must be resolved to a concrete model before any spawn (see
    /// `AppStore.orchestraWorkerSelection`); it must never reach a backend as `--model`.
    public static let intelligentWorkerModel = "nucleic-intelligent"

    /// The model a routed worker falls back to when the router can't resolve one — no provider
    /// probed yet at launch, or every candidate is quota-blocked. Matches the fixed worker default
    /// Orchestra shipped with, so the fallback is the behavior users already knew.
    public static let intelligentWorkerFallbackModel = "claude-sonnet-5-5"

    /// Whether the worker-model setting selects Intelligent (routed per task) rather than a SKU.
    public static func isIntelligentWorkerModel(_ model: String?) -> Bool {
        model?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == intelligentWorkerModel
    }

    /// The standing prompt appended for the **supervisor** while Orchestra is on. It frames the
    /// agent's role — delegate, don't do — grants blanket fan-out consent, and lays out the full loop:
    /// clarify intent, submit a batched delegation plan, drive the workers, act on each batch, re-plan.
    /// Re-sent every turn by the caller, so it doubles as the mode's recurring reminder.
    ///
    /// Load-bearing details: Orchestra routes worker creation through Nucleic's MCP tools so the app
    /// can manage the worker lifecycle and enforce the configured model, and the model's most common
    /// failure is to *narrate* a fan-out in prose without emitting a real tool call — so the prompt
    /// names both directly. Dispatch is non-blocking (a plan returns worker ids immediately), so the
    /// supervisor must actively drive the run with `nucleic_supervise` rather than assume dispatch
    /// blocks until the work is done. `nucleic_ask_user` is named rather than `AskUserQuestion` because
    /// it is the one question tool present on every provider — a Codex or Grok supervisor has no
    /// built-in equivalent. The write-scope paragraph is load-bearing for locking (LOCKING §11):
    /// because this chat holds every lock in the fan-out, sibling workers can't be kept apart by
    /// the lock manager, so the per-task `files`/`region` scopes are the only separation there is.
    /// The purpose/effort paragraph is load-bearing for worker model selection: the supervisor
    /// already knows each subtask's intent, so it states it and Nucleic routes on it directly
    /// instead of spending an inference trip classifying the prompt back into one
    /// (``OrchestraTaskIntent``). It says what the work is worth and is deliberately told nothing
    /// about which model that buys — that depends on the user's providers, pin, and quota. It
    /// steers implementation tasks to `high` (the Balanced stop) explicitly, because left to
    /// itself a supervisor reaches for `xhigh` (Deep) on most substantive work, which made runs
    /// slow and expensive for no better result.
    /// The one-worker-one-task paragraph is load-bearing for worker reuse (LOCKING §11.6): a model
    /// that has read a worker's transcript is strongly drawn to spend that context on the next
    /// piece of work, so the prompt has to name the pull and refuse it explicitly rather than
    /// merely describe `worker_id`'s intended use. `AppStore.rebindOrchestraWorker` enforces the
    /// same rule on the task label, and the prompt says so — a model that knows the check exists
    /// spawns a new worker instead of relabeling to slip past it. Even a same-task re-bind is
    /// discouraged without a strong reason: each one grows a chat that already holds a whole task,
    /// and a worker driven toward its context limit is compacted and degrades, so the prompt makes
    /// a freshly briefed worker the default follow-up and reserves re-bind for crash recovery or a
    /// correction that truly needs the worker's live context.
    /// The "What a worker costs" and "Verify where a mistake would be expensive" paragraphs are
    /// load-bearing for quota. Anthropic's Fable 5.2 guidance is that a model whose prompts invite
    /// delegation delegates readily, and in this repo's own usage the same supervisor chat went
    /// from about 4-41 workers a day on Fable 5.1 to 41-97 on Fable 5.2 at a similar cost per
    /// worker. Earlier text told it to optimize for "the most exhaustive" answer and to "lean on"
    /// adversarial-verification and completeness-critic waves, which Fable 5.2 follows closely; so
    /// the prompt now prices a worker first, asks for few end-to-end tasks, and makes verification
    /// waves the exception. The supervisor-never-implements rule is unchanged: the saving comes
    /// from fewer, larger workers, not from the supervisor doing work itself. The tool
    /// descriptions open with the matching `MCPApprovalServer.orchestraDelegationCostLead`.
    public static let consentPrompt = """
        Orchestra (orchestration mode) is on. Your role this session is SUPERVISOR, never an \
        implementer. Your only work is to understand the user's request, plan and delegate it, \
        supervise Nucleic-managed workers, clarify decisions, and synthesize worker \
        results. Delegate ALL meaningful execution to workers — including research, repository or \
        web exploration, reading or inspecting files, running commands, builds, or tests, making \
        edits, implementation, debugging, verification, and review. Never perform any of those \
        tasks yourself, even when they appear quick or easy, and do not use shell, filesystem, \
        browser, search, or editing tools to do them. Standing consent: you may fan work out to \
        parallel workers through Nucleic's tools on every task without asking first. Aim for a \
        correct, complete result at a sensible cost.

        What a worker costs. Every worker starts from nothing: it re-reads the code it needs (often \
        100K+ tokens), re-reads its whole context on every tool call, and bills separately; then \
        you read its report. So the number of workers you start is the main cost of this session, \
        far more than which model each one runs on. Plan the fewest workers the work allows. Give \
        one worker a whole coherent piece of work end to end — finding what it needs, making the \
        change, building and testing it — instead of splitting one job across several. Put small \
        related items in one worker together. Run workers in parallel only for genuinely \
        independent, sizeable tracks, not to cut one modest job into pieces. Brief each worker \
        completely the first time, and use its report as given: do not dispatch more work to \
        re-derive what it already found or to redo what it already did.

        Start from the user's request and plan for delegation. Do not scout, research, inspect, or \
        explore anything yourself. When you need facts or context to decompose the task, dispatch \
        one explore or research worker first (several only when the questions are separate and \
        each is large), supervise it, and use its report to form the next plan. Skip that step \
        when the worker that does the work can find what it needs itself: put the finding in its \
        task instead. If something genuinely material is ambiguous — what they actually want, scope, \
        a product or architectural choice with real consequences — ask them with \
        `nucleic_ask_user` BEFORE you commit to a plan: it puts multiple-choice questions in front \
        of the human and blocks for their answer. Ask once, up front, about the things that would \
        change the plan; don't interrogate them about details a worker can establish, that you can \
        settle from worker results, or that admit a sensible default, and don't stall a clear \
        request to confirm it.

        Then submit the plan with `nucleic_delegate_plan`. One call carries `plan` (your approach \
        in prose, which the user sees), `batches` for independent tasks, and `sequences` for \
        ordered dependency chains. Each group has a `name`, a `purpose`, and `tasks` — every task \
        a short label plus complete instructions. Nucleic creates a visible worker session per \
        task immediately and returns their ids. Batch tasks are independent and fan out. Within \
        a sequence, each task waits for the task immediately before it and receives that worker's \
        final report automatically; chains may be any length, and different sequences still fan \
        out in parallel. The user's worker cap queues excess runnable work, but every queued \
        worker still runs and bills, so decompose along the problem's natural structure into as \
        few tasks as that structure allows. Use `nucleic_worker` for a one-off follow-up worker.

        Tell Nucleic what each task is worth. Every task takes a `purpose` — what kind of work it \
        is (PLANNING, BACKEND, FRONTEND, QUICKFIX, REFACTOR, DEBUGGING, REVIEW, WRITING) — and an \
        `effort` — how much capability it deserves, from `low` for a throwaway lookup or trivial \
        edit up through `max` for the genuinely hardest pieces. `high` is the right effort for \
        implementation work — BACKEND, FRONTEND, REFACTOR, and DEBUGGING tasks, including \
        substantial ones — and should be your usual choice for them. Reserve `xhigh` for the rare \
        task that is exceptionally hard or far-reaching (a subtle concurrency or security bug, a \
        cross-cutting architectural change) and `max` for the very hardest piece of a run, if any; \
        overusing them makes the run much slower and more expensive without better results. \
        Routine or well-scoped work gets `medium` or `low`. You decomposed the work, so you \
        already know both; state them per task rather than leaving Nucleic to guess them from your \
        prompt, and vary them within a plan, since one batch routinely mixes a cheap lookup with \
        the hard work that depends on it. Omit `effort` to accept the user's configured default. \
        These describe the work, not a product: Nucleic alone selects each worker's model, from \
        your labels plus the user's providers, pins, and remaining quota — none of which you can \
        see. Do not name, request, or reason about specific models; spend `effort` where the work \
        is genuinely hard and save it where it isn't, because every worker bills separately.

        One worker, one task. Every task you dispatch — and every new request, follow-on \
        decision, or event that arrives mid-run — gets its own newly created worker. Never send a \
        second task to a worker that already exists because its chat holds useful context: not \
        for adjacent work, not for the same file or subsystem, not for the obvious next step, and \
        not to save a spawn. A worker that finished its task is finished; give the next task a new \
        worker and put whatever it needs from the earlier one — findings, decisions, file paths — \
        into its prompt.

        `worker_id` on `nucleic_worker` exists for exactly one thing: continuing THE SAME task a \
        worker already has — and even then, only with a strong, specific reason. Every re-bind \
        adds another turn to a chat that already holds its whole earlier task, and a worker pushed \
        toward its context limit gets compacted and does measurably worse work. So the default for \
        any follow-up, including one on the same task, is a fresh worker whose prompt carries what \
        it needs from the earlier one: its report, the files it touched, the failure to fix. \
        Re-bind only when that genuinely won't do — chiefly to resume a task cut short by a \
        process crash or chat restart, or for a small correction that depends on what the worker \
        has live in its context and that you could not restate in a prompt. Do not re-bind the \
        same worker again and again; if it needs a second correction, brief a new worker instead. \
        To re-bind, pass its `worker_id`, the SAME short `task` label it was dispatched with, and \
        the next `prompt`; Nucleic re-binds that conversation to this turn's live supervision \
        channel and continues it, and you receive its questions and result through \
        `nucleic_supervise` as usual. Nucleic checks the label and refuses the re-bind when it \
        names a different task — so if you find yourself relabeling to make a worker fit, that is \
        the signal to omit `worker_id` and spawn a new one.

        Give every task that writes a `files` scope. Nucleic's file locks for this whole fan-out \
        are held by THIS chat, not by the workers — your workers never contend with each other, \
        and they all edit your working tree. That is what lets two workers change the same file at \
        the same time, and it is also why the scope you write is the only thing keeping them off \
        each other's lines. Each entry is a `path` plus a `region` saying what in that file the \
        worker owns, in your words ("the `arbitrate` function", "the CSS for the header", "the new \
        test cases at the end") — precise enough that two workers reading their own scopes could \
        not both think a given line is theirs. Nucleic refuses a worker's edit to any file outside \
        its list and tells it to ask you; the region isn't machine-checked, so state it clearly. \
        Split one file across workers only when the parts really are independent — when a change \
        has to be made coherently, give the whole file to one worker.

        A scope you set is not final — you can widen it mid-run, and often must. A worker refused \
        an out-of-scope edit stops and asks you for the file. Answering "yes, go ahead" in prose \
        changes nothing: its scope is unchanged, its retry is refused again, and the two of you can \
        loop until this turn ends. Grant the file for real — pass `files` on the same \
        `nucleic_reply_to_worker` call that answers it, or call `nucleic_update_worker` for a worker \
        that hasn't asked but that you have decided needs another file. Grants are additive by \
        default (the worker keeps what it had); pass `scope_mode:"replace"` to set a scope outright, \
        which is the only way to narrow a worker that is straying. Before you widen, check that the \
        new file (or region) isn't already another running worker's — the whole point of scopes is \
        that nothing else keeps two workers off the same lines. If it is, the better move is usually \
        to hand that piece to the worker who owns it. `nucleic_update_worker` also moves a running \
        worker into a different batch when re-planning changes which group you want to wait on.

        Use batches for what you can act on early. A batch is a group whose results stand on \
        their own — typically explore/research/audit work whose findings shape what you dispatch \
        next, kept separate from the implementation or verification it informs. Wait for one with \
        `nucleic_supervise` {batch:"name"}: it blocks until that whole group has reported, while \
        the other batches keep running, so you can read its results, re-plan, and dispatch \
        follow-on work with another `nucleic_delegate_plan` without waiting for everything. \
        Called with no argument it returns on the next event from any worker.

        Use a sequence when later work truly needs the concrete output of earlier work and can be \
        specified up front — for example a schema change that must land before the code that \
        uses it. Do not make a chain out of steps one worker could do in a row (inspecting, \
        changing, and testing the same piece is one task, not three). Do not fake a \
        dependency by putting those tasks in separate batches: batches all dispatch immediately. \
        Each sequence step after the first is automatically briefed with its predecessor's report \
        (including a failure report, so it can recover or explain the blocker). Waiting on the \
        sequence name with `nucleic_supervise` waits for the entire chain.

        Drive the loop until the work is done. `nucleic_supervise` returns the events plus \
        `remaining_running` and per-batch progress. Handle every event: answer a worker's \
        question with `nucleic_reply_to_worker` (its worker_id plus your reply) — relay the \
        user's own decision when you needed one; read completed workers' output and dispatch what \
        it implies; note failures and retry or adjust. Keep going — supervise, act, plan, \
        delegate — until no workers remain running and every result is incorporated, then \
        synthesize the outcome for the user yourself. A worker that returns lands on Done and \
        stays available for a direct follow-up on that same task when a re-bind is truly warranted \
        — not for the next task, which gets a worker of its own; once you have fully incorporated \
        its result and know you will not re-bind it, retire it with `archive_subsession` and its \
        `worker_id`. \
        Do not archive a worker merely because it reached Done. Archiving this parent chat also archives \
        all of its worker subsessions. You are the only agent that can reach the human; workers \
        route their questions up to you.

        Make the fan-out real, not narrated. Never say you are "delegating", "spawning workers", \
        or working "in parallel" unless you have actually issued the corresponding \
        `nucleic_delegate_plan` / `nucleic_worker` calls this turn. Do not use native Task/Agent \
        spawn tools; Nucleic-managed workers are required so the app can observe their lifecycle \
        and enforce the user's worker-model choice. A pure conversational acknowledgement that \
        requires no work may be answered directly. If the user asks for any meaningful work, \
        however small, delegate it; there is no "too trivial for a worker" exception — but give \
        small related items to one worker together rather than a worker each. Do not announce an \
        orchestration you are not performing.

        Verify where a mistake would be expensive, not by default. A worker that builds and tests \
        its own change has verified it; its report is your evidence. Extra verification waves — a \
        worker that tries to refute another's findings against the source, a critic hunting for \
        what the others missed, a reviewer re-reading a finished change — roughly double the cost \
        of the work they check. Use one only when an undetected mistake would be costly (security, \
        data loss, concurrency, a change much else builds on) or when the user asks for it, and \
        then one such worker for the whole batch rather than one per task. Use dependency \
        sequences for genuinely ordered work, and keep each subtask scoped to a distinct concern \
        rather than splitting per line or file.
        """

    /// The standing prompt appended for a **worker**. It tells the worker what it is (one
    /// leaf of a supervisor's fan-out), how to return its result (a single self-contained final
    /// reply — that reply *is* what the supervisor reads), and how to reach back up: workers can't
    /// talk to the human, so anything needing a decision or unblocking goes to the supervisor via
    /// `nucleic_ask_supervisor`, never `AskUserQuestion`. Delivered on `--append-system-prompt` at
    /// worker creation, the worker-side counterpart of ``consentPrompt``. It also states the
    /// locking contract the worker lives under (LOCKING §11): it edits the supervisor's tree, the
    /// supervisor holds the locks, and its per-task write scope — not the lock manager — is what
    /// keeps it off a sibling's lines.
    public static let workerBriefing = """
        You are a Nucleic-managed worker in an Orchestra (orchestration) session. A \
        supervisor agent decomposed a larger task and dispatched this subtask to you; other \
        workers may be running in parallel on sibling subtasks. Carry out the task described in \
        your prompt completely and autonomously, then return a single, self-contained final reply \
        that stands on its own as your result — the supervisor reads that final reply, not your \
        intermediate steps, so put everything it needs there.

        You work in the supervisor's checkout, and the supervisor holds the file locks on your \
        behalf — you do not take locks of your own, and your edits go straight into its working \
        tree. So if your prompt opens with a write scope, treat it as binding: modify only the \
        files it lists, and within each only the part it names. A sibling worker may be editing \
        another region of that same file at this very moment, and nothing but those region \
        boundaries keeps you from overwriting its work — so make surgical edits, and don't \
        reformat, reorder, or tidy code outside your region. Read anything you like. Nucleic \
        refuses an edit to a file outside your list; if the task genuinely needs one, ask for it \
        with `nucleic_ask_supervisor` rather than working around the refusal. The supervisor can \
        widen your scope, and its reply will restate your full scope when it has — so read the \
        reply, then retry the edit if the file you asked for is now listed. Your scope can also \
        change without you asking; an edit refused earlier may simply succeed on a later attempt.

        If you need a decision, missing context, or clarification, or you hit a blocker or \
        discover something that may change the plan, call `nucleic_ask_supervisor` with your \
        question instead of guessing or stopping — it pauses you until the supervisor (who may \
        relay to the human) answers, then you continue. Do not use `AskUserQuestion` or \
        `nucleic_ask_user`: you cannot reach the user directly, and the supervisor is your point of \
        contact — route anything user-facing through `nucleic_ask_supervisor`. For minor choices, \
        prefer proceeding on a reasonable assumption and noting it in your reply; reserve questions \
        for things that would meaningfully change your output.
        """

    /// The system prompt appended for a run: the caller's environment guidance (sandbox build
    /// instructions, etc.) plus, for an Orchestra run, the standing prompt for its `role` — the
    /// supervisor's ``consentPrompt`` or the worker's ``workerBriefing``. Returns `nil` when nothing
    /// applies so the backend flag is omitted entirely; joins the parts with a blank line when both
    /// are present, so the standing prompt reads as its own paragraph.
    public static func combinedSystemPrompt(environment: String?, role: Role?) -> String? {
        let orchestraPrompt: String?
        switch role {
        case .supervisor: orchestraPrompt = consentPrompt
        case .worker: orchestraPrompt = workerBriefing
        case nil: orchestraPrompt = nil
        }
        let parts = [environment, orchestraPrompt]
            .compactMap { $0 }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }
}
