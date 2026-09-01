import type { App } from "obsidian";
import { BridgeError } from "./protocol";

type UnknownRecord = Record<string, unknown>;

export interface InternalCommand {
  id: string;
  name: string;
}

export interface InternalPlugin {
  id: string;
  name: string;
  version: string;
  enabled: boolean;
}

function record(value: unknown): UnknownRecord | null {
  return typeof value === "object" && value !== null ? (value as UnknownRecord) : null;
}

function functionAt(value: UnknownRecord | null, key: string): ((...args: unknown[]) => unknown) | null {
  const candidate = value?.[key];
  return typeof candidate === "function"
    ? (candidate as (...args: unknown[]) => unknown)
    : null;
}

/**
 * The only module allowed to touch Obsidian's undocumented commands/plugins objects.
 * Every access is guarded so an Obsidian internal change becomes UNSUPPORTED, not a crash.
 */
export class ObsidianInternals {
  constructor(private readonly app: App) {}

  supportsCommands(): boolean {
    const commands = record((this.app as unknown as UnknownRecord)["commands"]);
    return (
      functionAt(commands, "listCommands") !== null &&
      functionAt(commands, "executeCommandById") !== null
    );
  }

  supportsPlugins(): boolean {
    const plugins = record((this.app as unknown as UnknownRecord)["plugins"]);
    return record(plugins?.["manifests"]) !== null && plugins?.["enabledPlugins"] instanceof Set;
  }

  listCommands(): InternalCommand[] {
    const commands = record((this.app as unknown as UnknownRecord)["commands"]);
    const list = functionAt(commands, "listCommands");
    if (commands === null || list === null) {
      throw new BridgeError("UNSUPPORTED", "Obsidian command internals are unavailable");
    }
    const raw = list.call(commands);
    if (!Array.isArray(raw)) {
      throw new BridgeError("UNSUPPORTED", "Obsidian returned an unsupported command format");
    }
    return raw.flatMap((candidate): InternalCommand[] => {
      const command = record(candidate);
      const id = command?.["id"];
      const name = command?.["name"];
      return typeof id === "string" && typeof name === "string" ? [{ id, name }] : [];
    });
  }

  async executeCommand(id: string): Promise<void> {
    const commands = record((this.app as unknown as UnknownRecord)["commands"]);
    const execute = functionAt(commands, "executeCommandById");
    if (commands === null || execute === null) {
      throw new BridgeError("UNSUPPORTED", "Obsidian command internals are unavailable");
    }
    if (!this.listCommands().some((command) => command.id === id)) {
      throw new BridgeError("NOT_FOUND", `Command not found: ${id}`);
    }
    const result = await Promise.resolve(execute.call(commands, id));
    if (result === false) throw new BridgeError("NOT_FOUND", `Command not found: ${id}`);
  }

  listPlugins(): InternalPlugin[] {
    const plugins = record((this.app as unknown as UnknownRecord)["plugins"]);
    const manifests = record(plugins?.["manifests"]);
    const enabledPlugins = plugins?.["enabledPlugins"];
    if (plugins === null || manifests === null || !(enabledPlugins instanceof Set)) {
      throw new BridgeError("UNSUPPORTED", "Obsidian plugin internals are unavailable");
    }
    return Object.entries(manifests)
      .flatMap(([id, value]): InternalPlugin[] => {
        const manifest = record(value);
        const name = manifest?.["name"];
        const version = manifest?.["version"];
        if (typeof name !== "string" || typeof version !== "string") return [];
        return [{ id, name, version, enabled: enabledPlugins.has(id) }];
      })
      .sort((left, right) => left.id.localeCompare(right.id));
  }

  requirePlugin(id: string): void {
    if (!this.listPlugins().some((plugin) => plugin.id === id)) {
      throw new BridgeError("NOT_FOUND", `Plugin not found: ${id}`);
    }
  }
}
