import type { App } from "obsidian";
import type { EventHub } from "../events";
import type { ObsidianInternals } from "../internals";
import type { MutationOriginTracker } from "../mutation-origin";

export interface VerbContext {
  app: App;
  events: EventHub;
  internals: ObsidianInternals;
  mutations: MutationOriginTracker;
}
