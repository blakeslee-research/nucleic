// Explicit, user-initiated session problem reports. Unlike the anonymous heartbeat, a report
// intentionally contains project/session content: the app shows that disclosure before sending.
// Reports live in a private R2 bucket with a 90-day lifecycle rule (provisioning in README.md).

export const MAX_EXPLANATION_BYTES = 8 * 1024;
// The macOS client applies this to the final encoded JSON too. Keeping the exact request below
// Cloudflare's edge ceiling leaves headroom for transport metadata while preserving complete
// artifacts rather than silently truncating transcripts or patches.
export const MAX_REQUEST_BYTES = 75 * 1024 * 1024;
export const REPORT_ACCESS_TTL_SECONDS = 60 * 60 * 24 * 90;

const REPORT_KIND = "nucleic.session-problem-report";
export const REPORT_NOTIFICATION_ADDRESS = "feedback@blakeslee.xyz";
export const REPORT_NOTIFICATION_FROM = {
  name: "Nucleic Feedback",
  email: "nucleic-reports@nucleic.blakeslee.xyz",
};
export const REPORT_DOWNLOAD_BASE_URL = "https://api.nucleic.blakeslee.xyz/v1/session-report";
export const REPORT_RESOLVE_BASE_URL = "nucleic://resolve-report";
const CHANNELS = new Set(["dev", "canary", "beta", "rc", "stable"]);
const WORKTREE_STATES = new Set(["captured", "notApplicable", "failed"]);
const REPORT_ID = /^[A-Za-z0-9][A-Za-z0-9_-]{0,255}$/;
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
  /** Cloudflare Email Service binding pinned to the developer feedback inbox. */
  REPORT_EMAIL: SendEmail;
  /** HMAC key for time-limited developer download links. */
  REPORT_LINK_SECRET?: string;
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

function summaryValue(value: unknown, fallback = "—"): string {
  if (typeof value === "string") {
    const normalized = value.replace(/[\r\n\t]+/g, " ").trim();
    return normalized ? normalized.slice(0, 160) : fallback;
  }
  if (typeof value === "number" || typeof value === "boolean") return String(value);
  return fallback;
}

const escapeHTML = (value: string): string =>
  value.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");

function reportLinkKey(secret: string): Promise<CryptoKey> {
  return crypto.subtle.importKey(
    "raw",
    encoder.encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign", "verify"],
  );
}

function reportLinkMessage(id: string, expires: number): Uint8Array {
  return encoder.encode(`nucleic-session-report-v1:${id}:${expires}`);
}

function hex(bytes: ArrayBuffer): string {
  return [...new Uint8Array(bytes)].map((byte) => byte.toString(16).padStart(2, "0")).join("");
}

function unhex(value: string): Uint8Array | null {
  if (!/^[0-9a-f]{64}$/.test(value)) return null;
  return new Uint8Array(value.match(/../g)!.map((byte) => parseInt(byte, 16)));
}

/** Sign a report ID and expiry for the developer-only capability URL sent by email. */
export async function signReportAccess(secret: string, id: string, expires: number): Promise<string> {
  const signature = await crypto.subtle.sign(
    "HMAC",
    await reportLinkKey(secret),
    reportLinkMessage(id, expires),
  );
  return hex(signature);
}

async function verifyReportAccess(
  secret: string,
  id: string,
  expires: number,
  token: string,
): Promise<boolean> {
  const signature = unhex(token);
  if (!signature) return false;
  return crypto.subtle.verify(
    "HMAC",
    await reportLinkKey(secret),
    signature,
    reportLinkMessage(id, expires),
  );
}

/**
 * Notify developers without copying the diagnostic payload into email. The R2 object remains the
 * single source of sensitive report content; mail carries lookup/build/status/count metadata only.
 */
