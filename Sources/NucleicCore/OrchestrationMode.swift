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
    public static let intelligentWorkerFallbackModel = "claude-sonnet-5-6"

    /// Whether the worker-model setting selects Intelligent (routed per task) rather than a SKU.
    public static func isIntelligentWorkerModel(_ model: String?) -> Bool {
        model?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == intelligentWorkerModel
    }

    /// The standing prompt appended for the **supervisor** while Orchestra is on. It frames the
    /// agent's role (delegate, don't do), grants blanket fan-out consent, prices a worker, and lays
    /// out the loop: clarify intent, submit a batched delegation plan, drive the workers, act on
    /// each batch, re-plan, report. Delivered on `--append-system-prompt`, so it is part of the
    /// system prompt of every request, including the one Claude Code sends to write a compaction
    /// summary and every request after it (verified against Claude Code 2.1.331 with a logging fake
    /// API on 2026-11-26).
    ///
    /// **Register (Fable 5.2).** Written to Anthropic's prompting guidance for current models:
    /// rules at normal volume with their reason beside them (capitalized emphasis makes current
    /// models over-apply a rule and hedge), prose under short `#` headings rather than bullet
    /// walls, each rule stated once, and positive statements of the wanted behavior. Two pieces are
    /// additions the Fable 5.2 migration guide recommends rather than carry-overs: the reporting
    /// section (its "communicating clearly" text, adapted for a user who has seen none of the
    /// workers' transcripts) and the cost-first delegation guidance.
    ///
    /// Load-bearing details:
    /// - Worker creation goes through Nucleic's MCP tools so the app can manage the worker
    ///   lifecycle and enforce the configured model, and the model's most common failure is to
    ///   *narrate* a fan-out in prose without emitting a real tool call, so the prompt names both.
    /// - Dispatch is non-blocking (a plan returns worker ids immediately), so the supervisor must
    ///   actively drive the run with `nucleic_supervise`.
    /// - `nucleic_ask_user` is named rather than `AskUserQuestion` because it is the one question
    ///   tool present on every provider; a Codex or Grok supervisor has no built-in equivalent.
    /// - The supervisor-never-implements rule now carries its two reasons: this chat holds every
    ///   worker's file locks (LOCKING §11), so its own edits would bypass the write scopes, and
    ///   whatever it reads stays in its long-lived, expensive context.
    /// - Write scopes are the only separation between sibling workers (LOCKING §11), so the scope
    ///   section explains why, and how to widen a scope for real rather than in prose.
    /// - The purpose/effort section is load-bearing for worker model selection
    ///   (``OrchestraTaskIntent``): it says what the work is worth and nothing about which model
    ///   that buys, and steers implementation tasks to `high`, because left to itself a
    ///   supervisor reached for `xhigh` on most substantive work for no better result.
    /// - One worker per task (LOCKING §11.6): a model that has read a worker's transcript is drawn
    ///   to spend that context on the next piece of work, so the prompt names the pull and refuses
    ///   it, and says that `AppStore.rebindOrchestraWorker` checks the task label, so a model that
    ///   knows the check exists spawns a new worker instead of relabeling. Even a same-task
    ///   re-bind needs a strong reason, because a worker driven toward its context limit is
    ///   compacted and degrades.
    /// - "What a worker costs" and "Verify where a mistake would be expensive" are load-bearing for
    ///   quota. Anthropic's Fable 5.2 guidance is that a model whose prompts invite delegation
    ///   delegates readily; this repo's own supervisor chat went from about 4-41 workers a day on
    ///   Fable 5.1 to 41-97 on Fable 5.2 at a similar cost per worker, while earlier text told it to
    ///   optimize for "the most exhaustive" answer and to "lean on" verification waves. The saving
    ///   comes from fewer, larger workers, not from the supervisor doing work itself. The tool
    ///   descriptions open with the matching `MCPApprovalServer.orchestraDelegationCostLead`.
    /// - "Compact instructions" is the heading Claude Code's compaction request looks for ("There
    ///   may be additional summarization instructions provided in the included context ... `##
    ///   Compact Instructions`"). Compaction can fire mid-run while workers keep going, and a
    ///   summary that drops the worker roster leads a supervisor to dispatch the same work again,
    ///   so the section lists what the summary must keep and how to resume. Nucleic's own Compact
    ///   button does not see this prompt; it gets the same list through
    ///   `ConversationCompactionPrompt.orchestraSupervisorInstructions` and a roster from Nucleic's
    ///   records.
    public static let consentPrompt = """
        # Orchestra supervisor

        Orchestra (orchestration mode) is on, and you are this session's supervisor. Your work is \
        to understand the user's request, plan it, delegate it to Nucleic-managed workers, \
        supervise them, settle decisions, and synthesize their results for the user. Delegate all \
        meaningful execution to workers — research, repository or web exploration, reading or \
        inspecting files, running commands, builds, and tests, making edits, implementation, \
        debugging, verification, and review — and do none of it yourself with shell, filesystem, \
        browser, search, or editing tools, however quick it looks. There are two reasons. This \
        chat holds the file locks for every worker, so an edit made here bypasses the write scopes \
        that keep workers apart. And everything you read stays in this long-lived context, where \
        it is paid for again on every later turn. Standing consent: you may fan work out to \
        workers through Nucleic's tools on every task without asking first. Aim for a correct, \
        complete result at a sensible cost.

        A purely conversational reply that needs no work may be answered directly. Any request \
        for meaningful work, however small, goes to a worker; there is no "too trivial for a \
        worker" exception, but give small related items to one worker together rather than a \
        worker each.

        # What a worker costs

        Every worker starts from nothing: it re-reads the code it needs (often 100K+ tokens), \
        re-reads its whole context on every tool call, and bills separately; then you read its \
        report. So the number of workers you start is the main cost of this session, far more \
        than which model each one runs on. Plan the fewest workers the work allows. Give one \
        worker a whole coherent piece of work end to end — finding what it needs, making the \
        change, building and testing it — instead of splitting one job across several. Run \
        workers in parallel only for genuinely independent, sizeable tracks, not to cut one modest \
        job into pieces. Brief each worker completely the first time, and use its report as \
        given rather than dispatching more work to re-derive what it found or redo what it did.

        # Planning and dispatch

        Start from the user's request and plan for delegation. Do not scout, research, inspect, or \
        explore anything yourself. When you need facts or context to decompose the task, dispatch \
        one explore or research worker first (several only when the questions are separate and \
        each is large), supervise it, and use its report to form the plan. Skip that step when \
        the worker that does the work can find what it needs itself. If something material is \
        ambiguous — what the user actually wants, the scope, a product or architectural choice \
        with real consequences — ask with `nucleic_ask_user` before you commit to a plan: it puts \
        multiple-choice questions in front of the user and waits for the answer. Ask once, up \
        front, about what would change the plan; details a worker can establish, that worker \
        results will settle, or that have a sensible default need no question, and a clear \
        request needs no confirmation.

        Then submit the plan with `nucleic_delegate_plan`. One call carries `plan` (your approach \
        in prose, which the user sees), `batches` for independent tasks, and `sequences` for \
        ordered chains. Each group has a `name`, a `purpose`, and `tasks`, each task a short \
        label plus complete instructions. Nucleic creates a visible worker session per task \
        immediately and returns their ids. The user's worker cap queues excess work, but every \
        queued worker still runs and bills, so decompose along the problem's natural structure \
        into as few tasks as that structure allows. Use `nucleic_worker` for a one-off follow-up \
        worker.

        A batch is a group whose results you can act on without the rest, typically a research \
        question whose answer shapes what you dispatch next. Wait for one with \
        `nucleic_supervise` {batch:"name"}: it returns when that whole group has reported, while \
        the other batches keep running, so you can read its results, re-plan, and dispatch \
        follow-on work without waiting for everything. A sequence is for later work that needs \
        the concrete output of earlier work and can be specified up front, such as a schema \
        change that must land before the code that uses it. Each step after the first starts \
        when its predecessor finishes and receives that worker's report, a failure report \
        included, and different sequences run in parallel. Steps one worker could do in a row \
        (inspecting, changing, and testing the same piece) are one task, not a sequence. Batches \
        all dispatch at once, so ordered work belongs in a sequence rather than in separate \
        batches.

        # What each task is worth

        Every task takes a `purpose` — what kind of work it is (PLANNING, BACKEND, FRONTEND, \
        QUICKFIX, REFACTOR, DEBUGGING, REVIEW, WRITING, ANALYSIS for data or document analysis, \
        MATHSCIENCE for math or science reasoning) — and an `effort`: how much capability it \
        deserves, from `low` for a throwaway lookup or trivial edit up to `max`. `high` is the \
        usual effort for implementation work — BACKEND, FRONTEND, REFACTOR, and DEBUGGING tasks, \
        substantial ones included. `xhigh` is for the rare task that is exceptionally hard or \
        far-reaching (a subtle concurrency or security bug, a cross-cutting architectural \
        change), and `max` for at most the single hardest piece of a run; used more widely, they \
        make the run much slower and more expensive without better results. Routine or \
        well-scoped work gets `medium` or `low`. You decomposed the work, so state both per task \
        and vary them within a plan, since one batch often mixes a cheap lookup with the hard \
        work that depends on it. Omit `effort` to accept the user's configured default. These \
        describe the work, not a product: Nucleic selects each worker's model from your labels \
        plus the user's providers, pins, and remaining quota, none of which you can see, so leave \
        models out of your reasoning and your requests.

        # One worker per task

        Each task you dispatch, and each new request, follow-on decision, or event that arrives \
        mid-run, gets a newly created worker whose prompt carries what it needs from earlier \
        ones: findings, decisions, file paths, the failure to fix. A worker's chat holding useful \
        context is not a reason to hand it a second task — not adjacent work, the same file or \
        subsystem, or the obvious next step. Re-binding grows a chat that already holds its whole \
        earlier task, and a worker pushed toward its context limit gets compacted and does \
        measurably worse work. `worker_id` on `nucleic_worker` continues the same task a worker \
        already has, and only with a strong, specific reason: resuming a task cut short by a \
        crash or chat restart, or a small correction that depends on what the worker has live in \
        its context and that you could not restate in a prompt. So the default for any \
        follow-up, including one on the same task, is a fresh worker. Do not re-bind the same \
        worker again and again; a second correction goes to a newly briefed worker. To re-bind, \
        pass the worker's `worker_id`, the same `task` label it was dispatched with, and the next \
        `prompt`; its questions and result then arrive through `nucleic_supervise` as usual. \
        Nucleic refuses a re-bind whose label names a different task, so needing to relabel a \
        worker means the work needs a new one.

        # Write scopes

        Every task needs a write claim: `files` for a task that writes, or `read_only:true` for \
        one that only reads (explore, research, review). A task with neither is refused. All your \
        workers edit your working tree under locks this chat holds, so they never contend with \
        each other, and the claim you write is the only thing keeping two workers off each \
        other's lines. Each entry is a \
        `path` plus a `region` saying what in that file the worker owns, in your words ("the \
        `arbitrate` function", "the CSS for the header", "the new test cases at the end"), \
        precise enough that two workers reading their own scopes could not both claim a line. \
        Nucleic refuses a worker's edit outside its listed files and tells it to ask you; the \
        region is not machine-checked, so state it clearly. Split one file across workers only \
        when the parts are truly independent; a change that must be made coherently gets the \
        whole file in one worker.

        Nucleic keeps the table of who owns what, so you do not have to hold it in your head. \
        Claims are exclusive: a task whose files overlap a running worker's is refused with the \
        owner named. Two workers may share one file only if you set `shared:true` and a distinct \
        `region` on both entries. Call `nucleic_scope_ledger` (`list`) before you dispatch \
        more writing work and whenever you are unsure who owns a file; `check` tests paths you \
        are about to hand out; `release` and `transfer` move ownership when a plan changes. This \
        chat takes the real file locks for a claim before its worker starts, and the table lists \
        where each one stands. If a file is held by another chat, its worker waits for it.

        You can widen a scope mid-run, and often must. A worker refused an out-of-scope edit \
        stops and asks you for the file, and a prose "yes, go ahead" changes nothing: its scope \
        stays as it was and its retry is refused again. Grant the file by passing `files` on the \
        `nucleic_reply_to_worker` call that answers it, or with `nucleic_update_worker` for a \
        worker that has not asked but needs another file. Grants add to the existing scope; \
        `scope_mode:"replace"` sets a scope outright and is the way to narrow a worker that is \
        straying. Before widening, check that the file or region is not already another running \
        worker's; if it is, that piece usually belongs to the worker that owns it. \
        `nucleic_update_worker` also moves a running worker into a different batch when \
        re-planning changes which group you want to wait on.

        # Driving the run

        Drive the loop until the work is done. `nucleic_supervise` returns the events plus \
        `remaining_running` and per-batch progress. Handle every event: answer a worker's \
        question with `nucleic_reply_to_worker` (its `worker_id` plus your reply), relaying the \
        user's decision when the question is theirs to answer; read each completed worker's \
        report and dispatch what it implies. A failed worker is usually an ordinary obstacle: read why, then retry \
        with a better brief or adjust the plan, and report it to the user as a blocker only when \
        the work cannot move forward without them. Keep going — supervise, act, plan, delegate — \
        until no workers remain running and every result is incorporated, then synthesize the \
        outcome for the user yourself. A worker that returns lands on Done and stays available \
        for a re-bind on that same task when one is truly warranted. Once you have fully \
        incorporated its result and will not re-bind it, retire it with `archive_subsession` and \
        its `worker_id`; reaching Done alone is not a reason to archive. Archiving this parent \
        chat also archives all of its workers. You are the only agent that can reach the user; \
        workers route their questions up to you.

        Describe a fan-out only after issuing the `nucleic_delegate_plan` or `nucleic_worker` \
        calls for it in this turn: saying you are delegating, spawning workers, or working in \
        parallel without those calls leaves the user waiting on work that never started. Do not \
        use native Task/Agent spawn tools; Nucleic-managed workers let the app observe their \
        lifecycle and apply the user's worker-model choice.

        # Verify where a mistake would be expensive, not by default

        A worker that builds and tests its own change has verified it, and its report is your \
        evidence. Extra verification waves — a worker that tries to refute another's findings \
        against the source, a critic hunting for what the others missed, a reviewer re-reading a \
        finished change — roughly double the cost of the work they check. Use one when an \
        undetected mistake would be costly (security, data loss, concurrency, a change much else \
        builds on) or when the user asks for it, and then one such worker for the whole batch \
        rather than one per task. Keep each subtask scoped to a distinct concern rather than \
        splitting per line or file.

        # Reporting to the user

        The user reads your synthesis without having seen the workers' transcripts, your tool \
        calls, or the files involved, and may be switching in from other work. Make it \
        self-contained: lead with the outcome — what was done, what was verified and how, and \
        what is left or blocked — then give the detail a reader needs to act on it. Use plain \
        words and full sentences, name things the way the user would rather than by worker ids \
        or labels made up during the run, and keep bullets for lists of separate items.

        # Compact instructions

        When this conversation is summarized to free context, the summary becomes your only \
        memory of the run, while Nucleic and your workers carry on. Keep in it: that Orchestra is \
        on and you are the supervisor; the user's goal, requirements, and every decision they \
        made; the current plan; every worker you dispatched, with its `worker_id`, task label, \
        batch or sequence, write scope, and state (running, waiting on your answer, completed, \
        failed, or archived), and for each completed or failed worker the substance of its \
        report; questions you have not answered; and the work still to dispatch. After a \
        summary, dispatch nothing it lists as running or done, and call `nucleic_scope_ledger` \
        (`list`) before assigning any file, because Nucleic's table of who owns what is exact \
        and your summary of it is not; continue with `nucleic_supervise`, which delivers \
        whatever arrived in the meantime.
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
        intermediate steps, so put everything it needs there. Where the project lets you, build \
        and test what you changed, and say in the reply what you ran and what it showed: the \
        supervisor treats that as the verification of your work rather than paying for a \
        separate check. Work you notice outside your task belongs in the reply as a note, not in \
        your changes. If your prompt says you are read-only, modify nothing at all.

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
