// Explicit, user-initiated session problem reports. Unlike the anonymous heartbeat, a report
// intentionally contains project/session content: the app shows that disclosure before sending.
// Reports live in a private R2 bucket with a 90-day lifecycle rule (provisioning in README.md).

export const MAX_EXPLANATION_BYTES = 8 * 1024;
// The macOS client applies this to the final encoded JSON too. Keeping the exact request below
// Cloudflare's edge ceiling leaves headroom for transport metadata while preserving complete
// artifacts rather than silently truncating transcripts or patches.
export const MAX_REQUEST_BYTES = 75 * 1024 * 1024;

const REPORT_KIND = "nucleic.session-problem-report";
const CHANNELS = new Set(["dev", "canary", "beta", "rc", "stable"]);
const WORKTREE_STATES = new Set(["captured", "notApplicable", "failed"]);
const encoder = new TextEncoder();

export interface SessionReportClientInfo {
  platform: "macos";
  osVersion: string;
  channel: string;
  appVersion: string;
  build: string;
  arch: string;
}

/**
 * The Swift diagnostic model is intentionally retained as JSON rather than flattened into a
 * lossy support schema. These required fields establish that the payload really is a v1 session
 * capture; additive fields below any object pass through unchanged for forward compatibility.
 */
export interface SessionDiagnostics {
  schemaVersion: 1;
  capturedAt: string;
  session: Record<string, unknown> & {
    id: string;
    projectID: string;
    transcriptPath: string;
  };
  project?: Record<string, unknown> | null;
  application: Record<string, unknown>;
  controller: Record<string, unknown>;
  transcript: Record<string, unknown> & { normalizedEvents: unknown[] };
  workingTree: Record<string, unknown> & { status: "captured" | "notApplicable" | "failed" };
  captureIssues: unknown[];
}

export interface SessionReportSubmission {
  schemaVersion: 2;
  kind: typeof REPORT_KIND;
  diagnostics: SessionDiagnostics;
  explanation?: string;
  client: SessionReportClientInfo;
}

export interface StoredSessionReport extends SessionReportSubmission {
  id: string;
  receivedAt: string;
  agentTask: {
    kind: "investigate-session-problem";
    instructions: string;
  };
}

export interface SessionReportEnv {
  NUCLEIC_SESSION_REPORTS: R2Bucket;
}

export type ParseSessionReportResult =
  | { ok: true; value: SessionReportSubmission }
  | { ok: false; error: string; status: 413 | 422 };

function byteCount(value: string): number {
  return encoder.encode(value).byteLength;
}

function record(value: unknown): Record<string, unknown> | null {
  return typeof value === "object" && value !== null && !Array.isArray(value)
    ? value as Record<string, unknown>
    : null;
}

function field(value: unknown, maximum: number): string | null {
  if (typeof value !== "string") return null;
  const trimmed = value.trim();
  if (!trimmed || trimmed.includes("\0") || byteCount(trimmed) > maximum) return null;
  return trimmed;
}

function diagnostics(value: unknown): SessionDiagnostics | null {
  const raw = record(value);
  if (!raw || raw.schemaVersion !== 1 || !field(raw.capturedAt, 64)) return null;

  const session = record(raw.session);
  if (!session
      || !field(session.id, 256)
      || !field(session.projectID, 256)
      || !field(session.transcriptPath, 16 * 1024)) return null;

  if (raw.project !== undefined && raw.project !== null && !record(raw.project)) return null;
  if (!record(raw.application) || !record(raw.controller)) return null;

  const transcript = record(raw.transcript);
  if (!transcript || !Array.isArray(transcript.normalizedEvents)) return null;

  const workingTree = record(raw.workingTree);
  if (!workingTree || typeof workingTree.status !== "string"
      || !WORKTREE_STATES.has(workingTree.status)) return null;
  if (!Array.isArray(raw.captureIssues)) return null;

  // Validation above narrows the required structure. Preserve the original object at the JSON
  // value level so future additive Swift fields reach the receiving agent.
  return raw as unknown as SessionDiagnostics;
}

