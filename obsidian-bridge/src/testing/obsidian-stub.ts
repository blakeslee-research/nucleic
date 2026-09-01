/**
 * Test-only stand-in for the `obsidian` module.
 *
 * The published `obsidian` npm package is types-only — its `package.json` declares `"main": ""` —
 * so any module that imports a *runtime* value from it (`normalizePath`, `TFile`, `TFolder`)
 * cannot be loaded by vitest at all. `vitest.config.mjs` aliases `obsidian` to this file so the
 * pure logic in `path.ts` and `events.ts` is unit-testable. esbuild keeps `obsidian` external, so
 * this file is never part of the shipped bundle and the real host API is always what runs in
 * Obsidian.
 */

/**
 * Mirrors Obsidian's own `normalizePath`: fold separator runs, strip leading/trailing slashes,
 * replace the two non-breaking spaces Obsidian folds, and NFC-normalize. Kept faithful — the
 * containment tests in `path.test.ts` are only meaningful if this behaves like the real thing.
 */
export function normalizePath(path: string): string {
  const normalized = path
    .replace(/([\\/])+/g, "/")
    .replace(/(^\/+|\/+$)/g, "")
    .replace(/[\u00a0\u202f]/g, " ")
    .normalize("NFC");
  return normalized.length === 0 ? "/" : normalized;
}

export class TAbstractFile {
  path: string;
  name: string;
  parent: TFolder | null = null;

  constructor(path: string) {
    this.path = path;
    this.name = path.split("/").at(-1) ?? path;
  }
}

export class TFile extends TAbstractFile {
  basename: string;
  extension: string;
  stat = { ctime: 0, mtime: 0, size: 0 };

  constructor(path: string) {
    super(path);
    const dot = this.name.lastIndexOf(".");
    this.basename = dot <= 0 ? this.name : this.name.slice(0, dot);
    this.extension = dot <= 0 ? "" : this.name.slice(dot + 1);
  }
}

export class TFolder extends TAbstractFile {
  children: TAbstractFile[] = [];

  isRoot(): boolean {
    return this.path === "/" || this.path === "";
  }
}

/** Only ever used in type position by bridge sources; present so a value import still resolves. */
export class Plugin {}

export class Notice {
  constructor(public readonly message: string) {}
}
