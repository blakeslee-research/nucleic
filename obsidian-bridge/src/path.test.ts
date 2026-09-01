import { describe, expect, it } from "vitest";
import { bridgePath, isProtectedVaultPath, sanctionedPluginConfigPath } from "./path";
import { BridgeError } from "./protocol";

function restrictedCode(path: string, options?: { allowRoot?: boolean }): string {
  try {
    bridgePath(path, options ?? {});
  } catch (error) {
    return error instanceof BridgeError ? error.code : `not-a-BridgeError:${String(error)}`;
  }
  return "no-throw";
}

describe("bridgePath containment", () => {
  // The bypass matrix: every spelling below resolves to the vault config directory or the vault
  // trash once Obsidian normalizes it. `ObsidianVaultFiles.swift` rejects the same set on the
  // host tier — a path that only one tier rejects is a hole.
  const bypasses = [
    ".obsidian/app.json",
    "./.obsidian/app.json",
    ".Obsidian/app.json",
    ".OBSIDIAN/app.json",
    ".//.obsidian/app.json",
    ".obsidian",
    ".obsidian/plugins/other/data.json",
    ".trash/secret.md",
    "./.trash/secret.md",
    ".Trash/secret.md",
    ".//./.trash/secret.md",
  ];

  for (const path of bypasses) {
    it(`rejects ${JSON.stringify(path)} as protected`, () => {
      expect(restrictedCode(path)).toBe("RESTRICTED");
      expect(isProtectedVaultPath(path)).toBe(true);
    });
  }

  // macOS folds Unicode look-alikes into an existing directory, so a spelling the guard reads as
  // novel can name a file that already exists. U+017F (LATIN SMALL LETTER LONG S) case-folds to
  // `s`, which makes `.obſidian/plugins/<id>/main.js` the SAME on-disk file as the real
  // `.obsidian/plugins/<id>/main.js` — and `toLowerCase()` never touched it, because it is already
  // lowercase. The Swift tier rejected these via its resolved-path recheck; this tier accepted
  // them, which is the tiers disagreeing in the dangerous direction.
  const foldedBypasses = [
    ".obſidian/plugins/nucleic-bridge/main.js",
    ".obſidian",
    "./.OBſIDIAN/app.json",
    // Compatibility look-alikes: fullwidth `.obsidian`, fullwidth `.TRASH`, and `.t<script R>ash`.
    // APFS keeps these distinct from the real folders, so refusing them is deliberately broader
    // than the filesystem requires: NFKC lets the guard refuse a spelling it cannot vouch for
    // rather than resolve one.
    "．ｏｂｓｉｄｉａｎ/app.json",
    ".ＴＲａｓｈ/secret.md",
    ".tℛash/secret.md",
  ];

  for (const path of foldedBypasses) {
    it(`rejects unicode-folded ${JSON.stringify(path)} as protected`, () => {
      expect(restrictedCode(path)).toBe("RESTRICTED");
      expect(isProtectedVaultPath(path)).toBe(true);
    });
  }

  it("keeps folding root-anchored, so a folded look-alike is not a prefix match", () => {
    // The two deliberate non-matches, respelled with the folding character. Normalizing the
    // comparison key must not turn an exact first-component check into a prefix check.
    expect(bridgePath(".obſidian-notes/plan.md")).toBe(".obſidian-notes/plan.md");
    expect(bridgePath("Notes/.obſidian/thoughts.md")).toBe("Notes/.obſidian/thoughts.md");
    expect(isProtectedVaultPath(".obſidian-notes/plan.md")).toBe(false);
    expect(isProtectedVaultPath("Notes/.obſidian/thoughts.md")).toBe(false);
  });

  const escapes = ["/etc/passwd", "../outside.md", "notes/../../outside.md", "notes\\win.md"];
  for (const path of escapes) {
    it(`rejects ${JSON.stringify(path)} as outside the vault`, () => {
      expect(restrictedCode(path)).toBe("RESTRICTED");
    });
  }

  const allowed: Array<[string, string]> = [
    ["Notes/Daily.md", "Notes/Daily.md"],
    ["./Notes/Daily.md", "Notes/Daily.md"],
    ["Notes//Daily.md", "Notes/Daily.md"],
    ["Notes/Daily.md/", "Notes/Daily.md"],
    // Only the *first* component is protected; a nested folder that merely shares the name is a
    // normal vault folder and must keep working.
    ["Notes/.obsidian/thoughts.md", "Notes/.obsidian/thoughts.md"],
    ["obsidian/notes.md", "obsidian/notes.md"],
    [".obsidian-notes/plan.md", ".obsidian-notes/plan.md"],
    ["Archive/2026/Trip Report.md", "Archive/2026/Trip Report.md"],
  ];
  for (const [raw, expected] of allowed) {
    it(`accepts ${JSON.stringify(raw)}`, () => {
      expect(bridgePath(raw)).toBe(expected);
    });
  }

  it("rejects an empty path unless the caller opts into the vault root", () => {
    expect(restrictedCode("")).toBe("INVALID_ARGS");
    expect(restrictedCode(".")).toBe("INVALID_ARGS");
    expect(bridgePath("", { allowRoot: true })).toBe("");
    expect(bridgePath(".", { allowRoot: true })).toBe("");
    // An absolute path is an escape attempt even when the root is allowed.
    expect(restrictedCode("/", { allowRoot: true })).toBe("RESTRICTED");
  });

  it("does not treat an unprotected path as protected", () => {
    expect(isProtectedVaultPath("Notes/Daily.md")).toBe(false);
    expect(isProtectedVaultPath("")).toBe(false);
  });
});

describe("sanctionedPluginConfigPath", () => {
  it("addresses the requested plugin's own data.json", () => {
    expect(sanctionedPluginConfigPath(".obsidian", "dataview")).toBe(
      ".obsidian/plugins/dataview/data.json",
    );
    expect(sanctionedPluginConfigPath(".obsidian/", "nucleic-bridge")).toBe(
      ".obsidian/plugins/nucleic-bridge/data.json",
    );
  });

  it("refuses a plugin id that could climb out of the plugins directory", () => {
    for (const id of ["../../app", "a/b", ".", "", "plug in", "id;rm"]) {
      expect(() => sanctionedPluginConfigPath(".obsidian", id)).toThrow(BridgeError);
    }
  });
});
