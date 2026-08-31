import {
  getAllTags,
  TFile,
  TFolder,
  type CachedMetadata,
  type CliData,
  type CliFlags,
  type HeadingCache,
} from "obsidian";
import {
  cliFlags,
  NOTE_WRITE_MODES,
  PATCH_OPERATIONS,
  verbDescription,
  type VerbName,
} from "../contract";
import { contentEtag } from "../etag";
import { bridgePath, ensureParentFolders, requireFile } from "../path";
import {
  booleanFlag,
  BridgeError,
  enumFlag,
  parseJson,
  stringFlag,
} from "../protocol";
import type { VerbContext } from "./types";
import { patchBlock, patchHeading, type PatchOperation } from "./patch";

export interface CliVerb {
  command: string;
  description: string;
  flags: CliFlags | null;
  handler: (data: CliData) => Promise<unknown>;
}

function markParents(context: VerbContext, path: string): void {
  const segments = path.split("/").slice(0, -1);
  for (let index = 1; index <= segments.length; index += 1) {
    context.mutations.mark(segments.slice(0, index).join("/"));
  }
}

function requireExistingParent(context: VerbContext, path: string): void {
  const parentPath = path.split("/").slice(0, -1).join("/");
  if (parentPath.length === 0) return;
  if (!(context.app.vault.getAbstractFileByPath(parentPath) instanceof TFolder)) {
    throw new BridgeError("NOT_FOUND", `Parent folder not found: ${parentPath}`);
  }
}

function assertEtag(content: string, expected: string | undefined): void {
  if (expected === undefined) return;
  const currentEtag = contentEtag(content);
  if (currentEtag !== expected) {
    throw new BridgeError("CONFLICT", "Note changed since it was read", { currentEtag });
  }
}

function frontmatterFrom(cache: CachedMetadata | null): Record<string, unknown> {
  const value = cache?.frontmatter;
  if (value === undefined) return {};
  return Object.fromEntries(Object.entries(value).filter(([key]) => key !== "position"));
}

export interface OutlineNode {
  heading: string;
  level: number;
  line: number;
  children: OutlineNode[];
}

export function makeOutline(headings: readonly HeadingCache[]): OutlineNode[] {
  const roots: OutlineNode[] = [];
  const stack: OutlineNode[] = [];
  for (const heading of headings) {
    const node: OutlineNode = {
      heading: heading.heading,
      level: heading.level,
      line: heading.position.start.line + 1,
      children: [],
    };
    while ((stack.at(-1)?.level ?? 0) >= node.level) stack.pop();
    const parent = stack.at(-1);
    if (parent === undefined) roots.push(node);
    else parent.children.push(node);
    stack.push(node);
  }
  return roots;
}

function noteMetadata(context: VerbContext, file: TFile, cache: CachedMetadata | null): object {
  const sourceLinks = context.app.metadataCache.resolvedLinks[file.path] ?? {};
  const unresolved = context.app.metadataCache.unresolvedLinks[file.path] ?? {};
  const backlinks = Object.entries(context.app.metadataCache.resolvedLinks)
    .flatMap(([source, destinations]) => {
      const count = destinations[file.path];
      return count === undefined ? [] : [{ path: source, count }];
    })
    .sort((left, right) => left.path.localeCompare(right.path));
  const headings = cache?.headings ?? [];
  return {
    frontmatter: frontmatterFrom(cache),
    tags: cache === null ? [] : (getAllTags(cache) ?? []),
    headings: headings.map((heading) => ({
      heading: heading.heading,
      level: heading.level,
      line: heading.position.start.line + 1,
    })),
    outline: makeOutline(headings),
    links: Object.entries(sourceLinks).map(([path, count]) => ({ path, count })),
    backlinks,
    unresolvedLinks: Object.entries(unresolved).map(([path, count]) => ({ path, count })),
  };
}

