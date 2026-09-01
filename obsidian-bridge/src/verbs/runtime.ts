import {
  apiVersion as obsidianVersion,
  FileSystemAdapter,
  type CliData,
  type PaneType,
} from "obsidian";
import { PANE_TYPES } from "../contract";
import { stableId } from "../etag";
import { bridgePath, requireFile, sanctionedPluginConfigPath } from "../path";
import {
  API_VERSION,
  BRIDGE_VERSION,
  booleanFlag,
  BridgeError,
  enumFlag,
  integerFlag,
  parseJson,
  stringFlag,
} from "../protocol";
import { contractVerb, type CliVerb } from "./notes";
import type { VerbContext } from "./types";

function health(context: VerbContext): unknown {
  const vaultName = context.app.vault.getName();
  const vaultPath =
    context.app.vault.adapter instanceof FileSystemAdapter
      ? context.app.vault.adapter.getBasePath()
      : vaultName;
  const capabilities = ["notes", "list", "search", "graph", "workspace", "events"];
  if (context.internals.supportsCommands()) capabilities.push("commands");
  if (context.internals.supportsPlugins()) capabilities.push("plugins", "plugin-settings");
  return {
    bridgeVersion: BRIDGE_VERSION,
    apiVersion: API_VERSION,
    obsidianVersion,
    vaultId: stableId(vaultPath),
    vaultName,
    vaultPath,
    eventPort: context.events.port,
    capabilities,
  };
}

async function command(context: VerbContext, data: CliData): Promise<unknown> {
  const list = booleanFlag(data, "list");
  const id = stringFlag(data, "id");
  if (list === (id !== undefined)) {
    throw new BridgeError("INVALID_ARGS", "Provide exactly one of list or id");
  }
  if (list) return context.internals.listCommands();
  await context.internals.executeCommand(id ?? "");
  return { executed: true };
}

function layoutSummary(context: VerbContext): object {
  const viewTypes: Record<string, number> = {};
  let leafCount = 0;
  context.app.workspace.iterateAllLeaves((leaf) => {
    leafCount += 1;
    const type = leaf.view.getViewType();
    viewTypes[type] = (viewTypes[type] ?? 0) + 1;
  });
  return {
    leafCount,
    viewTypes,
    activeViewType: context.app.workspace.activeLeaf?.view.getViewType() ?? null,
  };
}

async function workspace(context: VerbContext, data: CliData): Promise<unknown> {
  const open = stringFlag(data, "open");
  const paneType = enumFlag(data, "paneType", PANE_TYPES, "tab");
  const reveal = booleanFlag(data, "reveal");
  const includeActive = booleanFlag(data, "active");
  if (open === undefined && !includeActive) {
    throw new BridgeError("INVALID_ARGS", "Provide open or active");
  }
  const result: Record<string, unknown> = {};
  if (open !== undefined) {
    const path = bridgePath(open);
    requireFile(context.app.vault, path);
    await context.app.workspace.openLinkText(path, "", paneType as PaneType, { active: true });
    if (reveal && context.app.workspace.activeLeaf !== null) {
      await context.app.workspace.revealLeaf(context.app.workspace.activeLeaf);
    }
    result["opened"] = path;
  }
  if (includeActive) {
    result["activeFile"] = context.app.workspace.getActiveFile()?.path ?? null;
    result["layoutSummary"] = layoutSummary(context);
  }
  return result;
}

async function plugins(context: VerbContext, data: CliData): Promise<unknown> {
  const list = booleanFlag(data, "list");
  const settingsGetRaw = stringFlag(data, "settingsGet");
  const settingsSetRaw = stringFlag(data, "settingsSet");
  const selected = Number(list) + Number(settingsGetRaw !== undefined) + Number(settingsSetRaw !== undefined);
  if (selected !== 1) {
    throw new BridgeError("INVALID_ARGS", "Provide exactly one of list, settingsGet, or settingsSet");
  }
  if (list) return context.internals.listPlugins();
  // Configuring an installed plugin is a deliberate product capability, so these two actions —
  // and only these two — reach inside the vault config directory. `sanctionedPluginConfigPath`
  // is the single named escape from the `bridgePath` guard that walls every note and file verb
  // out of `.obsidian`; it re-validates the plugin ID so the id cannot climb out of `plugins/`.
  const id = settingsGetRaw ?? settingsSetRaw ?? "";
  const path = sanctionedPluginConfigPath(context.app.vault.configDir, id);
  context.internals.requirePlugin(id);
  if (settingsGetRaw !== undefined) {
    if (!(await context.app.vault.adapter.exists(path))) return {};
    const raw = await context.app.vault.adapter.read(path);
    try {
      return JSON.parse(raw) as unknown;
    } catch {
      throw new BridgeError("INTERNAL", `Plugin settings are not valid JSON: ${id}`);
    }
  }
  const rawData = stringFlag(data, "data", { required: true, allowEmpty: false }) ?? "";
  const parsed = parseJson<unknown>(rawData, "data");
  await context.app.vault.adapter.write(path, `${JSON.stringify(parsed, null, 2)}\n`);
  return parsed;
}

function replay(context: VerbContext, data: CliData): unknown {
  const since = integerFlag(data, "since", 0, 0, Number.MAX_SAFE_INTEGER);
  const limit = integerFlag(data, "limit", 100, 1, 1_000);
  return context.events.replay(since, limit);
}

export function runtimeVerbs(context: VerbContext): CliVerb[] {
  return [
    contractVerb("nucleic", async () => ({
      bridgeVersion: BRIDGE_VERSION,
      apiVersion: API_VERSION,
      commands: ["health", "note", "list", "search", "graph", "command", "workspace", "plugins", "events"],
    })),
    contractVerb("nucleic:health", async () => health(context)),
    contractVerb("nucleic:command", (data) => command(context, data)),
    contractVerb("nucleic:workspace", (data) => workspace(context, data)),
    contractVerb("nucleic:plugins", (data) => plugins(context, data)),
    contractVerb("nucleic:events:info", async () => context.events.info()),
    contractVerb("nucleic:events:replay", async (data) => replay(context, data)),
  ];
}
