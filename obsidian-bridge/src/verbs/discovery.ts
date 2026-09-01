import {
  getAllTags,
  prepareSimpleSearch,
  TFile,
  TFolder,
  type CliData,
} from "obsidian";
import { GRAPH_DIRECTIONS, GRAPH_KINDS, LIST_KINDS, SEARCH_MODES } from "../contract";
import { bridgePath, requireFile } from "../path";
import { BridgeError, enumFlag, integerFlag, stringFlag, booleanFlag } from "../protocol";
import { contractVerb, makeOutline, type CliVerb } from "./notes";
import type { VerbContext } from "./types";

function inScope(path: string, scope: string, recursive: boolean): boolean {
  if (scope.length === 0) return recursive || !path.includes("/");
  if (!path.startsWith(`${scope}/`)) return false;
  return recursive || !path.slice(scope.length + 1).includes("/");
}

async function listVault(context: VerbContext, data: CliData): Promise<unknown> {
  const rawPath = stringFlag(data, "path", { allowEmpty: true }) ?? "";
  const scope = bridgePath(rawPath, { allowRoot: true });
  const recursive = booleanFlag(data, "recursive");
  const kind = enumFlag(data, "kind", LIST_KINDS, "all");
  if (scope.length > 0 && !(context.app.vault.getAbstractFileByPath(scope) instanceof TFolder)) {
    throw new BridgeError("NOT_FOUND", `Folder not found: ${scope}`);
  }
  const entries = context.app.vault
    .getAllLoadedFiles()
    .filter((item) => item.path.length > 0 && inScope(item.path, scope, recursive))
    .flatMap((item) => {
      if (item instanceof TFolder) {
        return kind === "folders" || kind === "all"
          ? [{ path: item.path, type: "folder", mtime: 0, size: 0 }]
          : [];
      }
      if (!(item instanceof TFile)) return [];
      const type = item.extension === "md" ? "note" : item.extension === "canvas" ? "canvas" : "file";
      const included =
        kind === "all" ||
        (kind === "notes" && type === "note") ||
        (kind === "canvas" && type === "canvas");
      return included
        ? [{ path: item.path, type, mtime: item.stat.mtime, size: item.stat.size }]
        : [];
    })
    .sort((left, right) => left.path.localeCompare(right.path));
  return { entries };
}

interface SearchMatchOutput {
  line: number;
  snippet: string;
}

interface SearchOutput {
  path: string;
  score: number;
  matches: SearchMatchOutput[];
}

function offsetMatch(content: string, start: number): SearchMatchOutput {
  const lineStart = content.lastIndexOf("\n", Math.max(0, start - 1)) + 1;
  const lineEndCandidate = content.indexOf("\n", start);
  const lineEnd = lineEndCandidate === -1 ? content.length : lineEndCandidate;
  const line = content.slice(0, lineStart).split("\n").length;
  const full = content.slice(lineStart, lineEnd).trim();
  const snippet = full.length <= 240 ? full : `${full.slice(0, 237)}...`;
  return { line, snippet };
}

function scopeMarkdownFiles(context: VerbContext, path: string): TFile[] {
  return context.app.vault
    .getMarkdownFiles()
    .filter((file) => path.length === 0 || file.path === path || file.path.startsWith(`${path}/`));
}

async function textSearch(
  context: VerbContext,
  files: readonly TFile[],
  query: string,
): Promise<SearchOutput[]> {
  const search = prepareSimpleSearch(query);
  const results: SearchOutput[] = [];
  for (const file of files) {
    const content = await context.app.vault.cachedRead(file);
    const result = search(content);
    if (result === null) continue;
    results.push({
      path: file.path,
      score: result.score,
      matches: result.matches.slice(0, 8).map(([start]) => offsetMatch(content, start)),
    });
  }
  return results;
}

async function tagSearch(
  context: VerbContext,
  files: readonly TFile[],
  query: string,
): Promise<SearchOutput[]> {
  const wanted = query.startsWith("#") ? query.toLowerCase() : `#${query.toLowerCase()}`;
  const results: SearchOutput[] = [];
  for (const file of files) {
    const cache = context.app.metadataCache.getFileCache(file);
    const tags = cache === null ? [] : (getAllTags(cache) ?? []);
    const matching = tags.filter((tag) => tag.toLowerCase().includes(wanted));
    if (matching.length === 0) continue;
    const content = await context.app.vault.cachedRead(file);
    const positioned = (cache?.tags ?? [])
      .filter((tag) => tag.tag.toLowerCase().includes(wanted))
      .slice(0, 8)
      .map((tag) => offsetMatch(content, tag.position.start.offset));
    results.push({
      path: file.path,
      score: matching.reduce(
        (best, tag) =>
          Math.max(
            best,
            tag.toLowerCase() === wanted ? 100 : tag.toLowerCase().startsWith(wanted) ? 75 : 50,
          ),
        0,
      ),
      matches: positioned.length > 0 ? positioned : [{ line: 1, snippet: matching.join(", ") }],
    });
  }
  return results;
}