async function getNote(context: VerbContext, data: CliData): Promise<unknown> {
  const path = bridgePath(stringFlag(data, "path", { required: true }) ?? "");
  const includeContent = booleanFlag(data, "content", true);
  const includeMetadata = booleanFlag(data, "meta", true);
  const file = requireFile(context.app.vault, path);
  const content = await context.app.vault.cachedRead(file);
  return {
    path,
    ...(includeContent ? { content } : {}),
    etag: contentEtag(content),
    mtime: file.stat.mtime,
    size: file.stat.size,
    ...(includeMetadata
      ? noteMetadata(context, file, context.app.metadataCache.getFileCache(file))
      : {}),
  };
}

async function putNote(context: VerbContext, data: CliData): Promise<unknown> {
  const path = bridgePath(stringFlag(data, "path", { required: true }) ?? "");
  const content = stringFlag(data, "content", { required: true, allowEmpty: true }) ?? "";
  const mode = enumFlag(data, "mode", NOTE_WRITE_MODES, "create");
  const ifMatch = stringFlag(data, "ifMatch");
  const createDirs = booleanFlag(data, "createDirs");
  const existing = context.app.vault.getAbstractFileByPath(path);

  if (mode === "create") {
    if (existing !== null) throw new BridgeError("CONFLICT", `Path already exists: ${path}`);
    if (ifMatch !== undefined) {
      throw new BridgeError("CONFLICT", "Cannot match an etag for a note that does not exist", {
        currentEtag: null,
      });
    }
    if (createDirs) {
      markParents(context, path);
      await ensureParentFolders(context.app.vault, path);
    } else requireExistingParent(context, path);
    context.mutations.mark(path);
    const file = await context.app.vault.create(path, content);
    return { path: file.path, etag: contentEtag(content) };
  }

  if (!(existing instanceof TFile)) throw new BridgeError("NOT_FOUND", `File not found: ${path}`);
  context.mutations.mark(path);
  const updated = await context.app.vault.process(existing, (current) => {
    assertEtag(current, ifMatch);
    if (mode === "overwrite") return content;
    if (mode === "append") return current + content;
    return content + current;
  });
  return { path, etag: contentEtag(updated) };
}

function validFrontmatterKey(key: string): string {
  const trimmed = key.trim();
  if (trimmed.length === 0) throw new BridgeError("INVALID_ARGS", "Frontmatter key cannot be empty");
  if (["__proto__", "constructor", "prototype"].includes(trimmed)) {
    throw new BridgeError("RESTRICTED", `Frontmatter key is restricted: ${trimmed}`);
  }
  return trimmed;
}

async function patchFrontmatterTarget(
  context: VerbContext,
  file: TFile,
  key: string,
  operation: PatchOperation,
  content: string,
  ifMatch: string | undefined,
): Promise<string> {
  assertEtag(await context.app.vault.cachedRead(file), ifMatch);
  context.mutations.mark(file.path);
  await context.app.fileManager.processFrontMatter(file, (frontmatter) => {
    if (operation === "delete") {
      delete frontmatter[key];
      return;
    }
    const oldValue = frontmatter[key];
    const oldText = oldValue === undefined ? "" : String(oldValue);
    frontmatter[key] =
      operation === "replace"
        ? content
        : operation === "append"
          ? oldText + content
          : content + oldText;
  });
  return context.app.vault.cachedRead(file);
}

async function patchNote(context: VerbContext, data: CliData): Promise<unknown> {
  const path = bridgePath(stringFlag(data, "path", { required: true }) ?? "");
  const operation = enumFlag(data, "op", PATCH_OPERATIONS);
  const target = stringFlag(data, "target", { required: true }) ?? "";
  const content = stringFlag(data, "content", {
    required: operation !== "delete",
    allowEmpty: true,
  }) ?? "";
  const ifMatch = stringFlag(data, "ifMatch");
  const file = requireFile(context.app.vault, path);

  let updated: string;
  if (target.startsWith("frontmatter:")) {
    const key = validFrontmatterKey(target.slice("frontmatter:".length));
    updated = await patchFrontmatterTarget(context, file, key, operation, content, ifMatch);
  } else {
    context.mutations.mark(path);
    updated = await context.app.vault.process(file, (current) => {
      assertEtag(current, ifMatch);
      if (target.startsWith("heading:")) {
        return patchHeading(current, target.slice("heading:".length), operation, content);
      }
      if (target.startsWith("block:")) {
        return patchBlock(current, target.slice("block:".length), operation, content);
      }
      throw new BridgeError(
        "INVALID_ARGS",
        "Target must start with heading:, block:, or frontmatter:",
      );
    });
  }
  return { path, etag: contentEtag(updated) };
}

