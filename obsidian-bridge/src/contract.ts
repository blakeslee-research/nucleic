import type { CliFlag, CliFlags } from "obsidian";

/**
 * The host↔bridge flag contract, in one place.
 *
 * Obsidian's CLI validates an invocation against the `flags` map a verb declares, so a flag the
 * host sends but the bridge never declares is rejected before the handler runs — and a flag the
 * handler reads but never declares can never arrive. Both halves used to be spelled out by hand
 * in the verb modules and again in `ObsidianManager.swift`, and they drifted: six tool paths
 * could not succeed on any input.
 *
 * So the verb modules build their `flags` maps *from* this table, `esbuild.config.mjs` emits it
 * to `contract/verbs.json`, and `ObsidianCoreTests.swift` asserts the flags the Swift manager
 * emits against that fixture. Adding a flag here, reading it in the handler, and sending it from
 * the manager are now the only three steps, and the test fails if any one is missed.
 *
 * This module imports nothing at runtime — it is pure data, which is what lets the build evaluate
 * it standalone to produce the JSON fixture.
 */

export type FlagKind = "string" | "boolean" | "integer" | "enum";

export interface FlagContract {
  readonly kind: FlagKind;
  readonly description: string;
  /** Placeholder override. Derived from `values`/`min`/`max` when omitted. */
  readonly value?: string;
  /** Rejected by the handler when absent, on every invocation of the verb. */
  readonly required?: boolean;
  /** Rejected by the handler when absent *and* the named flag is present. */
  readonly requiredWith?: string;
  readonly values?: readonly string[];
  readonly min?: number;
  readonly max?: number;
  /** Wire-form default the handler applies when the flag is absent, for help text and docs. */
  readonly default?: string;
}

export interface VerbContract {
  readonly description: string;
  readonly flags: Readonly<Record<string, FlagContract>> | null;
  /** The handler requires exactly one of these flags to be present. */
  readonly exactlyOneOf?: readonly string[];
}

const path: FlagContract = {
  kind: "string",
  value: "<path>",
  description: "Vault-relative path",
  required: true,
};

const ifMatch: FlagContract = {
  kind: "string",
  value: "<etag>",
  description: "Only proceed if the note's current etag matches",
};

const createDirs: FlagContract = {
  kind: "boolean",
  description: "Create missing parent folders",
};

export const NOTE_WRITE_MODES = ["create", "overwrite", "append", "prepend"] as const;
export const PATCH_OPERATIONS = ["replace", "append", "prepend", "delete"] as const;
export const LIST_KINDS = ["notes", "folders", "all", "canvas"] as const;
export const SEARCH_MODES = ["text", "tag", "property"] as const;
export const GRAPH_KINDS = [
  "graph",
  "backlinks",
  "links",
  "unresolved",
  "orphans",
  "outline",
  "tags",
] as const;
export const GRAPH_DIRECTIONS = ["in", "out", "both"] as const;
export const PANE_TYPES = ["tab", "split", "window"] as const;

