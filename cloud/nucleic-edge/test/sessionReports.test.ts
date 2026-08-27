// Run with: node --experimental-strip-types --test test/*.test.ts
import { test } from "node:test";
import assert from "node:assert/strict";
import {
  handleSessionReport,
  handleSessionReportDownload,
  MAX_EXPLANATION_BYTES,
  MAX_REQUEST_BYTES,
  parseSessionReport,
  REPORT_ACCESS_TTL_SECONDS,
  REPORT_DOWNLOAD_BASE_URL,
  REPORT_NOTIFICATION_FROM,
  REPORT_RESOLVE_BASE_URL,
  signReportAccess,
  type SessionReportEnv,
} from "../src/sessionReports.ts";

const REPORT_LINK_SECRET = "test-report-link-secret";

const valid = {
  schemaVersion: 2,
  kind: "nucleic.session-problem-report",
  diagnostics: {
    schemaVersion: 1,
    capturedAt: "2026-08-27T12:30:00Z",
    session: {
      id: "session-1",
      projectID: "project-1",
      transcriptPath: "/work/session.jsonl",
      status: "error",
    },
    project: { id: "project-1", rootPath: "/work/project" },
    application: { lastError: "backend exited", sessionOwnedLocally: true },
    controller: { pendingApprovals: [], activeProcessStalls: [], isBetweenTurns: true },
    transcript: {
      normalizedEvents: [{ seq: 1, type: "error", error: { message: "backend exited" } }],
      canonicalJSONL: { contents: "{\"version\":1}\n", byteCount: 14 },
      providerNativeJSONL: { contents: "{\"type\":\"result\"}\n", byteCount: 18 },
    },
    workingTree: {
      status: "captured",
      files: [{ path: "Sources/App.swift", status: "modified", added: 1, removed: 1 }],
      patch: "diff --git a/Sources/App.swift b/Sources/App.swift",
    },
    captureIssues: [],
  },
  explanation: "  The agent stopped after a failed tool call.  ",
  client: {
    platform: "macos",
    osVersion: "27.0",
    channel: "beta",
    appVersion: "0.2.0",
    build: "1042",
    arch: "arm64",
  },
};

test("parse accepts comprehensive diagnostics and preserves additive machine-readable fields", () => {
  const result = parseSessionReport(valid);
  assert.equal(result.ok, true);
  if (result.ok) {
    assert.equal(result.value.explanation, "The agent stopped after a failed tool call.");
    assert.equal(result.value.diagnostics.session.id, "session-1");
    assert.equal(result.value.diagnostics.transcript.normalizedEvents.length, 1);
    assert.equal(result.value.diagnostics.workingTree.patch, valid.diagnostics.workingTree.patch);
  }
});

test("parse accepts an omitted or blank explanation", () => {
  const omitted = { ...valid, explanation: undefined };
  const blank = { ...valid, explanation: "   " };
  assert.equal(parseSessionReport(omitted).ok, true);
  const result = parseSessionReport(blank);
  assert.equal(result.ok, true);
  if (result.ok) assert.equal(result.value.explanation, undefined);
});

test("parse rejects malformed envelope, diagnostics, and client metadata", () => {
  assert.deepEqual(parseSessionReport({ ...valid, schemaVersion: 1 }), {
    ok: false, error: "schemaVersion", status: 422,
  });
  assert.equal(parseSessionReport({ ...valid, kind: "transcript" }).ok, false);
  assert.equal(parseSessionReport({
    ...valid,
    diagnostics: { ...valid.diagnostics, transcript: {} },
  }).ok, false);
  assert.equal(parseSessionReport({
    ...valid,
    diagnostics: { ...valid.diagnostics, workingTree: { status: "unknown" } },
  }).ok, false);
  assert.equal(parseSessionReport({
    ...valid, client: { ...valid.client, platform: "ios" },
  }).ok, false);
  assert.equal(parseSessionReport({
    ...valid, client: { ...valid.client, channel: "nightly" },
  }).ok, false);
});

test("parse enforces the explanation byte limit without truncating it", () => {
  const explanation = parseSessionReport({
    ...valid, explanation: "x".repeat(MAX_EXPLANATION_BYTES + 1),
  });
  assert.deepEqual(explanation, {
    ok: false, error: "explanation too large", status: 413,
  });
});

function reportRequest(body: unknown, contentType = "application/json"): Request {
  return new Request("https://api.nucleic.blakeslee.xyz/v1/session-report", {
    method: "POST",
    headers: { "content-type": contentType },
    body: JSON.stringify(body),
  });
}

