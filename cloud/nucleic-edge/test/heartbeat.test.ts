import { describe, it, expect } from "vitest";
import { parseHeartbeat } from "../src/heartbeat";

const valid = {
  installId: "11111111-2222-3333-4444-555555555555",
  platform: "macos",
  osVersion: "26.0",
  channel: "beta",
  appVersion: "0.1.0",
  build: "42",
  arch: "arm64",
  locale: "en",
};

describe("parseHeartbeat", () => {
  it("accepts a well-formed macOS payload", () => {
    const r = parseHeartbeat(valid);
    expect(r.ok).toBe(true);
    if (r.ok) expect(r.value.platform).toBe("macos");
  });

  it("accepts an iOS App Store payload", () => {
    const r = parseHeartbeat({ ...valid, platform: "ios", channel: "appstore", osVersion: "17.4" });
    expect(r.ok).toBe(true);
  });

  it("rejects a missing installId", () => {
    expect(parseHeartbeat({ ...valid, installId: "" })).toMatchObject({ ok: false, error: "installId" });
  });

  it("rejects an over-long installId", () => {
    expect(parseHeartbeat({ ...valid, installId: "x".repeat(200) })).toMatchObject({ ok: false, error: "installId" });
  });

  it("rejects an unknown platform", () => {
    expect(parseHeartbeat({ ...valid, platform: "windows" })).toMatchObject({ ok: false, error: "platform" });
  });

  it("rejects an unknown channel", () => {
    expect(parseHeartbeat({ ...valid, channel: "nightly" })).toMatchObject({ ok: false, error: "channel" });
  });

  it("defaults missing minor fields to unknown", () => {
    const { osVersion, arch, ...rest } = valid;
    const r = parseHeartbeat(rest);
    expect(r.ok).toBe(true);
    if (r.ok) {
      expect(r.value.osVersion).toBe("unknown");
      expect(r.value.arch).toBe("unknown");
    }
  });

  it("rejects non-objects", () => {
    expect(parseHeartbeat(null).ok).toBe(false);
    expect(parseHeartbeat("x").ok).toBe(false);
    expect(parseHeartbeat(42).ok).toBe(false);
  });
});