export const VERB_CONTRACTS = {
  nucleic: {
    description: "Show Nucleic Bridge version and available command families",
    flags: null,
  },
  "nucleic:health": {
    description: "Report bridge, vault, event hub, and capability status",
    flags: null,
  },
  "nucleic:note:get": {
    description: "Read a note and its metadata",
    flags: {
      path,
      content: { kind: "boolean", description: "Include note content", default: "true" },
      meta: { kind: "boolean", description: "Include cached metadata", default: "true" },
    },
  },
  "nucleic:note:put": {
    description: "Create or atomically update a note",
    flags: {
      path,
      content: { kind: "string", value: "<text>", description: "New note content", required: true },
      mode: {
        kind: "enum",
        description: "Write mode",
        values: NOTE_WRITE_MODES,
        default: "create",
      },
      ifMatch: { ...ifMatch, description: "Only write if the current etag matches" },
      createDirs,
    },
  },
  "nucleic:note:patch": {
    description: "Atomically patch a heading, block, or frontmatter field",
    flags: {
      path,
      op: {
        kind: "enum",
        description: "Patch operation",
        values: PATCH_OPERATIONS,
        required: true,
      },
      target: {
        kind: "string",
        value: "<heading:text|block:^id|frontmatter:key>",
        description: "Structured patch target",
        required: true,
      },
      content: {
        kind: "string",
        value: "<text>",
        description: "Patch content (not needed for delete)",
      },
      ifMatch: { ...ifMatch, description: "Only patch if the current etag matches" },
    },
  },
  "nucleic:note:frontmatter": {
    description: "Merge and remove frontmatter properties",
    flags: {
      path,
      set: { kind: "string", value: "<json-object>", description: "Properties to merge" },
      unset: {
        kind: "string",
        value: "<key,key>",
        description: "Comma-separated properties to remove",
      },
    },
  },
  "nucleic:note:delete": {
    description: "Trash a note, or permanently delete it when explicitly requested",
    flags: {
      path,
      permanent: {
        kind: "boolean",
        description: "Permanently delete instead of moving to trash",
      },
      ifMatch: { ...ifMatch, description: "Only delete if the current etag matches" },
    },
  },
  "nucleic:note:move": {
    description: "Move or rename a note while updating inbound links",
    flags: {
      path,
      to: { kind: "string", value: "<path>", description: "Destination vault path", required: true },
      createDirs: { ...createDirs, description: "Create missing destination folders" },
      ifMatch: { ...ifMatch, description: "Only move if the source note's current etag matches" },
    },
  },
  "nucleic:list": {
    description: "List vault notes, folders, and canvases",
    flags: {
      path: { kind: "string", value: "<path>", description: "Folder scope (default vault root)" },
      recursive: { kind: "boolean", description: "Include descendants recursively" },
      kind: { kind: "enum", description: "Entry kind", values: LIST_KINDS, default: "all" },
    },
  },
  "nucleic:search": {
    description: "Search note text, tags, or frontmatter properties",
    flags: {
      query: {
        kind: "string",
        value: "<query>",
        description: "Text, tag, or key[=value] query",
        required: true,
      },
      mode: { kind: "enum", description: "Search mode", values: SEARCH_MODES, default: "text" },
      path: { kind: "string", value: "<path>", description: "Vault path prefix" },
      limit: { kind: "integer", description: "Maximum results", min: 1, max: 100, default: "20" },
    },
  },
  "nucleic:graph": {
    description: "Read the resolved and unresolved link graph",
    flags: {
      // Optional: `unresolved`, `orphans`, `tags`, and a whole-vault `graph` have no anchor note.
      path: { kind: "string", value: "<path>", description: "Anchor note (default whole vault)" },
      kind: { kind: "enum", description: "Projection", values: GRAPH_KINDS, default: "graph" },
      direction: {
        kind: "enum",
        description: "Traversal direction (kind=graph only)",
        values: GRAPH_DIRECTIONS,
        default: "both",
      },
      depth: {
        kind: "integer",
        description: "Traversal depth (kind=graph only)",
        min: 1,
        max: 2,
        default: "1",
      },
    },
  },
  "nucleic:command": {
    description: "List or execute an Obsidian command",
    flags: {
      id: { kind: "string", value: "<command-id>", description: "Command ID to execute" },
      list: { kind: "boolean", description: "List available commands" },
    },
    exactlyOneOf: ["list", "id"],
  },
  "nucleic:workspace": {
    description: "Open a note or inspect the active workspace",
    flags: {
      open: { kind: "string", value: "<path>", description: "Vault path to open" },
      paneType: { kind: "enum", description: "Pane type", values: PANE_TYPES, default: "tab" },
      reveal: { kind: "boolean", description: "Reveal the newly opened leaf" },
      active: { kind: "boolean", description: "Return active file and a layout summary" },
    },
  },
  "nucleic:plugins": {
    description: "List plugins or read/write a plugin data.json",
    flags: {
      list: { kind: "boolean", description: "List installed plugins" },
      settingsGet: { kind: "string", value: "<plugin-id>", description: "Read plugin data.json" },
      settingsSet: { kind: "string", value: "<plugin-id>", description: "Write plugin data.json" },
      data: {
        kind: "string",
        value: "<json>",
        description: "JSON value for settingsSet",
        requiredWith: "settingsSet",
      },
    },
    exactlyOneOf: ["list", "settingsGet", "settingsSet"],
  },
  "nucleic:events:info": {
    description: "Return loopback WebSocket connection information",
    flags: null,
  },
  "nucleic:events:replay": {
    description: "Replay buffered bridge events after a sequence number",
    flags: {
      since: {
        kind: "integer",
        value: "<sequence>",
        description: "Return events newer than this sequence",
        min: 0,
        max: Number.MAX_SAFE_INTEGER,
        default: "0",
      },
      limit: {
        kind: "integer",
        description: "Maximum events",
        min: 1,
        max: 1_000,
        default: "100",
      },
    },
  },
} as const satisfies Readonly<Record<string, VerbContract>>;