function stringifyProperty(value: unknown): string {
  if (typeof value === "string") return value;
  try {
    return JSON.stringify(value) ?? String(value);
  } catch {
    return String(value);
  }
}

function propertySearch(
  context: VerbContext,
  files: readonly TFile[],
  query: string,
): SearchOutput[] {
  const separator = query.indexOf("=");
  const wantedKey = (separator === -1 ? query : query.slice(0, separator)).trim().toLowerCase();
  const wantedValue = separator === -1 ? null : query.slice(separator + 1).trim();
  if (wantedKey.length === 0) {
    throw new BridgeError("INVALID_ARGS", "Property query must be key or key=value");
  }
  const searchValue = wantedValue === null ? null : prepareSimpleSearch(wantedValue);
  const results: SearchOutput[] = [];
  for (const file of files) {
    const frontmatter = context.app.metadataCache.getFileCache(file)?.frontmatter;
    if (frontmatter === undefined) continue;
    const found = Object.entries(frontmatter).find(
      ([key]) => key !== "position" && key.toLowerCase() === wantedKey,
    );
    if (found === undefined) continue;
    const rendered = stringifyProperty(found[1]);
    const match = searchValue?.(rendered) ?? null;
    if (searchValue !== null && match === null) continue;
    results.push({
      path: file.path,
      score: match?.score ?? 100,
      matches: [{ line: 1, snippet: `${found[0]}: ${rendered}` }],
    });
  }
  return results;
}

async function searchVault(context: VerbContext, data: CliData): Promise<unknown> {
  const query = stringFlag(data, "query", { required: true }) ?? "";
  const mode = enumFlag(data, "mode", SEARCH_MODES, "text");
  const rawPath = stringFlag(data, "path", { allowEmpty: true }) ?? "";
  const scope = bridgePath(rawPath, { allowRoot: true });
  const limit = integerFlag(data, "limit", 20, 1, 100);
  const files = scopeMarkdownFiles(context, scope);
  const results =
    mode === "text"
      ? await textSearch(context, files, query)
      : mode === "tag"
        ? await tagSearch(context, files, query)
        : propertySearch(context, files, query);
  results.sort((left, right) => right.score - left.score || left.path.localeCompare(right.path));
  return results.slice(0, limit);
}

interface GraphEdge {
  source: string;
  target: string;
  count: number;
}

interface LinkRef {
  path: string;
  count: number;
}

function sortEdges(edges: readonly GraphEdge[]): GraphEdge[] {
  return [...edges].sort(
    (left, right) =>
      left.source.localeCompare(right.source) || left.target.localeCompare(right.target),
  );
}

function sortRefs(refs: readonly LinkRef[]): LinkRef[] {
  return [...refs].sort((left, right) => left.path.localeCompare(right.path));
}

/** Empty scope means the whole vault; otherwise the note itself or anything beneath the folder. */
function inGraphScope(path: string, scope: string): boolean {
  return scope.length === 0 || path === scope || path.startsWith(`${scope}/`);
}

function toRefs(destinations: Record<string, number> | undefined): LinkRef[] {
  return sortRefs(Object.entries(destinations ?? {}).map(([path, count]) => ({ path, count })));
}

function flattenLinkMap(
  links: Record<string, Record<string, number>>,
  scope: string,
): GraphEdge[] {
  const edges: GraphEdge[] = [];
  for (const [source, destinations] of Object.entries(links)) {
    if (!inGraphScope(source, scope)) continue;
    for (const [target, count] of Object.entries(destinations)) {
      edges.push({ source, target, count });
    }
  }
  return sortEdges(edges);
}

/**
 * Anchored neighborhood walk: the original `kind=graph` behaviour, honouring direction and depth.
 */
function neighbourhood(
  context: VerbContext,
  path: string,
  direction: (typeof GRAPH_DIRECTIONS)[number],
  depth: number,
): unknown {
  const resolved = context.app.metadataCache.resolvedLinks;
  const unresolvedLinks = context.app.metadataCache.unresolvedLinks;
  const nodes = new Set<string>([path]);
  const edges = new Map<string, GraphEdge>();
  const unresolved = new Map<string, GraphEdge>();
  let frontier = [path];

  for (let level = 0; level < depth; level += 1) {
    const next = new Set<string>();
    for (const node of frontier) {
      if (direction === "out" || direction === "both") {
        for (const [target, count] of Object.entries(resolved[node] ?? {})) {
          edges.set(`${node}\0${target}`, { source: node, target, count });
          if (!nodes.has(target)) next.add(target);
          nodes.add(target);
        }
        for (const [target, count] of Object.entries(unresolvedLinks[node] ?? {})) {
          unresolved.set(`${node}\0${target}`, { source: node, target, count });
        }
      }
      if (direction === "in" || direction === "both") {
        for (const [source, destinations] of Object.entries(resolved)) {
          const count = destinations[node];
          if (count === undefined) continue;
          edges.set(`${source}\0${node}`, { source, target: node, count });
          if (!nodes.has(source)) next.add(source);
          nodes.add(source);
        }
      }
    }
    frontier = [...next];
  }

  return {
    nodes: [...nodes].sort().map((nodePath) => ({ path: nodePath })),
    edges: sortEdges([...edges.values()]),
    unresolved: sortEdges([...unresolved.values()]),
  };
}

