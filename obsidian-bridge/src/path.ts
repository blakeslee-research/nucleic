import { normalizePath, TFile, TFolder, type Vault } from "obsidian";
import { BridgeError } from "./protocol";

/**
 * Vault-relative first path components that note and file verbs may never touch. Matched
 * case-insensitively: APFS and NTFS both resolve `.Obsidian` to `.obsidian`, so a
 * case-sensitive check is a bypass. `ObsidianVaultFiles.swift` enforces the identical rule
 * on the host tier; the two must stay in sync.
 */
export const PROTECTED_ROOT_SEGMENTS: readonly string[] = [".obsidian", ".trash"];

/**
 * Collapse `./` and `//`, drop a trailing slash, and apply the same unicode folding Obsidian
 * applies, so containment is decided on the path the vault will actually resolve.
 */
function canonicalSegments(raw: string): string[] {
  return raw
    .normalize("NFC")
    .split("/")
    .filter((segment) => segment.length > 0 && segment !== ".");
}

/**
 * Comparison key for a single segment: NBSP-folded, compatibility-normalized, trimmed, lowercased.
 *
 * The NFKC pass is what makes this actually fold-aware. macOS folds Unicode look-alikes into an
 * existing directory: CaseFolding.txt maps U+017F (LATIN SMALL LETTER LONG S) to `s`, so
 * `.ob\u017fidian/plugins/<id>/main.js` is the SAME on-disk file as the real
 * `.obsidian/plugins/<id>/main.js`. `toLowerCase()` leaves U+017F alone (it is already lowercase),
 * so that spelling used to walk past this guard while the Swift tier's resolved-path recheck
 * rejected it, the two tiers disagreeing in the dangerous direction. NFKC additionally folds
 * compatibility look-alikes (fullwidth, letterlike) that APFS keeps distinct, so this key is
 * deliberately broader than the filesystem's own equivalence: it can refuse an exotic spelling,
 * never resolve one. Normalizing before `trim()` so that whitespace NFKC produces is still trimmed.
 */
function segmentKey(segment: string): string {
  return segment.replace(/[\u00a0\u202f]/g, " ").normalize("NFKC").trim().toLowerCase();
}

/** True when `raw` addresses the vault config directory or the vault trash, at any casing. */
export function isProtectedVaultPath(raw: string): boolean {
  const first = canonicalSegments(raw)[0];
  if (first === undefined) return false;
  return PROTECTED_ROOT_SEGMENTS.includes(segmentKey(first));
}

export function bridgePath(raw: string, options: { allowRoot?: boolean } = {}): string {
  if (raw.includes("\\") || raw.startsWith("/") || raw.split("/").includes("..")) {
    throw new BridgeError("RESTRICTED", "Path must stay inside the vault");
  }
  const segments = canonicalSegments(raw);
  if (isProtectedVaultPath(raw)) {
    throw new BridgeError("RESTRICTED", `Path is protected: ${segments[0] ?? raw}`);
  }
  const path = segments.length === 0 ? "" : normalizePath(segments.join("/"));
  if (path.length === 0 && options.allowRoot !== true) {
    throw new BridgeError("INVALID_ARGS", "Path cannot be empty");
  }
  // Obsidian's normalizePath trims and folds segments, so re-check what the vault will resolve.
  if (isProtectedVaultPath(path)) {
    throw new BridgeError("RESTRICTED", "Path is protected");
  }
  return path;
}

/**
 * The one sanctioned write inside the vault config directory: a plugin's own `data.json`,
 * reached only by `nucleic:plugins settingsGet` / `settingsSet`. Configuring any installed
 * plugin is a deliberate product capability, so this deliberately does not go through
 * `bridgePath` — note and file verbs stay walled out of `.obsidian` regardless. The host
 * classifies both verbs as always-prompt with no rememberable allow.
 */
export function sanctionedPluginConfigPath(configDir: string, pluginId: string): string {
  if (!/^[A-Za-z0-9_-]+$/.test(pluginId)) {
    throw new BridgeError("RESTRICTED", "Plugin ID contains invalid path characters");
  }
  return `${configDir.replace(/\/+$/, "")}/plugins/${pluginId}/data.json`;
}

export function requireFile(vault: Vault, path: string): TFile {
  const item = vault.getAbstractFileByPath(path);
  if (!(item instanceof TFile)) {
    throw new BridgeError("NOT_FOUND", `File not found: ${path}`);
  }
  return item;
}

export async function ensureParentFolders(vault: Vault, path: string): Promise<void> {
  const segments = path.split("/").slice(0, -1);
  let current = "";
  for (const segment of segments) {
    current = current.length === 0 ? segment : `${current}/${segment}`;
    const existing = vault.getAbstractFileByPath(current);
    if (existing instanceof TFolder) continue;
    if (existing !== null) {
      throw new BridgeError("CONFLICT", `Parent path is not a folder: ${current}`);
    }
    try {
      await vault.createFolder(current);
    } catch (error) {
      if (!(vault.getAbstractFileByPath(current) instanceof TFolder)) throw error;
    }
  }
}
