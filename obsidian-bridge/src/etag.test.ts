import { describe, expect, it } from "vitest";
import { contentEtag } from "./etag";

describe("contentEtag", () => {
  it("is stable and content-sensitive", () => {
    expect(contentEtag("hello")).toBe(contentEtag("hello"));
    expect(contentEtag("hello")).not.toBe(contentEtag("hello\n"));
    expect(contentEtag("hello")).toMatch(/^[a-f0-9]{64}$/);
  });

  it("matches the host's bare-hex SHA-256 so ifMatch compares equal across tiers", () => {
    expect(contentEtag("hello")).toBe(
      "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824",
    );
  });
});