/** Whole-vault projection, used when `kind=graph` arrives without an anchor note. */
function wholeGraph(context: VerbContext): unknown {
  const resolved = context.app.metadataCache.resolvedLinks;
  const nodes = new Set<string>(context.app.vault.getMarkdownFiles().map((file) => file.path));
  const edges: GraphEdge[] = [];
  for (const [source, destinations] of Object.entries(resolved)) {
    nodes.add(source);
    for (const [target, count] of Object.entries(destinations)) {
      nodes.add(target);
      edges.push({ source, target, count });
    }
  }
  return {
    nodes: [...nodes].sort().map((nodePath) => ({ path: nodePath })),
    edges: sortEdges(edges),
    unresolved: flattenLinkMap(context.app.metadataCache.unresolvedLinks, ""),
  };
}

async function graph(context: VerbContext, data: CliData): Promise<unknown> {
  const kind = enumFlag(data, "kind", GRAPH_KINDS, "graph");
  const direction = enumFlag(data, "direction", GRAPH_DIRECTIONS, "both");
  const depth = integerFlag(data, "depth", 1, 1, 2);
  // `path` is optional here: `unresolved`, `orphans`, `tags`, and a whole-vault `graph` have no
  // anchor note. The kinds that do need one say so themselves, with the kind in the message.
  const scope = bridgePath(stringFlag(data, "path", { allowEmpty: true }) ?? "", {
    allowRoot: true,
  });
  const anchor = (): TFile => {
    if (scope.length === 0) {
      throw new BridgeError("INVALID_ARGS", `Flag path is required when kind is ${kind}`);
    }
    return requireFile(context.app.vault, scope);
  };
  const scopeValue = scope.length === 0 ? null : scope;
  const resolved = context.app.metadataCache.resolvedLinks;

  switch (kind) {
    case "backlinks": {
      const file = anchor();
      const backlinks = sortRefs(
        Object.entries(resolved).flatMap(([source, destinations]) => {
          const count = destinations[file.path];
          return count === undefined ? [] : [{ path: source, count }];
        }),
      );
      return { kind, path: file.path, backlinks };
    }
    case "links": {
      const file = anchor();
      return {
        kind,
        path: file.path,
        links: toRefs(resolved[file.path]),
        unresolved: toRefs(context.app.metadataCache.unresolvedLinks[file.path]),
      };
    }
    case "outline": {
      const file = anchor();
      const cache = context.app.metadataCache.getFileCache(file);
      return { kind, path: file.path, outline: makeOutline(cache?.headings ?? []) };
    }
    case "unresolved": {
      return {
        kind,
        path: scopeValue,
        unresolved: flattenLinkMap(context.app.metadataCache.unresolvedLinks, scope),
      };
    }
    case "orphans": {
      const linked = new Set<string>();
      for (const destinations of Object.values(resolved)) {
        for (const target of Object.keys(destinations)) linked.add(target);
      }
      const orphans = context.app.vault
        .getMarkdownFiles()
        .filter((file) => inGraphScope(file.path, scope) && !linked.has(file.path))
        .map((file) => file.path)
        .sort();
      return { kind, path: scopeValue, orphans };
    }
    case "tags": {
      const counts = new Map<string, string[]>();
      for (const file of context.app.vault.getMarkdownFiles()) {
        if (!inGraphScope(file.path, scope)) continue;
        const cache = context.app.metadataCache.getFileCache(file);
        const tags = cache === null ? [] : (getAllTags(cache) ?? []);
        // Dedupe per note so `count` reads as "notes carrying this tag", not raw occurrences.
        for (const tag of new Set(tags)) {
          const paths = counts.get(tag) ?? [];
          paths.push(file.path);
          counts.set(tag, paths);
        }
      }
      const tags = [...counts.entries()]
        .map(([tag, paths]) => ({ tag, count: paths.length, paths: paths.sort() }))
        .sort((left, right) => right.count - left.count || left.tag.localeCompare(right.tag));
      return { kind, path: scopeValue, tags };
    }
    default: {
      const projection =
        scope.length === 0 ? wholeGraph(context) : neighbourhood(context, anchor().path, direction, depth);
      return { kind, path: scopeValue, ...(projection as object) };
    }
  }
}

export function discoveryVerbs(context: VerbContext): CliVerb[] {
  return [
    contractVerb("nucleic:list", (data) => listVault(context, data)),
    contractVerb("nucleic:search", (data) => searchVault(context, data)),
    contractVerb("nucleic:graph", (data) => graph(context, data)),
  ];
}