export type VerbName = keyof typeof VERB_CONTRACTS;

/** Placeholder shown in Obsidian's CLI help. Derived so it can never contradict the domain. */
function placeholder(flag: FlagContract): string | undefined {
  if (flag.value !== undefined) return flag.value;
  if (flag.kind === "boolean") return undefined;
  if (flag.values !== undefined) return `<${flag.values.join("|")}>`;
  if (flag.min !== undefined && flag.max !== undefined) return `<${flag.min}-${flag.max}>`;
  return "<value>";
}

function describe(flag: FlagContract): string {
  return flag.default === undefined
    ? flag.description
    : `${flag.description} (default ${flag.default})`;
}

/** Project one verb's contract down to the `CliFlags` map Obsidian's CLI registration wants. */
export function cliFlags(verb: VerbName): CliFlags | null {
  const contract = VERB_CONTRACTS[verb] as VerbContract;
  if (contract.flags === null) return null;
  const result: CliFlags = {};
  for (const [name, flag] of Object.entries(contract.flags)) {
    const value = placeholder(flag);
    const declared: CliFlag = {
      description: describe(flag),
      ...(value === undefined ? {} : { value }),
      ...(flag.required === true ? { required: true } : {}),
    };
    result[name] = declared;
  }
  return result;
}

export function verbDescription(verb: VerbName): string {
  return (VERB_CONTRACTS[verb] as VerbContract).description;
}

/**
 * The machine-readable form written to `contract/verbs.json` at build time and asserted against
 * by the Swift host tests. Kept explicit rather than serializing `VERB_CONTRACTS` directly so the
 * fixture's shape is a deliberate wire format instead of whatever this file happens to look like.
 */
export function contractManifest(): unknown {
  const verbs: Record<string, unknown> = {};
  for (const [verb, contract] of Object.entries(VERB_CONTRACTS as Record<string, VerbContract>)) {
    const flags: Record<string, unknown> = {};
    for (const [name, flag] of Object.entries(contract.flags ?? {})) {
      flags[name] = {
        kind: flag.kind,
        required: flag.required === true,
        ...(flag.requiredWith === undefined ? {} : { requiredWith: flag.requiredWith }),
        ...(flag.values === undefined ? {} : { values: [...flag.values] }),
        ...(flag.min === undefined ? {} : { min: flag.min }),
        ...(flag.max === undefined ? {} : { max: flag.max }),
        ...(flag.default === undefined ? {} : { default: flag.default }),
      };
    }
    verbs[verb] = {
      flags,
      ...(contract.exactlyOneOf === undefined
        ? {}
        : { exactlyOneOf: [...contract.exactlyOneOf] }),
    };
  }
  return { verbs };
}