test("handler stores a directly addressable agent work item and returns its reference id", async () => {
  const objects = new Map<string, { value: string; options: R2PutOptions }>();
  const messages: any[] = [];
  const bucket = {
    put: async (key: string, value: string, options: R2PutOptions) => {
      objects.set(key, { value, options });
      return {} as R2Object;
    },
  } as unknown as R2Bucket;
  const env = {
    NUCLEIC_SESSION_REPORTS: bucket,
    REPORT_LINK_SECRET,
    REPORT_EMAIL: {
      send: async (message: unknown) => { messages.push(message); return {} as any; },
    } as unknown as SendEmail,
  } satisfies SessionReportEnv;
  const response = await handleSessionReport(
    reportRequest(valid), env, new Date("2026-08-27T12:34:56.000Z"), () => "report-123");

  assert.equal(response.status, 201);
  assert.deepEqual(await response.json(), { id: "report-123" });
  const stored = objects.get("reports/report-123.json");
  assert.ok(stored);
  assert.equal(stored.options.httpMetadata?.contentType, "application/json; charset=utf-8");
  assert.deepEqual(stored.options.customMetadata, {
    schema: "2", diagnosticSchema: "1", channel: "beta", appVersion: "0.2.0", build: "1042",
  });
  const report = JSON.parse(stored.value);
  assert.equal(report.id, "report-123");
  assert.equal(report.receivedAt, "2026-08-27T12:34:56.000Z");
  assert.equal(report.explanation, "The agent stopped after a failed tool call.");
  assert.equal(report.agentTask.kind, "investigate-session-problem");
  assert.equal(report.diagnostics.workingTree.patch, valid.diagnostics.workingTree.patch);
  assert.equal(report.ip, undefined);
  assert.equal(report.requestHeaders, undefined);

  assert.equal(messages.length, 1);
  const message = messages[0];
  assert.equal(message.to, "feedback@blakeslee.xyz");
  assert.deepEqual(message.from, REPORT_NOTIFICATION_FROM);
  assert.equal(message.subject, "[Nucleic] New session report report-123");
  const expires = Math.floor(new Date("2026-08-27T12:34:56.000Z").getTime() / 1000)
    + REPORT_ACCESS_TTL_SECONDS;
  const token = await signReportAccess(REPORT_LINK_SECRET, "report-123", expires);
  const reportURL = `${REPORT_DOWNLOAD_BASE_URL}/report-123?expires=${expires}&token=${token}`;
  const resolveURL = `${REPORT_RESOLVE_BASE_URL}?id=report-123&report=${encodeURIComponent(reportURL)}`;
  assert.match(message.text, new RegExp(`Resolve in Nucleic: ${escapeRegex(resolveURL)}`));
  assert.match(message.text, new RegExp(`Open report: ${reportURL.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}`));
  assert.match(message.html, />Resolve in Nucleic</);
  assert.match(message.html, /background:#3925a0;color:#fff/);
  assert.match(message.html, /Open report JSON/);
  assert.match(message.html, new RegExp(escapeRegex(resolveURL).replace(/&/g, "&amp;")));
  assert.match(message.html, new RegExp(escapeRegex(reportURL).replace(/&/g, "&amp;")));
  assert.match(message.text, /Report ID: report-123/);
  assert.match(message.text, /R2 object: reports\/report-123\.json/);
  assert.match(message.text, /Client: beta · 0\.2\.0 \(1042\)/);
  assert.match(message.text, /Session status: error/);
  assert.match(message.text, /Normalized events: 1/);
  assert.match(message.text, /Changed files: 1/);
  assert.match(message.text, /User explanation: provided in the R2 report/);
  // Notification mail is a locator/summary, never a second copy of sensitive report content.
  assert.doesNotMatch(message.text, /The agent stopped after a failed tool call/);
  assert.doesNotMatch(message.text, /diff --git/);
  assert.doesNotMatch(message.text, /backend exited/);
  assert.doesNotMatch(message.html, /diff --git/);
});

function escapeRegex(value: string): string {
  return value.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

test("signed report link serves the original JSON and rejects forged or expired access", async () => {
  const payload = JSON.stringify({ id: "report-123", diagnostic: { exact: true } });
  const reads: string[] = [];
  const env = {
    NUCLEIC_SESSION_REPORTS: {
      get: async (key: string) => {
        reads.push(key);
        if (key !== "reports/report-123.json") return null;
        return { body: new Response(payload).body } as unknown as R2ObjectBody;
      },
    } as unknown as R2Bucket,
    REPORT_LINK_SECRET,
    REPORT_EMAIL: {} as SendEmail,
  } satisfies SessionReportEnv;
  const now = new Date("2026-08-27T12:34:56.000Z");
  const expires = Math.floor(now.getTime() / 1000) + REPORT_ACCESS_TTL_SECONDS;
  const token = await signReportAccess(REPORT_LINK_SECRET, "report-123", expires);
  const request = new Request(
    `${REPORT_DOWNLOAD_BASE_URL}/report-123?expires=${expires}&token=${token}`,
  );

  const response = await handleSessionReportDownload(request, env, "report-123", now);
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("cache-control"), "private, no-store");
  assert.equal(response.headers.get("content-type"), "application/json; charset=utf-8");
  assert.match(response.headers.get("content-disposition") ?? "", /nucleic-session-report-report-123\.json/);
  assert.deepEqual(await response.json(), { id: "report-123", diagnostic: { exact: true } });
  assert.deepEqual(reads, ["reports/report-123.json"]);

  const forged = new Request(
    `${REPORT_DOWNLOAD_BASE_URL}/report-123?expires=${expires}&token=${"0".repeat(64)}`,
  );
  assert.equal((await handleSessionReportDownload(forged, env, "report-123", now)).status, 404);

  const expiredAt = Math.floor(now.getTime() / 1000) - 1;
  const expiredToken = await signReportAccess(REPORT_LINK_SECRET, "report-123", expiredAt);
  const expired = new Request(
    `${REPORT_DOWNLOAD_BASE_URL}/report-123?expires=${expiredAt}&token=${expiredToken}`,
  );
  assert.equal((await handleSessionReportDownload(expired, env, "report-123", now)).status, 404);
  assert.deepEqual(reads, ["reports/report-123.json"]);
});

test("handler keeps a stored report successful when notification email fails", async () => {
  const objects = new Map<string, string>();
  const env = {
    NUCLEIC_SESSION_REPORTS: {
      put: async (key: string, value: string) => {
        objects.set(key, value);
        return {} as R2Object;
      },
    } as unknown as R2Bucket,
    REPORT_LINK_SECRET,
    REPORT_EMAIL: {
      send: async () => { throw new Error("email unavailable"); },
    } as unknown as SendEmail,
  } satisfies SessionReportEnv;

  const response = await handleSessionReport(
    reportRequest(valid), env, new Date("2026-08-27T12:34:56.000Z"), () => "report-mail-failed");
  assert.equal(response.status, 201);
  assert.ok(objects.has("reports/report-mail-failed.json"));
});

test("handler rejects non-JSON and invalid JSON without writing", async () => {
  let writes = 0;
  let emails = 0;
  const env = {
    NUCLEIC_SESSION_REPORTS: { put: async () => { writes += 1; } } as unknown as R2Bucket,
    REPORT_EMAIL: {
      send: async () => { emails += 1; return {} as any; },
    } as unknown as SendEmail,
  } satisfies SessionReportEnv;
  assert.equal((await handleSessionReport(reportRequest(valid, "text/plain"), env)).status, 415);
  const broken = new Request("https://api.nucleic.blakeslee.xyz/v1/session-report", {
    method: "POST", headers: { "content-type": "application/json" }, body: "{",
  });
  assert.equal((await handleSessionReport(broken, env)).status, 400);
  assert.equal(writes, 0);
  assert.equal(emails, 0);
});

test("handler rejects a declared oversized envelope before reading or writing it", async () => {
  let writes = 0;
  let emails = 0;
  const env = {
    NUCLEIC_SESSION_REPORTS: { put: async () => { writes += 1; } } as unknown as R2Bucket,
    REPORT_EMAIL: {
      send: async () => { emails += 1; return {} as any; },
    } as unknown as SendEmail,
  } satisfies SessionReportEnv;
  const request = new Request("https://api.nucleic.blakeslee.xyz/v1/session-report", {
    method: "POST",
    headers: {
      "content-type": "application/json",
      "content-length": String(MAX_REQUEST_BYTES + 1),
    },
    body: JSON.stringify(valid),
  });
  assert.equal((await handleSessionReport(request, env)).status, 413);
  assert.equal(writes, 0);
  assert.equal(emails, 0);
});