/** Validate and normalize an untrusted report body. Kept pure for unit tests. */
export function parseSessionReport(body: unknown): ParseSessionReportResult {
  const raw = record(body);
  if (!raw) return { ok: false, error: "body", status: 422 };
  if (raw.schemaVersion !== 2) {
    return { ok: false, error: "schemaVersion", status: 422 };
  }
  if (raw.kind !== REPORT_KIND) return { ok: false, error: "kind", status: 422 };

  const parsedDiagnostics = diagnostics(raw.diagnostics);
  if (!parsedDiagnostics) return { ok: false, error: "diagnostics", status: 422 };

  let explanation: string | undefined;
  if (raw.explanation !== undefined && raw.explanation !== null) {
    if (typeof raw.explanation !== "string") {
      return { ok: false, error: "explanation", status: 422 };
    }
    const trimmed = raw.explanation.trim();
    if (byteCount(trimmed) > MAX_EXPLANATION_BYTES) {
      return { ok: false, error: "explanation too large", status: 413 };
    }
    if (trimmed) explanation = trimmed;
  }

  const client = record(raw.client);
  if (!client) return { ok: false, error: "client", status: 422 };
  const platform = field(client.platform, 16);
  const osVersion = field(client.osVersion, 128);
  const channel = field(client.channel, 32);
  const appVersion = field(client.appVersion, 64);
  const build = field(client.build, 64);
  const arch = field(client.arch, 32);
  if (platform !== "macos") return { ok: false, error: "client.platform", status: 422 };
  if (!channel || !CHANNELS.has(channel)) {
    return { ok: false, error: "client.channel", status: 422 };
  }
  if (!osVersion || !appVersion || !build || !arch) {
    return { ok: false, error: "client", status: 422 };
  }

  return {
    ok: true,
    value: {
      schemaVersion: 2,
      kind: REPORT_KIND,
      diagnostics: parsedDiagnostics,
      ...(explanation ? { explanation } : {}),
      client: {
        platform: "macos",
        osVersion,
        channel,
        appVersion,
        build,
        arch,
      },
    },
  };
}

/** Accept one report and store it privately in R2. No request headers or IP fields are copied. */
export async function handleSessionReport(
  request: Request,
  env: SessionReportEnv,
  now: Date = new Date(),
  makeID: () => string = () => crypto.randomUUID(),
): Promise<Response> {
  if (request.headers.get("content-type")?.split(";", 1)[0].trim().toLowerCase()
      !== "application/json") {
    return new Response("content-type must be application/json", { status: 415 });
  }
  const declared = Number(request.headers.get("content-length") ?? "0");
  if (Number.isFinite(declared) && declared > MAX_REQUEST_BYTES) {
    return new Response("report too large", { status: 413 });
  }

  const text = await request.text();
  if (byteCount(text) > MAX_REQUEST_BYTES) {
    return new Response("report too large", { status: 413 });
  }

  let body: unknown;
  try {
    body = JSON.parse(text);
  } catch {
    return new Response("bad json", { status: 400 });
  }
  const parsed = parseSessionReport(body);
  if (!parsed.ok) return new Response(parsed.error, { status: parsed.status });

  const id = makeID();
  const receivedAt = now.toISOString();
  const report: StoredSessionReport = {
    id,
    receivedAt,
    agentTask: {
      kind: "investigate-session-problem",
      instructions: "Investigate the reported Nucleic session failure using all attached diagnostics. Preserve the report ID in findings.",
    },
    ...parsed.value,
  };
  // The user gets only `id`, so make it a direct object-key lookup for agent ingestion and an
  // access/deletion request. The object itself is the complete machine-readable work item.
  const key = `reports/${id}.json`;
  await env.NUCLEIC_SESSION_REPORTS.put(key, JSON.stringify(report), {
    httpMetadata: { contentType: "application/json; charset=utf-8" },
    customMetadata: {
      schema: String(report.schemaVersion),
      diagnosticSchema: String(report.diagnostics.schemaVersion),
      channel: report.client.channel,
      appVersion: report.client.appVersion,
      build: report.client.build,
    },
  });

  // The report id is safe operational telemetry; never log its content or request metadata.
  console.log(`session report stored id=${id}`);
  return Response.json({ id }, { status: 201 });
}