async function updateFrontmatter(context: VerbContext, data: CliData): Promise<unknown> {
  const path = bridgePath(stringFlag(data, "path", { required: true }) ?? "");
  const setValue = stringFlag(data, "set", { allowEmpty: false });
  const unsetValue = stringFlag(data, "unset", { allowEmpty: false });
  if (setValue === undefined && unsetValue === undefined) {
    throw new BridgeError("INVALID_ARGS", "Provide set, unset, or both");
  }
  const set = setValue === undefined ? {} : parseJson<unknown>(setValue, "set");
  if (typeof set !== "object" || set === null || Array.isArray(set)) {
    throw new BridgeError("INVALID_ARGS", "Flag set must contain a JSON object");
  }
  const entries = Object.entries(set as Record<string, unknown>).map(([key, value]) => [
    validFrontmatterKey(key),
    value,
  ] as const);
  const unset = (unsetValue ?? "")
    .split(",")
    .map((key) => key.trim())
    .filter((key) => key.length > 0)
    .map(validFrontmatterKey);
  const file = requireFile(context.app.vault, path);
  let merged: Record<string, unknown> = {};
  context.mutations.mark(path);
  await context.app.fileManager.processFrontMatter(file, (frontmatter) => {
    for (const [key, value] of entries) frontmatter[key] = value;
    for (const key of unset) delete frontmatter[key];
    merged = Object.fromEntries(Object.entries(frontmatter).filter(([key]) => key !== "position"));
  });
  return merged;
}

async function deleteNote(context: VerbContext, data: CliData): Promise<unknown> {
  const path = bridgePath(stringFlag(data, "path", { required: true }) ?? "");
  const permanent = booleanFlag(data, "permanent");
  const ifMatch = stringFlag(data, "ifMatch");
  const file = requireFile(context.app.vault, path);
  // Uncached read: an etag guard on a destructive verb must see the file as it is on disk.
  if (ifMatch !== undefined) assertEtag(await context.app.vault.read(file), ifMatch);
  context.mutations.mark(path);
  if (permanent) await context.app.vault.delete(file);
  else await context.app.fileManager.trashFile(file);
  return {};
}

async function moveNote(context: VerbContext, data: CliData): Promise<unknown> {
  const path = bridgePath(stringFlag(data, "path", { required: true }) ?? "");
  const destination = bridgePath(stringFlag(data, "to", { required: true }) ?? "");
  const createDirs = booleanFlag(data, "createDirs");
  const ifMatch = stringFlag(data, "ifMatch");
  const file = requireFile(context.app.vault, path);
  if (ifMatch !== undefined) assertEtag(await context.app.vault.read(file), ifMatch);
  if (context.app.vault.getAbstractFileByPath(destination) !== null) {
    throw new BridgeError("CONFLICT", `Destination already exists: ${destination}`);
  }
  if (createDirs) {
    markParents(context, destination);
    await ensureParentFolders(context.app.vault, destination);
  } else requireExistingParent(context, destination);
  context.mutations.mark(path);
  context.mutations.mark(destination);
  await context.app.fileManager.renameFile(file, destination);
  return {};
}

/** Build a verb from the shared contract so declared flags and handled flags cannot diverge. */
export function contractVerb(
  command: VerbName,
  handler: (data: CliData) => Promise<unknown>,
): CliVerb {
  return { command, description: verbDescription(command), flags: cliFlags(command), handler };
}

export function noteVerbs(context: VerbContext): CliVerb[] {
  return [
    contractVerb("nucleic:note:get", (data) => getNote(context, data)),
    contractVerb("nucleic:note:put", (data) => putNote(context, data)),
    contractVerb("nucleic:note:patch", (data) => patchNote(context, data)),
    contractVerb("nucleic:note:frontmatter", (data) => updateFrontmatter(context, data)),
    contractVerb("nucleic:note:delete", (data) => deleteNote(context, data)),
    contractVerb("nucleic:note:move", (data) => moveNote(context, data)),
  ];
}