async function notifyDevelopers(
  env: SessionReportEnv,
  report: StoredSessionReport,
  objectKey: string,
): Promise<void> {
  if (!env.REPORT_LINK_SECRET) throw new Error("REPORT_LINK_SECRET is not configured");
  const expires = Math.floor(Date.parse(report.receivedAt) / 1000) + REPORT_ACCESS_TTL_SECONDS;
  const token = await signReportAccess(env.REPORT_LINK_SECRET, report.id, expires);
  const reportURL = `${REPORT_DOWNLOAD_BASE_URL}/${encodeURIComponent(report.id)}`
    + `?expires=${expires}&token=${token}`;
  const resolveURL = `${REPORT_RESOLVE_BASE_URL}?id=${encodeURIComponent(report.id)}`
    + `&report=${encodeURIComponent(reportURL)}`;
  const session = report.diagnostics.session;
  const controller = record(report.diagnostics.controller) ?? {};
  const transcript = report.diagnostics.transcript;
  const canonical = record(transcript.canonicalJSONL);
  const providerNative = record(transcript.providerNativeJSONL);
  const workingTree = report.diagnostics.workingTree;
  const files = Array.isArray(workingTree.files) ? workingTree.files : [];
  const stat = record(workingTree.stat);
  const approvals = Array.isArray(controller.pendingApprovals) ? controller.pendingApprovals : [];
  const stalls = Array.isArray(controller.activeProcessStalls) ? controller.activeProcessStalls : [];

  const rows: Array<[string, string]> = [
    ["Report ID", report.id],
    ["R2 object", objectKey],
    ["Received", report.receivedAt],
    ["Captured", report.diagnostics.capturedAt],
    ["Session ID", summaryValue(session.id)],
    ["Project ID", summaryValue(session.projectID)],
    ["Backend", summaryValue(session.backend)],
    ["Session status", summaryValue(session.status)],
    ["Client", `${report.client.channel} · ${report.client.appVersion} (${report.client.build})`],
    ["System", `macOS ${report.client.osVersion} · ${report.client.arch}`],
    ["Normalized events", String(transcript.normalizedEvents.length)],
    ["Canonical transcript", canonical ? `${summaryValue(canonical.byteCount, "0")} bytes` : "unavailable"],
    ["Provider transcript", providerNative ? `${summaryValue(providerNative.byteCount, "0")} bytes` : "unavailable"],
    ["Working tree", summaryValue(workingTree.status)],
    ["Changed files", String(files.length)],
    ["Diff", stat
      ? `+${summaryValue(stat.added, "0")} / -${summaryValue(stat.removed, "0")}`
      : "unavailable"],
    ["Pending approvals", String(approvals.length)],
    ["Active stalls", String(stalls.length)],
    ["Capture issues", String(report.diagnostics.captureIssues.length)],
    ["User explanation", report.explanation ? "provided in the R2 report" : "not provided"],
  ];
  const textRows = rows.map(([label, value]) => `${label}: ${value}`).join("\n");
  const htmlRows = rows.map(([label, value]) =>
    `<tr><td style="padding:5px 14px 5px 0;color:#6b6570;vertical-align:top;white-space:nowrap">${escapeHTML(label)}</td><td style="padding:5px 0;font-family:ui-monospace,SFMono-Regular,Menlo,monospace">${escapeHTML(value)}</td></tr>`,
  ).join("");

  await env.REPORT_EMAIL.send({
    from: REPORT_NOTIFICATION_FROM,
    to: REPORT_NOTIFICATION_ADDRESS,
    subject: `[Nucleic] New session report ${report.id}`,
    text: `A new Nucleic session problem report is ready for investigation.\n\nResolve in Nucleic: ${resolveURL}\nOpen report: ${reportURL}\n\n${textRows}\n\nThe full diagnostic remains private in R2; it is available through the signed link for up to 90 days and is not attached to this email.\n`,
    html: `<!doctype html><html><body style="font-family:-apple-system,BlinkMacSystemFont,Segoe UI,Helvetica,Arial,sans-serif;color:#181520;line-height:1.5">
      <h2 style="margin:0 0 6px">New Nucleic session report</h2>
      <p style="margin:0 0 16px;color:#5b5560">A machine-readable diagnostic is ready for investigation.</p>
      <p style="margin:0 0 18px"><a href="${escapeHTML(resolveURL)}" style="display:inline-block;padding:9px 14px;border-radius:7px;background:#3925a0;color:#fff;text-decoration:none;font-weight:600">Resolve in Nucleic</a> <a href="${escapeHTML(reportURL)}" style="display:inline-block;margin-left:8px;padding:9px 14px;border-radius:7px;border:1px solid #cbc6d0;color:#312a3a;text-decoration:none;font-weight:600">Open report JSON</a></p>
      <table style="border-collapse:collapse;font-size:14px;margin-bottom:18px">${htmlRows}</table>
      <p style="color:#8b8590;font-size:12px">The full diagnostic remains private in Cloudflare R2, is available through the signed link for up to 90 days, and is not attached to this email.</p>
    </body></html>`,
  });
}

/** Serve the original machine-readable R2 object through its signed, time-limited email link. */
export async function handleSessionReportDownload(
  request: Request,
  env: SessionReportEnv,
  id: string,
  now: Date = new Date(),
): Promise<Response> {
  if (!env.REPORT_LINK_SECRET) return new Response("not configured", { status: 503 });

  const url = new URL(request.url);
  const expires = Number(url.searchParams.get("expires"));
  const token = url.searchParams.get("token") ?? "";
  const currentSecond = Math.floor(now.getTime() / 1000);
  if (!REPORT_ID.test(id)
      || !Number.isSafeInteger(expires)
      || expires < currentSecond
      || !(await verifyReportAccess(env.REPORT_LINK_SECRET, id, expires, token))) {
    return new Response("not found", { status: 404 });
  }

  const object = await env.NUCLEIC_SESSION_REPORTS.get(`reports/${id}.json`);
  if (!object) return new Response("not found", { status: 404 });

  return new Response(object.body, {
    headers: {
      "cache-control": "private, no-store",
      "content-disposition": `inline; filename="nucleic-session-report-${id}.json"`,
      "content-type": "application/json; charset=utf-8",
      "referrer-policy": "no-referrer",
      "x-content-type-options": "nosniff",
    },
  });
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

  // Storage is authoritative. A transient email failure must not turn a successfully persisted
  // report into a client-visible failure (and a retry that creates a duplicate report).
  try {
    await notifyDevelopers(env, report, key);
  } catch {
    console.error(`session report notification failed id=${id}`);
  }

  // The report id is safe operational telemetry; never log its content or request metadata.
  console.log(`session report stored id=${id}`);
  return Response.json({ id }, { status: 201 });
}
