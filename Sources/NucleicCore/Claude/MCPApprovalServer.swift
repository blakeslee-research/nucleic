import Foundation
import NIOCore
import HydrangeaContinuity
import HydrangeaPluginClaude
import HydrangeaRuntime
import HydrangeaToolServer

/// App adapter over the SDK's MCP core and control transport (ADAPTERS §1.2). The SDK owns
/// JSON-RPC framing and the suspending approval round-trip; product tools, hook routing,
/// listener lifecycle and the app's transport-pressure logging stay here.
///
/// One server can serve all sessions: requests are authenticated by a per-session
/// bearer token, which keys the registered handler.
public actor MCPApprovalServer {
    /// The permission-prompt call and its reply are the SDK's DTOs
    /// (`hydrangea/Sources/HydrangeaRuntime/Host/Approvals.swift`); the SDK's ToolServerWire
    /// supplies their MCP encoding.
    public typealias ApprovalCall = HydrangeaRuntime.PermissionPromptCall
    public typealias Reply = HydrangeaRuntime.PermissionPromptReply

    /// A `host_exec` tool call: the agent asks to run a shell command on the *host* machine,
    /// outside the sandbox container (e.g. to build/run a macOS binary the Linux container
    /// can't). The handler suspends (like `approve`) until the user approves and the host
    /// command finishes, then returns its output. Always gated; never auto-approved.
    public struct HostExecCall: Sendable {
        public let command: String
        /// The agent's stated justification for why this cannot run in the container. Required by
        /// the tool schema and enforced (non-empty, non-boilerplate) at the choke point; surfaced
        /// on the approval card as an *unverified claim* beside the command-derived summary.
        public let reason: String
        /// Optional shell override: `"zsh"` forces `/bin/zsh -lc` for this one call even when the
        /// host shell is hydrashell — the per-call escape hatch for a zsh-ism hydrashell can't parse
        /// (docs/HYDRASHELL.md §7.7.6), mirroring the macOS-VM wire op's `shell` field.
        public let shell: String?
        /// Only for a command that runs code the agent wrote: the state that exists only on this
        /// real Mac and that the code must read. Without it such a command is refused; with it a
        /// person decides (``HostExecPolicy/Decision/agentCode``). An unverified claim, like `reason`.
        public let hostState: String?
        public init(command: String, reason: String = "", shell: String? = nil, hostState: String? = nil) {
            self.command = command
            self.reason = reason
            self.shell = shell
            self.hostState = hostState
        }
    }

    public enum HostExecReply: Sendable {
        case denied(message: String)
        case ran(exitCode: Int32, stdout: String, stderr: String)

        /// Text-block JSON the agent reads back from the tool result.
        public func wireJSON() -> String {
            switch self {
            case .denied(let message):
                return JSONValue.object([
                    "denied": .bool(true), "message": .string(message),
                ]).canonicalString()
            case .ran(let exitCode, let stdout, let stderr):
                return JSONValue.object([
                    "exit_code": .number(Double(exitCode)),
                    "stdout": .string(stdout),
                    "stderr": .string(stderr),
                ]).canonicalString()
            }
        }
    }

    /// A dedicated host-file import. Unlike `host_exec`, this cannot execute a command or write
    /// anywhere except the run's worktree; unlike an in-container `cp`, it can reach a source file
    /// that is not mounted into the agent environment.
    public struct CopyArtifactCall: Sendable {
        public let source: String
        public let destination: String
        public init(source: String, destination: String) {
            self.source = source
            self.destination = destination
        }
    }

    public enum CopyArtifactReply: Sendable {
        case denied(message: String)
        case failed(message: String)
        case copied(source: String, destination: String, byteCount: Int64)

        public func wireJSON() -> String {
            switch self {
            case .denied(let message):
                JSONValue.object([
                    "denied": .bool(true), "message": .string(message),
                ]).canonicalString()
            case .failed(let message):
                JSONValue.object([
                    "ok": .bool(false), "message": .string(message),
                ]).canonicalString()
            case .copied(let source, let destination, let byteCount):
                JSONValue.object([
                    "ok": .bool(true), "source": .string(source),
                    "destination": .string(destination),
                    "bytes": .number(Double(byteCount)),
                ]).canonicalString()
            }
        }
    }

    /// A `mac_vm_exec` tool call: the agent asks to run a shell command inside its session's isolated
    /// **macOS guest VM** (Apple Virtualization framework) — for Mac-only work like `xcodebuild`, an
    /// `xcrun simctl` simulator run, or `codesign`. Unlike `host_exec` (which escapes onto the one
    /// shared host), each session gets its own VM with its own Mac toolchain, so parallel Mac builds
    /// don't thrash the one shared host. The handler suspends (like `approve`) until the user
    /// approves and the in-VM command finishes, then returns its output. Always gated; never
    /// auto-approved.
    public struct MacVMExecCall: Sendable {
        public let command: String
        /// The agent's stated justification for why this needs the macOS VM (rather than the Linux
        /// container). Required by the schema and enforced at the choke point; surfaced on the approval
        /// card as an *unverified claim*.
        public let reason: String
        /// Start the command as a detached guest process and return immediately with its guest PID.
        /// The caller then owns stopping that process group once it is no longer needed.
        public let longRunning: Bool
        public init(command: String, reason: String = "", longRunning: Bool = false) {
            self.command = command
            self.reason = reason
            self.longRunning = longRunning
        }
    }

    public enum MacVMExecReply: Sendable {
        case denied(message: String)
        case ran(exitCode: Int32, stdout: String, stderr: String)
        case started(pid: Int32, logPath: String)

        /// Text-block JSON the agent reads back from the tool result (same shape as `host_exec`).
        public func wireJSON() -> String {
            switch self {
            case .denied(let message):
                return JSONValue.object([
                    "denied": .bool(true), "message": .string(message),
                ]).canonicalString()
            case .ran(let exitCode, let stdout, let stderr):
                return JSONValue.object([
                    "exit_code": .number(Double(exitCode)),
                    "stdout": .string(stdout),
                    "stderr": .string(stderr),
                ]).canonicalString()
            case .started(let pid, let logPath):
                return JSONValue.object([
                    "long_running": .bool(true),
                    "pid": .number(Double(pid)),
                    "log_path": .string(logPath),
                    "cleanup_command": .string("kill -TERM -\(pid)"),
                    "message": .string(
                        "Long-running process started. You MUST run `kill -TERM -\(pid)` in this "
                            + "VM as soon as the process is no longer needed (the negative PID stops "
                            + "the entire process group). Use `tail \(logPath)` to inspect output."),
                ]).canonicalString()
            }
        }
    }

    /// A `mac_vm_computer` tool call: one **computer-use action** against the session's macOS VM —
    /// the agent driving the guest's GUI like its own Mac (Anthropic computer-use shape). The handler
    /// performs the action in the guest over SSH and returns a fresh screenshot so the agent can see
    /// the result. Runs inside the isolated, disposable VM, so — unlike `host_exec`/`mac_vm_exec` — it
    /// is NOT per-action approval-gated (a per-click prompt would make a navigation loop unusable);
    /// exposure is the opt-in boundary.
    public struct MacVMComputerCall: Sendable {
        /// The action verb: `screenshot`, `left_click`, `right_click`, `double_click`, `mouse_move`,
        /// `left_click_drag`, `type`, `key`, `scroll`, `cursor_position`, `launch_app`, `open_browser`,
        /// `wait`; plus the AX-semantic actions when the guest runs the native agent
        /// (docs/MACOS_VM_NATIVE_AGENT.md): `ax_dump`, `ax_element_at`, `ax_press`, `ax_set_value`,
        /// `ax_focus`.
        public let action: String
        /// Target point (screen pixels; the screenshot is 1:1 so the agent targets what it sees).
        public let x: Int?
        public let y: Int?
        /// Payload for `type` (literal text), `key` (a chord like `cmd+s`, `return`, `tab`),
        /// `launch_app` (an application name), `open_browser` (a short browser name like `chrome` or
        /// `firefox`; the page to start on goes in `url`), or `ax_press` (an optional AX action name to
        /// perform instead of the default `AXPress`, e.g. `AXShowMenu`).
        public let text: String?
        /// For the `ax_*` element actions: the element handle from the last `ax_dump`/`ax_element_at`.
        public let ref: String?
        /// For `ax_set_value`: the value to write into the element.
        public let value: String?
        /// For `open_browser`: the page to start on (e.g. `https://example.com`, `localhost:3000`).
        /// Omitted opens the browser's own start page.
        public let url: String?
        /// For `scroll`: `up`/`down`/`left`/`right` and a line amount (delivered as paced wheel notches;
        /// `x`/`y`, when given, aim the gesture — a wheel routes to whatever the pointer is over).
        public let scrollDirection: String?
        public let scrollAmount: Int?
        /// For `wait`: milliseconds to pause before the screenshot (e.g. let a window open).
        public let durationMs: Int?

        public init(
            action: String, x: Int? = nil, y: Int? = nil, text: String? = nil,
            ref: String? = nil, value: String? = nil, url: String? = nil,
            scrollDirection: String? = nil, scrollAmount: Int? = nil, durationMs: Int? = nil
        ) {
            self.action = action
            self.x = x
            self.y = y
            self.text = text
            self.ref = ref
            self.value = value
            self.url = url
            self.scrollDirection = scrollDirection
            self.scrollAmount = scrollAmount
            self.durationMs = durationMs
        }
    }

    public enum MacVMComputerReply: Sendable {
        case denied(message: String)
        /// The action ran; `text` is a short summary (e.g. cursor position / screen size), and
        /// `imageBase64` is the post-action screenshot as base64 JPEG (nil only if capture failed).
        case ok(text: String, imageBase64: String?)

        /// Denial JSON for the text-only failure path.
        public func deniedJSON() -> String {
            if case .denied(let message) = self {
                return JSONValue.object([
                    "denied": .bool(true), "message": .string(message),
                ]).canonicalString()
            }
            return JSONValue.object([:]).canonicalString()
        }
    }

    /// A `mac_vm_computer_batch` / `linux_vm_computer_batch` tool call: an **ordered sequence** of
    /// computer-use actions run against the session's VM in ONE turn. The agent that can already see
    /// every target (e.g. every window's close button in the last screenshot) plans the whole click
    /// sequence up front and fires it here, instead of burning one turn per click on the single-action
    /// `*_computer` tool. The handler boots/reuses the VM once and performs each ``MacVMComputerCall``
    /// step in order over the same GUI channel; like the single-action tool it runs inside the isolated,
    /// disposable VM and is NOT per-action approval-gated. Each step carries the exact same fields as a
    /// single `*_computer` action (including the semantic `ax_*` verbs), so anything valid there is
    /// valid as a step.
    public struct MacVMComputerBatchCall: Sendable {
        /// The actions to run, in order. An empty list is a no-op (the VM still boots/reuses, but no
        /// action runs and the log comes back empty).
        public let steps: [MacVMComputerCall]
        /// Stop the run at the first step that fails, rather than pressing on (default true). When a
        /// step fails and this is true, the remaining steps are reported as skipped.
        public let stopOnError: Bool
        /// Return a screenshot after EVERY step (default false — only a single final screenshot is
        /// attached, to keep the reply small). Turn on when the agent needs to see intermediate state.
        public let screenshotEachStep: Bool
        /// Milliseconds to pause after each step before the next, to let the UI settle (e.g. a window
        /// finishing its close animation). Applied between steps and after the last one; nil/0 = none.
        public let stepDelayMs: Int?

        public init(
            steps: [MacVMComputerCall], stopOnError: Bool = true,
            screenshotEachStep: Bool = false, stepDelayMs: Int? = nil
        ) {
            self.steps = steps
            self.stopOnError = stopOnError
            self.screenshotEachStep = screenshotEachStep
            self.stepDelayMs = stepDelayMs
        }
    }

    public enum MacVMComputerBatchReply: Sendable {
        case denied(message: String)
        /// The batch ran; `steps` is one outcome per executed step, in order. `stoppedAtError` is true
        /// when `stop_on_error` cut the run short — steps after the failing one were not attempted.
        case ran(steps: [StepOutcome], stoppedAtError: Bool)

        /// Outcome of a single executed step: its 0-based `index`, the `action` verb, a short `summary`,
        /// an optional post-step screenshot, and whether it `failed`.
        public struct StepOutcome: Sendable {
            public let index: Int
            public let action: String
            public let summary: String
            public let imageBase64: String?
            public let failed: Bool
            public init(
                index: Int, action: String, summary: String,
                imageBase64: String?, failed: Bool
            ) {
                self.index = index
                self.action = action
                self.summary = summary
                self.imageBase64 = imageBase64
                self.failed = failed
            }
        }

        /// Denial JSON for the text-only failure path (mirrors ``MacVMComputerReply/deniedJSON()``).
        public func deniedJSON() -> String {
            if case .denied(let message) = self {
                return JSONValue.object([
                    "denied": .bool(true), "message": .string(message),
                ]).canonicalString()
            }
            return JSONValue.object([:]).canonicalString()
        }
    }

    /// A `mac_vm_clear_notifications` tool call: while driving the session's macOS VM via
    /// `mac_vm_computer`, a banner/alert has slid in and is obstructing part of the screen. This
    /// dismisses the on-screen notifications by killing the guest's NotificationCenter (which relaunches
    /// clean). No parameters — it always runs the same fixed `killall NotificationCenter`. Like the
    /// computer-use / lifecycle tools it is NOT approval-gated: the blast radius is the agent's own
    /// disposable VM. Replies with the same `{exit_code, stdout, stderr}` shape as `mac_vm_exec`.
    public struct MacVMClearNotificationsCall: Sendable {
        public init() {}
    }

    /// A `mac_vm_request_operator` tool call: the agent — while driving the session's macOS VM via
    /// `mac_vm_computer` — hits a step only a human can clear (a CAPTCHA, a login / 2FA prompt, an
    /// interactive OS dialog) and asks the *user* to take the wheel. Modeled on `host_exec`: the agent
    /// must justify the request (`reason`) and say exactly what it needs done (`instructions`). The
    /// handler suspends (like `host_exec`) until the user finishes operating the VM or declines, then
    /// returns the outcome. Always gated; never auto-approved.
    public struct MacVMOperatorCall: Sendable {
        /// The agent's stated justification for why a human is required (rather than the agent driving
        /// the VM itself). Required by the schema and enforced at the choke point; surfaced on the
        /// request card as an *unverified claim*.
        public let reason: String
        /// What, concretely, the agent needs the user to do in the VM (e.g. "solve the CAPTCHA in the
        /// Safari window, then click Continue"). Required; shown to the user in the walkthrough popup.
        public let instructions: String
        public init(reason: String = "", instructions: String = "") {
            self.reason = reason
            self.instructions = instructions
        }
    }

    public enum MacVMOperatorReply: Sendable {
        case denied(message: String)
        /// The user finished (or gave up on) the hand-off. `completed` is whether they say they did
        /// what was asked; `note` is an optional free-text message back to the agent.
        case resolved(completed: Bool, note: String)

        /// Text-block JSON the agent reads back from the tool result.
        public func wireJSON() -> String {
            switch self {
            case .denied(let message):
                return JSONValue.object([
                    "denied": .bool(true), "message": .string(message),
                ]).canonicalString()
            case .resolved(let completed, let note):
                return JSONValue.object([
                    "completed": .bool(completed), "note": .string(note),
                ]).canonicalString()
            }
        }
    }

    /// A `linux_container` tool call: the agent manages its OWN throwaway Linux container — the
    /// lightest rung of isolation below a VM. One tool, multiple `op`s: `create` brings up a fresh
    /// container from an image (defaulting to the agent's own sandbox image) and returns its `name`;
    /// `exec` runs a shell `command` inside a named container; `stop`/`remove` tear it down; `list`
    /// enumerates the containers this session created. All operations are authorized by session
    /// ownership: the handler only resolves names from the calling session's private container map,
    /// so none of these operations can target a host resource or another session's container.
    public struct ContainerToolCall: Sendable {
        /// One of: `create`, `exec`, `stop`, `remove`, `list`.
        public let op: String
        /// The container to act on (required for `exec`/`stop`/`remove`; ignored for `list`). For
        /// `create` it is an optional caller-chosen label (namespaced per session); nil → auto-named.
        public let name: String?
        /// For `create`: the OCI image reference to run; nil → the agent's own sandbox image.
        public let image: String?
        /// For `exec`: the shell command to run inside the container.
        public let command: String?
        /// For `exec`: the working directory inside the container; nil → the image default.
        public let workdir: String?
        /// For `exec`: hard wall-clock deadline in milliseconds. Nil uses Nucleic's default.
        public let timeoutMs: Int?
        /// Legacy caller-supplied context. Kept wire-compatible with older clients; agent-owned
        /// container operations do not require a justification or a separate approval.
        public let reason: String
        public init(
            op: String, name: String? = nil, image: String? = nil, command: String? = nil,
            workdir: String? = nil, timeoutMs: Int? = nil, reason: String = ""
        ) {
            self.op = op
            self.name = name
            self.image = image
            self.command = command
            self.workdir = workdir
            self.timeoutMs = timeoutMs
            self.reason = reason
        }
    }

    /// A Nucleic-managed Orchestra worker request. Unlike Claude's native `Task` tool, this
    /// creates an ordinary Nucleic session so the app owns the worker lifecycle, transcript,
    /// sandbox/control routing, and model selection.
    public struct OrchestraWorkerCall: Sendable {
        public let task: String
        public let prompt: String
        /// Optional batch this worker joins, so the supervisor can wait on the group with
        /// `nucleic_supervise`'s `batch` argument.
        public let batch: String?
        /// The files (and the region of each) the supervisor is allowing this worker to modify.
        /// Empty = unscoped. Supervisor-only: the blocking worker shape never advertises it.
        public let files: [OrchestraFileScope]
        /// What the supervisor says this subtask is for and how much it deserves — the model
        /// routing key (``OrchestraTaskIntent``). Supervisor-only, and `.unspecified` when the
        /// supervisor named neither.
        public let intent: OrchestraTaskIntent
        /// Existing worker chat to continue after a crash/restart. Nil creates a fresh worker.
        public let rebindWorkerID: String?
        /// The supervisor's declaration that this worker writes nothing — the alternative to `files`
        /// (every Orchestra worker is dispatched with one or the other, LOCKING §11.8).
        public let readOnly: Bool
        public init(
            task: String, prompt: String, batch: String? = nil, files: [OrchestraFileScope] = [],
            intent: OrchestraTaskIntent = .unspecified,
            rebindWorkerID: String? = nil,
            readOnly: Bool = false
        ) {
            self.task = task
            self.prompt = prompt
            self.batch = batch
            self.files = files
            self.intent = intent
            self.rebindWorkerID = rebindWorkerID
            self.readOnly = readOnly
        }
    }

    /// A supervisor's `nucleic_delegate_plan` call: plan prose plus independent batches and ordered
    /// dependency sequences. Parsed from the tool's input schema, which is what makes the plan a
    /// structured output on every provider (no provider-specific schema support needed).
    public struct OrchestraPlanCall: Sendable {
        public let plan: String
        public let batches: [OrchestraPlanBatch]
        public let sequences: [OrchestraPlanSequence]
        public init(
            plan: String, batches: [OrchestraPlanBatch], sequences: [OrchestraPlanSequence] = []
        ) {
            self.plan = plan
            self.batches = batches
            self.sequences = sequences
        }
    }

    /// A `nucleic_ask_user` call: one or more multiple-choice questions for the human. Mirrors Claude
    /// Code's `AskUserQuestion` payload so the same UI renders it, and the raw `input` is carried
    /// through verbatim for that UI (and for folding the answers back in).
    public struct AskUserCall: Sendable {
        public let questions: [AskUserQuestion.Question]
        /// The original tool input, passed to the approval card unchanged.
        public let input: JSONValue
        public init(questions: [AskUserQuestion.Question], input: JSONValue) {
            self.questions = questions
            self.input = input
        }
    }

    /// A `nucleic_review_plan` call. The original input is preserved so the approval and
    /// transcript surfaces render exactly what the agent submitted.
    public struct PlanReviewCall: Sendable {
        public let plan: PlanReview.Plan
        public let input: JSONValue
        public init(plan: PlanReview.Plan, input: JSONValue) {
            self.plan = plan
            self.input = input
        }
    }

    /// A supervisor's `nucleic_reply_to_worker` call: the answer to a worker waiting in
    /// `nucleic_ask_supervisor`, addressed by the `worker_id` from the spawn ack.
    public struct OrchestraReplyToWorkerCall: Sendable {
        public let workerID: String
        public let reply: String
        /// Optional write-scope grant delivered with the answer (LOCKING §11.5) — how a supervisor
        /// unblocks a worker that asked for a file it isn't scoped to. Empty for a plain answer.
        public let files: [OrchestraFileScope]
        public let scopeMode: OrchestraScopeMode
        public init(
            workerID: String, reply: String, files: [OrchestraFileScope] = [],
            scopeMode: OrchestraScopeMode = .add
        ) {
            self.workerID = workerID
            self.reply = reply
            self.files = files
            self.scopeMode = scopeMode
        }
    }

    /// A supervisor's `nucleic_update_worker` call: re-scope and/or regroup a worker that is running
    /// right now, without waiting for it to ask (LOCKING §11.5).
    public struct OrchestraUpdateWorkerCall: Sendable {
        public let workerID: String
        public let files: [OrchestraFileScope]
        public let scopeMode: OrchestraScopeMode
        public let batch: String?
        public let batchPurpose: String?
        public init(
            workerID: String, files: [OrchestraFileScope] = [],
            scopeMode: OrchestraScopeMode = .add, batch: String? = nil,
            batchPurpose: String? = nil
        ) {
            self.workerID = workerID
            self.files = files
            self.scopeMode = scopeMode
            self.batch = batch
            self.batchPurpose = batchPurpose
        }
    }

    /// A supervisor's `nucleic_scope_ledger` call: read or maintain the table of which worker owns
    /// which files (LOCKING §11.8).
    public struct OrchestraLedgerCall: Sendable {
        public let action: String
        public let workerID: String?
        public let toWorkerID: String?
        public let paths: [String]
        public init(
            action: String, workerID: String? = nil, toWorkerID: String? = nil,
            paths: [String] = []
        ) {
            self.action = action
            self.workerID = workerID
            self.toWorkerID = toWorkerID
            self.paths = paths
        }
    }

    /// A worker's `nucleic_ask_supervisor` call. The worker's own identity is known from the run's
    /// token, so the tool carries only the question text.
    public struct OrchestraAskSupervisorCall: Sendable {
        public let question: String
        public init(question: String) {
            self.question = question
        }
    }

    public enum ContainerToolReply: Sendable {
        case denied(message: String)
        /// A `create`/`stop`/`remove`/`list` op succeeded. `name` echoes the affected container (empty
        /// for `list`); `names` lists the session's containers (for `list`); `message` is a short note.
        case ok(name: String, names: [String], message: String)
        /// An `exec` op ran to completion inside the container.
        case ran(exitCode: Int32, stdout: String, stderr: String)

        /// Text-block JSON the agent reads back from the tool result.
        public func wireJSON() -> String {
            switch self {
            case .denied(let message):
                return JSONValue.object([
                    "denied": .bool(true), "message": .string(message),
                ]).canonicalString()
            case .ok(let name, let names, let message):
                return JSONValue.object([
                    "ok": .bool(true),
                    "name": .string(name),
                    "names": .array(names.map { .string($0) }),
                    "message": .string(message),
                ]).canonicalString()
            case .ran(let exitCode, let stdout, let stderr):
                return JSONValue.object([
                    "exit_code": .number(Double(exitCode)),
                    "stdout": .string(stdout),
                    "stderr": .string(stderr),
                ]).canonicalString()
            }
        }
    }

    /// A `mac_vm_control` / `linux_vm_control` tool call: the agent manages the lifecycle of the
    /// isolated VM it booted for this session — `status` (a read-only query), `stop` (power off, keep
    /// the disk so the next command reboots), `suspend`/`resume` (freeze in RAM / thaw), `restart`
    /// (stop → reboot, reclaiming RAM), or `kill` (stop and delete the disk clone). One tool, one `op`.
    /// Not approval-gated: the blast radius is the agent's own disposable VM (exposure is the opt-in
    /// boundary, like the computer-use tools), and these ops only change that VM's power state.
    public struct VMControlCall: Sendable {
        /// One of: `status`, `stop`, `suspend`, `resume`, `restart`, `kill`.
        public let op: String
        public init(op: String) { self.op = op }
    }

    public enum VMControlReply: Sendable {
        case denied(message: String)
        /// The op completed. `state` is the VM's resulting lifecycle state — one of `running`,
        /// `suspended`, `stopped`, `removed`, or `absent`; `message` is a short human note.
        case ok(state: String, message: String)

        /// Text-block JSON the agent reads back from the tool result.
        public func wireJSON() -> String {
            switch self {
            case .denied(let message):
                return JSONValue.object([
                    "denied": .bool(true), "message": .string(message),
                ]).canonicalString()
            case .ok(let state, let message):
                return JSONValue.object([
                    "ok": .bool(true),
                    "state": .string(state),
                    "message": .string(message),
                ]).canonicalString()
            }
        }
    }

    /// One codex `PreToolUse` hook call — the Codex edit gate (docs/LOCKING.md §4.6,
    /// ``CodexToolGate``). Codex runs the hook **synchronously before the tool executes**, so unlike
    /// the report routes below this one is a *gate*: the handler suspends for as long as the
    /// arbitration takes (a contended file parks it in the lock queue) and its verdict decides
    /// whether the tool runs at all.
    ///
    /// The call and its verdict (`allow`, or `deny` carrying the message the model sees — codex
    /// honors no other decision, so there is no `ask` case) are the SDK's DTOs
    /// (`hydrangea/Sources/HydrangeaRuntime/Host/Approvals.swift`). The hook program's JSON body,
    /// `PreToolUseDecision.wireJSON()` (``CodexToolGate/hookScriptSource``), stays app-side in
    /// `Runtime/NucleicApprovalWire.swift`.
    public typealias PreToolUseCall = HydrangeaRuntime.PreToolUseCall
    public typealias PreToolUseDecision = HydrangeaRuntime.PreToolUseDecision

    /// A ground-truth report from the in-container `git` interceptor shim: the real git the
    /// agent ran (argv + cwd + exit code) in a Nucleic Control container. Delivered over a
    /// dedicated `POST /git-event` route (not an MCP tool), so the shim needs no MCP handshake.
    public struct GitReportCall: Sendable {
        public let argv: [String]
        public let cwd: String
        public let exitCode: Int
        public let subcommand: String?
        public let sessionID: String?
        public init(argv: [String], cwd: String, exitCode: Int, subcommand: String?, sessionID: String?) {
            self.argv = argv
            self.cwd = cwd
            self.exitCode = exitCode
            self.subcommand = subcommand
            self.sessionID = sessionID
        }
    }

    /// The in-container `git` shim asking, **before** it runs, whether a commit or a push may
    /// proceed (`POST /git-gate`). Unlike ``GitReportCall`` this is a gate, not a report: the shim
    /// is suspended on the reply and never spawns real git if it is a deny. See ``GitPublishGate``.
    public struct GitGateCall: Sendable {
        public let argv: [String]
        public let cwd: String
        /// The literal commit message this command would write — an inline `-m`, the contents of a
        /// `-F <path>`, or whatever was piped in on stdin. Resolved by the shim, which is the only
        /// side that can read a container path, so the approval card shows the text that would land
        /// in history rather than a file name. Nil for a push, or a commit with no message yet.
        public let message: String?
        /// Repo context the shim gathered before asking, already capped: the staged-file stat for a
        /// commit, the outgoing `@{u}..HEAD` commit list for a push. Lets the card say *what* is
        /// being committed or pushed instead of only that something is.
        public let context: String?
        public let sessionID: String?
        public init(
            argv: [String], cwd: String, message: String?, context: String?, sessionID: String?
        ) {
            self.argv = argv
            self.cwd = cwd
            self.message = message
            self.context = context
            self.sessionID = sessionID
        }
    }

    /// The gate's verdict for a ``GitGateCall``. `deny` carries the message printed to the agent's
    /// stderr in place of git's output (``GitPublishGate/denial(_:)``).
    public enum GitGateDecision: Sendable, Equatable {
        case allow
        case deny(reason: String)

        /// The JSON body the shim parses (``NucleicWorkspaceProvisioner/gitInterceptorSource``).
        public func wireJSON() -> String {
            switch self {
            case .allow:
                return JSONValue.object(["decision": .string("allow")]).canonicalString()
            case .deny(let reason):
                return JSONValue.object([
                    "decision": .string("deny"), "reason": .string(reason),
                ]).canonicalString()
            }
        }
    }

    /// A ground-truth report from the in-container `gh` interceptor shim — the agentic GitHub
    /// action the agent ran (argv + cwd + exit code). Same shape and `POST /gh-event` transport as
    /// `GitReportCall`; the host classifies it via `GhCommandSummary`.
    public struct GhReportCall: Sendable {
        public let argv: [String]
        public let cwd: String
        public let exitCode: Int
        public let subcommand: String?
        public let sessionID: String?
        public init(argv: [String], cwd: String, exitCode: Int, subcommand: String?, sessionID: String?) {
            self.argv = argv
            self.cwd = cwd
            self.exitCode = exitCode
            self.subcommand = subcommand
            self.sessionID = sessionID
        }
    }

    /// The in-container `gh` shim asking, **before** it runs, whether a GitHub-visible publish may
    /// proceed (`POST /gh-gate`). Unlike ``GhReportCall`` this is a gate, not a report: the shim is
    /// suspended on the reply and never spawns real gh if it is a deny.
    public struct GhGateCall: Sendable {
        public let argv: [String]
        public let cwd: String
        /// The literal texts this command would publish — a `--body` value, the contents of a
        /// `--body-file`, whatever was piped in on stdin. Resolved by the shim, which is the only
        /// side that can read a container path, so the approval card shows what coworkers would
        /// actually read rather than a file name.
        public let bodies: [String]
        public let sessionID: String?
        public init(argv: [String], cwd: String, bodies: [String], sessionID: String?) {
            self.argv = argv
            self.cwd = cwd
            self.bodies = bodies
            self.sessionID = sessionID
        }
    }

    /// The gate's verdict for a ``GhGateCall``. `deny` carries the message printed to the agent's
    /// stderr in place of gh's output (``GitHubPublishGate/denial(_:)``).
    public enum GhGateDecision: Sendable, Equatable {
        case allow
        case deny(reason: String)

        /// The JSON body the shim parses (``NucleicWorkspaceProvisioner/ghInterceptorSource``).
        public func wireJSON() -> String {
            switch self {
            case .allow:
                return JSONValue.object(["decision": .string("allow")]).canonicalString()
            case .deny(let reason):
                return JSONValue.object([
                    "decision": .string("deny"), "reason": .string(reason),
                ]).canonicalString()
            }
        }
    }

    /// A ground-truth report of one ordinary (non-git) command the in-container interceptor
    /// observed — from the output-capturing shim (`source == .shim`, carrying argv + a capped
    /// stdout/stderr head) or the bash command tracer (`source == .tracer`, a raw command line +
    /// metadata only). Delivered over `POST /command-event`. One HTTP request may carry many
    /// (the tracer batches a whole Bash tool call), so the route fans out to one call each.
    public struct CommandReportCall: Sendable {
        /// How the command was observed: the output-capturing shim, the bash `BASH_ENV` tracer,
        /// or (hydrashell) the agent shell's own exec gate (`POST /shell-event`).
        public enum Source: String, Sendable { case shim, tracer, hydrashell }
        /// The resolved command name (shim), or nil when only a raw command line is available
        /// (tracer) — the consumer derives it by tokenizing `commandLine`.
        public let command: String?
        /// Full argv (shim), or empty when only `commandLine` is available (tracer).
        public let argv: [String]
        /// The raw command line (tracer), or nil (shim).
        public let commandLine: String?
        public let cwd: String
        public let exitCode: Int
        /// Wall-clock duration in milliseconds, when the reporter measured it.
        public let durationMs: Int?
        /// Capped head of stdout / stderr (shim only; empty for the tracer).
        public let stdout: String
        public let stderr: String
        /// True when stdout/stderr exceeded the capture cap (shim).
        public let truncated: Bool
        public let source: Source
        public let sessionID: String?

        public init(
            command: String?, argv: [String], commandLine: String?, cwd: String, exitCode: Int,
            durationMs: Int?, stdout: String, stderr: String, truncated: Bool, source: Source,
            sessionID: String?
        ) {
            self.command = command
            self.argv = argv
            self.commandLine = commandLine
            self.cwd = cwd
            self.exitCode = exitCode
            self.durationMs = durationMs
            self.stdout = stdout
            self.stderr = stderr
            self.truncated = truncated
            self.source = source
            self.sessionID = sessionID
        }
    }

    /// One event decoded from a hydrashell `shell-batch` (`POST /shell-event`; docs/HYDRASHELL.md §6.1). hydrashell
    /// is the agent's own shell, so its exec gate reports every simple command it runs — structured
    /// argv, cwd, exit code, duration — plus derived `cd` / names-only `export` events, compat
    /// `fallback` warnings, and a `dropped` back-pressure counter. Delivered as a batch; the route
    /// fans it out to one call each. Exec events converge onto the same consumer path as the git/gh
    /// shims and the (retired) bash tracer.
    public struct ShellReportCall: Sendable, Equatable {
        public enum Kind: Sendable, Equatable {
            /// A simple command that ran (external, builtin, or function). `pipeline` is present
            /// only when it ran as a stage of `a | b | c`, and shares its id with that pipeline's
            /// `pipe` events so the two can be joined (docs/HYDRASHELL.md §5.1).
            case exec(
                argv: [String], cwd: String, exitCode: Int, durationMs: Int?,
                pipeline: HydrashellPipelineSlot?)
            /// A command hydrashell has been running for a while that has **not returned** (docs/HYDRASHELL.md
            /// §5.1). Purely an "it is still in flight" announcement: there is no exit code or
            /// duration yet, and the matching ``exec`` arrives when the command finally returns,
            /// carrying the same ``ShellReportCall/execToken``. Only commands that outlive hydrashell's
            /// announce threshold are reported this way — a fast command is reported once, on exit.
            ///
            /// `elapsedMs` is how long it had already been running when hydrashell announced it, which is
            /// what lets a row show elapsed time from when the command *started* rather than from
            /// when the host heard about it.
            case execStart(argv: [String], cwd: String, elapsedMs: Int, pipeline: HydrashellPipelineSlot?)
            /// A successful `cd`.
            case cd(from: String, to: String)
            /// A successful environment mutation — **names only**, never values (docs/HYDRASHELL.md §5.4).
            case export(op: String, names: [String])
            /// Data crossing a redirection operator (docs/HYDRASHELL.md §5.2): `op` (`>`,`>>`,`<`,`2>`,
            /// `&>`,`<<`,`<<<`), target path (nil for heredoc/here-string), total `bytes`, and a
            /// bounded, redacted base64 `previewB64` (empty for special files like `/dev/null`).
            case redirect(
                op: String, fd: Int, target: String?, bytes: Int, truncated: Bool,
                hash: String, previewB64: String)
            /// Command-substitution `$(…)` output (docs/HYDRASHELL.md §5.3): total `bytes` + bounded,
            /// redacted base64 preview.
            case cmdsub(bytes: Int, truncated: Bool, hash: String, previewB64: String)
            /// Data crossing one pipe link `a | b` (docs/HYDRASHELL.md §5.3): the pipeline id, the
            /// producing/consuming stage indices and their source text, total `bytes`, and a
            /// bounded, redacted preview. `fromText`/`toText` are rendered from the AST at spawn,
            /// so they name a compound stage correctly and arrive with the link itself; they are
            /// empty only for a batch from a hydrashell that predates them.
            case pipe(
                pipelineID: Int, fromIndex: Int, toIndex: Int, fromText: String, toText: String,
                bytes: Int, truncated: Bool, hash: String, previewB64: String)
            /// hydrashell re-execed the real bash because it could not handle `input` (docs/HYDRASHELL.md §4.1).
            case fallback(reason: String, input: String)
            /// An operator lever hydrashell was asked to act on (docs/HYDRASHELL.md §4.3). `action` is
            /// `ignored` when the lever arrived through the environment — which the observed
            /// process writes, so hydrashell refuses it — and `honored` when the trusted policy file set
            /// it. The `ignored` rows are the interesting ones: they are an agent's attempt to turn
            /// off the layer watching it, and they exist so that attempt shows up as a row instead
            /// of as a shell that quietly stopped reporting.
            case policy(lever: String, value: String, action: String, note: String)
            /// hydrashell dropped `count` events under back-pressure (best-effort; docs/HYDRASHELL.md §5.4).
            case dropped(count: Int)
        }
        public let kind: Kind
        public let sessionID: String?
        /// Emitter attribution from the batch envelope. Nil is backward-compatible and means the
        /// session's own agent unless the ingestion site (for example a VM spool drain) overrides it.
        public let environment: HydrashellEnvironment?
        /// The emitting hydrashell process (`shellId` on the batch envelope). Scopes that process's
        /// pipeline counter, which restarts at 1 in every shell — see ``HydrashellPipelineKey``.
        public let shellID: String?
        /// hydrashell's gate token for this command, carried by the ``Kind/execStart`` that announced it
        /// as still running and by the ``Kind/exec`` that later reports how it ended. Together with
        /// ``shellID`` it identifies one command run, which is what lets the in-flight row become
        /// the finished row instead of the two appearing as separate commands. Nil for every other
        /// kind, and for a batch from a hydrashell that predates the announcement.
        public let execToken: Int?
        public init(
            kind: Kind, sessionID: String?, environment: HydrashellEnvironment? = nil,
            shellID: String? = nil, execToken: Int? = nil
        ) {
            self.kind = kind
            self.sessionID = sessionID
            self.environment = environment
            self.shellID = shellID
            self.execToken = execToken
        }

        public func attributed(to environment: HydrashellEnvironment) -> ShellReportCall {
            ShellReportCall(
                kind: kind, sessionID: sessionID, environment: environment, shellID: shellID,
                execToken: execToken)
        }
    }

    public typealias Handler = @Sendable (ApprovalCall) async -> Reply
    public typealias HostExecHandler = @Sendable (HostExecCall) async -> HostExecReply
    public typealias CopyArtifactHandler = @Sendable (CopyArtifactCall) async -> CopyArtifactReply
    public typealias MacVMExecHandler = @Sendable (MacVMExecCall) async -> MacVMExecReply
    public typealias MacVMComputerHandler = @Sendable (MacVMComputerCall) async -> MacVMComputerReply
    /// Runs an ordered batch of computer-use actions against the VM in one call (see
    /// ``MacVMComputerBatchCall``). Shared by the macOS and Linux batch tools.
    public typealias MacVMComputerBatchHandler = @Sendable (MacVMComputerBatchCall) async -> MacVMComputerBatchReply
    /// Clears the guest's on-screen notifications. Reuses ``MacVMExecReply`` — the fixed `killall
    /// NotificationCenter` returns the same `{exit_code, stdout, stderr}` shape as `mac_vm_exec`.
    public typealias MacVMClearNotificationsHandler = @Sendable (MacVMClearNotificationsCall) async -> MacVMExecReply
    public typealias MacVMOperatorHandler = @Sendable (MacVMOperatorCall) async -> MacVMOperatorReply
    public typealias ContainerToolHandler = @Sendable (ContainerToolCall) async -> ContainerToolReply
    public typealias OrchestraWorkerHandler = @Sendable (OrchestraWorkerCall) async -> OrchestraWorkerResult
    /// Supervisor-side: `nucleic_delegate_plan` — spawns a worker for every task in the plan.
    public typealias OrchestraPlanServerHandler = @Sendable (OrchestraPlanCall) async -> OrchestraPlanResult
    /// `nucleic_ask_user` — surfaces the questions to the human and blocks for their answer.
    public typealias AskUserServerHandler = @Sendable (AskUserCall) async -> AskUserResult
    /// `nucleic_review_plan` — surfaces a Markdown plan and blocks for Accept / Revise / Deny.
    public typealias PlanReviewServerHandler = @Sendable (PlanReviewCall) async -> PlanReviewResult
    /// Supervisor-side: `nucleic_supervise` — blocks until worker events arrive (or the named batch
    /// finishes), then drains them. The argument is the optional batch to wait on.
    public typealias OrchestraSuperviseServerHandler = @Sendable (String?) async -> OrchestraSuperviseResult
    /// Supervisor-side: `nucleic_reply_to_worker` — answers a worker's pending question.
    public typealias OrchestraReplyToWorkerServerHandler = @Sendable (OrchestraReplyToWorkerCall) async -> OrchestraReplyResult
    /// Supervisor-side: `archive_subsession` — retires one settled worker chat by id.
    public typealias OrchestraArchiveSubsessionServerHandler =
        @Sendable (String) async -> OrchestraArchiveSubsessionResult
    /// Supervisor-side: `nucleic_update_worker` — re-scopes or regroups a live worker.
    public typealias OrchestraUpdateWorkerServerHandler =
        @Sendable (OrchestraUpdateWorkerCall) async -> OrchestraWorkerUpdateResult
    /// Supervisor-side: `nucleic_scope_ledger` — reads and maintains the write-scope ledger.
    public typealias OrchestraLedgerServerHandler =
        @Sendable (OrchestraLedgerCall) async -> OrchestraLedgerResult
    /// Worker-side: `nucleic_ask_supervisor` — routes a question to the supervisor and blocks for the reply.
    public typealias OrchestraAskSupervisorServerHandler = @Sendable (OrchestraAskSupervisorCall) async -> OrchestraAskSupervisorResult
    /// Mesh messaging: `nucleic_send_message` — publish an app-level message onto the mesh
    /// (host-mediated; provenance is stamped host-side). Returns the tool's result text.
    public typealias MeshSendMessageHandler = @Sendable (MeshSendRequest) async -> String
    /// Mesh messaging: `nucleic_subscribe_topic` — subscribe this session to a broadcast topic.
    public typealias MeshSubscribeTopicHandler = @Sendable (String) async -> String
    /// Mesh messaging: `nucleic_wait_for_message` — block until a message arrives for this
    /// session (optionally on a topic) or the timeout lapses. `(topic, timeoutSeconds)`.
    public typealias MeshWaitForMessageHandler = @Sendable (String?, Int?) async -> String
    /// Parsed `nucleic_monitor` arguments — arm a long-lived watch whose output re-invokes the
    /// session as fresh turns (the working replacement for the blocked provider-native `Monitor`).
    public struct MonitorCall: Sendable {
        /// Shell command/script; each stdout line is an event. Exit ends the watch. Empty when the
        /// `ws` source is used instead — exactly one of `command` / `ws` must be set.
        public let command: String
        /// WebSocket URL to open (mutually exclusive with `command`): each inbound text frame is an
        /// event, a binary frame is reported as a placeholder line, and socket close ends the watch.
        public let wsURL: String?
        /// Optional WebSocket subprotocols to offer on the handshake.
        public let wsProtocols: [String]
        /// Short human label shown in each delivered event and the transcript note.
        public let description: String
        /// Run the `command` inside this agent-created `linux_container` box instead of the session's
        /// own sandbox. Resolved against the backend's private container map, so it can only name a
        /// box THIS session created. Nil / empty keeps the default (the agent's Bash environment).
        public let container: String?
        /// Kill the watch after this deadline (ignored when `persistent`). Clamped host-side.
        public let timeoutMs: Int?
        /// Run for the session's lifetime (no timeout).
        public let persistent: Bool
        public init(
            command: String, wsURL: String? = nil, wsProtocols: [String] = [],
            description: String, container: String? = nil, timeoutMs: Int?, persistent: Bool
        ) {
            self.command = command
            self.wsURL = wsURL
            self.wsProtocols = wsProtocols
            self.description = description
            self.container = container
            self.timeoutMs = timeoutMs
            self.persistent = persistent
        }
    }
    /// `nucleic_monitor` — arm a background watch. Returns the agent-facing result text
    /// (armed confirmation, or a refusal). Events are delivered out-of-band via the host sink.
    public typealias MonitorHandler = @Sendable (MonitorCall) async -> String
    public typealias VMControlHandler = @Sendable (VMControlCall) async -> VMControlReply
    /// `nucleic_pull_request_review` — file a structured review on the pull request this chat was
    /// opened for. Returns the agent-facing confirmation (what was recorded, and how much of it
    /// became draft review comments). Unlike ``PlanReviewServerHandler`` this never blocks on the
    /// user: nothing is sent to GitHub, so there is nothing to wait for.
    public typealias PullRequestReviewServerHandler =
        @Sendable (PullRequestReview) async -> String
    /// Synchronous + non-gated: it just records the observed op and returns. No user approval,
    /// so a git report never blocks the agent's git call.
    public typealias GitReportHandler = @Sendable (GitReportCall) -> Void
    /// As `GitReportHandler`, for the `gh` interceptor's `POST /gh-event`.
    public typealias GhReportHandler = @Sendable (GhReportCall) -> Void
    /// The GitHub publish gate (`POST /gh-gate`). **Blocking, unlike ``GhReportHandler``**: the
    /// shim is suspended on the reply — for as long as the approval card sits unanswered — and only
    /// runs real gh on an allow.
    public typealias GhGateHandler = @Sendable (GhGateCall) async -> GhGateDecision
    /// The git commit/push gate (`POST /git-gate`). **Blocking, unlike ``GitReportHandler``**: the
    /// shim is suspended on the reply — for as long as the approval card sits unanswered — and only
    /// runs real git on an allow.
    public typealias GitGateHandler = @Sendable (GitGateCall) async -> GitGateDecision
    /// As ``GitReportHandler``, for the non-git command interceptor (`POST /command-event`).
    public typealias CommandReportHandler = @Sendable (CommandReportCall) -> Void
    /// The Codex edit gate (`POST /pre-tool-use`). **Blocking, unlike the report handlers**: it
    /// arbitrates the call's file locks and the reply decides whether codex runs the tool, so it
    /// suspends exactly as long as an `Edit`'s `arbitrate` would.
    public typealias PreToolUseHandler = @Sendable (PreToolUseCall) async -> PreToolUseDecision
    /// As ``GitReportHandler``, for the hydrashell agent shell's exec gate (`POST /shell-event`).
    ///
    /// Takes the **whole batch** rather than one call at a time (docs/HYDRASHELL_STREAM_PERF_PLAN.md §P1):
    /// hydrashell posts up to 200 events per body, and a build storm posts thousands per minute across
    /// every concurrent agent. Delivering per event made each one its own hop to the main actor —
    /// and, because those hops were unstructured `Task`s, let a batch's rows land out of the order
    /// hydrashell emitted them (an `exec` overtaking its own `exec-start`). One call per batch fixes both.
    public typealias ShellReportHandler = @Sendable ([ShellReportCall]) -> Void
    /// The agent hook passthrough (`POST /agent-hook`, ``AgentHookPassthrough``). Fire-and-forget
    /// like the report handlers: the relay's reply never waits on a host hook.
    public typealias AgentHookHandler = @Sendable (AgentHookPassthrough.Call) -> Void

    /// The dedicated POST path the `git` interceptor shim reports to — bearer-token gated like
    /// the MCP route, but a plain JSON POST rather than JSON-RPC.
    public static let gitEventPath = "/git-event"
    /// The dedicated POST path the `git` shim consults *before* a commit or a push
    /// (``GitPublishGate``). A *gate*, not a report: the response decides whether git runs.
    public static let gitGatePath = "/git-gate"
    /// The dedicated POST path the `gh` interceptor shim reports to (sibling of `gitEventPath`).
    public static let ghEventPath = "/gh-event"
    /// The dedicated POST path the `gh` shim consults *before* a GitHub-visible publish
    /// (``GitHubPublishGate``). A *gate*, not a report: the response decides whether gh runs.
    public static let ghGatePath = "/gh-gate"
    /// The dedicated POST path the non-git command shims + bash tracer report to.
    public static let commandEventPath = CommandInterceptor.eventPath
    /// The dedicated POST path the hydrashell agent shell reports its exec gate to (docs/HYDRASHELL.md §6.1).
    public static let shellEventPath = "/shell-event"
    /// The dedicated POST path codex's `PreToolUse` hook consults before each tool call
    /// (docs/LOCKING.md §4.6). A *gate*, not a report: the response decides whether the tool runs.
    public static let preToolUsePath = CodexToolGate.eventPath

    public static let toolName = "approve"
    /// Fully-qualified name passed to `--permission-prompt-tool`.
    public static let qualifiedToolName = "mcp__nucleic__approve"
    public static let hostExecToolName = "host_exec"
    /// Fully-qualified name — pre-allowed via `--allowedTools` so the call reaches our handler
    /// directly (the handler is the sole gate); never routed through Claude's permission path,
    /// so `auto` mode can't auto-approve it. Only advertised when a handler is registered.
    public static let qualifiedHostExecToolName = "mcp__nucleic__host_exec"
    public static let copyArtifactToolName = "copy_artifact"
    public static let qualifiedCopyArtifactToolName = "mcp__nucleic__copy_artifact"
    /// Appended to EVERY macOS-VM tool description. Concurrent macOS guests are hard-capped by macOS
    /// itself (``MacVMSettings/maxConcurrentVMs``), so one agent parking an idle VM starves every
    /// other agent's boot — that cap is why this notice rides on the tools that *use* the VM, not
    /// just on `mac_vm_control`. Linux VMs carry no such cap and deliberately omit it.
    public static let macVMFreeWhenIdleNotice =
        "MANDATORY — concurrent macOS VMs are hard-capped across ALL agents, and one you leave "
        + "running blocks every other agent (and your own later work) from booting one. The moment "
        + "you are no longer ACTIVELY using this VM you MUST free it with `mac_vm_control` — even "
        + "mid-turn, between two steps of the same task, before you read files, think, edit code, or "
        + "run container work: `suspend` when you'll need it again (it saves all state to disk and "
        + "frees the slot), `stop` when the in-VM state is disposable, `kill` when you're done with "
        + "it entirely. Never leave an idle macOS VM running."
    public static let macVMExecToolName = "mac_vm_exec"
    /// Fully-qualified name — pre-allowed like `host_exec` so the call reaches our handler directly
    /// (the handler is the sole gate). Only advertised when a handler is registered.
    public static let qualifiedMacVMExecToolName = "mcp__nucleic__mac_vm_exec"
    public static let macVMComputerToolName = "mac_vm_computer"
    /// Fully-qualified name — pre-allowed so the computer-use action reaches our handler directly
    /// (no per-action prompt). Only advertised when a handler is registered.
    public static let qualifiedMacVMComputerToolName = "mcp__nucleic__mac_vm_computer"
    public static let macVMComputerBatchToolName = "mac_vm_computer_batch"
    /// Fully-qualified name — pre-allowed like `mac_vm_computer` so the batch of actions reaches our
    /// handler directly (no per-action prompt). Only advertised when a handler is registered.
    public static let qualifiedMacVMComputerBatchToolName = "mcp__nucleic__mac_vm_computer_batch"
    public static let macVMClearNotificationsToolName = "mac_vm_clear_notifications"
    /// Fully-qualified name — pre-allowed like `mac_vm_computer` so the call reaches our handler directly
    /// (no per-call prompt; it only touches the agent's own disposable VM). Only advertised when a
    /// handler is registered.
    public static let qualifiedMacVMClearNotificationsToolName = "mcp__nucleic__mac_vm_clear_notifications"
    public static let macVMOperatorToolName = "mac_vm_request_operator"
    /// Fully-qualified name — pre-allowed like `host_exec` so the operator-help request reaches our
    /// handler directly (the handler is the sole gate). Only advertised when a handler is registered.
    public static let qualifiedMacVMOperatorToolName = "mcp__nucleic__mac_vm_request_operator"
    public static let linuxVMExecToolName = "linux_vm_exec"
    /// Fully-qualified name — pre-allowed like `mac_vm_exec` so the call reaches our handler directly
    /// (the handler is the sole gate). Only advertised when a handler is registered.
    public static let qualifiedLinuxVMExecToolName = "mcp__nucleic__linux_vm_exec"
    public static let linuxVMComputerToolName = "linux_vm_computer"
    /// Fully-qualified name — pre-allowed so the computer-use action reaches our handler directly
    /// (no per-action prompt). Only advertised when a handler is registered.
    public static let qualifiedLinuxVMComputerToolName = "mcp__nucleic__linux_vm_computer"
    public static let linuxVMComputerBatchToolName = "linux_vm_computer_batch"
    /// Fully-qualified name — the Linux sibling of ``qualifiedMacVMComputerBatchToolName``.
    public static let qualifiedLinuxVMComputerBatchToolName = "mcp__nucleic__linux_vm_computer_batch"
    public static let linuxContainerToolName = "linux_container"
    /// Fully-qualified name — pre-allowed so the container lifecycle op reaches our handler directly
    /// (the handler is the sole gate). Only advertised when a handler is registered.
    public static let qualifiedLinuxContainerToolName = "mcp__nucleic__linux_container"
    public static let macVMControlToolName = "mac_vm_control"
    /// Fully-qualified name — pre-allowed so the macOS-VM lifecycle op reaches our handler directly (no
    /// per-op prompt; the VM is the agent's own disposable one). Only advertised when a handler is
    /// registered.
    public static let qualifiedMacVMControlToolName = "mcp__nucleic__mac_vm_control"
    public static let linuxVMControlToolName = "linux_vm_control"
    /// Fully-qualified name — the Linux-VM sibling of ``qualifiedMacVMControlToolName``.
    public static let qualifiedLinuxVMControlToolName = "mcp__nucleic__linux_vm_control"
    public static let orchestraWorkerToolName = "nucleic_worker"
    /// Fully-qualified name — pre-allowed in Orchestra so spawning goes through Nucleic's handler.
    public static let qualifiedOrchestraWorkerToolName = "mcp__nucleic__nucleic_worker"
    /// The pre-rename wire name for the same tool. Never advertised, but still accepted on dispatch
    /// and still matched by the transcript renderers, so worker cards in transcripts recorded before
    /// the rename keep their dedicated card and saved permission rules keep matching.
    public static let legacyOrchestraWorkerToolName = "nucleic_subagent"
    public static let qualifiedLegacyOrchestraWorkerToolName = "mcp__nucleic__nucleic_subagent"

    /// Whether `name` is the fully-qualified worker-spawn tool under *either* wire name. Every
    /// renderer and grouping predicate goes through this rather than comparing to one constant, so
    /// a transcript recorded before the rename still gets the worker card instead of a generic row.
    public static func isQualifiedOrchestraWorkerTool(_ name: String) -> Bool {
        name == qualifiedOrchestraWorkerToolName || name == qualifiedLegacyOrchestraWorkerToolName
    }
    /// Submit a whole batched delegation plan in one call; Nucleic spawns a worker per task.
    public static let orchestraPlanToolName = "nucleic_delegate_plan"
    public static let qualifiedOrchestraPlanToolName = "mcp__nucleic__nucleic_delegate_plan"

    /// The cost-first opening of the supervisor's two dispatch tools (`nucleic_delegate_plan` and
    /// the supervisor shape of `nucleic_worker`). Anthropic's Fable 5.2 guidance: a model whose
    /// prompts invite delegation delegates readily, and the remedy is a spawn-tool description that
    /// says what a worker adds to the session's cost, when delegating is worth it and when it isn't,
    /// and how to brief one, with cost first (about a third fewer delegations at equal task success
    /// in Anthropic's testing). After the Fable 5.1 to 5.2 move, the same supervisor chat dispatched
    /// roughly three times as many workers per day at a similar cost per worker, so the worker
    /// count, not the per-worker price, is what this text is meant to hold down.
    static let orchestraDelegationCostLead =
        "Cost first: each task you dispatch is a separate worker that rebuilds its context from "
        + "scratch (re-reading the code it needs, often 100K+ tokens, then re-reading that whole "
        + "context on every tool call) and bills separately, and you then read its report, so the "
        + "number of workers is the main cost of an Orchestra run. Dispatch few, substantial tasks: "
        + "give one worker a whole coherent piece of work end to end (find what it needs, change "
        + "it, build and test it), put small related items in one worker together, and run workers "
        + "in parallel only for genuinely independent, sizeable tracks. Do not add a worker whose "
        + "only job is to explore for, re-check, review, or verify another worker's task unless an "
        + "undetected mistake would be expensive (security, data loss, concurrency, a change much "
        + "else builds on) or the user asked for it. Brief each worker completely the first time "
        + "and use its report as given; do not re-dispatch work to re-derive what it found. "

    /// JSON Schema for a delegated task's `files` write scope, shared by `nucleic_delegate_plan`'s
    /// per-task object and the supervisor's `nucleic_worker` (LOCKING §11.2). Orchestra file locks
    /// belong to the supervisor, so sibling workers never block each other — this list is what keeps
    /// two of them off the same lines, and `path` is enforced at the worker's edit gate.
    static let fileScopeSchema: JSONValue = .object([
        "type": .string("array"),
        "description": .string(
            "The files this worker may modify, and what in each it owns. Orchestra file locks are "
                + "held by THIS chat, not by the worker, so two workers you scope to the same file "
                + "can edit it at the same time — which means the scopes you write here are the "
                + "only thing keeping them off each other's lines. Give every worker that will "
                + "write code an explicit scope, and make same-file scopes disjoint (different "
                + "functions, types, or sections). A worker is refused any edit outside its "
                + "`path` list and must ask you to widen it, so list every file it will need, "
                + "including tests and docs. Claims are EXCLUSIVE: Nucleic refuses a worker whose "
                + "files overlap another running worker's, naming the owner, so two workers can "
                + "never be handed the same section by accident. A worker that writes nothing "
                + "(explore, research, review) passes `read_only:true` instead of `files`."),
        "items": .object([
            "type": .string("object"),
            "properties": .object([
                "path": .object([
                    "type": .string("string"),
                    "description": .string(
                        "Repo-relative path of a file this worker may modify, e.g. "
                            + "\"Sources/App/Store.swift\"."),
                ]),
                "region": .object([
                    "type": .string("string"),
                    "description": .string(
                        "What in that file this worker owns, in your words — \"the `arbitrate` "
                            + "function\", \"the CLI-flags section\", \"the new "
                            + "OrchestraFileScope type only\". Handed to the worker verbatim as "
                            + "its instruction for that file. Required in practice whenever "
                            + "another worker is scoped to the same file; omit only when this "
                            + "worker owns the whole file."),
                ]),
                "shared": .object([
                    "type": .string("boolean"),
                    "description": .string(
                        "Opt in to another worker holding a disjoint part of this same file. "
                            + "Overlapping claims are refused unless BOTH workers' entries for the "
                            + "file set `shared:true` AND name a distinct `region`. Leave unset "
                            + "(exclusive) unless two workers truly edit different parts of one "
                            + "file."),
                ]),
            ]),
            "required": .array([.string("path")]),
        ]),
    ])
    /// JSON Schema for a delegated task's `purpose` — the supervisor's own statement of what the
    /// subtask is, and half the key Nucleic routes the worker's model on (``OrchestraTaskIntent``).
    /// Shared by `nucleic_delegate_plan`'s per-task object and the supervisor's `nucleic_worker`
    /// so the two can't drift.
    ///
    /// The supervisor is asked for intent and told, in the description, that it does not choose the
    /// model. That is not politeness — the mapping depends on the user's connected providers, their
    /// pinned lane, and live quota, none of which the supervisor can see, and naming SKUs would
    /// invite it to optimize for a model instead of describing the work. Nothing here reveals which
    /// model any pair produces (see `IntelligenceRouter`).
    ///
    /// `GENERAL` is not offered: a supervisor with no strong signal should omit the field, which
    /// falls back to classifying the task text, rather than pin the deliberately mid-tier general row.
    static let taskPurposeSchema: JSONValue = .object([
        "type": .string("string"),
        "enum": .array(PromptPurpose.modelLabels.map { .string($0.classifierToken) }),
        "description": .string(
            "What kind of work this task IS — the single best fit: PLANNING (architecture, "
                + "design, strategy), BACKEND (server, API, data, algorithms), FRONTEND (UI, "
                + "views, styling), QUICKFIX (a typo, a one-liner, a contained tweak), REFACTOR "
                + "(restructuring with no behavior change), DEBUGGING (diagnosing a failure), "
                + "REVIEW (reading, explaining, auditing, exploring, researching), WRITING "
                + "(docs and prose), ANALYSIS (analyzing data or documents: CSVs, spreadsheets, "
                + "metrics, reports), MATHSCIENCE (proofs, derivations, numerical or scientific "
                + "reasoning). You decomposed the work, so you already know this; state it "
                + "rather than making Nucleic infer it from your prompt. Nucleic picks the "
                + "worker's model from it — you do not choose models, and the same label can "
                + "resolve differently depending on the user's providers and quota."),
    ])
    /// JSON Schema for a delegated task's `effort` — the other half of the routing key: how much
    /// capability the supervisor thinks the subtask deserves.
    ///
    /// It deliberately reuses the API-effort words every model already knows rather than Nucleic's
    /// internal level names; ``IntelligenceLevel/effortToken`` maps them back onto the routing ladder.
    /// Like `purpose`, it says how much the work is worth and never which model that buys.
    static let taskEffortSchema: JSONValue = .object([
        "type": .string("string"),
        "enum": .array(IntelligenceLevel.allCases.map { .string($0.effortToken) }),
        "description": .string(
            "How much capability this task deserves — low for throwaway lookups and trivial "
                + "edits, medium for routine work, high for implementation work (the usual "
                + "choice for BACKEND, FRONTEND, REFACTOR and DEBUGGING tasks, even substantial "
                + "ones), xhigh only for the rare exceptionally hard or far-reaching task, max "
                + "only for the very hardest piece of a run. Overusing xhigh and max makes the "
                + "run much slower and more expensive without better results. This is "
                + "a budget for THIS subtask, not your own effort: spend it where the work is "
                + "hard and save it where it isn't, since every worker bills separately. It "
                + "combines with `purpose` to select the worker's model and its reasoning "
                + "level; omit to use the user's configured default."),
    ])
    /// The intent pair as a property map, for merging into a property map built at runtime. They sit
    /// beside `task`/`prompt` as plain per-task fields rather than nested under a key of their own.
    static let taskIntentProperties: [String: JSONValue] = [
        "purpose": taskPurposeSchema, "effort": taskEffortSchema,
    ]

    /// JSON Schema for a delegated task's `read_only` flag — the alternative to `files` (LOCKING
    /// §11.8). Every Orchestra worker is dispatched with a write claim or this declaration, never
    /// neither, so a forgotten `files` is refused instead of silently producing an unrestricted
    /// worker.
    static let readOnlySchema: JSONValue = .object([
        "type": .string("boolean"),
        "description": .string(
            "True for a worker that only reads (explore, research, review) and writes nothing. "
                + "Required instead of `files` for such a worker: a task with neither is refused. "
                + "A read-only worker is refused every edit; claim files for it later with "
                + "`nucleic_update_worker` if that changes."),
    ])

    /// JSON Schema for how a mid-run scope grant folds into what the worker already holds
    /// (LOCKING §11.5), shared by `nucleic_reply_to_worker` and `nucleic_update_worker`.
    static let scopeModeSchema: JSONValue = .object([
        "type": .string("string"),
        "enum": .array([.string("add"), .string("replace")]),
        "description": .string(
            "How `files` combines with the worker's current scope. \"add\" (default) grants these "
                + "on top of what it already holds — the right choice for unblocking a refused "
                + "edit. \"replace\" makes `files` the worker's entire scope, which is how you "
                + "NARROW a worker or reassign it to different work; anything not listed is then "
                + "refused."),
    ])
    /// Provider-neutral counterpart to Claude Code's built-in `AskUserQuestion`: ask the human a
    /// multiple-choice question and block for their answer. Available on every provider, so an
    /// orchestrator can clarify intent regardless of which model is driving.
    public static let askUserToolName = AskUserQuestion.nucleicToolName
    public static let qualifiedAskUserToolName = AskUserQuestion.qualifiedNucleicToolName
    /// Provider-neutral counterpart to Claude Code's built-in `ExitPlanMode`.
    public static let planReviewToolName = PlanReview.toolName
    public static let qualifiedPlanReviewToolName = PlanReview.qualifiedToolName
    /// Supervisor drive loop: block until worker events arrive, then drain them.
    public static let orchestraSuperviseToolName = "nucleic_supervise"
    public static let qualifiedOrchestraSuperviseToolName = "mcp__nucleic__nucleic_supervise"
    /// Supervisor answers a worker's `nucleic_ask_supervisor`.
    public static let orchestraReplyToWorkerToolName = "nucleic_reply_to_worker"
    public static let qualifiedOrchestraReplyToWorkerToolName = "mcp__nucleic__nucleic_reply_to_worker"
    /// Supervisor explicitly retires a settled worker subsession after consuming its result.
    public static let orchestraArchiveSubsessionToolName = "archive_subsession"
    public static let qualifiedOrchestraArchiveSubsessionToolName = "mcp__nucleic__archive_subsession"
    /// Supervisor widens (or reassigns) a running worker's write scope, and/or moves it between
    /// batches — the mid-run counterpart to the `files` it named at spawn time.
    public static let orchestraUpdateWorkerToolName = "nucleic_update_worker"
    public static let qualifiedOrchestraUpdateWorkerToolName = "mcp__nucleic__nucleic_update_worker"
    /// Supervisor reads and maintains the write-scope ledger — which worker owns which files — that
    /// dispatch and every scope grant also write through (LOCKING §11.8).
    public static let orchestraLedgerToolName = "nucleic_scope_ledger"
    public static let qualifiedOrchestraLedgerToolName = "mcp__nucleic__nucleic_scope_ledger"
    /// Worker asks its supervisor and blocks for the reply.
    public static let orchestraAskSupervisorToolName = "nucleic_ask_supervisor"
    public static let qualifiedOrchestraAskSupervisorToolName = "mcp__nucleic__nucleic_ask_supervisor"
    /// Mesh messaging (mesh casting "messages" channel): send a message to a session/topic.
    public static let meshSendMessageToolName = "nucleic_send_message"
    public static let qualifiedMeshSendMessageToolName = "mcp__nucleic__nucleic_send_message"
    /// Mesh messaging: subscribe this session to a broadcast topic.
    public static let meshSubscribeTopicToolName = "nucleic_subscribe_topic"
    public static let qualifiedMeshSubscribeTopicToolName = "mcp__nucleic__nucleic_subscribe_topic"
    /// Mesh messaging: block for the next inbound message.
    public static let meshWaitForMessageToolName = "nucleic_wait_for_message"
    public static let qualifiedMeshWaitForMessageToolName = "mcp__nucleic__nucleic_wait_for_message"
    /// Monitor: arm a background watch whose output re-invokes the session as new turns (the
    /// working replacement for the provider-native `Monitor`, which Nucleic blocks).
    public static let monitorToolName = "nucleic_monitor"
    public static let qualifiedMonitorToolName = "mcp__nucleic__nucleic_monitor"
    /// Project knowledge graph: read the graph — free-text search, or the whole-graph overview when
    /// the query is omitted. All four knowledge tools gate on ONE registration
    /// (``registerKnowledge(token:handlers:)``), so a session either has the graph or has none of it.
    public static let knowledgeSearchToolName = "nucleic_knowledge_search"
    public static let qualifiedKnowledgeSearchToolName = "mcp__nucleic__nucleic_knowledge_search"
    /// Project knowledge graph: fetch named entities in full (observations with editable ids,
    /// relations both ways, anchors).
    public static let knowledgeGetToolName = "nucleic_knowledge_get"
    public static let qualifiedKnowledgeGetToolName = "mcp__nucleic__nucleic_knowledge_get"
    /// Project knowledge graph: append entities, observations, anchors, and relations.
    public static let knowledgeAddToolName = "nucleic_knowledge_add"
    public static let qualifiedKnowledgeAddToolName = "mcp__nucleic__nucleic_knowledge_add"
    /// Project knowledge graph: curate — rename, reclassify, retract, delete.
    public static let knowledgeEditToolName = "nucleic_knowledge_edit"
    public static let qualifiedKnowledgeEditToolName = "mcp__nucleic__nucleic_knowledge_edit"
    /// Obsidian vault tools. One registration gates the full family.
    public static let obsidianStatusToolName = "obsidian_status"
    public static let qualifiedObsidianStatusToolName = "mcp__nucleic__obsidian_status"
    public static let obsidianListToolName = "obsidian_list"
    public static let qualifiedObsidianListToolName = "mcp__nucleic__obsidian_list"
    public static let obsidianReadToolName = "obsidian_read"
    public static let qualifiedObsidianReadToolName = "mcp__nucleic__obsidian_read"
    public static let obsidianSearchToolName = "obsidian_search"
    public static let qualifiedObsidianSearchToolName = "mcp__nucleic__obsidian_search"
    public static let obsidianGraphToolName = "obsidian_graph"
    public static let qualifiedObsidianGraphToolName = "mcp__nucleic__obsidian_graph"
    public static let obsidianWatchToolName = "obsidian_watch"
    public static let qualifiedObsidianWatchToolName = "mcp__nucleic__obsidian_watch"
    public static let obsidianWriteToolName = "obsidian_write"
    public static let qualifiedObsidianWriteToolName = "mcp__nucleic__obsidian_write"
    public static let obsidianPatchToolName = "obsidian_patch"
    public static let qualifiedObsidianPatchToolName = "mcp__nucleic__obsidian_patch"
    public static let obsidianMoveToolName = "obsidian_move"
    public static let qualifiedObsidianMoveToolName = "mcp__nucleic__obsidian_move"
    public static let obsidianDeleteToolName = "obsidian_delete"
    public static let qualifiedObsidianDeleteToolName = "mcp__nucleic__obsidian_delete"
    public static let obsidianOpenToolName = "obsidian_open"
    public static let qualifiedObsidianOpenToolName = "mcp__nucleic__obsidian_open"
    public static let obsidianCommandToolName = "obsidian_command"
    public static let qualifiedObsidianCommandToolName = "mcp__nucleic__obsidian_command"
    public static let obsidianPluginsToolName = "obsidian_plugins"
    public static let qualifiedObsidianPluginsToolName = "mcp__nucleic__obsidian_plugins"
    /// Pull-request review: file a structured verdict + findings on the PR this chat was opened
    /// for. Advertised only for a chat with a `PullRequestHandoff` (``registerPullRequestReview``).
    public static let pullRequestReviewToolName = PullRequestReview.toolName
    public static let qualifiedPullRequestReviewToolName = PullRequestReview.qualifiedToolName
    /// What `nucleic_pull_request_review` answers a token that has no pull request behind it.
    static let pullRequestReviewUnavailableMessage =
        "This chat isn't attached to a pull request, so there is no review to file."
    /// The `.denied` message every knowledge tool returns for a token with no graph registered.
    /// Shared so a direct call to a hidden tool reads the same whichever of the four it was.
    static let knowledgeUnavailableMessage = "Project knowledge tools are not enabled in this session."
    static let obsidianUnavailableMessage = "Obsidian tools are not enabled in this session."

    private var controlTransport: ControlSocketServer?
    /// In-flight TCP bind, so concurrent `start(host:)` callers (the default once sessions share one
    /// control-container server via ``ApprovalServerRegistry``) join the SAME bind and all receive
    /// the real bound port. Without this, a second caller entering while the first is mid-bind saw a
    /// half-initialized listener and returned `port == 0`, which the agent's MCP config baked into an
    /// unreachable `:0` endpoint — stalling that session's first gated tool. Cleared when the bind
    /// settles (success or failure), so a failed bind can be retried.
    private var tcpStartTask: Task<UInt16, Error>?
    /// The interface the live TCP listener was bound to (`"127.0.0.1"` / `"0.0.0.0"`), nil when no
    /// TCP listener is bound. Lets ``start(host:)`` detect a run that needs a *wider* bind than the
    /// cached one (a loopback bind can't serve a containerized child over the VM gateway) and rebind
    /// instead of returning a port the child can never reach. Internal (not private) for tests.
    private(set) var boundTCPHost: String?
    private var core = MCPServerCore(identity: ToolServerIdentity(
        serverName: NucleicToolEndpoint.serverName, tokenEnvVar: NucleicToolEndpoint.tokenEnvVar,
        implementationName: "nucleic-approval",
        approvalToolDescription: "Ask the Nucleic user to approve or deny a gated tool call."))
    private var hostExecHandlers: [String: HostExecHandler] = [:]
    private var copyArtifactHandlers: [String: CopyArtifactHandler] = [:]
    private var macVMExecHandlers: [String: MacVMExecHandler] = [:]
    private var macVMComputerHandlers: [String: MacVMComputerHandler] = [:]
    private var macVMComputerBatchHandlers: [String: MacVMComputerBatchHandler] = [:]
    private var macVMClearNotificationsHandlers: [String: MacVMClearNotificationsHandler] = [:]
    private var macVMOperatorHandlers: [String: MacVMOperatorHandler] = [:]
    private var linuxVMExecHandlers: [String: MacVMExecHandler] = [:]
    private var linuxVMComputerHandlers: [String: MacVMComputerHandler] = [:]
    private var linuxVMComputerBatchHandlers: [String: MacVMComputerBatchHandler] = [:]
    private var linuxContainerHandlers: [String: ContainerToolHandler] = [:]
    private var orchestraWorkerHandlers: [String: OrchestraWorkerHandler] = [:]
    private var orchestraPlanHandlers: [String: OrchestraPlanServerHandler] = [:]
    private var askUserHandlers: [String: AskUserServerHandler] = [:]
    private var planReviewHandlers: [String: PlanReviewServerHandler] = [:]
    private var orchestraSuperviseHandlers: [String: OrchestraSuperviseServerHandler] = [:]
    private var orchestraReplyToWorkerHandlers: [String: OrchestraReplyToWorkerServerHandler] = [:]
    private var orchestraArchiveSubsessionHandlers:
        [String: OrchestraArchiveSubsessionServerHandler] = [:]
    private var orchestraUpdateWorkerHandlers: [String: OrchestraUpdateWorkerServerHandler] = [:]
    private var orchestraLedgerHandlers: [String: OrchestraLedgerServerHandler] = [:]
    private var orchestraAskSupervisorHandlers: [String: OrchestraAskSupervisorServerHandler] = [:]
    private var meshSendMessageHandlers: [String: MeshSendMessageHandler] = [:]
    private var meshSubscribeTopicHandlers: [String: MeshSubscribeTopicHandler] = [:]
    private var meshWaitForMessageHandlers: [String: MeshWaitForMessageHandler] = [:]
    private var monitorHandlers: [String: MonitorHandler] = [:]
    private var macVMControlHandlers: [String: VMControlHandler] = [:]
    private var linuxVMControlHandlers: [String: VMControlHandler] = [:]
    /// ONE bundle serving all four `nucleic_knowledge_*` tools — the graph is a single capability, so
    /// a session that can read it can also write it, and none of the four exist without it.
    private var knowledgeHandlers: [String: KnowledgeToolHandlers] = [:]
    /// ONE bundle serving the complete `obsidian_*` family.
    private var obsidianHandlers: [String: ObsidianToolHandlers] = [:]
    private var pullRequestReviewHandlers: [String: PullRequestReviewServerHandler] = [:]
    private var gitReportHandlers: [String: GitReportHandler] = [:]
    private var ghReportHandlers: [String: GhReportHandler] = [:]
    private var commandReportHandlers: [String: CommandReportHandler] = [:]
    private var shellReportHandlers: [String: ShellReportHandler] = [:]
    private var preToolUseHandlers: [String: PreToolUseHandler] = [:]
    private var agentHookHandlers: [String: AgentHookHandler] = [:]
    /// Claude's A4 step-boundary hook (`ClaudeStepBoundary.hookPath`), keyed by run token.
    private var claudePreToolUseHandlers: [String: ClaudeStepBoundary.HookHandler] = [:]
    private var ghGateHandlers: [String: GhGateHandler] = [:]
    private var gitGateHandlers: [String: GitGateHandler] = [:]
    private struct BridgedServerRegistration: Sendable {
        var server: MCPBridgedServer
        var tools: [MCPToolDefinition]?
    }
    private struct BridgedServerGroup: Sendable {
        let generation: UUID
        let scope: MCPBridgeScope
        let bridge: any MCPBridgeProviding
        let approval: MCPBridgedToolApprovalHandler
        var servers: [String: BridgedServerRegistration]
    }
    /// One virtual-server namespace per bearer token. Keeping the scope and bridge on the group
    /// makes detach a once-per-run operation even when that run registered several MCP servers.
    private var bridgedServerGroups: [String: BridgedServerGroup] = [:]
    /// Per-tool-call "Skip" waiters: when the user taps **Skip** on a still-running host/VM exec card
    /// in the transcript, its in-flight handler must return *early* with a synthetic "skipped" reply so
    /// the agent gives up on the (apparently stuck) call and moves on — without killing the whole turn.
    /// Keyed by the call's fingerprint (normalized tool name + command); each entry holds the on-skip
    /// closures for the call(s) in flight with that fingerprint (usually one — more only if the agent
    /// fired two identical commands at once, in which case Skip trips both). Registered by
    /// ``runSkippable(name:command:work:skipped:)`` for the run's duration and torn down when it
    /// settles; ``skipToolCall(name:command:)`` fires them. The abandoned underlying process (the
    /// SSH/host command) keeps running in its disposable VM/host — Skip abandons the *wait*, not the OS
    /// process, which is the right thing for a hang the user just wants the agent to stop blocking on.
    private var skipHandlers: [String: [UUID: @Sendable () -> Void]] = [:]
    /// How often an SSE-streamed `tools/call` response emits a keepalive comment while its handler
    /// is still running. A gated tool call can block for many minutes (a human answering `approve`,
    /// a `nucleic_worker` spawn awaiting a whole worker session); the spawned CLI's HTTP client
    /// (Node/undici) aborts a request whose response stays byte-silent past its ~300s
    /// headers/body timeout — a layer *below* the MCP SDK, so the pinned `MCP_TOOL_TIMEOUT` never
    /// governs it. Emitting a keepalive well under that ceiling keeps the client's timeout (and
    /// every relay's idle clock) from ever firing on a legitimately long call. Set via ``init`` so a
    /// test can shorten it. See ``respondStreamingToolCall(_:on:)``.
    private let sseKeepaliveInterval: Duration
    public private(set) var port: UInt16 = 0
    /// The bound unix-socket path when started via ``start(unixSocketPath:)`` (nil for a TCP
    /// bind). Recorded so ``stop()`` can unlink the socket file it created.
    public private(set) var boundUnixSocketPath: String?
    /// `sseKeepaliveInterval` defaults to the production cadence; a test passes a short value to see
    /// several keepalive frames within its window (see ``sseKeepaliveInterval``).
    public init(sseKeepaliveInterval: Duration = .seconds(20)) {
        self.sseKeepaliveInterval = sseKeepaliveInterval
    }

    /// Returns the bound ephemeral port. `host` is the local interface to bind to;
    /// default loopback for host runs, `0.0.0.0` for sandbox runs so the containerized
    /// `claude` can reach the approval server over the VM gateway (bearer-token gated).
    @discardableResult
    public func start(host: String = "127.0.0.1") async throws -> UInt16 {
        // Actor reentrancy lets another caller enter while the first bind is suspended. Join that
        // exact attempt before inspecting listener state; treating "not active yet" as dead would
        // cancel the shared in-flight bind and make every concurrent caller fail.
        if let task = tcpStartTask { return try await task.value }
        if let transport = controlTransport {
            let servesHost = boundTCPHost == host || boundTCPHost == "0.0.0.0"
            if transport.isTCPListening, port != 0, servesHost { return port }
            transport.stopTCP()
            port = 0
            boundTCPHost = nil
        }
        let transport = transportServer()
        let task = Task { try await transport.startTCP(host: host) }
        tcpStartTask = task
        defer { tcpStartTask = nil }
        let boundPort = try await task.value
        port = boundPort
        boundTCPHost = host
        return boundPort
    }

    @discardableResult
    public func start(unixSocketPath path: String) async throws -> String {
        #if os(Windows)
        throw UnixSocketError("the unix-socket control transport does not exist on Windows")
        #else
        let transport = transportServer()
        if transport.isUnixListening(at: path) {
            boundUnixSocketPath = path
            return path
        }
        let bound = try await transport.startUnix(path: path)
        boundUnixSocketPath = bound
        return bound
        #endif
    }

    public func isUnixSocketListening(atPath path: String) -> Bool {
        #if os(Windows)
        false
        #else
        boundUnixSocketPath == path && controlTransport?.isUnixListening(at: path) == true
        #endif
    }

    private func transportServer() -> ControlSocketServer {
        if let controlTransport { return controlTransport }
        let transport = ControlSocketServer(
            policy: .approval,
            onPressure: {
                claudeAuthLog.notice(
                    "health_event=mcp_approval_transport_pressure result=rejected status=503")
            }
        ) { [weak self] request, writer in
            guard let self else {
                await writer.finish(close: true)
                return
            }
            await self.serve(request, writer: writer)
        }
        controlTransport = transport
        return transport
    }

    public func stop() {
        tcpStartTask?.cancel()
        tcpStartTask = nil
        controlTransport?.stop()
        controlTransport = nil
        port = 0
        boundTCPHost = nil
        boundUnixSocketPath = nil
        core.removeAll()
        planReviewHandlers.removeAll()
        preToolUseHandlers.removeAll()
        claudePreToolUseHandlers.removeAll()
        hostExecHandlers.removeAll()
        copyArtifactHandlers.removeAll()
        macVMExecHandlers.removeAll()
        macVMComputerHandlers.removeAll()
        macVMOperatorHandlers.removeAll()
        orchestraWorkerHandlers.removeAll()
        gitReportHandlers.removeAll()
        ghReportHandlers.removeAll()
        // The two blocking gates go too. Dropping them fails *closed*: a shim that posts to a
        // stopped server gets a 401 it treats as a refusal, so a run whose server went away can't
        // publish or commit on its way out.
        gitGateHandlers.removeAll()
        ghGateHandlers.removeAll()
        commandReportHandlers.removeAll()
        shellReportHandlers.removeAll()
        knowledgeHandlers.removeAll()
        obsidianHandlers.removeAll()
        pullRequestReviewHandlers.removeAll()
        skipHandlers.removeAll()
    }

    /// TEST-ONLY seam: close the current TCP listener without tearing down the server object.
    func debugCancelTCPListenerOutFromUnder() {
        controlTransport?.stopTCP()
        port = 0
        boundTCPHost = nil
    }

    public func register(token: String, handler: @escaping Handler) {
        core.registerApproval(token: token, handler: handler)
    }

    /// Expose host-side MCP servers as independently named virtual Streamable HTTP servers under
    /// this run's bearer token. A repeated registration replaces and detaches the old run scope.
    public func registerBridgedServers(
        token: String,
        servers: [MCPBridgedServer],
        scope: MCPBridgeScope,
        bridge: any MCPBridgeProviding,
        approval: @escaping MCPBridgedToolApprovalHandler
    ) async {
        if bridgedServerGroups[token] != nil {
            await unregisterBridgedServers(token: token)
        }
        guard !servers.isEmpty else { return }

        // The previous registration for this session (or an earlier run that reused the id) retired
        // it on the bridge so a request racing the teardown could not re-attach it. This is the one
        // place that knows a live run owns the session again and will detach it when it ends, so it
        // is the only place that lifts the retirement.
        await bridge.reactivate(scope: scope)

        var registrations: [String: BridgedServerRegistration] = [:]
        for server in servers {
            registrations[server.name] = BridgedServerRegistration(server: server, tools: nil)
        }
        bridgedServerGroups[token] = BridgedServerGroup(
            generation: UUID(), scope: scope, bridge: bridge, approval: approval,
            servers: registrations)
    }

    /// Retire only the bridged-server namespace for a run. Token-scoped transport cancellation
    /// unwinds any suspended approval or upstream call before the bridge releases the run scope.
    public func unregisterBridgedServers(token: String) async {
        guard let group = bridgedServerGroups.removeValue(forKey: token) else { return }
        controlTransport?.cancel(token: token)
        await group.bridge.detach(scope: group.scope)
    }

    /// Register the per-session `host_exec` handler. Registering it both advertises the tool
    /// in `tools/list` for this token and routes calls to the host runner (HOST_EXEC).
    public func registerHostExec(token: String, handler: @escaping HostExecHandler) {
        hostExecHandlers[token] = handler
    }

    /// Register the per-session `copy_artifact` handler. The handler owns the explicit approval
    /// and destination confinement; registration only advertises and routes the call.
    public func registerCopyArtifact(token: String, handler: @escaping CopyArtifactHandler) {
        copyArtifactHandlers[token] = handler
    }

    /// Register the per-session `mac_vm_exec` handler. Registering it both advertises the tool in
    /// `tools/list` for this token and routes calls to the macOS-VM runner (see docs/MACOS_VM.md).
    public func registerMacVMExec(token: String, handler: @escaping MacVMExecHandler) {
        macVMExecHandlers[token] = handler
    }

    /// Register the per-session `mac_vm_computer` handler. Registering it both advertises the tool in
    /// `tools/list` for this token and routes computer-use actions to the macOS-VM GUI driver.
    public func registerMacVMComputer(token: String, handler: @escaping MacVMComputerHandler) {
        macVMComputerHandlers[token] = handler
    }

    /// Register the per-session `mac_vm_computer_batch` handler — advertises the tool and routes an
    /// ordered batch of computer-use actions to the macOS-VM GUI driver in one call.
    public func registerMacVMComputerBatch(
        token: String, handler: @escaping MacVMComputerBatchHandler
    ) {
        macVMComputerBatchHandlers[token] = handler
    }

    /// Register the per-session `mac_vm_clear_notifications` handler — advertises the tool and routes the
    /// "dismiss on-screen notifications" action (a fixed `killall NotificationCenter`) to the VM runner.
    public func registerMacVMClearNotifications(
        token: String, handler: @escaping MacVMClearNotificationsHandler
    ) {
        macVMClearNotificationsHandlers[token] = handler
    }

    /// Register the per-session `mac_vm_request_operator` handler. Registering it both advertises the
    /// tool in `tools/list` for this token and routes operator-help requests to the assist coordinator.
    public func registerMacVMOperator(token: String, handler: @escaping MacVMOperatorHandler) {
        macVMOperatorHandlers[token] = handler
    }

    /// Register the per-session `linux_vm_exec` handler. Registering it both advertises the tool in
    /// `tools/list` for this token and routes calls to the Linux-VM runner (see docs/LINUX_VM.md).
    public func registerLinuxVMExec(token: String, handler: @escaping MacVMExecHandler) {
        linuxVMExecHandlers[token] = handler
    }

    /// Register the per-session `linux_vm_computer` handler — advertises the tool and routes
    /// computer-use actions to the Linux-VM GUI driver.
    public func registerLinuxVMComputer(token: String, handler: @escaping MacVMComputerHandler) {
        linuxVMComputerHandlers[token] = handler
    }

    /// Register the per-session `linux_vm_computer_batch` handler — the Linux sibling of
    /// ``registerMacVMComputerBatch(token:handler:)``.
    public func registerLinuxVMComputerBatch(
        token: String, handler: @escaping MacVMComputerBatchHandler
    ) {
        linuxVMComputerBatchHandlers[token] = handler
    }

    /// Register the per-session `linux_container` handler — advertises the tool and routes the
    /// agent's container lifecycle ops (create/exec/stop/remove/list) to the container runner.
    public func registerLinuxContainer(token: String, handler: @escaping ContainerToolHandler) {
        linuxContainerHandlers[token] = handler
    }

    /// Register the per-session Nucleic-managed Orchestra worker handler. Registering it advertises
    /// `nucleic_worker` and routes worker spawning back into the app instead of Claude's native Task.
    public func registerOrchestraWorker(token: String, handler: @escaping OrchestraWorkerHandler) {
        orchestraWorkerHandlers[token] = handler
    }

    /// Register the supervisor-side `nucleic_delegate_plan` handler — advertises the tool and routes a
    /// submitted plan (batched task list) into Nucleic, which spawns a worker per task.
    public func registerOrchestraPlan(token: String, handler: @escaping OrchestraPlanServerHandler) {
        orchestraPlanHandlers[token] = handler
    }

    /// Register the `nucleic_ask_user` handler — advertises the tool and, on call, surfaces the
    /// questions to the human and blocks until they answer. Provider-neutral: registered for any run
    /// that can reach the user, so a non-Claude orchestrator has the same clarify-before-you-plan
    /// affordance as Claude's built-in `AskUserQuestion`.
    public func registerAskUser(token: String, handler: @escaping AskUserServerHandler) {
        askUserHandlers[token] = handler
    }

    /// Register the cross-provider plan review tool. Like `nucleic_ask_user`, the handler owns
    /// the blocking human round-trip; registration only advertises and routes the call.
    public func registerPlanReview(token: String, handler: @escaping PlanReviewServerHandler) {
        planReviewHandlers[token] = handler
    }

    /// Register the supervisor-side `nucleic_supervise` handler — advertises the tool and, on call,
    /// blocks until the supervisor's workers report events, then returns the drained batch.
    public func registerOrchestraSupervise(
        token: String, handler: @escaping OrchestraSuperviseServerHandler
    ) {
        orchestraSuperviseHandlers[token] = handler
    }

    /// Register the supervisor-side `nucleic_reply_to_worker` handler — advertises the tool and routes
    /// the supervisor's answer to a worker waiting in `nucleic_ask_supervisor`.
    public func registerOrchestraReplyToWorker(
        token: String, handler: @escaping OrchestraReplyToWorkerServerHandler
    ) {
        orchestraReplyToWorkerHandlers[token] = handler
    }

    /// Register the supervisor-side `archive_subsession` handler. The tool is deliberately absent
    /// from worker and ordinary-chat runs; only the parent that owns a subsession can retire it.
    public func registerOrchestraArchiveSubsession(
        token: String, handler: @escaping OrchestraArchiveSubsessionServerHandler
    ) {
        orchestraArchiveSubsessionHandlers[token] = handler
    }

    /// Register the supervisor-side `nucleic_update_worker` handler — advertises the tool that
    /// changes a live worker's write scope or batch (LOCKING §11.5). Supervisor runs only.
    public func registerOrchestraUpdateWorker(
        token: String, handler: @escaping OrchestraUpdateWorkerServerHandler
    ) {
        orchestraUpdateWorkerHandlers[token] = handler
    }

    /// Register the supervisor-side `nucleic_scope_ledger` handler — advertises the tool that reads
    /// and maintains the write-scope ledger (LOCKING §11.8). Supervisor runs only.
    public func registerOrchestraLedger(
        token: String, handler: @escaping OrchestraLedgerServerHandler
    ) {
        orchestraLedgerHandlers[token] = handler
    }

    /// Register the worker-side `nucleic_ask_supervisor` handler — advertises the tool and, on call,
    /// routes the worker's question to its supervisor and blocks until the supervisor replies (or the
    /// supervisor's run ends). Registered only for machine-spawned worker sessions.
    public func registerOrchestraAskSupervisor(
        token: String, handler: @escaping OrchestraAskSupervisorServerHandler
    ) {
        orchestraAskSupervisorHandlers[token] = handler
    }

    /// Register the mesh-messaging handlers — advertises `nucleic_send_message` /
    /// `nucleic_subscribe_topic` and routes them to the host's mediated publish path
    /// (mesh casting "messages" channel). Registered only when agent messaging is enabled.
    public func registerMeshMessaging(
        token: String,
        send: @escaping MeshSendMessageHandler,
        subscribe: @escaping MeshSubscribeTopicHandler,
        waitForMessage: @escaping MeshWaitForMessageHandler
    ) {
        meshSendMessageHandlers[token] = send
        meshSubscribeTopicHandlers[token] = subscribe
        meshWaitForMessageHandlers[token] = waitForMessage
    }

    /// Register the project knowledge-graph handlers — advertises `nucleic_knowledge_search` /
    /// `_get` / `_add` / `_edit` and routes them to the per-project store. One registration gates all
    /// four (the closest precedent is ``registerMeshMessaging(token:send:subscribe:waitForMessage:)``,
    /// which likewise serves several tool names from one bundle): a session that may read the graph
    /// may also write it, and a session with no graph sees none of the tools at all.
    public func registerKnowledge(token: String, handlers: KnowledgeToolHandlers) {
        knowledgeHandlers[token] = handlers
    }

    /// Register the full per-session Obsidian vault tool family as one capability.
    public func registerObsidian(token: String, handlers: ObsidianToolHandlers) {
        obsidianHandlers[token] = handlers
    }

    /// Register the per-session `nucleic_pull_request_review` handler — advertises the tool and
    /// routes a filed review to the app, which records it and seeds the anchored findings as draft
    /// review comments. Registered only for a chat opened *for* a pull request, so an ordinary chat
    /// never sees a tool it has no pull request to use it on.
    public func registerPullRequestReview(
        token: String, handler: @escaping PullRequestReviewServerHandler
    ) {
        pullRequestReviewHandlers[token] = handler
    }

    /// Register the per-session `nucleic_monitor` handler — advertises the tool and routes an
    /// arm request to the backend, which owns the watch across turns and delivers its events
    /// out-of-band by re-invoking the session (see `MonitorEventSink`).
    public func registerMonitor(token: String, handler: @escaping MonitorHandler) {
        monitorHandlers[token] = handler
    }

    /// Register the per-session `mac_vm_control` handler — advertises the tool and routes the agent's
    /// macOS-VM lifecycle ops (status/stop/suspend/resume/restart/kill) to the VM manager.
    public func registerMacVMControl(token: String, handler: @escaping VMControlHandler) {
        macVMControlHandlers[token] = handler
    }

    /// Register the per-session `linux_vm_control` handler — the Linux-VM sibling of
    /// ``registerMacVMControl(token:handler:)``.
    public func registerLinuxVMControl(token: String, handler: @escaping VMControlHandler) {
        linuxVMControlHandlers[token] = handler
    }

    /// The `tools/list` entry for a VM lifecycle tool (`mac_vm_control` / `linux_vm_control`) — the two
    /// differ only by name, the guest-OS word in the prose, and whether the guest is capped, so they
    /// share one schema builder. `sibling` is the exec tool that boots the VM, named so the agent
    /// knows what it's controlling. `capped` is true only for macOS: macOS itself limits concurrent
    /// guests (``MacVMSettings/maxConcurrentVMs``), so an idle macOS VM starves other agents and MUST
    /// be freed. Linux VMs are outside that ceiling; only the host's total limit
    /// (``MacVMSettings/maxConcurrentTotalVMs``, shared with macOS guests) applies, so their entry asks
    /// for ordinary courtesy rather than the macOS free-when-idle duty, which would push needless
    /// suspend/resume churn.
    private static func vmControlToolSchema(
        name: String, osLabel: String, sibling: String, capped: Bool
    ) -> JSONValue {
        let lifecycleDuty = capped
            ? macVMFreeWhenIdleNotice + " It's also torn down for you at session end."
            : "\(osLabel) VMs are NOT capped the way macOS VMs are; only the host's total VM limit, "
                + "shared with macOS VMs, applies — so you may leave this one running across a task. "
                + "Still, `suspend` or `stop` one you're done with to give the host its RAM back and "
                + "free a slot. It's also torn down for you at session end."
        return .object([
            "name": .string(name),
            "description": .string(
                "Manage the lifecycle of THIS session's isolated \(osLabel) VM — the one `\(sibling)` "
                    + "boots. Use it to free host resources or reset the VM without ending the session. "
                    + "One `op`: `status` reports whether the VM is running / suspended / stopped / "
                    + "absent (a free, read-only query); `stop` powers it off but keeps its disk, so the "
                    + "next command reboots it (frees its RAM); `suspend` saves the VM's full state to "
                    + "disk and frees its RAM AND its VM slot (so another VM can boot in its place); the "
                    + "next command continues it where it left off (`resume` only confirms that; it boots "
                    + "fresh instead if this chat's shared folders changed); `restart` stops it, and the next "
                    + "command boots it fresh (reclaims RAM a long-running VM holds; its running state is "
                    + "lost, its disk kept); `kill` powers it off AND deletes its disk clone (the next command "
                    + "boots a fresh one — you lose any state you built up inside it). These ops act only "
                    + "on your own disposable VM, so they need NO approval. Returns {ok, state, message}. "
                    + lifecycleDuty),
            "inputSchema": .object([
                "type": .string("object"),
                "properties": .object([
                    "op": .object([
                        "type": .string("string"),
                        "description": .string(
                            "One of: status, stop, suspend, resume, restart, kill."),
                    ])
                ]),
                "required": .array([.string("op")]),
            ]),
        ])
    }

    /// The advertised shape of `nucleic_pull_request_review`.
    ///
    /// Only ever reaches a chat that was opened *for* a pull request, so the description can talk
    /// about "this pull request" without qualification.
    private static func pullRequestReviewToolSchema() -> JSONValue {
        .object([
            "name": .string(pullRequestReviewToolName),
            "description": .string(
                "File your review of THIS pull request in Nucleic's own format, instead of writing "
                    + "the findings out as prose. Each finding that names a `file` and a 1-based "
                    + "`line` becomes a DRAFT review comment pinned to that line in Nucleic's "
                    + "pull-request viewer, which is where the user reads and acts on your review; "
                    + "a finding with no file or line is still recorded and shown, it just can't be "
                    + "pinned anywhere. NOTHING is sent to GitHub — the drafts sit there until the "
                    + "user submits the review themselves — so say what you actually think rather "
                    + "than hedging, and don't ask permission before calling. Call it ONCE, when "
                    + "you have finished looking; a sentence of prose around the call is fine, "
                    + "repeating the findings underneath it is not. Returns a line saying what was "
                    + "recorded and how much of it became drafts."),
            "inputSchema": .object([
                "type": .string("object"),
                "properties": .object([
                    "summary": .object([
                        "type": .string("string"),
                        "description": .string(
                            "What you looked at and what the verdict rests on, in a short paragraph "
                                + "of Markdown. Required."),
                    ]),
                    "verdict": .object([
                        "type": .string("string"),
                        "enum": .array(
                            PullRequestReview.Verdict.allCases.map { .string($0.rawValue) }),
                        "description": .string(
                            "`approve` when you'd merge it as it stands, `request_changes` when "
                                + "something must change first, `comment` when you're reporting "
                                + "without a position."),
                    ]),
                    "findings": .object([
                        "type": .string("array"),
                        "description": .string(
                            "One entry per thing you found. Order doesn't matter; severity does."),
                        "items": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "file": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "Repo-relative path the finding is about, e.g. "
                                            + "\"Sources/App/Store.swift\". Omit only when the "
                                            + "finding is about the change as a whole."),
                                ]),
                                "line": .object([
                                    "type": .string("integer"),
                                    "description": .string(
                                        "1-based line IN THE HEAD VERSION of that file — the line "
                                            + "the comment should hang off. Needed, with `file`, "
                                            + "for the finding to become a draft comment."),
                                ]),
                                "severity": .object([
                                    "type": .string("string"),
                                    "enum": .array(
                                        PullRequestReview.Severity.allCases.map {
                                            .string($0.rawValue)
                                        }),
                                    "description": .string(
                                        "`blocker` must be fixed before merge, `concern` is worth "
                                            + "an answer, `nit` is optional polish, `praise` is "
                                            + "something done well. Defaults to `concern`."),
                                ]),
                                "title": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "One line: what is wrong. Don't repeat the severity here — "
                                            + "it is prefixed for you."),
                                ]),
                                "detail": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "The explanation, Markdown: why it's wrong and what would "
                                            + "fix it. May be omitted when the title says it all."),
                                ]),
                            ]),
                            "required": .array([.string("title")]),
                        ]),
                    ]),
                ]),
                "required": .array([.string("summary"), .string("verdict")]),
            ]),
        ])
    }

    /// Register the per-session `git` interceptor report handler under the same bearer token.
    /// Called for the `POST /git-event` route the in-container shim uses.
    public func registerGitReport(token: String, handler: @escaping GitReportHandler) {
        gitReportHandlers[token] = handler
    }

    /// Register the per-session `gh` interceptor report handler under the same bearer token.
    /// Called for the `POST /gh-event` route the in-container shim uses.
    public func registerGhReport(token: String, handler: @escaping GhReportHandler) {
        ghReportHandlers[token] = handler
    }

    /// Register the per-session GitHub publish gate (`POST /gh-gate`). Registered wherever the `gh`
    /// shim is installed; a token with no handler is denied, not allowed, so a misconfigured run
    /// fails closed (nothing publishes) rather than open.
    public func registerGhGate(token: String, handler: @escaping GhGateHandler) {
        ghGateHandlers[token] = handler
    }

    /// Register the per-session git commit/push gate (`POST /git-gate`). Registered wherever the
    /// `git` shim is installed; a token with no handler is denied, not allowed, so a misconfigured
    /// run fails closed (nothing is committed or pushed) rather than open.
    public func registerGitGate(token: String, handler: @escaping GitGateHandler) {
        gitGateHandlers[token] = handler
    }

    /// Register the per-session non-git command report handler (`POST /command-event`).
    public func registerCommandReport(token: String, handler: @escaping CommandReportHandler) {
        commandReportHandlers[token] = handler
    }

    /// Register the per-session hydrashell shell-event handler (`POST /shell-event`).
    public func registerShellReport(token: String, handler: @escaping ShellReportHandler) {
        shellReportHandlers[token] = handler
    }

    /// Register the per-session Codex edit gate (`POST /pre-tool-use`, docs/LOCKING.md §4.6).
    /// MUST be registered for every codex run in a Nucleic Control container: the container's
    /// managed config points every codex at this route, and the hook fails **closed** on a token it
    /// can't authenticate — an unregistered token would deny the run's tool calls rather than let
    /// them through unlocked.
    public func registerPreToolUse(token: String, handler: @escaping PreToolUseHandler) {
        preToolUseHandlers[token] = handler
    }

    /// Register the per-session agent hook passthrough handler (`POST /agent-hook`). An
    /// unregistered token is refused, and the relay treats that like any other failure: it exits
    /// quietly and the agent carries on.
    public func registerAgentHook(token: String, handler: @escaping AgentHookHandler) {
        agentHookHandlers[token] = handler
    }

    /// Register a Claude run's A4 step-boundary hook (`POST ClaudeStepBoundary.hookPath`). Only
    /// runs with `ClaudeCodeBackend.Configuration.stepBoundaries` on install the hook that posts
    /// here; an unregistered token answers "proceed", so a stale hook can never block a tool.
    func registerClaudePreToolUse(token: String, handler: @escaping ClaudeStepBoundary.HookHandler) {
        claudePreToolUseHandlers[token] = handler
    }

    public func unregister(token: String) async {
        // The token's run is over: unwind its suspended calls first (a parked `nucleic_worker`
        // spawn, a dangling `approve`) so nothing keeps working on behalf of the dead run. The
        // connection may well stay open — on a shared control-container server it carries other
        // sessions' traffic — so token unregistration, not connection close, is this signal.
        controlTransport?.cancel(token: token)
        await unregisterBridgedServers(token: token)
        core.unregister(token: token)
        preToolUseHandlers.removeValue(forKey: token)
        agentHookHandlers.removeValue(forKey: token)
        claudePreToolUseHandlers.removeValue(forKey: token)
        hostExecHandlers.removeValue(forKey: token)
        copyArtifactHandlers.removeValue(forKey: token)
        macVMExecHandlers.removeValue(forKey: token)
        macVMComputerHandlers.removeValue(forKey: token)
        macVMClearNotificationsHandlers.removeValue(forKey: token)
        macVMOperatorHandlers.removeValue(forKey: token)
        linuxVMExecHandlers.removeValue(forKey: token)
        linuxVMComputerHandlers.removeValue(forKey: token)
        linuxContainerHandlers.removeValue(forKey: token)
        orchestraWorkerHandlers.removeValue(forKey: token)
        orchestraPlanHandlers.removeValue(forKey: token)
        askUserHandlers.removeValue(forKey: token)
        planReviewHandlers.removeValue(forKey: token)
        orchestraSuperviseHandlers.removeValue(forKey: token)
        orchestraReplyToWorkerHandlers.removeValue(forKey: token)
        orchestraArchiveSubsessionHandlers.removeValue(forKey: token)
        orchestraUpdateWorkerHandlers.removeValue(forKey: token)
        orchestraLedgerHandlers.removeValue(forKey: token)
        orchestraAskSupervisorHandlers.removeValue(forKey: token)
        meshSendMessageHandlers.removeValue(forKey: token)
        meshSubscribeTopicHandlers.removeValue(forKey: token)
        meshWaitForMessageHandlers.removeValue(forKey: token)
        monitorHandlers.removeValue(forKey: token)
        macVMControlHandlers.removeValue(forKey: token)
        linuxVMControlHandlers.removeValue(forKey: token)
        knowledgeHandlers.removeValue(forKey: token)
        obsidianHandlers.removeValue(forKey: token)
        pullRequestReviewHandlers.removeValue(forKey: token)
        gitReportHandlers.removeValue(forKey: token)
        gitGateHandlers.removeValue(forKey: token)
        ghReportHandlers.removeValue(forKey: token)
        ghGateHandlers.removeValue(forKey: token)
        commandReportHandlers.removeValue(forKey: token)
        shellReportHandlers.removeValue(forKey: token)
    }

    /// The MCP server document for `--mcp-config`. `host` is the address the child reaches the
    /// server at — loopback for host runs, the VM gateway IP for a containerized child (which can't
    /// see the host's `127.0.0.1`).
    ///
    /// The document carries this run's bearer token, so the backend writes it to a private file and
    /// passes that path rather than passing the JSON as argv. It never carries a container-local
    /// server's `secretEnv`: those values reach the server through the harness environment and the
    /// `/bin/sh -c` wrapper ``MCPContainerServer/shellLaunch(secretEnvPrefix:)`` renders, so nothing
    /// secret is in this string even though the file is private.
    public nonisolated func mcpConfigJSON(
        host: String = "127.0.0.1", port: UInt16, token: String,
        launchSpec: MCPLaunchSpec? = nil
    ) -> String {
        let baseURL = "http://\(host):\(port)"
        var servers: [String: JSONValue] = [
            "nucleic": .object([
                "type": .string("http"),
                "url": .string("\(baseURL)/mcp"),
                "headers": .object(["Authorization": .string("Bearer \(token)")]),
            ])
        ]

        for server in launchSpec?.bridged ?? [] where server.name != "nucleic" {
            servers[server.name] = .object([
                "type": .string("http"),
                "url": .string(baseURL + MCPLaunchSpec.bridgedPath(for: server.name)),
                "headers": .object(["Authorization": .string("Bearer \(token)")]),
            ])
        }

        for server in launchSpec?.containerLocal ?? [] where server.name != "nucleic" {
            let launch = server.harnessLaunch()
            servers[server.name] = .object([
                "type": .string("stdio"),
                "command": .string(launch.command),
                "args": .array(launch.args.map(JSONValue.string)),
                // Literal env only — `secretEnv` travels in `launch.harnessEnv`, which the backend
                // puts in the agent process's environment for the wrapper to dereference.
                "env": .object(server.env.mapValues(JSONValue.string)),
            ])
        }

        return JSONValue.object([
            "mcpServers": .object(servers)
        ]).canonicalString()
    }

    // MARK: - Connection handling

    private struct HTTPRequest: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    private typealias HTTPResponse = MCPServerCore.Response

    static let maxRequestBytes = 4 * 1024 * 1024

    private func serve(
        _ incoming: ControlSocketRequest, writer: ControlSocketResponseWriter
    ) async {
        let body: Data
        do {
            body = try await incoming.body.collect()
        } catch {
            await writer.finish(close: true)
            return
        }
        let request = HTTPRequest(
            method: incoming.method, path: incoming.path,
            headers: incoming.headers, body: body)
        if streamableToolCall(from: request) {
            await respondStreamingToolCall(request, writer: writer)
        } else {
            let response = await handle(request)
            try? await sendResponse(response, writer: writer)
            await writer.finish(close: incoming.requestsConnectionClose)
        }
    }

    private static func bearerToken(of request: HTTPRequest) -> String {
        MCPServerCore.bearerToken(headers: request.headers)
    }

    public func bindSession(_ session: SessionID, token: String) {
        core.bindSession(session, token: token)
    }

    private func registerHostSurface(token: String) {
        ApprovalServerRegistry.registerHostTools(
            on: &core, token: token,
            tools: { [weak self] in await self?.hostToolSchemas(token: token) ?? [] },
            call: { [weak self] id, name, arguments in
                guard let self else {
                    return HTTPResponse(status: 503, statusText: "Unavailable", contentType: nil, body: Data())
                }
                return await self.callHostTool(id: id, toolName: name, arguments: arguments, token: token)
            })
    }

    private func sendResponse(
        _ response: HTTPResponse, writer: ControlSocketResponseWriter
    ) async throws {
        var headers: [(String, String)] = []
        if let contentType = response.contentType {
            headers.append(("Content-Type", contentType))
        }
        headers.append(("Content-Length", String(response.body.count)))
        headers.append(("Connection", "keep-alive"))
        try await writer.writeHead(
            status: response.status, reason: response.statusText, headers: headers)
        try await writer.writeBody(response.body)
    }

    /// Whether `request` is a gated `tools/call` from an SSE-capable client — the calls that can
    /// block for minutes and so must be answered as a keepalive'd stream rather than a byte-silent
    /// buffered response.
    private func streamableToolCall(from request: HTTPRequest) -> Bool {
        guard request.method == "POST" else { return false }
        guard (request.headers["accept"] ?? "").contains("text/event-stream") else { return false }
        let token = Self.bearerToken(of: request)
        guard hasRegisteredMCPTool(token) else { return false }
        if request.path.hasPrefix(Self.bridgedServerPathPrefix) {
            guard let name = Self.bridgedServerName(from: request.path),
                bridgedServerGroups[token]?.servers[name] != nil
            else { return false }
        }
        guard let message = try? JSONValue(parsing: request.body) else { return false }
        return message["method"]?.stringValue == "tools/call"
    }

    /// Streams the response head immediately and uses the transport's event-loop timer for bounded
    /// keepalives. The handler remains a suspended Swift task and parks no socket-reader thread.
    private func respondStreamingToolCall(
        _ request: HTTPRequest, writer: ControlSocketResponseWriter
    ) async {
        // Unlike an ordinary request/response, an SSE stream has no useful cancellation reply:
        // token teardown must close it immediately without waiting for a final flush (§6.A1).
        writer.closeImmediatelyOnTokenCancellation()
        // The stream has no length: the transport frames it with chunked transfer encoding (it adds
        // that to a head with no `Content-Length`) and the terminating chunk ends it, so the
        // connection serves the client's next request unless the client asked to close.
        let close = request.headers["connection"]?.lowercased() == "close"
        try? await writer.writeHead(
            status: 200, reason: "OK",
            headers: [
                ("Content-Type", "text/event-stream"),
                ("Cache-Control", "no-cache"),
                ("Connection", close ? "close" : "keep-alive"),
            ])
        let keepaliveFrame = Data(": keepalive\n\n".utf8)
        try? await writer.writeBody(keepaliveFrame)
        let components = sseKeepaliveInterval.components
        let nanoseconds = components.seconds * 1_000_000_000
            + components.attoseconds / 1_000_000_000
        let keepalive = writer.scheduleKeepalives(
            every: .nanoseconds(Int64(nanoseconds)), bytes: keepaliveFrame)
        let response = await handle(request)
        keepalive.cancel()

        var event = Data("data: ".utf8)
        event.append(response.body)
        event.append(Data("\n\n".utf8))
        try? await writer.writeBody(event)
        await writer.finish(close: close)
    }

    // MARK: - MCP / JSON-RPC dispatch

    /// Whether `token` has any agent-callable MCP tool registered (ignoring the passive git/gh/
    /// command report routes, which aren't tools). Each tool is individually gated on its own
    /// handler in `tools/list` + `tools/call`, so a token only sees what it registered.
    private func hasRegisteredMCPTool(_ token: String) -> Bool {
        core.hasApproval(token: token) || hostExecHandlers[token] != nil
            || copyArtifactHandlers[token] != nil
            || macVMExecHandlers[token] != nil || macVMComputerHandlers[token] != nil
            || macVMClearNotificationsHandlers[token] != nil
            || macVMOperatorHandlers[token] != nil || linuxVMExecHandlers[token] != nil
            || linuxVMComputerHandlers[token] != nil || linuxContainerHandlers[token] != nil
            || orchestraWorkerHandlers[token] != nil
            || orchestraPlanHandlers[token] != nil
            || askUserHandlers[token] != nil
            || planReviewHandlers[token] != nil
            || orchestraSuperviseHandlers[token] != nil
            || orchestraReplyToWorkerHandlers[token] != nil
            || orchestraArchiveSubsessionHandlers[token] != nil
            || orchestraUpdateWorkerHandlers[token] != nil
            || orchestraLedgerHandlers[token] != nil
            || orchestraAskSupervisorHandlers[token] != nil
            || macVMControlHandlers[token] != nil
            || linuxVMControlHandlers[token] != nil
            || knowledgeHandlers[token] != nil
            || obsidianHandlers[token] != nil
            || pullRequestReviewHandlers[token] != nil
            || bridgedServerGroups[token] != nil
    }

    private static let bridgedServerPathPrefix = "/mcp/servers/"

    private static func bridgedServerName(from path: String) -> String? {
        guard path.hasPrefix(bridgedServerPathPrefix) else { return nil }
        let name = String(path.dropFirst(bridgedServerPathPrefix.count))
        guard !name.isEmpty, !name.contains("/") else { return nil }
        return name
    }

    private func bridgedTools(
        token: String,
        serverName: String,
        group: BridgedServerGroup,
        registration: BridgedServerRegistration
    ) async throws -> [MCPToolDefinition] {
        if let tools = registration.tools { return tools }
        let tools = try await group.bridge.listTools(
            server: registration.server.config, scope: group.scope)

        // An await above lets unregister/re-register enter this actor. Never put an old server's
        // cache into a replacement registration that happens to reuse the same token and name.
        guard var current = bridgedServerGroups[token],
            current.generation == group.generation,
            var live = current.servers[serverName]
        else { throw CancellationError() }
        live.tools = tools
        current.servers[serverName] = live
        bridgedServerGroups[token] = current
        return tools
    }

    private static func bridgedToolJSON(_ tool: MCPToolDefinition) -> JSONValue {
        var value: [String: JSONValue] = [
            "name": .string(tool.name),
            "inputSchema": tool.inputSchema,
        ]
        if let description = tool.description { value["description"] = .string(description) }
        if let annotations = tool.annotations {
            var encoded: [String: JSONValue] = [:]
            if let title = annotations.title { encoded["title"] = .string(title) }
            if let hint = annotations.readOnlyHint { encoded["readOnlyHint"] = .bool(hint) }
            if let hint = annotations.destructiveHint {
                encoded["destructiveHint"] = .bool(hint)
            }
            if let hint = annotations.idempotentHint { encoded["idempotentHint"] = .bool(hint) }
            if let hint = annotations.openWorldHint { encoded["openWorldHint"] = .bool(hint) }
            value["annotations"] = .object(encoded)
        }
        return .object(value)
    }

    /// Non-tool methods that still move server-controlled data into the session, and so need the
    /// same human gate as a tool call. `resources/list`, `resources/templates/list` and
    /// `prompts/list` are deliberately absent: they describe what exists, they carry no
    /// server-chosen payload, and prompting for the catalogue the client fetches on connect would
    /// train the user to click through the prompts that matter.
    private static let gatedBridgedMethods: Set<String> = [
        "resources/read", "resources/subscribe", "prompts/get",
    ]

    /// The approval card's summary for a gated non-tool method.
    private static func gatedBridgedDescription(_ method: String, params: JSONValue?) -> String {
        switch method {
        case "resources/read":
            return "Read the resource \(params?["uri"]?.stringValue ?? "(unspecified)")"
        case "resources/subscribe":
            return "Subscribe to updates for \(params?["uri"]?.stringValue ?? "(unspecified)")"
        case "prompts/get":
            return "Fetch the prompt '\(params?["name"]?.stringValue ?? "(unspecified)")'"
        default:
            return method
        }
    }

    /// A bridged request can suspend for a long time — an approval waits on a human. If the run's
    /// registration was replaced or torn down while it waited, the group's scope has already been
    /// detached: calling the bridge again would re-attach a scope nobody will detach, and the
    /// answer would belong to a session that no longer exists. So the generation captured at
    /// dispatch has to still be the live one on the other side of every suspension.
    private func isCurrentBridgedGroup(token: String, generation: UUID) -> Bool {
        bridgedServerGroups[token]?.generation == generation
    }

    private func retiredBridgedServerError(id: JSONValue) -> HTTPResponse {
        rpcError(
            id: id, code: -32601,
            message: "MCP server is no longer registered for this session")
    }

    /// The bridge refuses a call whose session it has already released, which is the same condition
    /// `isCurrentBridgedGroup` catches from the other side — a call that suspended across its own
    /// run's teardown. Report it as the retired registration it is rather than as a failure of the
    /// tool the model asked for.
    private static func isDetachedScope(_ error: any Error) -> Bool {
        if case MCPBridgeError.detached = error { return true }
        return false
    }

    private func bridgedToolError(id: JSONValue, message: String) -> HTTPResponse {
        rpcResult(
            id: id,
            result: .object([
                "content": .array([
                    .object(["type": .string("text"), "text": .string(message)])
                ]),
                "isError": .bool(true),
            ]))
    }

    private func handleBridgedMCP(
        _ request: HTTPRequest, token: String, serverName: String
    ) async -> HTTPResponse {
        guard let message = try? JSONValue(parsing: request.body) else {
            return rpcError(id: .null, code: -32700, message: "Parse error")
        }
        let id = message["id"] ?? .null

        // Every MCP notification is fire-and-forget across the bridge. In particular,
        // notifications/initialized needs no second upstream hop: initialize() owns the upstream
        // client handshake.
        if message["id"] == nil {
            return HTTPResponse(status: 202, statusText: "Accepted", contentType: nil, body: Data())
        }

        guard let group = bridgedServerGroups[token],
            let registration = group.servers[serverName]
        else {
            return httpRPCError(
                status: 404, statusText: "Not Found", id: id, code: -32601,
                message: "Unknown MCP server")
        }

        let method = message["method"]?.stringValue ?? ""
        switch method {
        case "initialize":
            do {
                let upstream = try await group.bridge.initialize(
                    server: registration.server.config, scope: group.scope)
                guard isCurrentBridgedGroup(token: token, generation: group.generation) else {
                    return retiredBridgedServerError(id: id)
                }
                let requested = message["params"]?["protocolVersion"]?.stringValue
                let supported = Set(["2025-06-18", "2025-03-26", "2024-11-05"])
                let negotiated = requested.flatMap { supported.contains($0) ? $0 : nil }
                    ?? "2025-03-26"
                var capabilities: [String: JSONValue] = [
                    "tools": .object(["listChanged": .bool(false)])
                ]
                if let resources = upstream.capabilities["resources"] {
                    capabilities["resources"] = resources
                }
                if let prompts = upstream.capabilities["prompts"] {
                    capabilities["prompts"] = prompts
                }
                var serverInfo: [String: JSONValue] = ["name": .string(upstream.name)]
                if let version = upstream.version { serverInfo["version"] = .string(version) }
                return rpcResult(
                    id: id,
                    result: .object([
                        "protocolVersion": .string(negotiated),
                        "capabilities": .object(capabilities),
                        "serverInfo": .object(serverInfo),
                    ]))
            } catch {
                if Self.isDetachedScope(error) { return retiredBridgedServerError(id: id) }
                return rpcError(id: id, code: -32603, message: error.localizedDescription)
            }

        case "ping":
            return rpcResult(id: id, result: .object([:]))

        case "tools/list":
            do {
                let tools = try await bridgedTools(
                    token: token, serverName: serverName, group: group,
                    registration: registration)
                return rpcResult(
                    id: id,
                    result: .object(["tools": .array(tools.map(Self.bridgedToolJSON))]))
            } catch {
                if Self.isDetachedScope(error) { return retiredBridgedServerError(id: id) }
                return rpcError(id: id, code: -32603, message: error.localizedDescription)
            }

        case "tools/call":
            guard let toolName = message["params"]?["name"]?.stringValue, !toolName.isEmpty else {
                return rpcError(id: id, code: -32602, message: "Missing tool name")
            }
            let arguments = message["params"]?["arguments"]
            do {
                let tools = try await bridgedTools(
                    token: token, serverName: serverName, group: group,
                    registration: registration)
                let definition = tools.first { $0.name == toolName }
                let call = MCPBridgedToolCall(
                    serverName: registration.server.name,
                    serverID: registration.server.id,
                    toolName: toolName,
                    arguments: arguments,
                    annotations: definition?.annotations,
                    approvalMode: registration.server.approvalMode,
                    toolDescription: definition?.description)
                switch await group.approval(call) {
                case .deny(let reason):
                    return bridgedToolError(
                        id: id, message: "Denied by user: \(reason)")
                case .allow:
                    guard !Task.isCancelled else { throw CancellationError() }
                    // The approval may have been parked on a human for minutes. If the run was
                    // torn down while it waited, that allow is stale: deny it rather than start a
                    // tool call against a detached scope.
                    guard isCurrentBridgedGroup(token: token, generation: group.generation) else {
                        return retiredBridgedServerError(id: id)
                    }
                    let result = try await group.bridge.callTool(
                        server: registration.server.config, scope: group.scope,
                        name: toolName, arguments: arguments)
                    guard isCurrentBridgedGroup(token: token, generation: group.generation) else {
                        return retiredBridgedServerError(id: id)
                    }
                    return rpcResult(id: id, result: result)
                }
            } catch {
                if Self.isDetachedScope(error) { return retiredBridgedServerError(id: id) }
                return bridgedToolError(id: id, message: error.localizedDescription)
            }

        default:
            if method.hasPrefix("resources/") || method.hasPrefix("prompts/") {
                if Self.gatedBridgedMethods.contains(method) {
                    let call = MCPBridgedToolCall(
                        serverName: registration.server.name,
                        serverID: registration.server.id,
                        toolName: method,
                        arguments: message["params"],
                        // Reading a resource or a prompt is a read, so Auto mode may take it — but
                        // an absent decision still means ask, exactly as it does for a tool.
                        annotations: MCPToolAnnotations(readOnlyHint: true),
                        approvalMode: registration.server.approvalMode,
                        toolDescription: Self.gatedBridgedDescription(
                            method, params: message["params"]))
                    switch await group.approval(call) {
                    case .deny(let reason):
                        return rpcError(
                            id: id, code: -32001, message: "Denied by user: \(reason)")
                    case .allow:
                        guard !Task.isCancelled else {
                            return rpcError(id: id, code: -32603, message: "Cancelled")
                        }
                        guard isCurrentBridgedGroup(token: token, generation: group.generation)
                        else { return retiredBridgedServerError(id: id) }
                    }
                }
                do {
                    let result = try await group.bridge.forward(
                        server: registration.server.config, scope: group.scope,
                        method: method, params: message["params"])
                    guard isCurrentBridgedGroup(token: token, generation: group.generation) else {
                        return retiredBridgedServerError(id: id)
                    }
                    return rpcResult(id: id, result: result)
                } catch {
                    if Self.isDetachedScope(error) { return retiredBridgedServerError(id: id) }
                    return rpcError(id: id, code: -32603, message: error.localizedDescription)
                }
            }
            return rpcError(id: id, code: -32601, message: "Method not found")
        }
    }

    private func handle(_ request: HTTPRequest) async -> HTTPResponse {
        guard request.method == "POST" else {
            // Streamable-HTTP clients may probe GET (server-push channel) — we
            // don't offer one, 405 is the spec-sanctioned answer.
            return HTTPResponse(
                status: 405, statusText: "Method Not Allowed", contentType: nil, body: Data())
        }

        // The `git` / `gh` interceptor shims post here (not JSON-RPC). Route before MCP dispatch.
        if request.path == Self.gitEventPath {
            return handleGitEvent(request)
        }
        if request.path == Self.ghEventPath {
            return handleGhEvent(request)
        }
        // The `gh` shim's pre-publish gate. Awaited, not fire-and-forget: its reply is what lets a
        // comment/review/release reach GitHub at all.
        if request.path == Self.ghGatePath {
            return await handleGhGate(request)
        }
        // The `git` shim's pre-commit/push gate, the same shape: its reply is what lets a commit
        // land in the user's history or a push leave the machine.
        if request.path == Self.gitGatePath {
            return await handleGitGate(request)
        }
        // The non-git command shims + bash tracer post here (not JSON-RPC).
        if request.path == Self.commandEventPath {
            return handleCommandEvent(request)
        }
        // The hydrashell agent shell posts its exec gate here (not JSON-RPC).
        if request.path == Self.shellEventPath {
            return handleShellEvent(request)
        }
        // Codex's PreToolUse hook consults the edit gate here (not JSON-RPC). Awaited, not
        // fire-and-forget: its reply is what allows or blocks the agent's edit.
        if request.path == Self.preToolUsePath {
            return await handlePreToolUse(request)
        }
        // The agent hook passthrough's relay (not JSON-RPC). Fire-and-forget.
        if request.path == AgentHookPassthrough.eventPath {
            return handleAgentHook(request)
        }
        // Claude's A4 step-boundary hook (an http hook, so it posts the CLI's own hook input and
        // reads the CLI's own hook output). Awaited: the reply decides proceed or `defer`.
        if request.path == ClaudeStepBoundary.hookPath {
            return await handleClaudePreToolUse(request)
        }

        let authorization = request.headers["authorization"] ?? ""
        let token = authorization.hasPrefix("Bearer ") ? String(authorization.dropFirst(7)) : ""
        guard hasRegisteredMCPTool(token) else {
            return HTTPResponse(
                status: 401, statusText: "Unauthorized", contentType: "application/json",
                body: Data(#"{"error":"invalid bearer token"}"#.utf8))
        }

        // A bridged server keeps its own MCP identity and method surface. Resolve it only after
        // bearer authentication so unknown tokens never learn which virtual names exist.
        if request.path.hasPrefix(Self.bridgedServerPathPrefix) {
            guard let serverName = Self.bridgedServerName(from: request.path),
                bridgedServerGroups[token]?.servers[serverName] != nil
            else {
                let id = (try? JSONValue(parsing: request.body))?["id"] ?? .null
                return httpRPCError(
                    status: 404, statusText: "Not Found", id: id, code: -32601,
                    message: "Unknown MCP server")
            }
            return await handleBridgedMCP(request, token: token, serverName: serverName)
        }

        registerHostSurface(token: token)
        return await core.respond(body: request.body, token: token)
    }

    private func hostToolSchemas(token: String) -> [JSONValue] {
        var tools: [JSONValue] = []
            if hostExecHandlers[token] != nil {
                tools.append(
                    .object([
                        "name": .string(Self.hostExecToolName),
                        "description": .string(
                            "Run a command on the HOST machine (macOS), OUTSIDE this Linux sandbox "
                                + "— a LAST-RESORT escape hatch, NOT a general-purpose tool. It exists "
                                + "solely for work that genuinely cannot run inside the container: "
                                + "compiling or running a macOS-only target (a Swift package, a "
                                + "SwiftUI/AppKit app, an xcodebuild/codesign/xcrun step). Before "
                                + "calling it you must have confirmed the task is impossible in the "
                                + "container — which already builds and tests JavaScript, Python, and "
                                + "C/C++ and handles all ordinary shell, file, and search work. Do NOT "
                                + "use it for convenience, for anything that would run in the "
                                + "container, to install software, to fetch from the network, or to "
                                + "run git/gh (host git/gh is blocked and bypasses the shared-trunk "
                                + "version control — run git inside the container). Pass a single shell "
                                + "`command`; it runs in this session's worktree on the host (combine "
                                + "build + run into one command, e.g. \"swift build && swift run "
                                + "MyTool\"). The host shell is bash-compatible — write the command "
                                + "as bash, not zsh (no setopt/zsh-only globs); pass shell:\"zsh\" "
                                + "only if a command genuinely needs zsh. Also pass `reason`: a "
                                + "specific justification for why "
                                + "this cannot run in the container (a container-runnable command is "
                                + "rejected, and an empty/vague reason is rejected). Never use it to "
                                + "run code you wrote, in any language or form: a script, inline "
                                + "code, a one-off binary you compiled, or a probe. Those are refused "
                                + "wherever the file is and whatever runs it; run them in your own "
                                + "container or VM. Only when such code must read state that exists "
                                + "solely on this real Mac, pass `host_state` naming it, and a person "
                                + "approves that call. A refusal covers the goal, not the spelling: "
                                + "never retry a refused goal another way. Returns "
                                + "{exit_code, stdout, stderr}. Call it only when host "
                                + "execution is genuinely unavoidable."),
                        "inputSchema": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "command": .object(["type": .string("string")]),
                                "reason": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "Why this command cannot run inside the sandbox container. "
                                            + "If the command names an executable that also exists on "
                                            + "Linux, do not just restate the command — the host need "
                                            + "is not self-evident, so explain what specifically makes "
                                            + "THIS invocation require macOS and why the container "
                                            + "cannot do it (e.g. it links an Xcode-only framework, or "
                                            + "it is a codesign/notarization step). Required; empty or "
                                            + "vague reasons are rejected."),
                                ]),
                                "shell": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "Optional: \"zsh\" runs this one command under /bin/zsh "
                                            + "instead of the default bash-compatible host shell — "
                                            + "only for a command that genuinely needs zsh syntax."),
                                ]),
                                "host_state": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "Only when the command runs code you wrote (a script, inline "
                                            + "code, or a binary you built): the specific state that "
                                            + "exists only on this real Mac, and not in your own "
                                            + "container or VM, that this code must read (e.g. \"the "
                                            + "running Nucleic app's open file descriptors\"). Without "
                                            + "it, running your own code on the host is refused. With "
                                            + "it, a person must approve the call; it is never "
                                            + "approved automatically. Leave it out otherwise."),
                                ]),
                            ]),
                            "required": .array([.string("command"), .string("reason")]),
                        ]),
                    ]))
            }
            if copyArtifactHandlers[token] != nil {
                tools.append(
                    .object([
                        "name": .string(Self.copyArtifactToolName),
                        "description": .string(
                            "Copy one file from an absolute path elsewhere on the host system into "
                                + "this agent's environment. Use this when the source is not mounted "
                                + "in the environment; do NOT request host_exec merely to run `cp`. "
                                + "This tool runs no command. `source` must be an absolute path to a "
                                + "regular file. `destination` must be a relative path inside the "
                                + "current worktree; parent directories are created, symlink escapes "
                                + "are rejected, and an existing destination is never overwritten. "
                                + "Because the source may be any host path, every call requires an "
                                + "explicit one-off user approval. Returns {ok, source, destination, "
                                + "bytes} on success."),
                        "inputSchema": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "source": .object([
                                    "type": .string("string"),
                                    "description": .string("Absolute path of the host file to copy."),
                                ]),
                                "destination": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "Destination file path relative to the current worktree."),
                                ]),
                            ]),
                            "required": .array([.string("source"), .string("destination")]),
                        ]),
                    ]))
            }
            // Only advertise mac_vm_exec when this session opted into the macOS VM.
            if macVMExecHandlers[token] != nil {
                tools.append(
                    .object([
                        "name": .string(Self.macVMExecToolName),
                        "description": .string(
                            "Run a command inside this session's isolated macOS VM (Apple "
                                + "Virtualization) — a real, disposable Mac separate from both this Linux "
                                + "sandbox AND the shared host. Use it for macOS-only work that needs a "
                                + "full Mac: `xcodebuild`, `xcrun simctl` (booting/driving iOS/other "
                                + "simulators), running a built .app, `codesign`/notarization, or any "
                                + "true end-to-end test of a Mac/iOS build. PREFER this over `host_exec` "
                                + "for such work: each agent gets its OWN VM with its own Mac "
                                + "toolchain, so parallel Mac builds don't thrash the ONE shared Mac the "
                                + "way host_exec does (host_exec escapes onto that single shared host). Do "
                                + "NOT use it for work the Linux container already does (JavaScript, "
                                + "Python, C/C++, ordinary shell/file/git) — that belongs in the "
                                + "container. The command runs in the VM, already IN the session's repo "
                                + "— its working directory is the repo at its original absolute host "
                                + "path, so do NOT `cd` there yourself and do NOT look for it under "
                                + "\"/Volumes/My Shared Files\" (a legacy automount; globbing that path "
                                + "in zsh aborts the command). The command must be non-interactive and "
                                + "exit on its own unless `long_running` is true. Set `long_running: "
                                + "true` for a server or other process that must stay alive while you "
                                + "continue with later tool calls; the result returns its guest PID, log "
                                + "path, and cleanup command. You MUST run that cleanup command as soon "
                                + "as the process is no longer needed. An ordinary foreground command "
                                + "that never returns is terminated after a timeout and returns its "
                                + "partial output. Pass a "
                                + "single shell `command` (combine build + run, e.g. \"xcodebuild "
                                + "-scheme App test\"), plus `reason`: why this needs the macOS VM "
                                + "specifically. Returns {exit_code, stdout, stderr}. Every call needs "
                                + "explicit user approval and is NEVER auto-approved. "
                                + Self.macVMFreeWhenIdleNotice),
                        "inputSchema": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "command": .object(["type": .string("string")]),
                                "reason": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "Why this command needs the macOS VM (a Mac-only toolchain: "
                                            + "Xcode, the simulators, codesign) rather than the Linux "
                                            + "container. Required; empty or vague reasons are rejected."),
                                ]),
                                "long_running": .object([
                                    "type": .string("boolean"),
                                    "description": .string(
                                        "Set true to detach a server or other persistent command and "
                                            + "return its guest PID immediately. You then MUST kill the "
                                            + "returned process group when it is no longer needed. "
                                            + "Defaults to false."),
                                ]),
                            ]),
                            "required": .array([.string("command"), .string("reason")]),
                        ]),
                    ]))
            }
            // Only advertise mac_vm_clear_notifications when this session opted into VM computer-use.
            if macVMClearNotificationsHandlers[token] != nil {
                tools.append(
                    .object([
                        "name": .string(Self.macVMClearNotificationsToolName),
                        "description": .string(
                            "Dismiss the macOS VM's on-screen notifications when a banner or alert is "
                                + "obstructing part of the screen (e.g. it's covering a control you need to "
                                + "click, or hiding what you're trying to read in a `mac_vm_computer` "
                                + "screenshot). Kills the guest's NotificationCenter — the on-screen "
                                + "notifications clear immediately and it relaunches clean. Takes no "
                                + "arguments. Acts only on your own disposable VM, so it needs NO approval. "
                                + "Returns {exit_code, stdout, stderr}. After calling it, take a fresh "
                                + "`mac_vm_computer` screenshot to confirm the view is clear. "
                                + Self.macVMFreeWhenIdleNotice),
                        "inputSchema": .object([
                            "type": .string("object"),
                            "properties": .object([:]),
                        ]),
                    ]))
            }
            // Only advertise mac_vm_computer when this session opted into VM computer-use.
            if macVMComputerHandlers[token] != nil {
                tools.append(
                    .object([
                        "name": .string(Self.macVMComputerToolName),
                        "description": .string(
                            "Drive the GUI of this session's isolated macOS VM like your own Mac — a "
                                + "computer-use loop for a real, disposable Mac. Use it to SEE and "
                                + "operate the desktop when a command isn't enough: visually debug a "
                                + "macOS/iOS app you built (launch it, look at its window, click through "
                                + "it), drive Xcode or the Simulator UI, or verify how something looks. "
                                + "Each call performs ONE `action` and returns a fresh screenshot of the "
                                + "VM screen, so work in a loop: screenshot → decide → act → screenshot. "
                                + "The screenshot is the full screen at its native pixels, so target "
                                + "`x`,`y` exactly as you see them. Pixel actions: `screenshot` (just "
                                + "look); `left_click`/`right_click`/`double_click` at `x`,`y`; "
                                + "`mouse_move` to `x`,`y`; `left_click_drag` to `x`,`y` (from the "
                                + "current cursor); `type` the literal `text`; `key` a chord in `text` "
                                + "(e.g. \"cmd+s\", \"return\", \"tab\", \"cmd+shift+4\"); `scroll` with "
                                + "`scroll_direction`+`scroll_amount`, plus `x`,`y` to aim it at a "
                                + "specific pane (a scroll goes to whatever the pointer is over, so "
                                + "aim it when the window has more than one scrollable area); "
                                + "`launch_app` the app named in "
                                + "`text` (e.g. \"Safari\", \"Xcode\"); `open_browser` a browser named "
                                + "in `text` (\"chrome\", \"firefox\", \"safari\", \"edge\"; default "
                                + "safari), optionally straight to the page in `url` (e.g. "
                                + "\"localhost:3000\" — scheme-less loopback gets http, anything else "
                                + "https) — a predictable shortcut that finds and opens it, then waits "
                                + "for its window; `cursor_position`; `wait` "
                                + "`duration_ms` (let a window open). SEMANTIC actions (preferred when "
                                + "available — they act on controls by identity, not coordinates, and "
                                + "keep working even when screenshots come back blank): `ax_dump` "
                                + "returns the frontmost app's accessibility tree (every control's "
                                + "role/title/value/frame/actions, each with a `ref`); `ax_press` a "
                                + "`ref` (optionally a specific AX action name in `text`); "
                                + "`ax_set_value` writes `value` into a `ref`'d field; `ax_focus` a "
                                + "`ref`; `ax_element_at` resolves the element under `x`,`y`. Convention: "
                                + "ax_dump → act on a ref → ax_dump again (refs go stale after the UI "
                                + "changes). The ax_* actions need the VM's native agent; if the reply "
                                + "says it's unavailable, use screenshots + pixel actions. If screenshots "
                                + "come back blank or unavailable, rely on `ax_dump` — it is "
                                + "framebuffer-independent. This runs in the VM sandbox, so actions are "
                                + "NOT individually approval-gated. Treat this VM as entirely your "
                                + "own sandbox — you have free rein to install tools, sign in to apps, "
                                + "change settings, edit files, or otherwise reconfigure it however "
                                + "gets the job done; it's a disposable clone reset at session end, so "
                                + "don't hold back or ask permission for changes inside it. Prefer "
                                + "`mac_vm_exec` for headless "
                                + "build/test commands; use this when you need to look at or operate the "
                                + "screen. " + Self.macVMFreeWhenIdleNotice),
                        "inputSchema": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "action": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "One of: screenshot, left_click, right_click, double_click, "
                                            + "mouse_move, left_click_drag, type, key, scroll, "
                                            + "cursor_position, launch_app, open_browser, wait, "
                                            + "ax_dump, ax_element_at, ax_press, ax_set_value, "
                                            + "ax_focus."),
                                ]),
                                "x": .object(["type": .string("integer")]),
                                "y": .object(["type": .string("integer")]),
                                "text": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "Text to type, a key/chord for `key`, an app name for "
                                            + "`launch_app`, a browser name for `open_browser` "
                                            + "(chrome/firefox/safari/edge), or an AX action name for "
                                            + "`ax_press` (default AXPress)."),
                                ]),
                                "url": .object([
                                    "type": .string("string"),
                                    "description": .string(Self.openBrowserURLDescription),
                                ]),
                                "ref": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "Element handle from the last ax_dump/ax_element_at (for "
                                            + "ax_press/ax_set_value/ax_focus)."),
                                ]),
                                "value": .object([
                                    "type": .string("string"),
                                    "description": .string("The value to write, for ax_set_value."),
                                ]),
                                "scroll_direction": .object(["type": .string("string")]),
                                "scroll_amount": .object(["type": .string("integer")]),
                                "duration_ms": .object(["type": .string("integer")]),
                            ]),
                            "required": .array([.string("action")]),
                        ]),
                    ]))
            }
            // Batch sibling of mac_vm_computer — advertised on the same opt-in.
            if macVMComputerBatchHandlers[token] != nil {
                tools.append(
                    .object([
                        "name": .string(Self.macVMComputerBatchToolName),
                        "description": .string(
                            "Run an ORDERED SEQUENCE of macOS-VM computer-use actions in ONE call — the "
                                + "batch form of `mac_vm_computer`. Reach for it when you can already see "
                                + "every target in the last screenshot and want to fire the whole plan at "
                                + "once instead of spending a turn per action: e.g. close five windows by "
                                + "clicking each close button, or click → type → press return to fill a "
                                + "field. Pass `steps`: an array where each element has the SAME fields as "
                                + "a single `mac_vm_computer` action (`action` plus its `x`,`y`,`text`,"
                                + "`url`,`ref`,`value`,`scroll_direction`,`scroll_amount`,"
                                + "`duration_ms`), "
                                + "including the semantic `ax_*` verbs. The steps run top-to-bottom against "
                                + "this session's VM, which is booted/reused once. By default the run stops "
                                + "at the first failing step (`stop_on_error`, default true) and only a "
                                + "single screenshot of the FINAL state is returned; set "
                                + "`screenshot_each_step` true to get a screenshot after every step, and "
                                + "`step_delay_ms` to pause between steps so the UI can settle (e.g. a "
                                + "closing window's animation). The reply lists each step's outcome in "
                                + "order. Like `mac_vm_computer` this runs in the VM sandbox and is NOT "
                                + "per-action approval-gated. Prefer the single-action `mac_vm_computer` "
                                + "when you need to SEE the result before deciding the next action; use "
                                + "this when the plan is already known. "
                                + Self.macVMFreeWhenIdleNotice),
                        "inputSchema": Self.computerBatchInputSchema(
                            actionEnumDescription:
                                "One of: screenshot, left_click, right_click, double_click, mouse_move, "
                                + "left_click_drag, type, key, scroll, cursor_position, launch_app, "
                                + "open_browser, wait, ax_dump, ax_element_at, ax_press, ax_set_value, "
                                + "ax_focus.",
                            textDescription:
                                "Text to type, a key/chord for `key`, an app name for `launch_app`, a "
                                + "browser name for `open_browser` (chrome/firefox/safari/edge), or an AX "
                                + "action name for `ax_press` (default AXPress).",
                            includeAX: true),
                    ]))
            }
            // Only advertise mac_vm_request_operator when this session opted into VM computer-use.
            if macVMOperatorHandlers[token] != nil {
                tools.append(
                    .object([
                        "name": .string(Self.macVMOperatorToolName),
                        "description": .string(
                            "Ask the Nucleic USER to take the wheel and operate this session's macOS VM "
                                + "by hand — a LAST-RESORT hand-off for the rare step you cannot do "
                                + "yourself with `mac_vm_computer`, because it genuinely requires a human: "
                                + "solving a CAPTCHA, completing a login / two-factor prompt, accepting a "
                                + "one-time interactive OS dialog. Do NOT use it for ordinary GUI work you "
                                + "can drive yourself (clicking, typing, launching apps) — that is what "
                                + "`mac_vm_computer` is for; use this ONLY when a real person is required. "
                                + "When you call it, Nucleic shows the user a request card, and if they "
                                + "accept, opens an interactive viewer of the VM they can click and type "
                                + "into, with your `instructions` shown alongside. The call BLOCKS until "
                                + "the user finishes or declines. Pass `instructions`: exactly what the "
                                + "user should do in the VM, specific and self-contained (name the window "
                                + "/ page and the concrete action). Pass `reason`: why a human is required "
                                + "rather than you doing it. Returns {completed, note}: `completed` is "
                                + "whether the user says they did it, `note` is any message they left — "
                                + "read both, then continue (re-screenshot the VM to confirm state). Every "
                                + "call needs explicit user consent and is NEVER auto-approved. "
                                + Self.macVMFreeWhenIdleNotice),
                        "inputSchema": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "instructions": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "What the user should do in the VM, concretely and "
                                            + "self-contained (e.g. \"solve the CAPTCHA in the Safari "
                                            + "window, then click Continue\"). Required."),
                                ]),
                                "reason": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "Why this step needs a human rather than you driving the VM "
                                            + "yourself. Required; empty or vague reasons are rejected."),
                                ]),
                            ]),
                            "required": .array([.string("instructions"), .string("reason")]),
                        ]),
                    ]))
            }
            // Only advertise linux_vm_exec when this session opted into the Linux VM.
            if linuxVMExecHandlers[token] != nil {
                tools.append(
                    .object([
                        "name": .string(Self.linuxVMExecToolName),
                        "description": .string(
                            "Run a command inside this session's isolated Linux VM (Apple "
                                + "Virtualization) — a real, disposable Linux machine with its own kernel, "
                                + "separate from both this Linux container AND any `linux_container` you "
                                + "create. Use it ONLY for Linux dev work a container CANNOT do: things that "
                                + "need a real kernel (custom kernel modules, systemd, nested "
                                + "virtualization, low-level networking) or a full desktop/GUI. For ordinary "
                                + "build/test/scripting, a `linux_container` covers it — the "
                                + "VM is heavier. Prefer this over a macOS VM whenever the choice is open "
                                + "(it is lighter and boots faster). The command runs over the VM's vsock "
                                + "agent; the session's repo is shared into the VM (the tool mounts it and "
                                + "runs there by default). Pass a single shell `command`, plus `reason`: why "
                                + "a container can't do this and it needs the Linux VM. Set `long_running: "
                                + "true` for a server or other process that must stay alive while you "
                                + "continue with later tool calls; the result returns its guest PID, log "
                                + "path, and cleanup command. You MUST run that cleanup command as soon "
                                + "as the process is no longer needed. Otherwise returns {exit_code, "
                                + "stdout, stderr}. Every call needs explicit user approval and is NEVER "
                                + "auto-approved."),
                        "inputSchema": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "command": .object(["type": .string("string")]),
                                "reason": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "Why this needs the Linux VM (a real kernel, systemd, or a "
                                            + "desktop/GUI) rather than the container. Required; empty or "
                                            + "vague reasons are rejected."),
                                ]),
                                "long_running": .object([
                                    "type": .string("boolean"),
                                    "description": .string(
                                        "Set true to detach a server or other persistent command and "
                                            + "return its guest PID immediately. You then MUST kill the "
                                            + "returned process group when it is no longer needed. "
                                            + "Defaults to false."),
                                ]),
                            ]),
                            "required": .array([.string("command"), .string("reason")]),
                        ]),
                    ]))
            }
            // Only advertise linux_vm_computer when this session opted into Linux VM computer-use.
            if linuxVMComputerHandlers[token] != nil {
                tools.append(
                    .object([
                        "name": .string(Self.linuxVMComputerToolName),
                        "description": .string(
                            "Drive the GUI of this session's isolated Linux VM like your own Linux "
                                + "desktop — a computer-use loop for a real, disposable machine. Use it to "
                                + "SEE and operate a Linux desktop app or GUI you can't test headlessly. "
                                + "Each call performs ONE `action` and returns a fresh screenshot, so work "
                                + "in a loop: screenshot → decide → act → screenshot. The screenshot is the "
                                + "full screen at native pixels, so target `x`,`y` exactly as you see them. "
                                + "Actions: `screenshot`; `left_click`/`right_click`/`double_click` at "
                                + "`x`,`y`; `mouse_move` to `x`,`y`; `left_click_drag` to `x`,`y`; `type` "
                                + "the literal `text`; `key` a chord in `text` (e.g. \"ctrl+s\", \"return\", "
                                + "\"tab\"); `scroll` with `scroll_direction`+`scroll_amount`, plus "
                                + "`x`,`y` to aim it at a specific pane (a scroll goes to whatever the "
                                + "pointer is over); `launch_app` "
                                + "the binary named in `text`; `open_browser` a browser named in `text` "
                                + "(\"firefox\" or \"chrome\"; default firefox — both Firefox and "
                                + "Chromium ship in the base), optionally straight to the page in `url` (e.g. "
                                + "\"localhost:3000\" — scheme-less loopback gets http, anything else "
                                + "https) — a predictable shortcut that finds and opens it in the desktop "
                                + "session, then waits for its window; `cursor_position`; `wait` "
                                + "`duration_ms`. The "
                                + "semantic `ax_*` actions are macOS-only and unavailable here — use pixel "
                                + "actions. This runs in the VM sandbox, so actions are NOT individually "
                                + "approval-gated. Treat this VM as entirely your own sandbox — you have "
                                + "free rein to install tools, sign in to apps, change settings, edit "
                                + "files, or otherwise reconfigure it however gets the job done; it's a "
                                + "disposable clone reset at session end, so don't hold back or ask "
                                + "permission for changes inside it."),
                        "inputSchema": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "action": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "One of: screenshot, left_click, right_click, double_click, "
                                            + "mouse_move, left_click_drag, type, key, scroll, "
                                            + "cursor_position, launch_app, open_browser, wait."),
                                ]),
                                "x": .object(["type": .string("integer")]),
                                "y": .object(["type": .string("integer")]),
                                "text": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "Text to type, a key/chord for `key`, a binary name for "
                                            + "`launch_app`, or a browser name for `open_browser` "
                                            + "(firefox/chrome)."),
                                ]),
                                "url": .object([
                                    "type": .string("string"),
                                    "description": .string(Self.openBrowserURLDescription),
                                ]),
                                "scroll_direction": .object(["type": .string("string")]),
                                "scroll_amount": .object(["type": .string("integer")]),
                                "duration_ms": .object(["type": .string("integer")]),
                            ]),
                            "required": .array([.string("action")]),
                        ]),
                    ]))
            }
            // Batch sibling of linux_vm_computer — advertised on the same opt-in.
            if linuxVMComputerBatchHandlers[token] != nil {
                tools.append(
                    .object([
                        "name": .string(Self.linuxVMComputerBatchToolName),
                        "description": .string(
                            "Run an ORDERED SEQUENCE of Linux-VM computer-use actions in ONE call — the "
                                + "batch form of `linux_vm_computer`. Reach for it when you can already see "
                                + "every target in the last screenshot and want to fire the whole plan at "
                                + "once instead of spending a turn per action (e.g. close several windows, "
                                + "or click → type → press return to fill a field). Pass `steps`: an array "
                                + "where each element has the SAME fields as a single `linux_vm_computer` "
                                + "action (`action` plus `x`,`y`,`text`,`url`,`scroll_direction`,"
                                + "`scroll_amount`,`duration_ms`). The steps run top-to-bottom against "
                                + "this session's VM, "
                                + "which is booted/reused once. By default the run stops at the first "
                                + "failing step (`stop_on_error`, default true) and only a single "
                                + "screenshot of the FINAL state is returned; set `screenshot_each_step` "
                                + "true for a screenshot after every step, and `step_delay_ms` to pause "
                                + "between steps so the UI can settle. The reply lists each step's outcome "
                                + "in order. Runs in the VM sandbox, NOT per-action approval-gated. The "
                                + "semantic `ax_*` actions are macOS-only and unavailable here — use pixel "
                                + "actions. Prefer the single-action `linux_vm_computer` when you need to "
                                + "SEE the result before deciding the next action; use this when the plan "
                                + "is already known."),
                        "inputSchema": Self.computerBatchInputSchema(
                            actionEnumDescription:
                                "One of: screenshot, left_click, right_click, double_click, mouse_move, "
                                + "left_click_drag, type, key, scroll, cursor_position, launch_app, "
                                + "open_browser, wait.",
                            textDescription:
                                "Text to type, a key/chord for `key`, a binary name for `launch_app`, or "
                                + "a browser name for `open_browser` (firefox/chrome).",
                            includeAX: false),
                    ]))
            }
            // Only advertise linux_container when the agent may create its own containers.
            if linuxContainerHandlers[token] != nil {
                tools.append(
                    .object([
                        "name": .string(Self.linuxContainerToolName),
                        "description": .string(
                            "Spin up and manage your OWN throwaway Linux containers — the LIGHTEST "
                                + "isolation available, far cheaper than any VM. This is where HEAVY "
                                + "processes belong: run a build, a full test suite, a long compile, a "
                                + "big install or a long-running server HERE, not in your session "
                                + "container — your own agent process runs in that one and shares its "
                                + "CPU and memory, so heavy work there can crash the session mid-task. "
                                + "A container you create mounts your worktree at the SAME absolute "
                                + "path and starts in it, so the build sees the files you just edited "
                                + "and its artifacts land in the same tree — nothing to copy in or out, "
                                + "and one container serves every build in the task. Also reach for it "
                                + "for work you want kept separate from your main sandbox: trying a "
                                + "risky install, testing a build in a fresh checkout, or running something "
                                + "you don't want touching your working tree. PREFER a container over a "
                                + "Linux VM for anything that doesn't need a real kernel, systemd, or a GUI "
                                + "— it covers almost all ordinary build/test/scripting. Managed lifecycle "
                                + "via `op`: `create` starts a container (optional `image`, defaults to your "
                                + "sandbox image; optional `name` label) and returns its `name`; `exec` runs "
                                + "a `command` (optional `workdir`, optional hard `timeout_ms`, default "
                                + "30 minutes) in the named container; `stop` and "
                                + "`remove` tear it down; `list` returns the containers you created. "
                                + "Every operation is limited to containers created by this session, so "
                                + "no separate approval is required — and `exec` runs as root, so this "
                                + "is also how you get unattended root: your main sandbox gives you no "
                                + "root (`sudo` there is unavailable or stops for user approval), while "
                                + "installing packages or editing system files in a container you "
                                + "created does not. Returns {ok, name, names, message} "
                                + "or, for `exec`, "
                                + "{exit_code, stdout, stderr}."),
                        "inputSchema": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "op": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "One of: create, exec, stop, remove, list."),
                                ]),
                                "name": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "The container to act on (exec/stop/remove), or an optional "
                                            + "label for create."),
                                ]),
                                "image": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "For create: the OCI image; omit for your own sandbox image."),
                                ]),
                                "command": .object([
                                    "type": .string("string"),
                                    "description": .string("For exec: the shell command to run."),
                                ]),
                                "workdir": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "For exec: the working directory inside the container."),
                                ]),
                                "timeout_ms": .object([
                                    "type": .string("integer"),
                                    "description": .string(
                                        "For exec: hard wall-clock timeout in milliseconds (default "
                                            + "1800000; minimum 1000, maximum 21600000). The process "
                                            + "group is terminated when it expires."),
                                ]),
                                "reason": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "Optional legacy context for the container operation."),
                                ]),
                            ]),
                            "required": .array([.string("op")]),
                        ]),
                    ]))
            }
            // Advertise nucleic_worker whenever a worker handler is registered — for an Orchestra
            // supervisor (non-blocking, driven via nucleic_supervise) or for a Control-project blocking
            // worker run. The two are told apart by whether a `supervise` handler is registered: only
            // the supervisor has one, so its absence means this is the blocking (Task-drop-in) shape,
            // which gets a matching description.
            if orchestraWorkerHandlers[token] != nil {
                let isSupervisor = orchestraSuperviseHandlers[token] != nil
                let description = isSupervisor
                    ? (Self.orchestraDelegationCostLead
                        + "Spawn one Nucleic-managed worker for Orchestra: the single-task "
                        + "sibling of `nucleic_delegate_plan` (prefer the plan tool to dispatch a "
                        + "whole decomposition at once; use this for a one-off follow-up worker). "
                        + "Use either instead of native Task/Agent tools: Nucleic creates an "
                        + "ordinary observed session for the worker, applies the user's configured "
                        + "worker model, and routes it through Nucleic Control/sandboxing, tracking "
                        + "its transcript and approvals. Non-blocking: it returns as soon as the "
                        + "worker starts, with a `worker_id` to track it, and does not wait for "
                        + "the worker to finish. One worker per task: every task, and every new "
                        + "request or event that arrives mid-run, gets its own newly created "
                        + "worker rather than a second task for an existing one, however related "
                        + "the work (same file, same subsystem, obvious next step). `worker_id` "
                        + "continues the same task a worker already has and nothing else, and "
                        + "only with a strong, specific reason, because every re-bind grows a "
                        + "chat that already holds its whole task, and a worker pushed toward its "
                        + "context limit degrades. Default to a fresh worker briefed with the "
                        + "earlier one's report even for a same-task follow-up; re-bind only to "
                        + "resume a task cut short by a crash or chat restart, or for a small "
                        + "correction that truly needs that worker's live context, and not "
                        + "repeatedly. To re-bind, pass one of this supervisor chat's earlier "
                        + "`worker_id`s with the same `task` label it was dispatched with; Nucleic "
                        + "re-binds that chat to the new live supervision channel "
                        + "and sends `prompt` as its next turn instead of creating a blank worker. "
                        + "Nucleic refuses a re-bind naming a different task; spawn a new worker "
                        + "for it and put whatever it needs from the earlier one in its prompt. "
                        + "Otherwise omit `worker_id`. Pass `task`: a short "
                        + "label, and `prompt`: "
                        + "the complete self-contained instructions the worker should execute; "
                        + "`files`: the write scope it is allowed (required for any worker that "
                        + "will edit code — this chat holds its locks, so the scope is what keeps "
                        + "concurrent workers in one file apart); `purpose` and `effort`: what "
                        + "kind of work this is and how much capability it deserves, from which "
                        + "Nucleic picks the worker's model (you never name a model); optionally "
                        + "`batch` to group it with siblings you want to wait on "
                        + "together. For independent subtasks, issue multiple calls in one message "
                        + "to fan out (bounded by the user's worker cap). After dispatching, call "
                        + "`nucleic_supervise` to receive worker questions and results, and "
                        + "`nucleic_reply_to_worker` to answer questions. Returns "
                        + "{ok, worker_id, status:\"running\", title, model} or "
                        + "{denied:true, message}.")
                    : ("Spawn a Nucleic-managed worker to carry out a delegated subtask. "
                        + "Use this instead of the native Task/Agent tools (which are disabled): "
                        + "Nucleic runs the worker as an ordinary observed session — shown in the "
                        + "Subagents panel with its own transcript and approvals — using the "
                        + "configured worker model. BLOCKING: the call runs the worker to completion "
                        + "and returns its final report inline, so use it exactly like a Task "
                        + "subagent. Pass `task`: a short label, and `prompt`: the complete, "
                        + "self-contained instructions the worker should execute. For independent "
                        + "subtasks, issue multiple calls in one message to run them in parallel. "
                        + "The worker edits in a checkout of its own, forked from THIS chat's "
                        + "branch, and Nucleic merges its edits back into this chat when it "
                        + "finishes — so its work is in your working tree by the time this call "
                        + "returns, and `output` says where it landed or, if the merge hit a "
                        + "conflict, which files clash and that its branch is left intact. "
                        + "Returns {ok, worker_id, status:\"completed\", title, model, output} or "
                        + "{denied:true, message}.")
                // The write-scope argument is a supervisor-only contract: an Orchestra supervisor
                // holds its workers' file locks, so it must say what each worker may touch
                // (LOCKING §11). The blocking worker shape locks under its own session as before,
                // so it doesn't advertise `files`.
                var workerProperties: [String: JSONValue] = [
                    "task": .object([
                        "type": .string("string"),
                        "description": .string("Short label for the worker session."),
                    ]),
                    "prompt": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Complete, self-contained instructions for the worker."),
                    ]),
                    "batch": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Optional group name. Workers sharing a batch can be awaited "
                                + "together with `nucleic_supervise` {batch}, so you act "
                                + "on the group's results while other batches run."),
                    ]),
                ]
                // `purpose`/`effort` are supervisor-only for the same structural reason: the
                // supervisor decomposed the work and can state each subtask's intent directly, so
                // Nucleic routes the worker's model from it instead of re-deriving one by
                // classifying the prompt. A blocking worker is spawned by a worker that inherits
                // its parent's model, so the shape has nothing to route and doesn't advertise them.
                if isSupervisor {
                    workerProperties["files"] = Self.fileScopeSchema
                    workerProperties["read_only"] = Self.readOnlySchema
                    workerProperties.merge(Self.taskIntentProperties) { current, _ in current }
                    // For a supervisor the label is not just a caption: it is the worker's
                    // identity, and the only thing a later re-bind is checked against
                    // (LOCKING §11.6). Say so here as well as under `worker_id`, since this is
                    // the field being filled in at spawn time, long before the re-bind exists.
                    workerProperties["task"] = .object([
                        "type": .string("string"),
                        "description": .string(
                            "Short label for the worker session, naming the one task it is being "
                                + "dispatched for. It is that worker's identity for the rest of "
                                + "its life: re-binding it later with `worker_id` requires this "
                                + "same label."),
                    ])
                    workerProperties["worker_id"] = .object([
                        "type": .string("string"),
                        "description": .string(
                            "Optional id of an existing worker chat spawned by this supervisor, to "
                                + "continue THE SAME task it already has, and only with a strong "
                                + "reason — resuming a task cut short by a crash or chat restart, "
                                + "or a small correction that truly needs that worker's live "
                                + "context. Re-binding grows the worker's context and degrades it, "
                                + "so prefer a new worker briefed with the earlier one's report, "
                                + "and never re-bind one repeatedly. Pass the SAME `task` label it was "
                                + "dispatched with: Nucleic refuses the re-bind when `task` names "
                                + "different work, and a worker is never reused for a second task "
                                + "however related. Omit to create a new worker — which is what "
                                + "every new task and event gets."),
                    ])
                }
                // `purpose` is required of a supervisor: stating it is the whole point of asking,
                // and an omission silently costs an inference trip to classify prose we were
                // already handed. `effort` stays optional — omitting it is a real answer ("use the
                // user's default budget"), unlike omitting what the task is for.
                var workerRequired: [JSONValue] = [.string("task"), .string("prompt")]
                if isSupervisor { workerRequired.append(.string("purpose")) }
                tools.append(
                    .object([
                        "name": .string(Self.orchestraWorkerToolName),
                        "description": .string(description),
                        // Claude Code executes an MCP tool call concurrently with its siblings only
                        // when the tool advertises `readOnlyHint` (its MCP adapter maps
                        // isConcurrencySafe directly to that annotation; there is no separate
                        // concurrency hint). Without it, several nucleic_worker calls in one
                        // assistant block run strictly one-at-a-time — serializing the whole
                        // fan-out. Spawning is not literally read-only, but the hint is safe here:
                        // the tool is pre-allowed (--allowedTools), so it never rides the
                        // permission path this hint could otherwise relax, and real concurrency
                        // is bounded app-side by the Settings > Agents worker cap
                        // (`defaultOrchestraMaxConcurrentWorkers`).
                        "annotations": .object(["readOnlyHint": .bool(true)]),
                        "inputSchema": .object([
                            "type": .string("object"),
                            "properties": .object(workerProperties),
                            "required": .array(workerRequired),
                        ]),
                    ]))
            }
            // Plan submission — the supervisor's primary dispatch path. Advertised alongside
            // nucleic_worker for a supervisor run only (a blocking-worker run has no plan handler).
            // readOnlyHint for the same reason the spawn tool carries it: it is pre-allowed, and it may
            // be issued beside other calls in one block.
            if orchestraPlanHandlers[token] != nil {
                tools.append(
                    .object([
                        "name": .string(Self.orchestraPlanToolName),
                        "description": .string(
                            Self.orchestraDelegationCostLead
                                + "Submit your delegation plan and dispatch it in one call — the primary way "
                                + "to fan work out in Orchestra. Pass `plan` (your plan in prose, shown "
                                + "to the user), plus `batches` for independent tasks and/or `sequences` "
                                + "for ordered chains; both contain {name, purpose, tasks:[{task, prompt, "
                                + "files, purpose, effort}]}. Every task becomes an observed worker "
                                + "session immediately. "
                                + "Batch workers run independently. Within a sequence, only its first "
                                + "worker runs immediately; each later worker waits for the one before "
                                + "it and receives that worker's terminal report in its prompt. Sequences "
                                + "may be arbitrarily long, and separate groups still fan out subject to "
                                + "the user's worker cap. Returns {ok, total_spawned, batches:[{batch, "
                                + "mode, spawned, workers:[{worker_id, task, "
                                + "depends_on_worker_id?}], rejected}]}. Non-blocking: it returns once the workers exist. "
                                + "A batch is a group whose results you can act on WITHOUT the rest — "
                                + "typically an explore/research batch that shapes the work you "
                                + "dispatch next. Wait for one with `nucleic_supervise` {batch:\"name\"}: "
                                + "you are woken when that whole group has reported, while the other "
                                + "batches keep running, and you may then submit another plan (or call "
                                + "`nucleic_worker`) based on what it found. Each `prompt` must be "
                                + "complete and self-contained; a dependent sequence task additionally "
                                + "receives its predecessor's report — and "
                                + "each writing task needs a `files` write scope, since this chat "
                                + "holds the file locks on its workers' behalf and the scope is what "
                                + "keeps two workers in one file off each other's lines. "
                                + "Give every task its own `purpose` (what kind of work it is) and, "
                                + "where it differs from the user's default, an `effort` (how much "
                                + "capability it deserves): Nucleic selects each worker's model from "
                                + "that pair, per task, so a throwaway lookup and the hard piece it "
                                + "feeds can run on different models in one plan. You state what the "
                                + "work is worth; you never name a model. "
                                + "Returns {denied:true, message} if the plan carries no usable tasks."),
                        "annotations": .object(["readOnlyHint": .bool(true)]),
                        "inputSchema": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "plan": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "Your plan for accomplishing the user's goal, in prose: the "
                                            + "approach, how it decomposes, and what each batch is for."),
                                ]),
                                "batches": .object([
                                    "type": .string("array"),
                                    "description": .string(
                                        "Groups of independent delegated tasks. Every task in every "
                                            + "batch is eligible to run immediately."),
                                    "items": .object([
                                        "type": .string("object"),
                                        "properties": .object([
                                            "name": .object([
                                                "type": .string("string"),
                                                "description": .string(
                                                    "Short batch name you'll pass to "
                                                        + "`nucleic_supervise` (e.g. \"explore\")."),
                                            ]),
                                            "purpose": .object([
                                                "type": .string("string"),
                                                "description": .string(
                                                    "What this batch is for (explore, implement, "
                                                        + "verify, …). Shown to the user."),
                                            ]),
                                            "tasks": .object([
                                                "type": .string("array"),
                                                "description": .string(
                                                    "The delegated tasks in this batch."),
                                                "items": .object([
                                                    "type": .string("object"),
                                                    "properties": .object([
                                                        "task": .object([
                                                            "type": .string("string"),
                                                            "description": .string(
                                                                "Short label for the worker session."),
                                                        ]),
                                                        "prompt": .object([
                                                            "type": .string("string"),
                                                            "description": .string(
                                                                "Complete, self-contained instructions "
                                                                    + "for this worker."),
                                                        ]),
                                                        "files": Self.fileScopeSchema,
                                                        "read_only": Self.readOnlySchema,
                                                        "purpose": Self.taskPurposeSchema,
                                                        "effort": Self.taskEffortSchema,
                                                    ]),
                                                    "required": .array([
                                                        .string("task"), .string("prompt"),
                                                        .string("purpose"),
                                                    ]),
                                                ]),
                                            ]),
                                        ]),
                                        "required": .array([.string("name"), .string("tasks")]),
                                    ]),
                                ]),
                                "sequences": .object([
                                    "type": .string("array"),
                                    "description": .string(
                                        "Ordered dependency chains. Sequences run in parallel with "
                                            + "other groups, but each task within one sequence waits "
                                            + "for and receives the terminal report of the task before it."),
                                    "items": .object([
                                        "type": .string("object"),
                                        "properties": .object([
                                            "name": .object([
                                                "type": .string("string"),
                                                "description": .string(
                                                    "Short sequence name; it labels the connected "
                                                        + "chain in the Subagents panel."),
                                            ]),
                                            "purpose": .object([
                                                "type": .string("string"),
                                                "description": .string(
                                                    "What this dependency chain accomplishes. Shown "
                                                        + "to the user."),
                                            ]),
                                            "tasks": .object([
                                                "type": .string("array"),
                                                "description": .string(
                                                    "Tasks in execution order. Each task after the "
                                                        + "first consumes its predecessor's report."),
                                                "items": .object([
                                                    "type": .string("object"),
                                                    "properties": .object([
                                                        "task": .object([
                                                            "type": .string("string"),
                                                            "description": .string(
                                                                "Short label for the worker session."),
                                                        ]),
                                                        "prompt": .object([
                                                            "type": .string("string"),
                                                            "description": .string(
                                                                "Instructions for this step. A prior "
                                                                    + "step's report is injected automatically."),
                                                        ]),
                                                        "files": Self.fileScopeSchema,
                                                        "read_only": Self.readOnlySchema,
                                                        "purpose": Self.taskPurposeSchema,
                                                        "effort": Self.taskEffortSchema,
                                                    ]),
                                                    "required": .array([
                                                        .string("task"), .string("prompt"),
                                                        .string("purpose"),
                                                    ]),
                                                ]),
                                            ]),
                                        ]),
                                        "required": .array([.string("name"), .string("tasks")]),
                                    ]),
                                ]),
                            ]),
                            "required": .array([.string("plan")]),
                        ]),
                    ]))
            }
            // Ask the human — provider-neutral AskUserQuestion. Advertised whenever the run can reach a
            // user (i.e. not a worker, which must route questions to its supervisor instead).
            if askUserHandlers[token] != nil {
                tools.append(
                    .object([
                        "name": .string(Self.askUserToolName),
                        "description": .string(
                            "Ask the USER a multiple-choice question and BLOCK until they answer. Use "
                                + "it when a decision is genuinely theirs — an ambiguous requirement, a "
                                + "product or scope choice, a tradeoff you shouldn't silently pick — "
                                + "and especially to clarify intent BEFORE committing to a plan. Pass "
                                + "`questions`: 1-4 items of {question, header (≤12 chars), multiSelect, "
                                + "options:[{label, description}]} with 2-4 options each; the user can "
                                + "always add their own answer, so don't include an \"Other\" option. "
                                + "Put your recommended option first and mark it \"(Recommended)\". "
                                + "Returns {ok:true, answers:{\"<question>\": \"<label>\" | [labels]}, "
                                + "answered:[{question, labels}]}, or {ok:false, declined:true} if the "
                                + "user dismissed it — then proceed on your best judgment. Reserve this "
                                + "for choices you cannot settle from the request, the code, or a sane "
                                + "default; don't ask what you can verify yourself."),
                        "inputSchema": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "questions": .object([
                                    "type": .string("array"),
                                    "description": .string("The questions to ask (1-4)."),
                                    "minItems": .number(1),
                                    "maxItems": .number(4),
                                    "items": .object([
                                        "type": .string("object"),
                                        "properties": .object([
                                            "question": .object([
                                                "type": .string("string"),
                                                "description": .string(
                                                    "The complete question, ending in a question mark."),
                                            ]),
                                            "header": .object([
                                                "type": .string("string"),
                                                "maxLength": .number(12),
                                                "description": .string(
                                                    "Very short label shown as a chip (max 12 chars)."),
                                            ]),
                                            "multiSelect": .object([
                                                "type": .string("boolean"),
                                                "description": .string(
                                                    "True to let the user pick several options."),
                                            ]),
                                            "options": .object([
                                                "type": .string("array"),
                                                "description": .string(
                                                    "The choices (2-4). Each {label, description}."),
                                                "minItems": .number(2),
                                                "maxItems": .number(4),
                                                "items": .object([
                                                    "type": .string("object"),
                                                    "properties": .object([
                                                        "label": .object([
                                                            "type": .string("string"),
                                                            "description": .string(
                                                                "Concise choice text (1-5 words)."),
                                                        ]),
                                                        "description": .object([
                                                            "type": .string("string"),
                                                            "description": .string(
                                                                "What choosing this means / its "
                                                                    + "tradeoffs."),
                                                        ]),
                                                    ]),
                                                    "required": .array([
                                                        .string("label"), .string("description"),
                                                    ]),
                                                    "additionalProperties": .bool(false),
                                                ]),
                                            ]),
                                        ]),
                                        "required": .array([
                                            .string("question"), .string("header"),
                                            .string("options"), .string("multiSelect"),
                                        ]),
                                        "additionalProperties": .bool(false),
                                    ]),
                                ]),
                            ]),
                            "required": .array([.string("questions")]),
                            "additionalProperties": .bool(false),
                        ]),
                    ]))
            }
            // Plan review — the same blocking three-way decision on every provider. It is
            // deliberately separate from Orchestra's `nucleic_delegate_plan`: this tool asks the
            // human to authorize implementation; the Orchestra tool dispatches approved work.
            if planReviewHandlers[token] != nil {
                tools.append(
                    .object([
                        "name": .string(Self.planReviewToolName),
                        "description": .string(
                            "Present a complete Markdown plan to the USER and BLOCK for their review "
                                + "before implementation. Use this when planning is complete and user "
                                + "approval is required. Pass the full plan in `plan`, opening it with "
                                + "a `## Goal` section that states the outcome in a sentence or two: "
                                + "the transcript card collapses to that Goal, so a plan without one "
                                + "sits in the transcript at full length. Nucleic shows the plan "
                                + "in the composer and Plan side panel with Accept, Revise, and Deny. "
                                + "Returns decision=`approved`, `revise` (with feedback), or `denied`. "
                                + "Only begin implementation after `approved`; on `revise`, update the "
                                + "plan and call this tool again; on `denied`, do not implement it."),
                        "inputSchema": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "plan": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "The complete proposed plan in Markdown, starting with a "
                                            + "`## Goal` section, and including validation "
                                            + "and important risks or tradeoffs."),
                                ]),
                            ]),
                            "required": .array([.string("plan")]),
                        ]),
                    ]))
            }
            // Supervisor drive loop — advertised alongside nucleic_worker. No readOnlyHint: this is
            // the single serializing wait the supervisor blocks on, not a concurrent sibling call.
            if orchestraSuperviseHandlers[token] != nil {
                tools.append(
                    .object([
                        "name": .string(Self.orchestraSuperviseToolName),
                        "description": .string(
                            "Drive your dispatched Orchestra workers. Blocks until there is something "
                                + "to act on, then drains every pending event: {events:[…], "
                                + "remaining_running, batches:[{batch, running, completed, failed, "
                                + "complete}]}. Each event has a `kind`: \"question\" ({worker_id, "
                                + "task, batch, question}) — a worker is paused awaiting your answer, "
                                + "reply with `nucleic_reply_to_worker`; \"completed\" ({worker_id, "
                                + "task, batch, model, output}) — the worker's final result; \"failed\" "
                                + "({worker_id, task, batch, message}). Pass `batch` to wait for one "
                                + "GROUP to finish instead of the next single event: you are woken once "
                                + "that whole batch has reported (also returning "
                                + "{awaited_batch, awaited_batch_complete}) while other batches keep "
                                + "running — so you can act on it, dispatch follow-on work, and come "
                                + "back. A worker question or failure always cuts the wait short, "
                                + "since a blocked worker needs your answer and an errored worker "
                                + "needs your attention. With no argument, returns as soon as any "
                                + "event lands. "
                                + "Loop until `remaining_running` is 0 and every worker has reported."),
                        "inputSchema": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "batch": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "Optional batch name to wait for (from your plan). Omit to "
                                            + "return on the next event from any worker."),
                                ])
                            ]),
                        ]),
                    ]))
            }
            // Supervisor answers a worker's nucleic_ask_supervisor. No readOnlyHint (mutates channel state).
            if orchestraReplyToWorkerHandlers[token] != nil {
                tools.append(
                    .object([
                        "name": .string(Self.orchestraReplyToWorkerToolName),
                        "description": .string(
                            "Answer a worker that is paused in `nucleic_ask_supervisor` (surfaced as a "
                                + "\"question\" event from `nucleic_supervise`). Pass `worker_id` (from "
                                + "the question event) and `reply` (your answer/decision — relay the "
                                + "user's choice here if you escalated via AskUserQuestion). The worker "
                                + "resumes with your reply. Returns {ok:true} or {ok:false, message} if "
                                + "no worker with that id is currently waiting.\n\nIf the worker asked "
                                + "for a file it is not scoped to, answering \"yes, go ahead\" in prose "
                                + "changes NOTHING — its write scope is unchanged and its retry is "
                                + "refused again, which can loop until your turn ends. To actually "
                                + "grant it, pass `files` on THIS call: the scope is applied before the "
                                + "worker resumes, and your reply restates its full new scope. Grants "
                                + "are additive (the worker keeps what it had) unless you pass "
                                + "`scope_mode:\"replace\"`. Keep same-file scopes disjoint across "
                                + "workers when you widen one — that discipline is all that keeps two "
                                + "workers off each other's lines."),
                        "inputSchema": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "worker_id": .object([
                                    "type": .string("string"),
                                    "description": .string("The waiting worker's id."),
                                ]),
                                "reply": .object([
                                    "type": .string("string"),
                                    "description": .string("Your answer to the worker's question."),
                                ]),
                                "files": Self.fileScopeSchema,
                                "scope_mode": Self.scopeModeSchema,
                            ]),
                            "required": .array([.string("worker_id"), .string("reply")]),
                        ]),
                    ]))
            }
            // Supervisor re-scopes or regroups a worker that is running right now.
            if orchestraUpdateWorkerHandlers[token] != nil {
                tools.append(
                    .object([
                        "name": .string(Self.orchestraUpdateWorkerToolName),
                        "description": .string(
                            "Change a RUNNING worker's write scope and/or its batch, without waiting "
                                + "for it to ask you. Pass `worker_id` plus `files` (the paths to "
                                + "grant) and/or `batch` (the group to move it into).\n\nUse this when "
                                + "you decide a worker needs another file — because you re-read the "
                                + "plan, or because a sibling's result changed what this one must "
                                + "touch — but it has not paused to ask. A worker that IS paused in "
                                + "`nucleic_ask_supervisor` should be granted on the "
                                + "`nucleic_reply_to_worker` call instead, so the grant and the answer "
                                + "arrive together.\n\n`files` is additive by default: the worker "
                                + "keeps its current scope and gains these. Pass "
                                + "`scope_mode:\"replace\"` to set the scope outright — the only way "
                                + "to NARROW a worker that is straying. Naming a path already in scope "
                                + "with a new `region` rewords that entry rather than duplicating "
                                + "it.\n\nThe change takes effect on the worker's next edit; there is "
                                + "no channel to tell it mid-turn, so it learns the new scope from its "
                                + "next attempt succeeding (or from your reply, if it asks). A worker "
                                + "with no run in flight is refused — re-bind it with "
                                + "`nucleic_worker` (its `worker_id` plus new `files`) instead. A "
                                + "step of a sequence cannot change batch. Returns {ok, worker_id, "
                                + "scope, batch} or {ok:false, message}."),
                        "inputSchema": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "worker_id": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "The running worker to change, from the spawn ack or a "
                                            + "`nucleic_supervise` event."),
                                ]),
                                "files": Self.fileScopeSchema,
                                "scope_mode": Self.scopeModeSchema,
                                "batch": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "Move the worker into this batch, so `nucleic_supervise` "
                                            + "waiting on that name waits for this worker too. Omit "
                                            + "to leave its grouping alone."),
                                ]),
                                "batch_purpose": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "What that batch is for, shown beside its name. Only used "
                                            + "when `batch` names a group that doesn't exist yet."),
                                ]),
                            ]),
                            "required": .array([.string("worker_id")]),
                        ]),
                    ]))
            }
            // Supervisor reads and maintains the structured table of who owns which files.
            if orchestraLedgerHandlers[token] != nil {
                tools.append(
                    .object([
                        "name": .string(Self.orchestraLedgerToolName),
                        "description": .string(
                            "Read and maintain the write-scope ledger: the table of which running "
                                + "worker owns which files, kept by Nucleic so you never have to "
                                + "remember it. It survives context compaction — call it whenever "
                                + "you are unsure who owns a file, before dispatching more writing "
                                + "work, and after compaction.\n\nEvery assignment you make "
                                + "(`nucleic_worker`/`nucleic_delegate_plan` `files`, a grant on "
                                + "`nucleic_reply_to_worker` or `nucleic_update_worker`) is "
                                + "recorded here and checked against it: a claim overlapping "
                                + "another worker's is refused with the owner named, unless both "
                                + "entries set `shared:true` with distinct `region`s. This chat "
                                + "takes the real file lock for a claim before its worker starts.\n\n"
                                + "`action`: \"list\" (default) — every live worker, its task, state, "
                                + "claims, and where each claim's file lock stands (held / blocked "
                                + "by another chat / not yet taken); \"check\" — `paths`: who owns "
                                + "(or would collide on) each path, before you dispatch; "
                                + "\"release\" — `worker_id` + `paths`: free those paths from that "
                                + "worker's claim; \"transfer\" — `worker_id` (giving up) + "
                                + "`to_worker_id` (receiving) + `paths`: move them in one step. A "
                                + "claim moves or frees whole — name the exact path it was assigned "
                                + "under. Releasing a claim frees the assignment, not the lock: "
                                + "this chat keeps the lock until the work lands. A worker's row "
                                + "ends when its run ends."),
                        "inputSchema": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "action": .object([
                                    "type": .string("string"),
                                    "enum": .array([
                                        .string("list"), .string("check"), .string("release"),
                                        .string("transfer"),
                                    ]),
                                    "description": .string("What to do. Defaults to \"list\"."),
                                ]),
                                "worker_id": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "release: the worker whose claim is trimmed. transfer: "
                                            + "the worker giving the paths up."),
                                ]),
                                "to_worker_id": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "transfer only: the worker receiving the paths."),
                                ]),
                                "paths": .object([
                                    "type": .string("array"),
                                    "items": .object(["type": .string("string")]),
                                    "description": .string(
                                        "check/release/transfer: repo-relative paths."),
                                ]),
                            ]),
                        ]),
                    ]))
            }
            // Supervisor retires a worker only after its terminal result has been incorporated.
            if orchestraArchiveSubsessionHandlers[token] != nil {
                tools.append(
                    .object([
                        "name": .string(Self.orchestraArchiveSubsessionToolName),
                        "description": .string(
                            "Archive one of your settled Orchestra worker chats after you have "
                                + "fully incorporated its result and no longer expect to re-bind it. "
                                + "Pass the `worker_id` returned by delegation/supervision. Do not "
                                + "call this merely because the worker reached Done: keep it active "
                                + "when follow-up work may reuse its conversation. A running or "
                                + "blocked worker is refused. Returns {ok, worker_id, archived}."),
                        "inputSchema": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "worker_id": .object([
                                    "type": .string("string"),
                                    "description": .string("The settled worker chat to archive."),
                                ])
                            ]),
                            "required": .array([.string("worker_id")]),
                        ]),
                    ]))
            }
            // Worker-only: ask the supervisor. Advertised only for machine-spawned worker sessions.
            if orchestraAskSupervisorHandlers[token] != nil {
                tools.append(
                    .object([
                        "name": .string(Self.orchestraAskSupervisorToolName),
                        "description": .string(
                            "Ask your supervisor for a decision, missing context, or clarification, or "
                                + "flag a blocker or a discovery that may change the plan. BLOCKS until "
                                + "the supervisor replies (they may relay to the human), then returns "
                                + "{ok:true, answer}. Use this instead of guessing on anything that "
                                + "would meaningfully change your output; do NOT use AskUserQuestion — "
                                + "you cannot reach the user directly. If the supervisor's run has "
                                + "ended, returns {ok:false, supervisor_unavailable:true, answer} — "
                                + "proceed autonomously on your best judgment. Pass `question`."),
                        "inputSchema": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "question": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "What you need from the supervisor."),
                                ]),
                            ]),
                            "required": .array([.string("question")]),
                        ]),
                    ]))
            }
            // Mesh messaging — advertised only when the user enabled agent messaging in Settings.
            if meshSendMessageHandlers[token] != nil {
                tools.append(
                    .object([
                        "name": .string(Self.meshSendMessageToolName),
                        "description": .string(
                            "Send a short app-level message to another Nucleic session or device "
                                + "on this user's mesh (their other Macs/runners), or broadcast it "
                                + "on a topic. Use it to coordinate with agent sessions running "
                                + "elsewhere — hand off findings, signal readiness, request "
                                + "artifacts. Pass exactly one destination: `topic` (delivered to "
                                + "sessions subscribed via nucleic_subscribe_topic), or `to` (a "
                                + "host's name or id) with optional `session` (a session id on "
                                + "that host). `body` is markdown text (max 16 KiB). Delivery is "
                                + "asynchronous and best-effort: the target agent receives the "
                                + "message as hidden coordination input attributed to this session; "
                                + "it is not shown in the user's transcript or composer. "
                                + "Your identity is attached by Nucleic automatically and cannot "
                                + "be spoofed via arguments."),
                        "inputSchema": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "to": .object([
                                    "type": .string("string"),
                                    "description": .string("Destination host name or id."),
                                ]),
                                "session": .object([
                                    "type": .string("string"),
                                    "description": .string("Target session id on that host."),
                                ]),
                                "topic": .object([
                                    "type": .string("string"),
                                    "description": .string("Broadcast topic (instead of to/session)."),
                                ]),
                                "body": .object(["type": .string("string")]),
                            ]),
                            "required": .array([.string("body")]),
                        ]),
                    ]))
            }
            if meshSubscribeTopicHandlers[token] != nil {
                tools.append(
                    .object([
                        "name": .string(Self.meshSubscribeTopicToolName),
                        "description": .string(
                            "Subscribe this session to a mesh message topic. Messages other "
                                + "sessions/devices broadcast on that topic (nucleic_send_message "
                                + "with `topic`) are then delivered to this agent as hidden "
                                + "coordination input. The subscription lasts for this session's lifetime. "
                                + "Pass `topic`."),
                        "inputSchema": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "topic": .object(["type": .string("string")]),
                            ]),
                            "required": .array([.string("topic")]),
                        ]),
                    ]))
            }
            if meshWaitForMessageHandlers[token] != nil {
                tools.append(
                    .object([
                        "name": .string(Self.meshWaitForMessageToolName),
                        "description": .string(
                            "BLOCK until a mesh message arrives for this session, then return it. "
                                + "Use this to coordinate with agent sessions elsewhere on the mesh "
                                + "— wait for another session to hand off a result or signal "
                                + "readiness before you continue. Pass an optional `topic` (waits "
                                + "for the next message broadcast on it — and subscribes you to it) "
                                + "and an optional `timeout_seconds` (default 300, max 3600). "
                                + "Returns {from, topic, body} on a message, {timedOut:true} if "
                                + "nothing arrived, or {unavailable:true} if the session ended. Do "
                                + "NOT poll in a tight loop; one call blocks efficiently."),
                        "inputSchema": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "topic": .object(["type": .string("string")]),
                                "timeout_seconds": .object(["type": .string("integer")]),
                            ]),
                        ]),
                    ]))
            }
            // Monitor — the working replacement for the provider-native `Monitor` tool, which
            // Nucleic blocks (its single-shot turn model has no loop to re-invoke the agent when a
            // monitor fires). Advertised whenever the host wired an event sink for this session.
            if monitorHandlers[token] != nil {
                tools.append(
                    .object([
                        "name": .string(Self.monitorToolName),
                        "description": .string(
                            "Start a background monitor that watches a long-running source and "
                                + "re-invokes YOU whenever it produces output — use this instead of "
                                + "the native `Monitor` tool (which does not work here). Arm it and "
                                + "end your turn: you do NOT block and you do NOT need to wait. Each "
                                + "batch of events is delivered to you as a new turn in this chat "
                                + "(labelled with `description`), so you are woken up exactly when "
                                + "the event fires. Pass EXACTLY ONE source: `command` — a shell "
                                + "command/script run in the SAME environment as your Bash tool, "
                                + "where each stdout line is one event and the watch ends when the "
                                + "command exits (use an unbounded command like `tail -f` or a poll "
                                + "loop to get an event per occurrence); OR `ws` — a WebSocket URL "
                                + "to open, where each inbound text frame is one event and the watch "
                                + "ends when the socket closes (no shell, no polling: the server "
                                + "pushes, you get woken). For `command`, make the filter selective "
                                + "— emit only the success AND failure lines you'd act on (e.g. "
                                + "`grep -E --line-buffered 'PASSED|FAILED|Error'`), and every pipe "
                                + "stage must flush per line (`grep --line-buffered`, `awk` "
                                + "`fflush()`; never `| head`); prefer `ws` over "
                                + "`command: 'websocat …'` when a WebSocket feed exists. To watch "
                                + "work running in a throwaway box you made with `linux_container`, "
                                + "pass its name as `container` — the command then runs INSIDE that "
                                + "box and the box is kept running for as long as the watch is "
                                + "armed. Pass "
                                + "`persistent: true` for a session-length watch, or `timeout_ms` to "
                                + "auto-stop a bounded one (default 300000, max 3600000). "
                                + "`timeout_ms` is the EARLIEST the watch may auto-stop, not a hard "
                                + "kill: past it, the watch is reaped only once the source also goes "
                                + "idle (no output and near-zero CPU/disk I/O), so a build that "
                                + "simply takes longer than the timeout keeps running to completion. "
                                + "The watch runs outside your turn and survives until the source "
                                + "ends, it is reaped as idle, or the session ends. Returns an armed "
                                + "confirmation with a monitor id."),
                        "inputSchema": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "command": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "Shell command/script. Each stdout line is an event; exit "
                                            + "ends the watch. Mutually exclusive with `ws`."),
                                ]),
                                "ws": .object([
                                    "type": .string("object"),
                                    "description": .string(
                                        "WebSocket source (mutually exclusive with `command`): each "
                                            + "text frame is an event; close ends the watch."),
                                    "properties": .object([
                                        "url": .object([
                                            "type": .string("string"),
                                            "description": .string("ws:// or wss:// URL to open."),
                                        ]),
                                        "protocols": .object([
                                            "type": .string("array"),
                                            "items": .object(["type": .string("string")]),
                                            "description": .string(
                                                "Optional subprotocols to offer on the handshake."),
                                        ]),
                                    ]),
                                    "required": .array([.string("url")]),
                                ]),
                                "description": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "Short label for what you're watching (shown on every "
                                            + "delivered event)."),
                                ]),
                                "container": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "Run `command` inside a throwaway box you created with "
                                            + "`linux_container` (its name), instead of your own "
                                            + "sandbox. The box is held running for as long as the "
                                            + "watch is armed, so a build you backgrounded in it "
                                            + "isn't idle-stopped while you wait."),
                                ]),
                                "timeout_ms": .object([
                                    "type": .string("integer"),
                                    "description": .string(
                                        "Earliest auto-stop, in ms (default 300000, max 3600000). "
                                            + "After this the watch stops only once the source is "
                                            + "also idle; work still in progress is never cut off. "
                                            + "Ignored when persistent."),
                                ]),
                                "persistent": .object([
                                    "type": .string("boolean"),
                                    "description": .string(
                                        "Run for the whole session (no timeout)."),
                                ]),
                            ]),
                            "required": .array([.string("description")]),
                        ]),
                    ]))
            }
            // Only advertise mac_vm_control when this session can use the macOS VM (exec or computer).
            if macVMControlHandlers[token] != nil {
                tools.append(Self.vmControlToolSchema(
                    name: Self.macVMControlToolName, osLabel: "macOS",
                    sibling: Self.macVMExecToolName, capped: true))
            }
            // Only advertise linux_vm_control when this session can use the Linux VM.
            if linuxVMControlHandlers[token] != nil {
                tools.append(Self.vmControlToolSchema(
                    name: Self.linuxVMControlToolName, osLabel: "Linux",
                    sibling: Self.linuxVMExecToolName, capped: false))
            }
            // The structured review a pull-request chat files. Present only for a chat opened *for*
            // a PR, so it can never be called somewhere there is nothing to review.
            if pullRequestReviewHandlers[token] != nil {
                tools.append(Self.pullRequestReviewToolSchema())
            }
            // The project knowledge graph — all four tools ride ONE registration, so they appear and
            // disappear together. The descriptions are where the doctrine lives: search before you
            // grep, and write back what you learned.
            if knowledgeHandlers[token] != nil {
                tools.append(
                    .object([
                        "name": .string(Self.knowledgeSearchToolName),
                        "description": .string(
                            "Search this project's shared KNOWLEDGE GRAPH — durable notes about how "
                                + "the project works, written by earlier agent sessions (including "
                                + "your own past runs) and carried forward for you. QUERY THIS "
                                + "FIRST, before repo-wide grep/glob exploration, whenever you need "
                                + "to understand how something in this project works, where a "
                                + "component lives, why a decision was made, or what gotcha bit the "
                                + "last session: a hit here costs one call and replaces a long dig "
                                + "through the tree. Omit `query` (or pass an empty one) to get the "
                                + "OVERVIEW instead of matches — a digest of the graph plus the full "
                                + "index of entity names by type, which is how you orient yourself "
                                + "before you know what to ask for and what you should link new "
                                + "knowledge to. Always inspect this overview before a graph "
                                + "mutation when the session briefing did not already show the "
                                + "relevant names. Narrow with `entity_type`, or "
                                + "with `path` to ask \"what do we already know about this file?\". "
                                + "Each match carries the entity's name, type, matching "
                                + "observations (with ids), anchor paths, and counts; use "
                                + "`nucleic_knowledge_get` to pull a promising entity in full. If "
                                + "the graph returns nothing relevant, that is not a dead end — "
                                + "fall back to ordinary search of the code, AND THEN WRITE WHAT "
                                + "YOU LEARNED BACK with `nucleic_knowledge_add`, so the next "
                                + "session does not repeat the dig you just did."),
                        // Read-only, so the CLI may run it concurrently with sibling calls — the
                        // whole point of "search first" is that it costs nothing to try.
                        "annotations": .object(["readOnlyHint": .bool(true)]),
                        "inputSchema": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "query": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "Free text matched against entity names and observation "
                                            + "text. OMIT or leave empty for the whole-graph "
                                            + "overview (digest + type index)."),
                                ]),
                                "entity_type": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "Restrict to entities of this type, e.g. \"feature\", "
                                            + "\"component\", \"decision\", \"convention\". The "
                                            + "overview lists the types this project actually uses."),
                                ]),
                                "path": .object([
                                    "type": .string("string"),
                                    "description": .string(
                                        "Restrict to entities anchored to a repo-relative path "
                                            + "containing this string — the \"what do we know about "
                                            + "this file or directory?\" query."),
                                ]),
                                "limit": .object([
                                    "type": .string("integer"),
                                    "description": .string(
                                        "Maximum matches to return (1–100, default 20). Values "
                                            + "outside the range are clamped, not refused."),
                                ]),
                            ]),
                        ]),
                    ]))
                tools.append(
                    .object([
                        "name": .string(Self.knowledgeGetToolName),
                        "description": .string(
                            "Fetch entities from this project's knowledge graph IN FULL, by name — "
                                + "the follow-up to a `nucleic_knowledge_search` hit, which only "
                                + "summarizes. Each found entity returns every observation with the "
                                + "`id` you need to correct it later via `nucleic_knowledge_edit`, "
                                + "every relation at either end with the neighbor's name, type and "
                                + "direction (so you can walk the graph by name in a follow-up "
                                + "call), and every file anchor with its detail — start reading "
                                + "code at those anchors rather than searching for the file "
                                + "yourself. Pass several names at once; entries come back in "
                                + "request order. A name that does not exist is NOT an error: it "
                                + "returns `found:false` with the nearest existing names as "
                                + "`suggestions`, so a near miss should be retried with the "
                                + "suggested spelling before you conclude nothing is recorded."),
                        "annotations": .object(["readOnlyHint": .bool(true)]),
                        "inputSchema": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "names": .object([
                                    "type": .string("array"),
                                    "items": .object(["type": .string("string")]),
                                    "description": .string(
                                        "Exact entity names to fetch, as reported by "
                                            + "`nucleic_knowledge_search`."),
                                ])
                            ]),
                            "required": .array([.string("names")]),
                        ]),
                    ]))
                tools.append(
                    .object([
                        "name": .string(Self.knowledgeAddToolName),
                        "description": .string(
                            "Record what you learned about this project in the shared knowledge "
                                + "graph, so the next session starts where you finished. Store "
                                + "DURABLE, NON-OBVIOUS knowledge: what a feature or component is, "
                                + "where it lives, an invariant the code relies on, why a design "
                                + "decision went the way it did, a gotcha that cost you an hour, or "
                                + "a convention the repo follows. Use a `feature` entity as a living "
                                + "cross-session record: capture its description and desired outcome, "
                                + "chosen design and constraints, ordered implementation milestones, "
                                + "current progress, and remaining or blocked work. Relate components "
                                + "that deliver it with `implements` edges. Feature progress is "
                                + "explicitly in scope, but ephemeral per-turn state (\"fixed the "
                                + "test\") and scratch todo lists are not. When a feature plan or "
                                + "progress fact changes, update or delete the superseded observation "
                                + "with `nucleic_knowledge_edit` instead of appending a dated journal. "
                                + "Do not store anything a reader trivially derives from opening one "
                                + "file. Write observations as "
                                + "ATOMIC facts — one claim per string — because a later session "
                                + "retracts them one at a time. Anchor entities to the "
                                + "repo-relative files they describe, and link them with typed "
                                + "relations (\"MergeQueue\" —serializes→ \"WorktreeMerge\"); a "
                                + "non-empty graph should not gain a degree-zero entity unless the "
                                + "concept is genuinely independent. Before inventing a name, "
                                + "reuse the exact entity names supplied in the session briefing "
                                + "or call `nucleic_knowledge_search` with no query, then `_get` "
                                + "the likely neighbors. Include the new entity's relation(s) in "
                                + "THIS SAME CALL whenever possible. The reply's "
                                + "`unlinked_entities` and `unlinked_entity_count` are a mandatory "
                                + "connectivity review: if your new entity appears there, either "
                                + "link it in a follow-up add or deliberately confirm from the "
                                + "graph context that it stands alone. A "
                                + "relation endpoint that does not exist yet is created for you. "
                                + "Adding is safe and idempotent: an exact-duplicate observation "
                                + "and a duplicate relation are skipped, and an entity that already "
                                + "exists is EXTENDED, never overwritten — `type` applies only when "
                                + "the entity is created, so a careless add cannot reclassify the "
                                + "graph (use `nucleic_knowledge_edit` for that). The reply reports "
                                + "exactly what was created, extended, auto-created, and skipped. "
                                + "Prefer adding a little as you go over saving it all for the end "
                                + "of the session."),
                        "inputSchema": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "entities": .object([
                                    "type": .string("array"),
                                    "description": .string(
                                        "Entities to create or extend. An entity with no usable "
                                            + "`name` is skipped."),
                                    "items": .object([
                                        "type": .string("object"),
                                        "properties": .object([
                                            "name": .object([
                                                "type": .string("string"),
                                                "description": .string(
                                                    "The entity's unique handle in this project, "
                                                        + "e.g. \"MergeQueue\". Reuse the existing "
                                                        + "name to extend an entity."),
                                            ]),
                                            "type": .object([
                                                "type": .string("string"),
                                                "description": .string(
                                                    "Free-form lowercase classifier — "
                                                        + "\"feature\", \"component\", \"decision\", "
                                                        + "\"convention\", \"person\". Use `feature` "
                                                        + "for a living description, plan, and "
                                                        + "implementation-progress record. Applied ONLY "
                                                        + "when the entity is created; it never "
                                                        + "reclassifies an existing entity."),
                                            ]),
                                            "observations": .object([
                                                "type": .string("array"),
                                                "items": .object(["type": .string("string")]),
                                                "description": .string(
                                                    "Atomic, durable facts — one claim per string. "
                                                        + "Exact duplicates are skipped. Blank "
                                                        + "strings are dropped."),
                                            ]),
                                            "anchors": .object([
                                                "type": .string("array"),
                                                "description": .string(
                                                    "Repo files this entity is about, so a later "
                                                        + "search by `path` finds it."),
                                                "items": .object([
                                                    "type": .string("object"),
                                                    "properties": .object([
                                                        "path": .object([
                                                            "type": .string("string"),
                                                            "description": .string(
                                                                "Repo-relative path, e.g. "
                                                                    + "\"Sources/App/Store.swift\"."),
                                                        ]),
                                                        "detail": .object([
                                                            "type": .string("string"),
                                                            "description": .string(
                                                                "Optional note about WHAT in that "
                                                                    + "file matters — a symbol, a "
                                                                    + "section."),
                                                        ]),
                                                    ]),
                                                    "required": .array([.string("path")]),
                                                ]),
                                            ]),
                                        ]),
                                        "required": .array([.string("name")]),
                                    ]),
                                ]),
                                "relations": .object([
                                    "type": .string("array"),
                                    "description": .string(
                                        "Typed directed edges. Either endpoint that does not exist "
                                            + "is auto-created, so you never need a separate call "
                                            + "for the endpoints. Duplicate edges are skipped. An "
                                            + "entry missing `from`, `to`, or `type` is skipped."),
                                    "items": .object([
                                        "type": .string("object"),
                                        "properties": .object([
                                            "from": .object([
                                                "type": .string("string"),
                                                "description": .string("Source entity name."),
                                            ]),
                                            "to": .object([
                                                "type": .string("string"),
                                                "description": .string("Target entity name."),
                                            ]),
                                            "type": .object([
                                                "type": .string("string"),
                                                "description": .string(
                                                    "The verb, read from `from` to `to` — "
                                                        + "\"depends_on\", \"serializes\", "
                                                        + "\"supersedes\"."),
                                            ]),
                                        ]),
                                        "required": .array([
                                            .string("from"), .string("to"), .string("type"),
                                        ]),
                                    ]),
                                ]),
                            ]),
                        ]),
                    ]))
                tools.append(
                    .object([
                        "name": .string(Self.knowledgeEditToolName),
                        "description": .string(
                            "CURATE this project's knowledge graph: correct what went stale, retract "
                                + "what turned out wrong, and delete what no longer exists. This is "
                                + "the counterpart to `nucleic_knowledge_add` — add appends, edit "
                                + "changes and removes. When you discover that a recorded fact is "
                                + "now false, FIX THE OBSERVATION rather than adding a contradicting "
                                + "one; a graph full of mutually contradictory claims is worse than "
                                + "no graph, because the next session cannot tell which claim won. "
                                + "In particular, keep `feature` plan and progress observations "
                                + "current by updating or deleting superseded state rather than "
                                + "accumulating a chronological journal. "
                                + "Observations are addressed by the `id` "
                                + "`nucleic_knowledge_search`/`_get` handed you, entities by name. "
                                + "`delete_entity` CASCADES — it takes the entity's observations, "
                                + "its anchors, and every relation at either end — so prefer "
                                + "renaming or reclassifying when the thing still exists under "
                                + "another guise, and `merge_entities` when it exists TWICE: two "
                                + "names for one thing become one entity with both names' facts "
                                + "rather than one of them thrown away. Operations are applied IN "
                                + "ORDER and reported "
                                + "individually: a failure (a stale id, a name that moved) does not "
                                + "abandon the operations after it, so read every entry of "
                                + "`operations` in the reply rather than just `ok`. An operation "
                                + "whose `op` is unrecognized, or that omits a field that `op` "
                                + "requires, is DROPPED before execution — its siblings still run, "
                                + "and the outcome list will be shorter than the batch you sent; if "
                                + "NOTHING in the batch is readable the whole call is denied with a "
                                + "message rather than reported as a vacuous success. The reply "
                                + "also returns every visible degree-zero node as "
                                + "`unlinked_entities`; review it after deleting an entity or "
                                + "relation, because that edit may have disconnected a neighbor."),
                        "inputSchema": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "operations": .object([
                                    "type": .string("array"),
                                    "description": .string(
                                        "The mutations to apply, in order. Each object is "
                                            + "discriminated by `op`: `rename_entity` {name, "
                                            + "new_name} keeps observations/relations/anchors; "
                                            + "`set_entity_type` {name, type} reclassifies; "
                                            + "`merge_entities` {source, into} folds one entity "
                                            + "into another and deletes it, moving observations "
                                            + "(with their ids and provenance), anchors and "
                                            + "relations onto the survivor and dropping whatever "
                                            + "it already had; `delete_entity` {name} removes the "
                                            + "entity AND everything hanging off it; "
                                            + "`update_observation` "
                                            + "{id, text} rewrites one fact in place; "
                                            + "`delete_observation` {id} retracts one fact; "
                                            + "`delete_relation` {from, to, type} removes one "
                                            + "directed edge (all three must match); `add_anchor` "
                                            + "{entity, path, detail?} ties an entity to a file; "
                                            + "`remove_anchor` {entity, path} unties it."),
                                    "items": .object([
                                        "type": .string("object"),
                                        "properties": .object([
                                            "op": .object([
                                                "type": .string("string"),
                                                "enum": .array([
                                                    .string("rename_entity"),
                                                    .string("set_entity_type"),
                                                    .string("merge_entities"),
                                                    .string("delete_entity"),
                                                    .string("update_observation"),
                                                    .string("delete_observation"),
                                                    .string("delete_relation"),
                                                    .string("add_anchor"),
                                                    .string("remove_anchor"),
                                                ]),
                                                "description": .string(
                                                    "Which mutation this object is."),
                                            ]),
                                            "name": .object([
                                                "type": .string("string"),
                                                "description": .string(
                                                    "Entity name — for rename_entity, "
                                                        + "set_entity_type, delete_entity."),
                                            ]),
                                            "new_name": .object([
                                                "type": .string("string"),
                                                "description": .string(
                                                    "The new name — rename_entity only. Fails if "
                                                        + "already taken; use merge_entities when "
                                                        + "the name is taken by the same thing."),
                                            ]),
                                            "source": .object([
                                                "type": .string("string"),
                                                "description": .string(
                                                    "The entity to fold in and delete — "
                                                        + "merge_entities only."),
                                            ]),
                                            "into": .object([
                                                "type": .string("string"),
                                                "description": .string(
                                                    "The entity that survives the merge, keeping "
                                                        + "its own name and type — merge_entities "
                                                        + "only."),
                                            ]),
                                            "type": .object([
                                                "type": .string("string"),
                                                "description": .string(
                                                    "The new classifier for set_entity_type, or the "
                                                        + "relation type for delete_relation."),
                                            ]),
                                            "id": .object([
                                                "type": .string("integer"),
                                                "description": .string(
                                                    "Observation id from a search/get reply — "
                                                        + "update_observation, "
                                                        + "delete_observation."),
                                            ]),
                                            "text": .object([
                                                "type": .string("string"),
                                                "description": .string(
                                                    "Replacement observation text — "
                                                        + "update_observation only."),
                                            ]),
                                            "from": .object([
                                                "type": .string("string"),
                                                "description": .string(
                                                    "Source entity — delete_relation only."),
                                            ]),
                                            "to": .object([
                                                "type": .string("string"),
                                                "description": .string(
                                                    "Target entity — delete_relation only."),
                                            ]),
                                            "entity": .object([
                                                "type": .string("string"),
                                                "description": .string(
                                                    "Entity the anchor hangs off — add_anchor, "
                                                        + "remove_anchor."),
                                            ]),
                                            "path": .object([
                                                "type": .string("string"),
                                                "description": .string(
                                                    "Repo-relative anchor path — add_anchor, "
                                                        + "remove_anchor."),
                                            ]),
                                            "detail": .object([
                                                "type": .string("string"),
                                                "description": .string(
                                                    "Optional note on the anchor — add_anchor "
                                                        + "only."),
                                            ]),
                                        ]),
                                        "required": .array([.string("op")]),
                                    ]),
                                ])
                            ]),
                            "required": .array([.string("operations")]),
                        ]),
                    ]))
            }
            // Obsidian is one registered capability with thirteen focused operations. The schemas
            // make the approval tier explicit so an agent knows which call will pause for a human.
            if obsidianHandlers[token] != nil {
                func obsidianTool(
                    _ name: String, _ description: String,
                    properties: [String: JSONValue], required: [String] = [],
                    readOnly: Bool = false
                ) -> JSONValue {
                    var schema: [String: JSONValue] = [
                        "name": .string(name),
                        "description": .string(description),
                        "inputSchema": .object([
                            "type": .string("object"),
                            "properties": .object(properties),
                            "required": .array(required.map(JSONValue.string)),
                        ]),
                    ]
                    if readOnly {
                        schema["annotations"] = .object(["readOnlyHint": .bool(true)])
                    }
                    return .object(schema)
                }
                func obsidianString(_ description: String) -> JSONValue {
                    .object(["type": .string("string"), "description": .string(description)])
                }
                func obsidianBool(_ description: String) -> JSONValue {
                    .object(["type": .string("boolean"), "description": .string(description)])
                }
                func obsidianEnum(_ values: [String], _ description: String) -> JSONValue {
                    .object([
                        "type": .string("string"),
                        "enum": .array(values.map(JSONValue.string)),
                        "description": .string(description),
                    ])
                }
                let vault = obsidianString(
                    "Optional opaque vault id from obsidian_status or obsidian_list(kind=vaults).")
                let path = obsidianString(
                    "Vault-relative path. Call obsidian_list before guessing a note or folder path.")
                let ifMatch = obsidianString(
                    "Optional etag from obsidian_read; the mutation fails if the note changed.")

                tools.append(obsidianTool(
                    Self.obsidianStatusToolName,
                    "Inspect Obsidian connectivity, capability tier, configured vaults, and the "
                        + "selected vault. Read-only and unattended.",
                    properties: ["vault_id": vault], readOnly: true))
                tools.append(obsidianTool(
                    Self.obsidianListToolName,
                    "List vaults, notes, folders, canvases, plugins, commands, or templates. Paths "
                        + "are vault-relative: CALL THIS BEFORE guessing a path. Read-only and unattended.",
                    properties: [
                        "vault_id": vault,
                        "kind": obsidianEnum(
                            ObsidianListKind.allCases.map(\.rawValue), "What to list (default notes)."),
                        "path": path,
                        "recursive": obsidianBool("Recurse below path (default true)."),
                    ], readOnly: true))
                tools.append(obsidianTool(
                    Self.obsidianReadToolName,
                    "Read one note or canvas. The path is vault-relative; call obsidian_list before "
                        + "guessing it. Read-only and unattended; the result includes an etag for safe edits.",
                    properties: ["vault_id": vault, "path": path], required: ["path"],
                    readOnly: true))
                tools.append(obsidianTool(
                    Self.obsidianSearchToolName,
                    "Search Obsidian content, optionally below a vault-relative path. Call "
                        + "obsidian_list before guessing a path. Read-only and unattended.",
                    properties: [
                        "vault_id": vault,
                        "query": obsidianString("Search text."),
                        "mode": .object([
                            "type": .string("string"),
                            "enum": .array(["text", "tag", "property"].map(JSONValue.string)),
                            "default": .string("text"),
                            "description": .string(
                                "Search mode: text = full-text; tag = tag search; property = frontmatter-property search."),
                        ]),
                        "path": path,
                        "limit": .object([
                            "type": .string("integer"),
                            "minimum": .number(1),
                            "maximum": .number(100),
                            "description": .string("Maximum results (default 50, silently clamped to 1–100)."),
                        ]),
                    ], required: ["query"], readOnly: true))
                tools.append(obsidianTool(
                    Self.obsidianGraphToolName,
                    "Inspect graph, backlink, link, unresolved-link, orphan, outline, or tag data. "
                        + "Any path is vault-relative; call obsidian_list before guessing it. Read-only and unattended.",
                    properties: [
                        "vault_id": vault,
                        "kind": obsidianEnum([
                            "graph", "backlinks", "links", "unresolved", "orphans", "outline", "tags",
                        ], "Graph query kind (default graph)."),
                        "path": path,
                    ], readOnly: true))
                tools.append(obsidianTool(
                    Self.obsidianWatchToolName,
                    "Subscribe to filtered vault events, or unsubscribe by subscription_id. Paths "
                        + "are vault-relative; call obsidian_list before guessing a prefix. Read-only and "
                        + "unattended. Subscribed events arrive as fresh session turns; at most five may be active.",
                    properties: [
                        "action": obsidianEnum(["subscribe", "unsubscribe"], "Default subscribe."),
                        "vault_id": vault,
                        "subscription_id": obsidianString("Required to unsubscribe."),
                        "path_prefix": obsidianString("Optional vault-relative path prefix."),
                        "event_types": .object([
                            "type": .string("array"),
                            "items": .object(["type": .string("string")]),
                            "description": .string("Optional event-type filter; empty means all events."),
                        ]),
                    ], readOnly: true))
                tools.append(obsidianTool(
                    Self.obsidianWriteToolName,
                    "Create, overwrite, append to, or prepend to a note. The path is vault-relative; "
                        + "call obsidian_list before guessing it. Requires approval; Allow Always is permitted.",
                    properties: [
                        "vault_id": vault, "path": path,
                        "content": obsidianString("Text to write."),
                        "mode": obsidianEnum(
                            ["create", "overwrite", "append", "prepend"], "Write mode (default create)."),
                        "if_match": ifMatch,
                        "create_dirs": obsidianBool("Create missing parent folders (default false)."),
                        "daily": obsidianBool("Target the configured daily note (default false)."),
                        "template": obsidianString("Optional Obsidian template name."),
                    ], required: ["path", "content", "mode"]))
                tools.append(obsidianTool(
                    Self.obsidianPatchToolName,
                    "Apply a structured patch to a vault-relative note. Call obsidian_list before "
                        + "guessing the path. Requires approval; Allow Always is permitted.",
                    properties: [
                        "vault_id": vault, "path": path,
                        "patch": .object(["description": .string("Bridge-defined structured patch value.")]),
                        "if_match": ifMatch,
                    ], required: ["path", "patch"]))
                tools.append(obsidianTool(
                    Self.obsidianMoveToolName,
                    "Move a note while Obsidian updates links. Both paths are vault-relative; call "
                        + "obsidian_list before guessing them. Requires approval; Allow Always is permitted.",
                    properties: [
                        "vault_id": vault,
                        "from": obsidianString("Existing vault-relative path."),
                        "to": obsidianString("Destination vault-relative path."),
                        "if_match": ifMatch,
                        "create_dirs": obsidianBool("Create missing destination folders (default false)."),
                    ], required: ["from", "to"]))
                tools.append(obsidianTool(
                    Self.obsidianDeleteToolName,
                    "Delete a vault-relative note. Call obsidian_list before guessing the path. Moving "
                        + "to trash requires approval and may be remembered; permanent=true always prompts "
                        + "for a one-off decision and never permits Allow Always.",
                    properties: [
                        "vault_id": vault, "path": path,
                        "permanent": obsidianBool("Permanently delete instead of trash (default false)."),
                        "if_match": ifMatch,
                    ], required: ["path"]))
                tools.append(obsidianTool(
                    Self.obsidianOpenToolName,
                    "Open Obsidian, optionally at a vault-relative note. Call obsidian_list before "
                        + "guessing the path. Requires approval; Allow Always is permitted.",
                    properties: [
                        "vault_id": vault, "path": path,
                        "new_leaf": obsidianBool("Open in a new leaf (default false)."),
                    ]))
                tools.append(obsidianTool(
                    Self.obsidianCommandToolName,
                    "List or execute Obsidian commands. Prefer obsidian_list(kind=commands) for an "
                        + "unattended inventory. Execution always prompts for a one-off decision and "
                        + "never permits Allow Always.",
                    properties: [
                        "vault_id": vault,
                        "action": obsidianEnum(["list", "execute"], "Default list."),
                        "id": obsidianString("Command id; required for execute."),
                    ]))
                tools.append(obsidianTool(
                    Self.obsidianPluginsToolName,
                    "Mutate plugin state or settings. Use obsidian_list(kind=plugins) for unattended "
                        + "inventory. Every call to this tool always prompts for a one-off decision and "
                        + "never permits Allow Always.",
                    properties: [
                        "vault_id": vault,
                        "action": obsidianEnum([
                            "list", "enable", "disable", "install", "uninstall", "reload",
                            "restrict", "settingsGet", "settingsSet",
                        ], "Plugin operation (default list)."),
                        "id": obsidianString("Plugin id."),
                        "version": obsidianString("Plugin version for install."),
                        "restricted": obsidianBool("Restricted-mode value."),
                        "setting": obsidianString("Setting key."),
                        "value": .object(["description": .string("Setting value for settingsSet.")]),
                    ]))
            }
        return tools
    }

    private func callHostTool(
        id: JSONValue, toolName: String?, arguments: JSONValue?, token: String
    ) async -> HTTPResponse {
        switch toolName {
            case Self.hostExecToolName:
                let call = HostExecCall(
                    command: arguments?["command"]?.stringValue ?? "",
                    reason: arguments?["reason"]?.stringValue ?? "",
                    shell: arguments?["shell"]?.stringValue,
                    hostState: arguments?["host_state"]?.stringValue)
                // No handler (tool shouldn't be visible) → refuse rather than run anything.
                guard let hostExecHandler = hostExecHandlers[token] else {
                    return toolResult(
                        id: id,
                        text: HostExecReply.denied(message: "Host execution is not enabled.")
                            .wireJSON())
                }
                // Suspends until the user approves and the host command finishes (HOST_EXEC) — or
                // until the user taps Skip on the running card, which abandons the wait and hands the
                // agent a "skipped" reply so it stops blocking on a hung command.
                let reply = await runSkippable(
                    name: toolName ?? Self.hostExecToolName, command: call.command,
                    work: { await hostExecHandler(call) },
                    skipped: HostExecReply.denied(message: Self.skippedReplyMessage))
                return toolResult(id: id, text: reply.wireJSON())

            case Self.copyArtifactToolName:
                let call = CopyArtifactCall(
                    source: arguments?["source"]?.stringValue ?? "",
                    destination: arguments?["destination"]?.stringValue ?? "")
                guard let copyArtifactHandler = copyArtifactHandlers[token] else {
                    return toolResult(
                        id: id,
                        text: CopyArtifactReply.denied(
                            message: "Artifact copying is not enabled in this session.").wireJSON())
                }
                let reply = await copyArtifactHandler(call)
                return toolResult(id: id, text: reply.wireJSON())

            case Self.macVMExecToolName:
                let call = MacVMExecCall(
                    command: arguments?["command"]?.stringValue ?? "",
                    reason: arguments?["reason"]?.stringValue ?? "",
                    longRunning: arguments?["long_running"]?.boolValue ?? false)
                guard let macVMExecHandler = macVMExecHandlers[token] else {
                    return toolResult(
                        id: id,
                        text: MacVMExecReply.denied(message: "The macOS VM is not enabled.")
                            .wireJSON())
                }
                // Suspends until the user approves and the in-VM command finishes — or until the user
                // taps Skip on the running card, abandoning the wait with a "skipped" reply.
                let reply = await runSkippable(
                    name: toolName ?? Self.macVMExecToolName, command: call.command,
                    work: { await macVMExecHandler(call) },
                    skipped: MacVMExecReply.denied(message: Self.skippedReplyMessage))
                return toolResult(id: id, text: reply.wireJSON())

            case Self.macVMClearNotificationsToolName:
                guard let macVMClearNotificationsHandler = macVMClearNotificationsHandlers[token] else {
                    return toolResult(
                        id: id,
                        text: MacVMExecReply.denied(message: "The macOS VM is not enabled.")
                            .wireJSON())
                }
                let clearReply = await macVMClearNotificationsHandler(MacVMClearNotificationsCall())
                return toolResult(id: id, text: clearReply.wireJSON())

            case Self.macVMComputerToolName:
                let call = MacVMComputerCall(
                    action: arguments?["action"]?.stringValue ?? "screenshot",
                    x: arguments?["x"]?.intValue,
                    y: arguments?["y"]?.intValue,
                    text: arguments?["text"]?.stringValue,
                    ref: arguments?["ref"]?.stringValue,
                    value: arguments?["value"]?.stringValue,
                    url: arguments?["url"]?.stringValue,
                    scrollDirection: arguments?["scroll_direction"]?.stringValue,
                    scrollAmount: arguments?["scroll_amount"]?.intValue,
                    durationMs: arguments?["duration_ms"]?.intValue)
                guard let macVMComputerHandler = macVMComputerHandlers[token] else {
                    return toolResult(
                        id: id,
                        text: MacVMComputerReply.denied(message: "VM computer-use is not enabled.")
                            .deniedJSON())
                }
                // Runs the action in the VM and returns the post-action screenshot as image content.
                switch await macVMComputerHandler(call) {
                case .denied(let message):
                    return toolResult(
                        id: id, text: MacVMComputerReply.denied(message: message).deniedJSON())
                case .ok(let text, let image):
                    if let image {
                        return toolResult(id: id, text: text, imageBase64: image)
                    }
                    return toolResult(id: id, text: text)
                }

            case Self.macVMComputerBatchToolName:
                let call = Self.parseComputerBatchCall(arguments)
                guard let handler = macVMComputerBatchHandlers[token] else {
                    return toolResult(
                        id: id,
                        text: MacVMComputerBatchReply.denied(message: "VM computer-use is not enabled.")
                            .deniedJSON())
                }
                return batchToolResult(id: id, reply: await handler(call))

            case Self.macVMOperatorToolName:
                let call = MacVMOperatorCall(
                    reason: arguments?["reason"]?.stringValue ?? "",
                    instructions: arguments?["instructions"]?.stringValue ?? "")
                guard let macVMOperatorHandler = macVMOperatorHandlers[token] else {
                    return toolResult(
                        id: id,
                        text: MacVMOperatorReply.denied(message: "The macOS VM is not enabled.")
                            .wireJSON())
                }
                // Suspends until the user finishes operating the VM (or declines).
                let reply = await macVMOperatorHandler(call)
                return toolResult(id: id, text: reply.wireJSON())

            case Self.linuxVMExecToolName:
                let call = MacVMExecCall(
                    command: arguments?["command"]?.stringValue ?? "",
                    reason: arguments?["reason"]?.stringValue ?? "",
                    longRunning: arguments?["long_running"]?.boolValue ?? false)
                guard let linuxVMExecHandler = linuxVMExecHandlers[token] else {
                    return toolResult(
                        id: id,
                        text: MacVMExecReply.denied(message: "The Linux VM is not enabled.")
                            .wireJSON())
                }
                // Skippable like the other exec tools: Skip abandons a hung in-VM command.
                let reply = await runSkippable(
                    name: toolName ?? Self.linuxVMExecToolName, command: call.command,
                    work: { await linuxVMExecHandler(call) },
                    skipped: MacVMExecReply.denied(message: Self.skippedReplyMessage))
                return toolResult(id: id, text: reply.wireJSON())

            case Self.linuxVMComputerToolName:
                let call = MacVMComputerCall(
                    action: arguments?["action"]?.stringValue ?? "screenshot",
                    x: arguments?["x"]?.intValue,
                    y: arguments?["y"]?.intValue,
                    text: arguments?["text"]?.stringValue,
                    ref: arguments?["ref"]?.stringValue,
                    value: arguments?["value"]?.stringValue,
                    url: arguments?["url"]?.stringValue,
                    scrollDirection: arguments?["scroll_direction"]?.stringValue,
                    scrollAmount: arguments?["scroll_amount"]?.intValue,
                    durationMs: arguments?["duration_ms"]?.intValue)
                guard let linuxVMComputerHandler = linuxVMComputerHandlers[token] else {
                    return toolResult(
                        id: id,
                        text: MacVMComputerReply.denied(message: "VM computer-use is not enabled.")
                            .deniedJSON())
                }
                switch await linuxVMComputerHandler(call) {
                case .denied(let message):
                    return toolResult(
                        id: id, text: MacVMComputerReply.denied(message: message).deniedJSON())
                case .ok(let text, let image):
                    if let image {
                        return toolResult(id: id, text: text, imageBase64: image)
                    }
                    return toolResult(id: id, text: text)
                }

            case Self.linuxVMComputerBatchToolName:
                let call = Self.parseComputerBatchCall(arguments)
                guard let handler = linuxVMComputerBatchHandlers[token] else {
                    return toolResult(
                        id: id,
                        text: MacVMComputerBatchReply.denied(message: "VM computer-use is not enabled.")
                            .deniedJSON())
                }
                return batchToolResult(id: id, reply: await handler(call))

            case Self.linuxContainerToolName:
                let call = ContainerToolCall(
                    op: arguments?["op"]?.stringValue ?? "",
                    name: arguments?["name"]?.stringValue,
                    image: arguments?["image"]?.stringValue,
                    command: arguments?["command"]?.stringValue,
                    workdir: arguments?["workdir"]?.stringValue,
                    timeoutMs: arguments?["timeout_ms"]?.intValue,
                    reason: arguments?["reason"]?.stringValue ?? "")
                guard let linuxContainerHandler = linuxContainerHandlers[token] else {
                    return toolResult(
                        id: id,
                        text: ContainerToolReply.denied(
                            message: "Agent-managed containers are not enabled.").wireJSON())
                }
                let reply = await linuxContainerHandler(call)
                return toolResult(id: id, text: reply.wireJSON())

            // Both names dispatch here: a CLI resumed against a transcript recorded before the
            // rename can still call the tool by its old name.
            case Self.orchestraWorkerToolName, Self.legacyOrchestraWorkerToolName:
                let call = OrchestraWorkerCall(
                    task: arguments?["task"]?.stringValue ?? "",
                    prompt: arguments?["prompt"]?.stringValue ?? "",
                    batch: Self.trimmedNonEmpty(arguments?["batch"]?.stringValue),
                    files: Self.parseFileScopes(arguments?["files"]),
                    intent: Self.parseTaskIntent(arguments),
                    rebindWorkerID: Self.trimmedNonEmpty(arguments?["worker_id"]?.stringValue),
                    readOnly: arguments?["read_only"]?.boolValue ?? false)
                guard let orchestraWorkerHandler = orchestraWorkerHandlers[token] else {
                    return toolResult(
                        id: id,
                        text: OrchestraWorkerResult.denied(
                            message: "Nucleic-managed Orchestra workers are not enabled.")
                            .wireJSON())
                }
                let reply = await orchestraWorkerHandler(call)
                return toolResult(id: id, text: reply.wireJSON())

            case Self.orchestraPlanToolName:
                let call = Self.parsePlanCall(arguments)
                guard let planHandler = orchestraPlanHandlers[token] else {
                    return toolResult(
                        id: id,
                        text: OrchestraPlanResult.denied(
                            message: "Orchestra plan delegation is not enabled for this session.")
                            .wireJSON())
                }
                let reply = await planHandler(call)
                return toolResult(id: id, text: reply.wireJSON())

            case Self.askUserToolName:
                let input = arguments ?? .object([:])
                guard let askUserHandler = askUserHandlers[token] else {
                    return toolResult(
                        id: id,
                        text: AskUserResult.unavailable(
                            message: "Asking the user isn't available in this session; proceed on your "
                                + "best judgment.").wireJSON())
                }
                guard let questions = AskUserQuestion.questions(from: input),
                    questions.contains(where: { !$0.question.isEmpty })
                else {
                    return toolResult(
                        id: id,
                        text: AskUserResult.unavailable(
                            message: "No questions to ask: pass `questions` as a non-empty array of "
                                + "{question, options:[{label}]}.").wireJSON())
                }
                // Suspends until the human answers; cancelled by `unregister` if the run ends first.
                let reply = await askUserHandler(AskUserCall(questions: questions, input: input))
                return toolResult(id: id, text: reply.wireJSON())

            case Self.planReviewToolName:
                let input = arguments ?? .object([:])
                guard let planReviewHandler = planReviewHandlers[token] else {
                    return toolResult(
                        id: id,
                        text: PlanReviewResult.denied(
                            message: "Plan review is not available in this session; do not treat the plan as approved.")
                            .wireJSON())
                }
                guard let plan = PlanReview.plan(from: input) else {
                    return toolResult(
                        id: id,
                        text: PlanReviewResult.denied(
                            message: "No plan was submitted. Pass a non-empty Markdown `plan` and request review again.")
                            .wireJSON())
                }
                // Suspends until the human accepts, requests a revision, or denies the plan.
                let reply = await planReviewHandler(PlanReviewCall(plan: plan, input: input))
                return toolResult(id: id, text: reply.wireJSON())

            case Self.orchestraSuperviseToolName:
                let awaitedBatch = Self.trimmedNonEmpty(arguments?["batch"]?.stringValue)
                guard let superviseHandler = orchestraSuperviseHandlers[token] else {
                    return toolResult(
                        id: id,
                        text: OrchestraSuperviseResult(events: [], remainingRunning: 0).wireJSON())
                }
                // Suspends (like `approve`) until the supervisor's workers report events — or until the
                // awaited batch finishes; the handler task is cancelled by `unregister` if the
                // supervisor's run ends first.
                let reply = await superviseHandler(awaitedBatch)
                return toolResult(id: id, text: reply.wireJSON())

            case Self.orchestraReplyToWorkerToolName:
                let call = OrchestraReplyToWorkerCall(
                    workerID: arguments?["worker_id"]?.stringValue ?? "",
                    reply: arguments?["reply"]?.stringValue ?? "",
                    files: Self.parseFileScopes(arguments?["files"]),
                    scopeMode: OrchestraScopeMode.parse(arguments?["scope_mode"]?.stringValue))
                guard let replyHandler = orchestraReplyToWorkerHandlers[token] else {
                    return toolResult(
                        id: id,
                        text: OrchestraReplyResult.unknown(
                            message: "Orchestra supervision is not enabled for this session.")
                            .wireJSON())
                }
                let reply = await replyHandler(call)
                return toolResult(id: id, text: reply.wireJSON())

            case Self.orchestraArchiveSubsessionToolName:
                let workerID = arguments?["worker_id"]?.stringValue ?? ""
                guard let archiveHandler = orchestraArchiveSubsessionHandlers[token] else {
                    return toolResult(
                        id: id,
                        text: OrchestraArchiveSubsessionResult.denied(
                            message: "Orchestra supervision is not enabled for this session.")
                            .wireJSON())
                }
                let reply = await archiveHandler(workerID)
                return toolResult(id: id, text: reply.wireJSON())

            case Self.orchestraUpdateWorkerToolName:
                let call = OrchestraUpdateWorkerCall(
                    workerID: arguments?["worker_id"]?.stringValue ?? "",
                    files: Self.parseFileScopes(arguments?["files"]),
                    scopeMode: OrchestraScopeMode.parse(arguments?["scope_mode"]?.stringValue),
                    batch: Self.trimmedNonEmpty(arguments?["batch"]?.stringValue),
                    batchPurpose: Self.trimmedNonEmpty(arguments?["batch_purpose"]?.stringValue))
                guard let updateHandler = orchestraUpdateWorkerHandlers[token] else {
                    return toolResult(
                        id: id,
                        text: OrchestraWorkerUpdateResult.denied(
                            message: "Orchestra supervision is not enabled for this session.")
                            .wireJSON())
                }
                let reply = await updateHandler(call)
                return toolResult(id: id, text: reply.wireJSON())

            case Self.orchestraLedgerToolName:
                let call = OrchestraLedgerCall(
                    action: Self.trimmedNonEmpty(arguments?["action"]?.stringValue) ?? "list",
                    workerID: Self.trimmedNonEmpty(arguments?["worker_id"]?.stringValue),
                    toWorkerID: Self.trimmedNonEmpty(arguments?["to_worker_id"]?.stringValue),
                    paths: (arguments?["paths"]?.arrayValue ?? [])
                        .compactMap { Self.trimmedNonEmpty($0.stringValue) })
                guard let ledgerHandler = orchestraLedgerHandlers[token] else {
                    return toolResult(
                        id: id,
                        text: OrchestraLedgerResult.denied(
                            message: "Orchestra supervision is not enabled for this session.")
                            .wireJSON())
                }
                let reply = await ledgerHandler(call)
                return toolResult(id: id, text: reply.wireJSON())

            case Self.orchestraAskSupervisorToolName:
                let call = OrchestraAskSupervisorCall(
                    question: arguments?["question"]?.stringValue ?? "")
                guard let askHandler = orchestraAskSupervisorHandlers[token] else {
                    return toolResult(
                        id: id,
                        text: OrchestraAskSupervisorResult.unavailable(
                            message: "No supervisor is available; proceed autonomously.")
                            .wireJSON())
                }
                // Suspends until the supervisor replies via `nucleic_reply_to_worker`, or this
                // worker's own run ends (its token is unregistered → this handler task cancelled →
                // the AppStore side resumes it with an `.unavailable` answer).
                let reply = await askHandler(call)
                return toolResult(id: id, text: reply.wireJSON())

            case Self.meshSendMessageToolName:
                guard let sendHandler = meshSendMessageHandlers[token] else {
                    return toolResult(
                        id: id, text: "Mesh messaging is not enabled on this Mac.")
                }
                let request = MeshSendRequest(
                    to: arguments?["to"]?.stringValue,
                    sessionID: arguments?["session"]?.stringValue,
                    topic: arguments?["topic"]?.stringValue,
                    body: arguments?["body"]?.stringValue ?? "")
                return toolResult(id: id, text: await sendHandler(request))

            case Self.meshSubscribeTopicToolName:
                guard let subscribeHandler = meshSubscribeTopicHandlers[token] else {
                    return toolResult(
                        id: id, text: "Mesh messaging is not enabled on this Mac.")
                }
                let topic = arguments?["topic"]?.stringValue ?? ""
                return toolResult(id: id, text: await subscribeHandler(topic))

            case Self.meshWaitForMessageToolName:
                guard let waitHandler = meshWaitForMessageHandlers[token] else {
                    return toolResult(id: id, text: "Mesh messaging is not enabled on this Mac.")
                }
                let topic = arguments?["topic"]?.stringValue
                let timeout = arguments?["timeout_seconds"]?.intValue
                return toolResult(id: id, text: await waitHandler(topic, timeout))

            case Self.monitorToolName:
                guard let monitorHandler = monitorHandlers[token] else {
                    return toolResult(id: id, text: "Monitoring is not available in this session.")
                }
                let ws = arguments?["ws"]
                let call = MonitorCall(
                    command: arguments?["command"]?.stringValue ?? "",
                    wsURL: ws?["url"]?.stringValue,
                    wsProtocols: ws?["protocols"]?.arrayValue?.compactMap(\.stringValue) ?? [],
                    description: arguments?["description"]?.stringValue ?? "",
                    container: arguments?["container"]?.stringValue,
                    timeoutMs: arguments?["timeout_ms"]?.intValue,
                    persistent: arguments?["persistent"]?.boolValue ?? false)
                return toolResult(id: id, text: await monitorHandler(call))

            case Self.macVMControlToolName:
                let call = VMControlCall(op: arguments?["op"]?.stringValue ?? "")
                guard let macVMControlHandler = macVMControlHandlers[token] else {
                    return toolResult(
                        id: id,
                        text: VMControlReply.denied(message: "The macOS VM is not enabled.")
                            .wireJSON())
                }
                let reply = await macVMControlHandler(call)
                return toolResult(id: id, text: reply.wireJSON())

            case Self.linuxVMControlToolName:
                let call = VMControlCall(op: arguments?["op"]?.stringValue ?? "")
                guard let linuxVMControlHandler = linuxVMControlHandlers[token] else {
                    return toolResult(
                        id: id,
                        text: VMControlReply.denied(message: "The Linux VM is not enabled.")
                            .wireJSON())
                }
                let reply = await linuxVMControlHandler(call)
                return toolResult(id: id, text: reply.wireJSON())

            case Self.pullRequestReviewToolName:
                guard let pullRequestReviewHandler = pullRequestReviewHandlers[token] else {
                    return toolResult(id: id, text: Self.pullRequestReviewUnavailableMessage)
                }
                guard let arguments, let review = PullRequestReview.review(from: arguments) else {
                    // Denied rather than silently accepted: a review with nothing in it would come
                    // back as a success the agent believes, and the findings would be lost.
                    return toolResult(
                        id: id,
                        text: "That call carried no review. `summary` is what the verdict rests on, "
                            + "and each entry of `findings` needs at least a `title`. Nothing was "
                            + "recorded — call again with the findings filled in.")
                }
                return toolResult(id: id, text: await pullRequestReviewHandler(review))

            case Self.obsidianStatusToolName:
                let request = Self.parseObsidianStatusRequest(arguments)
                guard let handlers = obsidianHandlers[token] else {
                    return toolResult(id: id, text: ObsidianWire.denied(Self.obsidianUnavailableMessage))
                }
                return toolResult(id: id, text: await handlers.status(request).wireJSON())

            case Self.obsidianListToolName:
                let request = Self.parseObsidianListRequest(arguments)
                guard let handlers = obsidianHandlers[token] else {
                    return toolResult(id: id, text: ObsidianWire.denied(Self.obsidianUnavailableMessage))
                }
                return toolResult(id: id, text: await handlers.list(request).wireJSON())

            case Self.obsidianReadToolName:
                let request = Self.parseObsidianReadRequest(arguments)
                guard let handlers = obsidianHandlers[token] else {
                    return toolResult(id: id, text: ObsidianWire.denied(Self.obsidianUnavailableMessage))
                }
                return toolResult(id: id, text: await handlers.read(request).wireJSON())

            case Self.obsidianSearchToolName:
                let request = Self.parseObsidianSearchRequest(arguments)
                guard let handlers = obsidianHandlers[token] else {
                    return toolResult(id: id, text: ObsidianWire.denied(Self.obsidianUnavailableMessage))
                }
                return toolResult(id: id, text: await handlers.search(request).wireJSON())

            case Self.obsidianGraphToolName:
                let request = Self.parseObsidianGraphRequest(arguments)
                guard let handlers = obsidianHandlers[token] else {
                    return toolResult(id: id, text: ObsidianWire.denied(Self.obsidianUnavailableMessage))
                }
                return toolResult(id: id, text: await handlers.graph(request).wireJSON())

            case Self.obsidianWatchToolName:
                let request = Self.parseObsidianWatchRequest(arguments)
                guard let handlers = obsidianHandlers[token] else {
                    return toolResult(id: id, text: ObsidianWire.denied(Self.obsidianUnavailableMessage))
                }
                return toolResult(id: id, text: await handlers.watch(request).wireJSON())

            case Self.obsidianWriteToolName:
                let request = Self.parseObsidianWriteRequest(arguments)
                guard let handlers = obsidianHandlers[token] else {
                    return toolResult(id: id, text: ObsidianWire.denied(Self.obsidianUnavailableMessage))
                }
                return toolResult(id: id, text: await handlers.write(request).wireJSON())

            case Self.obsidianPatchToolName:
                let request = Self.parseObsidianPatchRequest(arguments)
                guard let handlers = obsidianHandlers[token] else {
                    return toolResult(id: id, text: ObsidianWire.denied(Self.obsidianUnavailableMessage))
                }
                return toolResult(id: id, text: await handlers.patch(request).wireJSON())

            case Self.obsidianMoveToolName:
                let request = Self.parseObsidianMoveRequest(arguments)
                guard let handlers = obsidianHandlers[token] else {
                    return toolResult(id: id, text: ObsidianWire.denied(Self.obsidianUnavailableMessage))
                }
                return toolResult(id: id, text: await handlers.move(request).wireJSON())

            case Self.obsidianDeleteToolName:
                let request = Self.parseObsidianDeleteRequest(arguments)
                guard let handlers = obsidianHandlers[token] else {
                    return toolResult(id: id, text: ObsidianWire.denied(Self.obsidianUnavailableMessage))
                }
                return toolResult(id: id, text: await handlers.delete(request).wireJSON())

            case Self.obsidianOpenToolName:
                let request = Self.parseObsidianOpenRequest(arguments)
                guard let handlers = obsidianHandlers[token] else {
                    return toolResult(id: id, text: ObsidianWire.denied(Self.obsidianUnavailableMessage))
                }
                return toolResult(id: id, text: await handlers.open(request).wireJSON())

            case Self.obsidianCommandToolName:
                let request = Self.parseObsidianCommandRequest(arguments)
                guard let handlers = obsidianHandlers[token] else {
                    return toolResult(id: id, text: ObsidianWire.denied(Self.obsidianUnavailableMessage))
                }
                return toolResult(id: id, text: await handlers.command(request).wireJSON())

            case Self.obsidianPluginsToolName:
                let request = Self.parseObsidianPluginsRequest(arguments)
                guard let handlers = obsidianHandlers[token] else {
                    return toolResult(id: id, text: ObsidianWire.denied(Self.obsidianUnavailableMessage))
                }
                return toolResult(id: id, text: await handlers.plugins(request).wireJSON())

            case Self.knowledgeSearchToolName:
                let request = Self.parseKnowledgeSearchRequest(arguments)
                guard let handlers = knowledgeHandlers[token] else {
                    return toolResult(
                        id: id,
                        text: KnowledgeSearchReply.denied(message: Self.knowledgeUnavailableMessage)
                            .wireJSON())
                }
                return toolResult(id: id, text: await handlers.search(request).wireJSON())

            case Self.knowledgeGetToolName:
                let request = Self.parseKnowledgeGetRequest(arguments)
                guard let handlers = knowledgeHandlers[token] else {
                    return toolResult(
                        id: id,
                        text: KnowledgeGetReply.denied(message: Self.knowledgeUnavailableMessage)
                            .wireJSON())
                }
                return toolResult(id: id, text: await handlers.get(request).wireJSON())

            case Self.knowledgeAddToolName:
                let request = Self.parseKnowledgeAddRequest(arguments)
                guard let handlers = knowledgeHandlers[token] else {
                    return toolResult(
                        id: id,
                        text: KnowledgeAddReply.denied(message: Self.knowledgeUnavailableMessage)
                            .wireJSON())
                }
                return toolResult(id: id, text: await handlers.add(request).wireJSON())

            case Self.knowledgeEditToolName:
                let request = Self.parseKnowledgeEditRequest(arguments)
                guard let handlers = knowledgeHandlers[token] else {
                    return toolResult(
                        id: id,
                        text: KnowledgeEditReply.denied(message: Self.knowledgeUnavailableMessage)
                            .wireJSON())
                }
                // A batch whose operations were ALL unreadable would otherwise reach the store as an
                // empty request and come back `{"ok":true,"applied_count":0}` — a success the agent
                // would believe. Deny it instead, and say why (the tool description promises this).
                if request.operations.isEmpty {
                    // Distinguish the two ways a batch arrives empty: no `operations` array at all
                    // (a single op flattened to the top level) is a shape mistake, and telling that
                    // caller its entries "were missing `op`" invites the identical retry. An empty
                    // array has no entries to have been unusable, so it reads as the shape mistake
                    // too.
                    let carriedOperations = !(arguments?["operations"]?.arrayValue ?? []).isEmpty
                    return toolResult(
                        id: id,
                        text: KnowledgeEditReply.denied(
                            message: carriedOperations
                                ? "No usable operations: every entry was missing `op`, named an "
                                    + "unknown `op`, or omitted a field that op requires."
                                : "`operations` must be a non-empty array of edit operations — wrap "
                                    + "each op object in the `operations` array.").wireJSON())
                }
                return toolResult(id: id, text: await handlers.edit(request).wireJSON())

            default:
                return rpcError(id: id, code: -32602, message: "Unknown tool")
            }
    }

    /// Handle a `POST /git-event` from the in-container `git` interceptor shim: bearer-token
    /// gated like the MCP route, but a plain JSON body `{argv, cwd, exitCode, subcommand,
    /// sessionId}`. Fire-and-forget — the registered handler returns immediately (it offloads
    /// any real work), so a report never blocks the agent's git call. Always 202s a known
    /// token (even on a malformed body) so the shim never retries or stalls; 401s an unknown one.
    private func handleGitEvent(_ request: HTTPRequest) -> HTTPResponse {
        let authorization = request.headers["authorization"] ?? ""
        let token = authorization.hasPrefix("Bearer ") ? String(authorization.dropFirst(7)) : ""
        guard let handler = gitReportHandlers[token] else {
            return HTTPResponse(
                status: 401, statusText: "Unauthorized", contentType: "application/json",
                body: Data(#"{"error":"invalid bearer token"}"#.utf8))
        }
        if let message = try? JSONValue(parsing: request.body) {
            let argv = (message["argv"]?.arrayValue ?? []).compactMap { $0.stringValue }
            handler(GitReportCall(
                argv: argv,
                cwd: message["cwd"]?.stringValue ?? "",
                exitCode: message["exitCode"]?.intValue ?? 0,
                subcommand: message["subcommand"]?.stringValue,
                sessionID: message["sessionId"]?.stringValue))
        }
        return HTTPResponse(status: 202, statusText: "Accepted", contentType: nil, body: Data())
    }

    /// Handle a `POST /git-gate` from the in-container `git` shim — the *blocking* counterpart of
    /// `handleGitEvent`, asked before the commit or push rather than told after it. Body is
    /// `{argv, cwd, message, context, sessionId}`; the reply is a ``GitGateDecision``.
    ///
    /// Every uncertain path **denies**, for the same reason `handleGhGate` does: this route's whole
    /// job is to keep something out of the user's history and off their remote until they have seen
    /// it, so an unknown token or a body it can't read must never become a write.
    private func handleGitGate(_ request: HTTPRequest) async -> HTTPResponse {
        func reply(_ decision: GitGateDecision) -> HTTPResponse {
            HTTPResponse(
                status: 200, statusText: "OK", contentType: "application/json",
                body: Data(decision.wireJSON().utf8))
        }
        let token = Self.bearerToken(of: request)
        guard let handler = gitGateHandlers[token] else {
            return HTTPResponse(
                status: 401, statusText: "Unauthorized", contentType: "application/json",
                body: Data(#"{"error":"invalid bearer token"}"#.utf8))
        }
        guard let message = try? JSONValue(parsing: request.body),
            let argv = message["argv"]?.arrayValue?.compactMap({ $0.stringValue }),
            !argv.isEmpty
        else {
            return reply(.deny(reason:
                "Blocked by Nucleic: the commit/push gate could not read this command, so it was "
                + "not run. Tell the user what you wanted to commit or push rather than retrying."))
        }
        let decision = await handler(
            GitGateCall(
                argv: argv,
                cwd: message["cwd"]?.stringValue ?? "",
                message: message["message"]?.stringValue,
                context: message["context"]?.stringValue,
                sessionID: message["sessionId"]?.stringValue))
        return reply(decision)
    }

    /// Handle a `POST /gh-event` from the in-container `gh` interceptor shim — the exact twin of
    /// `handleGitEvent`: bearer-token gated, plain JSON `{argv, cwd, exitCode, subcommand,
    /// sessionId}`, fire-and-forget (202 on any known-token body, 401 on an unknown token).
    private func handleGhEvent(_ request: HTTPRequest) -> HTTPResponse {
        let authorization = request.headers["authorization"] ?? ""
        let token = authorization.hasPrefix("Bearer ") ? String(authorization.dropFirst(7)) : ""
        guard let handler = ghReportHandlers[token] else {
            return HTTPResponse(
                status: 401, statusText: "Unauthorized", contentType: "application/json",
                body: Data(#"{"error":"invalid bearer token"}"#.utf8))
        }
        if let message = try? JSONValue(parsing: request.body) {
            let argv = (message["argv"]?.arrayValue ?? []).compactMap { $0.stringValue }
            handler(GhReportCall(
                argv: argv,
                cwd: message["cwd"]?.stringValue ?? "",
                exitCode: message["exitCode"]?.intValue ?? 0,
                subcommand: message["subcommand"]?.stringValue,
                sessionID: message["sessionId"]?.stringValue))
        }
        return HTTPResponse(status: 202, statusText: "Accepted", contentType: nil, body: Data())
    }

    /// Handle a `POST /gh-gate` from the in-container `gh` shim — the *blocking* counterpart of
    /// `handleGhEvent`, asked before the publish rather than told after it. Body is
    /// `{argv, cwd, bodies, sessionId}`; the reply is a ``GhGateDecision``.
    ///
    /// Every uncertain path **denies**, which is the opposite of `/pre-tool-use`'s fail-open rule
    /// and deliberate: a coordination gap must not block an agent's edit, but this route's entire
    /// job is to stop something from reaching the user's colleagues, so an unknown token or a body
    /// it can't read must never become a publish.
    private func handleGhGate(_ request: HTTPRequest) async -> HTTPResponse {
        func reply(_ decision: GhGateDecision) -> HTTPResponse {
            HTTPResponse(
                status: 200, statusText: "OK", contentType: "application/json",
                body: Data(decision.wireJSON().utf8))
        }
        let token = Self.bearerToken(of: request)
        guard let handler = ghGateHandlers[token] else {
            return HTTPResponse(
                status: 401, statusText: "Unauthorized", contentType: "application/json",
                body: Data(#"{"error":"invalid bearer token"}"#.utf8))
        }
        guard let message = try? JSONValue(parsing: request.body),
            let argv = message["argv"]?.arrayValue?.compactMap({ $0.stringValue }),
            !argv.isEmpty
        else {
            return reply(.deny(reason:
                "Blocked by Nucleic: the publish gate could not read this command, so it was not "
                + "run. Tell the user what you wanted to post rather than retrying."))
        }
        let decision = await handler(
            GhGateCall(
                argv: argv,
                cwd: message["cwd"]?.stringValue ?? "",
                bodies: (message["bodies"]?.arrayValue ?? []).compactMap { $0.stringValue },
                sessionID: message["sessionId"]?.stringValue))
        return reply(decision)
    }

    /// Handle a `POST /command-event` from the non-git command interceptor: bearer-token gated
    /// like `/git-event`. Two body shapes, both fanned out to one `CommandReportCall` per command:
    ///
    ///   * shim — `{type:"command", command, argv, cwd, exitCode, durationMs, stdout, stderr,
    ///     truncated, sessionId}` — one rich, output-carrying report.
    ///   * tracer — `{type:"command-batch", sessionId, events:[{line, cwd, exitCode, durationMs}]}`
    ///     — a batch of metadata-only reports for a whole Bash tool call.
    ///
    /// Fire-and-forget: handlers return immediately. Always 202s a known token (even on a malformed
    /// body) so the shim/tracer never retry or stall; 401s an unknown one.
    private func handleCommandEvent(_ request: HTTPRequest) -> HTTPResponse {
        let authorization = request.headers["authorization"] ?? ""
        let token = authorization.hasPrefix("Bearer ") ? String(authorization.dropFirst(7)) : ""
        guard let handler = commandReportHandlers[token] else {
            return HTTPResponse(
                status: 401, statusText: "Unauthorized", contentType: "application/json",
                body: Data(#"{"error":"invalid bearer token"}"#.utf8))
        }
        if let message = try? JSONValue(parsing: request.body) {
            for call in Self.parseCommandReports(message) { handler(call) }
        }
        return HTTPResponse(status: 202, statusText: "Accepted", contentType: nil, body: Data())
    }

    /// Decode a `/command-event` body into zero or more `CommandReportCall`s. A `command-batch`
    /// (tracer) yields one per `events[]` entry; anything else is treated as a single shim report.
    static func parseCommandReports(_ message: JSONValue) -> [CommandReportCall] {
        let sessionID = message["sessionId"]?.stringValue
        if message["type"]?.stringValue == "command-batch" {
            return (message["events"]?.arrayValue ?? []).map { event in
                CommandReportCall(
                    command: nil, argv: [], commandLine: event["line"]?.stringValue ?? "",
                    cwd: event["cwd"]?.stringValue ?? "",
                    exitCode: event["exitCode"]?.intValue ?? 0,
                    durationMs: event["durationMs"]?.intValue,
                    stdout: "", stderr: "", truncated: false, source: .tracer, sessionID: sessionID)
            }
        }
        let argv = (message["argv"]?.arrayValue ?? []).compactMap { $0.stringValue }
        return [CommandReportCall(
            command: message["command"]?.stringValue, argv: argv,
            commandLine: message["commandLine"]?.stringValue,
            cwd: message["cwd"]?.stringValue ?? "",
            exitCode: message["exitCode"]?.intValue ?? 0,
            durationMs: message["durationMs"]?.intValue,
            stdout: message["stdout"]?.stringValue ?? "",
            stderr: message["stderr"]?.stringValue ?? "",
            truncated: message["truncated"]?.boolValue ?? false,
            source: .shim, sessionID: sessionID)]
    }

    /// Handle a `POST /shell-event` from the hydrashell agent shell (docs/HYDRASHELL.md §6.1): bearer-token
    /// gated like `/git-event`. Body is a `shell-batch` (`{type, source:"hydrashell", sessionId, shellId,
    /// events:[…]}`), decoded to one ``ShellReportCall`` per event and delivered to the handler as
    /// **one batch** — the ingest cost is per delivery, not per event, so a 200-event body must not
    /// become 200 hops (docs/HYDRASHELL_STREAM_PERF_PLAN.md §P1). Fire-and-forget: the handler returns
    /// immediately. Always 202s a known token (even on a malformed body) so hydrashell never retries or
    /// stalls; 401s an unknown one (which hydrashell treats as "spool instead").
    private func handleShellEvent(_ request: HTTPRequest) -> HTTPResponse {
        let authorization = request.headers["authorization"] ?? ""
        let token = authorization.hasPrefix("Bearer ") ? String(authorization.dropFirst(7)) : ""
        guard let handler = shellReportHandlers[token] else {
            return HTTPResponse(
                status: 401, statusText: "Unauthorized", contentType: "application/json",
                body: Data(#"{"error":"invalid bearer token"}"#.utf8))
        }
        if let message = try? JSONValue(parsing: request.body) {
            let calls = Self.parseShellBatch(message)
            if !calls.isEmpty { handler(calls) }
        }
        return HTTPResponse(status: 202, statusText: "Accepted", contentType: nil, body: Data())
    }

    /// Handle a `POST /pre-tool-use` from codex's `PreToolUse` hook (docs/LOCKING.md §4.6): the
    /// Codex edit gate. Bearer-token gated like `/git-event`, but **awaited** — codex is blocked on
    /// this response, and the registered handler acquires the call's file locks before replying, so
    /// a contended file legitimately parks the request for as long as the holder needs.
    ///
    /// A body that doesn't parse is *allowed* (`decision: allow`): there is no path to lock, so the
    /// only alternative would be blocking a tool call over our own parse failure. An unknown token
    /// still 401s, which the hook treats as fail-closed — the run is either over or was never wired,
    /// and letting an unauthenticated codex edit unlocked is the outcome this whole route exists to
    /// prevent.
    private func handlePreToolUse(_ request: HTTPRequest) async -> HTTPResponse {
        let token = Self.bearerToken(of: request)
        guard let handler = preToolUseHandlers[token] else {
            return HTTPResponse(
                status: 401, statusText: "Unauthorized", contentType: "application/json",
                body: Data(#"{"error":"invalid bearer token"}"#.utf8))
        }
        func reply(_ decision: PreToolUseDecision) -> HTTPResponse {
            HTTPResponse(
                status: 200, statusText: "OK", contentType: "application/json",
                body: Data(decision.wireJSON().utf8))
        }
        guard let message = try? JSONValue(parsing: request.body),
            let toolName = message["tool_name"]?.stringValue
        else {
            return reply(.allow)
        }
        let decision = await handler(
            PreToolUseCall(
                toolName: toolName,
                input: message["tool_input"] ?? .object([:]),
                toolUseID: message["tool_use_id"]?.stringValue,
                cwd: message["cwd"]?.stringValue))
        return reply(decision)
    }

    /// Handle a `POST /agent-hook` from the in-container relay: the body is the agent's hook input,
    /// verbatim, and the `X-Nucleic-Agent` header names the agent. 202s a known token (even when
    /// the body is not a hook input, which is dropped) and 401s an unknown one.
    private func handleAgentHook(_ request: HTTPRequest) -> HTTPResponse {
        guard let handler = agentHookHandlers[Self.bearerToken(of: request)] else {
            return HTTPResponse(
                status: 401, statusText: "Unauthorized", contentType: "application/json",
                body: Data(#"{"error":"invalid bearer token"}"#.utf8))
        }
        if let agent = AgentHookPassthrough.Agent(
            rawValue: request.headers[AgentHookPassthrough.agentHeader] ?? ""),
            let input = try? JSONValue(parsing: request.body),
            input["hook_event_name"]?.stringValue != nil
        {
            handler(AgentHookPassthrough.Call(agent: agent, input: input, body: request.body))
        }
        return HTTPResponse(status: 202, statusText: "Accepted", contentType: nil, body: Data())
    }

    /// Handle a `POST ClaudeStepBoundary.hookPath` from Claude's PreToolUse http hook (A4). Unlike
    /// the Codex gate above, an unknown token or an unreadable body answers *proceed* (`{}`), never
    /// a denial: this route only observes step boundaries and parks a run on request; Nucleic's
    /// permission gate (`--permission-prompt-tool`) still decides every call after it.
    private func handleClaudePreToolUse(_ request: HTTPRequest) async -> HTTPResponse {
        func reply(_ answer: ClaudeStepBoundary.HookAnswer) -> HTTPResponse {
            HTTPResponse(
                status: 200, statusText: "OK", contentType: "application/json",
                body: Data(answer.wireJSON(deferReason: ClaudeStepBoundary.nucleicDeferReason).utf8))
        }
        guard let handler = claudePreToolUseHandlers[Self.bearerToken(of: request)],
            let message = try? JSONValue(parsing: request.body),
            let call = ClaudeStepBoundary.HookCall(hookInput: message)
        else {
            return reply(.proceed)
        }
        return reply(await handler(call))
    }

    /// Most stages any one pipeline is credited with. Real pipelines are a handful of stages; this
    /// exists only so a corrupt or hostile batch can't hand the viewer a stage count it will try to
    /// build a row for.
    static let maxPipelineStages = 256

    /// A pipe link's stage index, forced into `0...maxPipelineStages`.
    static func clampStageIndex(_ raw: Int?) -> Int {
        min(max(raw ?? 0, 0), maxPipelineStages)
    }

    /// The pipeline slot on an `exec` / `exec-start` event, or nil when the command didn't run as
    /// a stage of one — absent for a standalone command, which is the overwhelming majority, so a
    /// missing object means "not in a pipeline", not a malformed event.
    ///
    /// A stage index must fall inside its own pipeline. These bound loops and arithmetic in the
    /// viewer, so a nonsensical slot is dropped here rather than trusted downstream — a negative
    /// `len` reached a SwiftUI range and trapped. Dropping the slot costs only the stage's
    /// pipeline attribution.
    static func pipelineSlot(_ slot: JSONValue?) -> HydrashellPipelineSlot? {
        guard let slot, let id = slot["id"]?.intValue, let index = slot["index"]?.intValue,
            let length = slot["len"]?.intValue,
            length > 0, length <= maxPipelineStages, index >= 0, index < length
        else { return nil }
        return HydrashellPipelineSlot(id: id, index: index, length: length)
    }

    /// Decode a hydrashell `shell-batch` body into zero or more ``ShellReportCall``s — one per `events[]`
    /// entry, skipping any event whose `kind` is unknown or whose required fields are absent.
    static func parseShellBatch(_ message: JSONValue) -> [ShellReportCall] {
        guard message["type"]?.stringValue == "shell-batch" else { return [] }
        let sessionID = message["sessionId"]?.stringValue
        let environment = HydrashellEnvironment.fromWire(
            kind: message["environmentKind"]?.stringValue,
            id: message["environmentId"]?.stringValue,
            label: message["environmentLabel"]?.stringValue)
        let shellID = message["shellId"]?.stringValue
        return (message["events"]?.arrayValue ?? []).compactMap { event in
            let kind: ShellReportCall.Kind
            switch event["kind"]?.stringValue {
            case "exec":
                kind = .exec(
                    argv: (event["argv"]?.arrayValue ?? []).compactMap { $0.stringValue },
                    cwd: event["cwd"]?.stringValue ?? "",
                    exitCode: event["exitCode"]?.intValue ?? 0,
                    durationMs: event["durationMs"]?.intValue,
                    pipeline: pipelineSlot(event["pipeline"]))
            case "exec-start":
                // The in-flight half of an exec (docs/HYDRASHELL.md §5.1). A command with no argv says
                // nothing a viewer could render as a running row, and the `exec` that follows will
                // report it anyway, so drop it rather than spin an empty row.
                let argv = (event["argv"]?.arrayValue ?? []).compactMap { $0.stringValue }
                guard !argv.isEmpty else { return nil }
                kind = .execStart(
                    argv: argv, cwd: event["cwd"]?.stringValue ?? "",
                    // Back-dates the row's clock, so it is clamped to a day: a garbage value would
                    // otherwise stamp a live command with a timestamp from an arbitrary past.
                    elapsedMs: min(max(event["elapsedMs"]?.intValue ?? 0, 0), 86_400_000),
                    pipeline: pipelineSlot(event["pipeline"]))
            case "cd":
                kind = .cd(
                    from: event["from"]?.stringValue ?? "",
                    to: event["to"]?.stringValue ?? "")
            case "export":
                kind = .export(
                    op: event["op"]?.stringValue ?? "export",
                    names: (event["names"]?.arrayValue ?? []).compactMap { $0.stringValue })
            case "redirect":
                kind = .redirect(
                    op: event["op"]?.stringValue ?? "",
                    fd: event["fd"]?.intValue ?? 1,
                    target: event["target"]?.stringValue,
                    bytes: event["bytes"]?.intValue ?? 0,
                    truncated: event["truncated"]?.boolValue ?? false,
                    hash: event["hash"]?.stringValue ?? "",
                    previewB64: event["previewB64"]?.stringValue ?? "")
            case "cmdsub":
                kind = .cmdsub(
                    bytes: event["bytes"]?.intValue ?? 0,
                    truncated: event["truncated"]?.boolValue ?? false,
                    hash: event["hash"]?.stringValue ?? "",
                    previewB64: event["previewB64"]?.stringValue ?? "")
            case "pipe":
                kind = .pipe(
                    pipelineID: event["pipelineId"]?.intValue ?? 0,
                    // Clamped for the same reason as the exec slot: these indices size a view's
                    // stage list and get `+ 1`'d for display, so unbounded wire values are an
                    // out-of-memory and an overflow waiting to happen.
                    fromIndex: Self.clampStageIndex(event["fromIndex"]?.intValue),
                    toIndex: Self.clampStageIndex(event["toIndex"]?.intValue),
                    fromText: event["fromText"]?.stringValue ?? "",
                    toText: event["toText"]?.stringValue ?? "",
                    bytes: event["bytes"]?.intValue ?? 0,
                    truncated: event["truncated"]?.boolValue ?? false,
                    hash: event["hash"]?.stringValue ?? "",
                    previewB64: event["previewB64"]?.stringValue ?? "")
            case "fallback":
                kind = .fallback(
                    reason: event["reason"]?.stringValue ?? "",
                    input: event["input"]?.stringValue ?? "")
            case "policy":
                // A lever with no name says nothing a viewer could act on; drop it rather than
                // render an empty row.
                guard let lever = event["lever"]?.stringValue, !lever.isEmpty else { return nil }
                kind = .policy(
                    lever: lever,
                    value: event["value"]?.stringValue ?? "",
                    action: event["action"]?.stringValue ?? "ignored",
                    note: event["note"]?.stringValue ?? "")
            case "dropped":
                kind = .dropped(count: event["count"]?.intValue ?? 0)
            case "exec-unfinished":
                // A command still running when its shell was killed (docs/HYDRASHELL.md §5.7) —
                // reported by the shell's signal handler, or recovered from a SIGKILLed shell's
                // journal by the next shell. It never returned, so it becomes a finished `exec` with
                // the shell's death as its exit (128 + signal), which also retires any in-flight row
                // its `exec-start` opened under the same token.
                let argv = (event["argv"]?.arrayValue ?? []).compactMap { $0.stringValue }
                guard !argv.isEmpty else { return nil }
                kind = .exec(
                    argv: argv, cwd: event["cwd"]?.stringValue ?? "",
                    exitCode: event["exitCode"]?.intValue ?? 137,
                    durationMs: event["durationMs"]?.intValue,
                    pipeline: pipelineSlot(event["pipeline"]))
            case "terminated":
                // The shell itself was killed by a signal (§5.7). Rendered as a policy row because
                // that is what it is to an operator: the observed shell stopped, and any gap after
                // this row is the kill's, not the agent's quiet.
                let signal = event["signal"]?.stringValue ?? "SIGKILL"
                let unfinished = event["unfinished"]?.intValue ?? 0
                let recovered = event["recovered"]?.boolValue ?? false
                kind = .policy(
                    lever: "signal", value: signal, action: "terminated",
                    note: (recovered
                        ? "shell was killed without a chance to report; recovered from its journal"
                        : "shell was killed by a signal")
                        + (unfinished > 0 ? "; \(unfinished) command(s) never returned" : ""))
            default:
                return nil
            }
            return ShellReportCall(
                kind: kind, sessionID: sessionID, environment: environment, shellID: shellID,
                execToken: event["token"]?.intValue)
        }
    }

    /// A successful `tools/call` result wrapping `text` in a single MCP text content block.
    // MARK: - Per-call Skip (abandon a stuck host/VM exec)

    /// The fully-qualified names of the tools whose calls carry a **Skip** affordance — the
    /// long-running host/VM exec tools, where a hung command (a stuck build, a wedged SSH) is the
    /// thing the user needs the agent to stop waiting on. The transcript shows Skip only for these,
    /// and only ``runSkippable(name:command:work:skipped:)`` wraps their dispatch, so the UI and the
    /// mechanism agree on exactly which calls are skippable.
    public static let skippableToolNames: Set<String> = [
        qualifiedHostExecToolName, qualifiedMacVMExecToolName, qualifiedLinuxVMExecToolName,
    ]

    /// Whether `toolName` (fully-qualified, as it appears on a transcript ``ToolCall``) is a skippable
    /// host/VM exec call. Used by the UI to decide whether to offer the Skip button.
    public static func isSkippable(toolName: String) -> Bool { skippableToolNames.contains(toolName) }

    /// The message the agent reads back when the user skips a call: it explains the call was abandoned
    /// as apparently stuck (not that it failed on its own or was policy-denied), notes the process may
    /// still be running, and steers the agent away from blindly re-running the same command.
    static let skippedReplyMessage =
        "The user skipped this call because it appeared to be stuck. The command may still be running "
        + "in the background; its result was abandoned. Do not automatically retry the same command — "
        + "reconsider the approach, or check the VM/host state, before trying anything similar again."

    /// Strip the `mcp__nucleic__` prefix so a fully-qualified tool name (what the transcript
    /// ``ToolCall`` carries, e.g. `mcp__nucleic__mac_vm_exec`) and the bare `tools/call` name the
    /// dispatch sees (e.g. `mac_vm_exec`) map to the SAME fingerprint.
    static func normalizedSkipName(_ name: String) -> String {
        let prefix = "mcp__nucleic__"
        return name.hasPrefix(prefix) ? String(name.dropFirst(prefix.count)) : name
    }

    /// The fingerprint keying a call for Skip: its normalized tool name + its exact command. Both
    /// sides (the dispatch that runs the call and the UI-driven ``skipToolCall``) derive it the same
    /// way, so a Skip tap finds the right in-flight handler.
    private func skipFingerprint(name: String, command: String) -> String {
        Self.normalizedSkipName(name) + "\u{1}" + command
    }

    /// Fire the on-skip closures for every in-flight call matching this tool name + command, causing
    /// each to return its synthetic "skipped" reply. A no-op if nothing matches (the call already
    /// finished, or never registered) — Skip is always safe to send. Called from the app's control
    /// path (``ClaudeCodeBackend/skipToolCall(_:)``) when the user taps Skip on a running exec card.
    public func skipToolCall(name: String, command: String) {
        let fingerprint = skipFingerprint(name: name, command: command)
        // Snapshot the closures: each `onSkip` unregisters its own entry, mutating `skipHandlers`.
        for (_, onSkip) in skipHandlers[fingerprint] ?? [:] { onSkip() }
    }

    private func registerSkip(fingerprint: String, id: UUID, _ onSkip: @escaping @Sendable () -> Void) {
        skipHandlers[fingerprint, default: [:]][id] = onSkip
    }

    private func unregisterSkip(fingerprint: String, id: UUID) {
        skipHandlers[fingerprint]?[id] = nil
        if skipHandlers[fingerprint]?.isEmpty == true { skipHandlers[fingerprint] = nil }
    }

    /// Run a skippable exec handler, returning its reply — but if the user taps **Skip** on this
    /// call while it's in flight, return `skipped` instead and let the real work orphan. This is the
    /// choke point that makes a stuck host/VM command abandonable: the handler (`work`) runs in an
    /// unstructured task so we can hand back the synthetic reply the moment Skip fires, rather than
    /// being pinned to the `withTaskGroup` barrier that would wait for the hung command to finish.
    /// Whichever of {work completes, Skip fires} happens first wins; the loser's later resume is a
    /// no-op (``ResumeOnce``). The abandoned `work` keeps running in its disposable VM/host until its
    /// command finally exits, then quietly discards its reply.
    private func runSkippable<R: Sendable>(
        name: String,
        command: String,
        work: @escaping @Sendable () async -> R,
        skipped: R
    ) async -> R {
        let fingerprint = skipFingerprint(name: name, command: command)
        let id = UUID()
        return await withCheckedContinuation { (continuation: CheckedContinuation<R, Never>) in
            let box = ResumeOnce(continuation)
            // Register the Skip closure BEFORE any suspension point, so a Skip that races in can't slip
            // between dispatch and registration (both run on this actor; skipToolCall can only interleave
            // at an await). It resumes with the synthetic reply and tears its own entry down.
            registerSkip(fingerprint: fingerprint, id: id) { [weak self] in
                box.resume(skipped)
                Task { await self?.unregisterSkip(fingerprint: fingerprint, id: id) }
            }
            // The real handler, unstructured so it can outlive an early Skip return.
            Task { [weak self] in
                let reply = await work()
                box.resume(reply)
                await self?.unregisterSkip(fingerprint: fingerprint, id: id)
            }
        }
    }

    /// The `url` field's schema description — identical on macOS and Linux, single-action and batch, so
    /// the agent reads the same contract wherever it meets `open_browser`.
    static let openBrowserURLDescription =
        "For `open_browser`: the page to start on (e.g. \"https://example.com\", \"localhost:3000\", a "
        + "file:// path). Opens it directly instead of making you drive the address bar; if the browser "
        + "is already running it lands in a new tab. A scheme-less URL gets http:// for localhost and "
        + "https:// otherwise. Omit to open the browser's own start page."

    /// The JSON Schema for a `*_computer_batch` tool: a `steps` array whose element schema mirrors the
    /// single-action `*_computer` tool, plus the batch-run options. `actionEnumDescription`/
    /// `textDescription` differ between macOS and Linux; `includeAX` adds the semantic-action fields
    /// (`ref`, `value`) that only macOS supports.
    private static func computerBatchInputSchema(
        actionEnumDescription: String, textDescription: String, includeAX: Bool
    ) -> JSONValue {
        var stepProps: [String: JSONValue] = [
            "action": .object([
                "type": .string("string"),
                "description": .string(actionEnumDescription),
            ]),
            "x": .object(["type": .string("integer")]),
            "y": .object(["type": .string("integer")]),
            "text": .object([
                "type": .string("string"),
                "description": .string(textDescription),
            ]),
            "url": .object([
                "type": .string("string"),
                "description": .string(openBrowserURLDescription),
            ]),
            "scroll_direction": .object(["type": .string("string")]),
            "scroll_amount": .object(["type": .string("integer")]),
            "duration_ms": .object(["type": .string("integer")]),
        ]
        if includeAX {
            stepProps["ref"] = .object([
                "type": .string("string"),
                "description": .string(
                    "Element handle from the last ax_dump/ax_element_at (for "
                        + "ax_press/ax_set_value/ax_focus)."),
            ])
            stepProps["value"] = .object([
                "type": .string("string"),
                "description": .string("The value to write, for ax_set_value."),
            ])
        }
        return .object([
            "type": .string("object"),
            "properties": .object([
                "steps": .object([
                    "type": .string("array"),
                    "description": .string(
                        "The actions to run, in order. Each element is a single computer-use action "
                            + "with the same fields as the non-batch tool."),
                    "items": .object([
                        "type": .string("object"),
                        "properties": .object(stepProps),
                        "required": .array([.string("action")]),
                    ]),
                ]),
                "stop_on_error": .object([
                    "type": .string("boolean"),
                    "description": .string(
                        "Stop at the first failing step instead of continuing (default true)."),
                ]),
                "screenshot_each_step": .object([
                    "type": .string("boolean"),
                    "description": .string(
                        "Return a screenshot after every step, not just the final one (default "
                            + "false)."),
                ]),
                "step_delay_ms": .object([
                    "type": .string("integer"),
                    "description": .string(
                        "Milliseconds to pause after each step so the UI can settle (optional)."),
                ]),
            ]),
            "required": .array([.string("steps")]),
        ])
    }

    /// Parse a `*_computer_batch` call's arguments into a ``MacVMComputerBatchCall`` — each element of
    /// `steps` becomes a ``MacVMComputerCall`` with the same field mapping the single-action tool uses
    /// (a missing `action` defaults to `screenshot`, matching the single-action parse).
    private static func parseComputerBatchCall(
        _ arguments: JSONValue?
    ) -> MacVMComputerBatchCall {
        let steps = (arguments?["steps"]?.arrayValue ?? []).map { element -> MacVMComputerCall in
            MacVMComputerCall(
                action: element["action"]?.stringValue ?? "screenshot",
                x: element["x"]?.intValue,
                y: element["y"]?.intValue,
                text: element["text"]?.stringValue,
                ref: element["ref"]?.stringValue,
                value: element["value"]?.stringValue,
                url: element["url"]?.stringValue,
                scrollDirection: element["scroll_direction"]?.stringValue,
                scrollAmount: element["scroll_amount"]?.intValue,
                durationMs: element["duration_ms"]?.intValue)
        }
        return MacVMComputerBatchCall(
            steps: steps,
            stopOnError: arguments?["stop_on_error"]?.boolValue ?? true,
            screenshotEachStep: arguments?["screenshot_each_step"]?.boolValue ?? false,
            stepDelayMs: arguments?["step_delay_ms"]?.intValue)
    }

    /// A trimmed string argument, or nil when absent/blank — so `{"batch": ""}` (or a lone space) reads
    /// as "no batch" rather than creating a batch literally named the empty string.
    static func trimmedNonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty
        else { return nil }
        return trimmed
    }

    /// Parse a `nucleic_delegate_plan` call into an ``OrchestraPlanCall``. Tolerant by design:
    /// unnamed groups are named positionally and promptless tasks are dropped. Sequences use array
    /// order as their dependency graph, making arbitrary-length chains cycle-free by construction.
    static func parsePlanCall(_ arguments: JSONValue?) -> OrchestraPlanCall {
        func tasks(in raw: JSONValue) -> [OrchestraPlanTask] {
            (raw["tasks"]?.arrayValue ?? []).compactMap { element -> OrchestraPlanTask? in
                guard let prompt = trimmedNonEmpty(element["prompt"]?.stringValue) else { return nil }
                let label = trimmedNonEmpty(element["task"]?.stringValue) ?? "Delegated task"
                return OrchestraPlanTask(
                    task: label, prompt: prompt, files: parseFileScopes(element["files"]),
                    intent: parseTaskIntent(element),
                    readOnly: element["read_only"]?.boolValue ?? false)
            }
        }
        var batches: [OrchestraPlanBatch] = []
        for (index, raw) in (arguments?["batches"]?.arrayValue ?? []).enumerated() {
            let parsedTasks = tasks(in: raw)
            guard !parsedTasks.isEmpty else { continue }
            batches.append(
                OrchestraPlanBatch(
                    name: trimmedNonEmpty(raw["name"]?.stringValue) ?? "batch-\(index + 1)",
                    purpose: trimmedNonEmpty(raw["purpose"]?.stringValue),
                    tasks: parsedTasks))
        }
        var sequences: [OrchestraPlanSequence] = []
        for (index, raw) in (arguments?["sequences"]?.arrayValue ?? []).enumerated() {
            let parsedTasks = tasks(in: raw)
            guard !parsedTasks.isEmpty else { continue }
            sequences.append(
                OrchestraPlanSequence(
                    name: trimmedNonEmpty(raw["name"]?.stringValue) ?? "sequence-\(index + 1)",
                    purpose: trimmedNonEmpty(raw["purpose"]?.stringValue),
                    tasks: parsedTasks))
        }
        return OrchestraPlanCall(
            plan: arguments?["plan"]?.stringValue ?? "", batches: batches, sequences: sequences)
    }

    /// Parse a delegated task's `purpose`/`effort` — the supervisor's own statement of what the
    /// subtask is for and how much capability it deserves, which routes the worker's model
    /// (``OrchestraTaskIntent``). Reads them off the task object (a plan task) or the call arguments
    /// (a lone `nucleic_worker`); the two carry identical keys.
    ///
    /// Tolerant like the rest of the plan parse, and for the same reason plus one more: an
    /// unrecognized label must fall back to classifying the task text, never fail the spawn or land
    /// on some arbitrary purpose. `GENERAL` is off-menu here as everywhere — a supervisor that means
    /// "no strong signal" should omit the field, which routes through the classifier rather than
    /// pinning the deliberately mid-tier general row.
    static func parseTaskIntent(_ raw: JSONValue?) -> OrchestraTaskIntent {
        OrchestraTaskIntent(
            purpose: trimmedNonEmpty(raw?["purpose"]?.stringValue)
                .flatMap(PromptPurpose.fromClassifierToken),
            level: trimmedNonEmpty(raw?["effort"]?.stringValue)
                .flatMap(IntelligenceLevel.fromEffortToken))
    }

    /// Parse a task's `files` write scope (LOCKING §11.2). Tolerant like the rest of the plan parse:
    /// a bare string element (`"Sources/App/Store.swift"`) is accepted as a whole-file scope, an
    /// object element takes `{path, region}`, and an entry with no usable `path` is dropped rather
    /// than failing the task — a scope Nucleic can't read must not silently become an *empty* scope
    /// for some other file. Absent/empty `files` yields `[]`, which means "unscoped".
    static func parseFileScopes(_ raw: JSONValue?) -> [OrchestraFileScope] {
        (raw?.arrayValue ?? []).compactMap { element in
            if let path = trimmedNonEmpty(element.stringValue) {
                return OrchestraFileScope(path: path, region: nil)
            }
            guard let path = trimmedNonEmpty(element["path"]?.stringValue) else { return nil }
            return OrchestraFileScope(
                path: path, region: trimmedNonEmpty(element["region"]?.stringValue),
                shared: element["shared"]?.boolValue ?? false)
        }
    }

    // MARK: - Obsidian argument parsing

    /// Obsidian parsers are deliberately total: malformed or absent fields become safe request
    /// defaults, and the no-throw handler returns a normal denied/failed payload when required data
    /// is unusable. A malformed model call must never crash the MCP server or become an RPC error.
    static func parseObsidianStatusRequest(_ arguments: JSONValue?) -> ObsidianStatusRequest {
        ObsidianStatusRequest(vaultID: trimmedNonEmpty(arguments?["vault_id"]?.stringValue))
    }

    static func parseObsidianListRequest(_ arguments: JSONValue?) -> ObsidianListRequest {
        ObsidianListRequest(
            vaultID: trimmedNonEmpty(arguments?["vault_id"]?.stringValue),
            kind: arguments?["kind"]?.stringValue.flatMap(ObsidianListKind.init(rawValue:)) ?? .notes,
            path: trimmedNonEmpty(arguments?["path"]?.stringValue),
            recursive: arguments?["recursive"]?.boolValue ?? true)
    }

    static func parseObsidianReadRequest(_ arguments: JSONValue?) -> ObsidianReadRequest {
        ObsidianReadRequest(
            vaultID: trimmedNonEmpty(arguments?["vault_id"]?.stringValue),
            path: arguments?["path"]?.stringValue ?? "")
    }

    static func parseObsidianSearchRequest(_ arguments: JSONValue?) -> ObsidianSearchRequest {
        ObsidianSearchRequest(
            vaultID: trimmedNonEmpty(arguments?["vault_id"]?.stringValue),
            query: arguments?["query"]?.stringValue ?? "",
            mode: arguments?["mode"]?.stringValue.flatMap(ObsidianSearchMode.init(rawValue:)) ?? .text,
            path: trimmedNonEmpty(arguments?["path"]?.stringValue),
            limit: arguments?["limit"]?.intValue ?? 50)
    }

    static func parseObsidianGraphRequest(_ arguments: JSONValue?) -> ObsidianGraphRequest {
        ObsidianGraphRequest(
            vaultID: trimmedNonEmpty(arguments?["vault_id"]?.stringValue),
            kind: arguments?["kind"]?.stringValue.flatMap(ObsidianGraphKind.init(rawValue:)) ?? .graph,
            path: trimmedNonEmpty(arguments?["path"]?.stringValue))
    }

    static func parseObsidianWatchRequest(_ arguments: JSONValue?) -> ObsidianWatchRequest {
        ObsidianWatchRequest(
            action: arguments?["action"]?.stringValue.flatMap(ObsidianWatchAction.init(rawValue:))
                ?? .subscribe,
            vaultID: trimmedNonEmpty(arguments?["vault_id"]?.stringValue),
            subscriptionID: trimmedNonEmpty(arguments?["subscription_id"]?.stringValue),
            pathPrefix: trimmedNonEmpty(arguments?["path_prefix"]?.stringValue),
            eventTypes: Set((arguments?["event_types"]?.arrayValue ?? []).compactMap {
                trimmedNonEmpty($0.stringValue)
            }))
    }

    static func parseObsidianWriteRequest(_ arguments: JSONValue?) -> ObsidianWriteRequest {
        ObsidianWriteRequest(
            vaultID: trimmedNonEmpty(arguments?["vault_id"]?.stringValue),
            path: arguments?["path"]?.stringValue ?? "",
            content: arguments?["content"]?.stringValue ?? "",
            mode: arguments?["mode"]?.stringValue.flatMap(ObsidianWriteMode.init(rawValue:))
                ?? .create,
            ifMatch: trimmedNonEmpty(arguments?["if_match"]?.stringValue),
            createDirs: arguments?["create_dirs"]?.boolValue ?? false,
            daily: arguments?["daily"]?.boolValue ?? false,
            template: trimmedNonEmpty(arguments?["template"]?.stringValue))
    }

    static func parseObsidianPatchRequest(_ arguments: JSONValue?) -> ObsidianPatchRequest {
        ObsidianPatchRequest(
            vaultID: trimmedNonEmpty(arguments?["vault_id"]?.stringValue),
            path: arguments?["path"]?.stringValue ?? "",
            patch: arguments?["patch"] ?? .object([:]),
            ifMatch: trimmedNonEmpty(arguments?["if_match"]?.stringValue))
    }

    static func parseObsidianMoveRequest(_ arguments: JSONValue?) -> ObsidianMoveRequest {
        ObsidianMoveRequest(
            vaultID: trimmedNonEmpty(arguments?["vault_id"]?.stringValue),
            from: arguments?["from"]?.stringValue ?? "",
            to: arguments?["to"]?.stringValue ?? "",
            ifMatch: trimmedNonEmpty(arguments?["if_match"]?.stringValue),
            createDirs: arguments?["create_dirs"]?.boolValue ?? false)
    }

    static func parseObsidianDeleteRequest(_ arguments: JSONValue?) -> ObsidianDeleteRequest {
        ObsidianDeleteRequest(
            vaultID: trimmedNonEmpty(arguments?["vault_id"]?.stringValue),
            path: arguments?["path"]?.stringValue ?? "",
            permanent: arguments?["permanent"]?.boolValue ?? false,
            ifMatch: trimmedNonEmpty(arguments?["if_match"]?.stringValue))
    }

    static func parseObsidianOpenRequest(_ arguments: JSONValue?) -> ObsidianOpenRequest {
        ObsidianOpenRequest(
            vaultID: trimmedNonEmpty(arguments?["vault_id"]?.stringValue),
            path: trimmedNonEmpty(arguments?["path"]?.stringValue),
            newLeaf: arguments?["new_leaf"]?.boolValue ?? false)
    }

    static func parseObsidianCommandRequest(_ arguments: JSONValue?) -> ObsidianCommandRequest {
        ObsidianCommandRequest(
            vaultID: trimmedNonEmpty(arguments?["vault_id"]?.stringValue),
            action: arguments?["action"]?.stringValue.flatMap(ObsidianCommandAction.init(rawValue:))
                ?? .list,
            id: trimmedNonEmpty(arguments?["id"]?.stringValue))
    }

    static func parseObsidianPluginsRequest(_ arguments: JSONValue?) -> ObsidianPluginsRequest {
        ObsidianPluginsRequest(
            vaultID: trimmedNonEmpty(arguments?["vault_id"]?.stringValue),
            action: arguments?["action"]?.stringValue.flatMap(ObsidianPluginsAction.init(rawValue:))
                ?? .list,
            id: trimmedNonEmpty(arguments?["id"]?.stringValue),
            version: trimmedNonEmpty(arguments?["version"]?.stringValue),
            restricted: arguments?["restricted"]?.boolValue,
            setting: trimmedNonEmpty(arguments?["setting"]?.stringValue),
            value: arguments?["value"])
    }

    // MARK: - Knowledge-graph argument parsing

    /// Parse a `nucleic_knowledge_search` call. Every field is optional: an absent or blank `query`
    /// is overview mode (``KnowledgeSearchRequest/isOverview``), and an absent `limit` takes the
    /// contract's default. Clamping is *delegated* — ``KnowledgeSearchRequest/init`` pins the value
    /// into ``KnowledgeSearchRequest/limitRange``, so a model that asks for 5000 or 0 gets a usable
    /// page rather than a refusal, and the clamp lives in exactly one place.
    static func parseKnowledgeSearchRequest(_ arguments: JSONValue?) -> KnowledgeSearchRequest {
        KnowledgeSearchRequest(
            query: trimmedNonEmpty(arguments?["query"]?.stringValue),
            entityType: trimmedNonEmpty(arguments?["entity_type"]?.stringValue),
            path: trimmedNonEmpty(arguments?["path"]?.stringValue),
            limit: arguments?["limit"]?.intValue ?? KnowledgeSearchRequest.defaultLimit)
    }

    /// Parse a `nucleic_knowledge_get` call. Names are trimmed and blanks dropped, so
    /// `{"names":["MergeQueue","  "]}` asks about one entity rather than about the empty string.
    static func parseKnowledgeGetRequest(_ arguments: JSONValue?) -> KnowledgeGetRequest {
        KnowledgeGetRequest(
            names: (arguments?["names"]?.arrayValue ?? []).compactMap {
                trimmedNonEmpty($0.stringValue)
            })
    }

    /// Parse a `nucleic_knowledge_add` call. Lenient in the same spirit as ``parseFileScopes(_:)``:
    /// an entity with no usable `name`, an observation that is blank, an anchor with no `path`, and a
    /// relation missing any of `from`/`to`/`type` are each dropped rather than failing the whole call
    /// — one malformed element must not cost the agent the rest of a batch it got right. Everything
    /// is trimmed; `type` is nil when absent so the store applies its own fallback (and, per the
    /// contract, only on creation).
    static func parseKnowledgeAddRequest(_ arguments: JSONValue?) -> KnowledgeAddRequest {
        let entities = (arguments?["entities"]?.arrayValue ?? [])
            .compactMap { element -> KnowledgeEntityUpsert? in
                guard let name = trimmedNonEmpty(element["name"]?.stringValue) else { return nil }
                let observations = (element["observations"]?.arrayValue ?? [])
                    .compactMap { trimmedNonEmpty($0.stringValue) }
                let anchors = (element["anchors"]?.arrayValue ?? [])
                    .compactMap { raw -> KnowledgeAnchorUpsert? in
                        guard let path = trimmedNonEmpty(raw["path"]?.stringValue) else {
                            return nil
                        }
                        return KnowledgeAnchorUpsert(
                            path: path, detail: trimmedNonEmpty(raw["detail"]?.stringValue))
                    }
                return KnowledgeEntityUpsert(
                    name: name, type: trimmedNonEmpty(element["type"]?.stringValue),
                    observations: observations, anchors: anchors)
            }
        let relations = (arguments?["relations"]?.arrayValue ?? [])
            .compactMap { element -> KnowledgeRelationUpsert? in
                guard let from = trimmedNonEmpty(element["from"]?.stringValue),
                    let to = trimmedNonEmpty(element["to"]?.stringValue),
                    let type = trimmedNonEmpty(element["type"]?.stringValue)
                else { return nil }
                return KnowledgeRelationUpsert(from: from, to: to, type: type)
            }
        return KnowledgeAddRequest(entities: entities, relations: relations)
    }

    /// Parse a `nucleic_knowledge_edit` call into ``KnowledgeEditOperation`` values, discriminated by
    /// the `op` field.
    ///
    /// **Lenient-drop, then deny if nothing survives.** An operation with an unknown `op`, or missing
    /// a field that op requires, is dropped — the sibling operations in the batch still run, which is
    /// the whole point of per-operation outcomes. Dropping silently would be worse than useless
    /// though, so the *caller* turns a wholly-unreadable batch (nothing parsed, from a request that
    /// carried operations) into a `.denied` reply rather than an empty success; the tool description
    /// says so, so a model that mistypes one `op` sees either a short outcome list or an explicit
    /// refusal, never a fabricated "all applied".
    static func parseKnowledgeEditRequest(_ arguments: JSONValue?) -> KnowledgeEditRequest {
        let operations = (arguments?["operations"]?.arrayValue ?? [])
            .compactMap { element -> KnowledgeEditOperation? in
                switch trimmedNonEmpty(element["op"]?.stringValue) {
                case "rename_entity":
                    guard let name = trimmedNonEmpty(element["name"]?.stringValue),
                        let newName = trimmedNonEmpty(element["new_name"]?.stringValue)
                    else { return nil }
                    return .renameEntity(name: name, newName: newName)
                case "set_entity_type":
                    guard let name = trimmedNonEmpty(element["name"]?.stringValue),
                        let type = trimmedNonEmpty(element["type"]?.stringValue)
                    else { return nil }
                    return .setEntityType(name: name, type: type)
                case "merge_entities":
                    guard let source = trimmedNonEmpty(element["source"]?.stringValue),
                        let target = trimmedNonEmpty(element["into"]?.stringValue)
                    else { return nil }
                    return .mergeEntities(source: source, into: target)
                case "delete_entity":
                    guard let name = trimmedNonEmpty(element["name"]?.stringValue) else {
                        return nil
                    }
                    return .deleteEntity(name: name)
                case "update_observation":
                    guard let id = element["id"]?.intValue,
                        let text = trimmedNonEmpty(element["text"]?.stringValue)
                    else { return nil }
                    return .updateObservation(id: Int64(id), text: text)
                case "delete_observation":
                    guard let id = element["id"]?.intValue else { return nil }
                    return .deleteObservation(id: Int64(id))
                case "delete_relation":
                    guard let from = trimmedNonEmpty(element["from"]?.stringValue),
                        let to = trimmedNonEmpty(element["to"]?.stringValue),
                        let type = trimmedNonEmpty(element["type"]?.stringValue)
                    else { return nil }
                    return .deleteRelation(from: from, to: to, type: type)
                case "add_anchor":
                    guard let entity = trimmedNonEmpty(element["entity"]?.stringValue),
                        let path = trimmedNonEmpty(element["path"]?.stringValue)
                    else { return nil }
                    return .addAnchor(
                        entity: entity, path: path,
                        detail: trimmedNonEmpty(element["detail"]?.stringValue))
                case "remove_anchor":
                    guard let entity = trimmedNonEmpty(element["entity"]?.stringValue),
                        let path = trimmedNonEmpty(element["path"]?.stringValue)
                    else { return nil }
                    return .removeAnchor(entity: entity, path: path)
                default:
                    return nil
                }
            }
        return KnowledgeEditRequest(operations: operations)
    }

    private func toolResult(id: JSONValue, text: String) -> HTTPResponse {
        rpcResult(
            id: id,
            result: .object([
                "content": .array([
                    .object(["type": .string("text"), "text": .string(text)])
                ]),
                "isError": .bool(false),
            ]))
    }

    /// As ``toolResult(id:text:)`` but also attaches an image content block, so a tool can return a
    /// **screenshot the model actually sees** (standard MCP image content; the Claude CLI forwards an
    /// image tool result into the model's context). Used by `mac_vm_computer` to close the see→act loop.
    /// `mimeType` is the base64 payload's type (e.g. `image/jpeg`).
    private func toolResult(
        id: JSONValue, text: String, imageBase64: String, mimeType: String = "image/jpeg"
    ) -> HTTPResponse {
        rpcResult(
            id: id,
            result: .object([
                "content": .array([
                    .object(["type": .string("text"), "text": .string(text)]),
                    .object([
                        "type": .string("image"),
                        "data": .string(imageBase64),
                        "mimeType": .string(mimeType),
                    ]),
                ]),
                "isError": .bool(false),
            ]))
    }

    /// Render a `*_computer_batch` reply into a tool result: a text log of every step in order,
    /// followed by the attached screenshot(s). Each step contributes a text line, and any step that
    /// carries an image (the final one, or all of them under `screenshot_each_step`) contributes an
    /// image block right after its line, so the model reads "step → picture" in order.
    private func batchToolResult(
        id: JSONValue, reply: MCPApprovalServer.MacVMComputerBatchReply
    ) -> HTTPResponse {
        guard case .ran(let steps, let stoppedAtError) = reply else {
            return toolResult(id: id, text: reply.deniedJSON())
        }
        var content: [JSONValue] = []
        var lines: [String] = []
        for step in steps {
            let status = step.failed ? "FAILED" : "ok"
            lines.append("step \(step.index) [\(step.action)] \(status): \(step.summary)")
        }
        if stoppedAtError {
            lines.append("(stopped at first error; remaining steps not attempted)")
        }
        content.append(
            .object([
                "type": .string("text"),
                "text": .string(lines.joined(separator: "\n")),
            ]))
        // Attach screenshots after the summary. Label each so the model can tell which step a picture
        // belongs to when several are present (screenshot_each_step).
        for step in steps {
            guard let image = step.imageBase64 else { continue }
            content.append(
                .object([
                    "type": .string("text"),
                    "text": .string("screenshot after step \(step.index) [\(step.action)]:"),
                ]))
            content.append(
                .object([
                    "type": .string("image"),
                    "data": .string(image),
                    "mimeType": .string("image/jpeg"),
                ]))
        }
        return rpcResult(
            id: id,
            result: .object([
                "content": .array(content),
                "isError": .bool(false),
            ]))
    }

    private func rpcResult(id: JSONValue, result: JSONValue) -> HTTPResponse {
        let body = JSONValue.object(["jsonrpc": .string("2.0"), "id": id, "result": result])
        return HTTPResponse(
            status: 200, statusText: "OK", contentType: "application/json",
            body: (try? body.encodedData()) ?? Data())
    }

    private func rpcError(id: JSONValue, code: Int, message: String) -> HTTPResponse {
        httpRPCError(status: 200, statusText: "OK", id: id, code: code, message: message)
    }

    private func httpRPCError(
        status: Int, statusText: String, id: JSONValue, code: Int, message: String
    ) -> HTTPResponse {
        let body = JSONValue.object([
            "jsonrpc": .string("2.0"), "id": id,
            "error": .object(["code": .number(Double(code)), "message": .string(message)]),
        ])
        return HTTPResponse(
            status: status, statusText: statusText, contentType: "application/json",
            body: (try? body.encodedData()) ?? Data())
    }
}

/// Failure binding/listening the control-plane socket (unix on Darwin/Linux, NIO TCP on Windows).
private struct UnixSocketError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// A `CheckedContinuation` that can be resumed from two racing paths — the real handler finishing vs.
/// the user tapping Skip — where exactly one resume must reach the continuation and any later ones are
/// dropped. Used by ``MCPApprovalServer/runSkippable(name:command:work:skipped:)``; the lock makes the
/// claim atomic across the handler's task and the actor-driven Skip closure.
private final class ResumeOnce<R: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<R, Never>?

    init(_ continuation: CheckedContinuation<R, Never>) { self.continuation = continuation }

    func resume(_ value: R) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(returning: value)
    }
}

#if canImport(Network)
/// Resume-once guard for NWListener state callbacks (ready may be followed by
/// failed; the continuation must fire exactly once).
private final class OnceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}
#endif
