// Explicit, user-initiated session problem reports. Unlike the anonymous heartbeat, a report
// intentionally contains project/session content: the app shows that disclosure before sending.
// Reports live in a private R2 bucket with a 90-day lifecycle rule (provisioning in README.md).

export const MAX_TRANSCRIPT_BYTES = 25 * 1024 * 1024;
export const MAX_EXPLANATION_BYTES = 8 * 1024;
// JSON escaping adds wire bytes (especially in the raw JSONL appendix), so the envelope limit
// must be comfortably above the decoded transcript limit. It remains below Cloudflare's request
// ceiling and prevents an attacker from making the Worker parse an unbounded body.
export const MAX_REQUEST_BYTES = 50 * 1024 * 1024;

const CHANNELS = new Set(["dev", "canary", "beta", "rc", "stable"]);
const encoder = new TextEncoder();

export interface SessionReportClientInfo {
  platform: "macos";
  osVersion: string;
  channel: string;
  appVersion: string;
  build: string;
  arch: string;
}

export interface SessionReportSubmission {
  schemaVersion: 1;
  transcript: string;
  explanation?: string;
  client: SessionReportClientInfo;
}

export interface StoredSessionReport extends SessionReportSubmission {
  id: string;
  receivedAt: string;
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

function field(value: unknown, maximum: number): string | null {
  if (typeof value !== "string") return null;
  const trimmed = value.trim();
  if (!trimmed || trimmed.includes("\0") || byteCount(trimmed) > maximum) return null;
  return trimmed;
}

/** Validate and normalize an untrusted report body. Kept pure for unit tests. */
export function parseSessionReport(body: unknown): ParseSessionReportResult {
  if (typeof body !== "object" || body === null) {
    return { ok: false, error: "body", status: 422 };
  }
  const raw = body as Record<string, unknown>;
  if (raw.schemaVersion !== 1) {
    return { ok: false, error: "schemaVersion", status: 422 };
  }

  if (typeof raw.transcript !== "string" || raw.transcript.trim().length === 0) {
    return { ok: false, error: "transcript", status: 422 };
  }
  if (byteCount(raw.transcript) > MAX_TRANSCRIPT_BYTES) {
    return { ok: false, error: "transcript too large", status: 413 };
  }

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

  if (typeof raw.client !== "object" || raw.client === null) {
    return { ok: false, error: "client", status: 422 };
  }
  const client = raw.client as Record<string, unknown>;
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
      schemaVersion: 1,
      transcript: raw.transcript,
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
  const report: StoredSessionReport = { id, receivedAt, ...parsed.value };
  // The user gets only `id`, so make it a direct object-key lookup for an access/deletion request.
  // `receivedAt` stays in the record for date sorting; lifecycle expiry applies to the prefix.
  const key = `reports/${id}.json`;
  await env.NUCLEIC_SESSION_REPORTS.put(key, JSON.stringify(report), {
    httpMetadata: { contentType: "application/json; charset=utf-8" },
    customMetadata: {
      schema: String(report.schemaVersion),
      channel: report.client.channel,
      appVersion: report.client.appVersion,
      build: report.client.build,
    },
  });

  // The report id is safe operational telemetry; never log its content or request metadata.
  console.log(`session report stored id=${id}`);
  return Response.json({ id }, { status: 201 });
}
