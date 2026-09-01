import { Plugin, type CliData } from "obsidian";
import { EventHub } from "./events";
import { ObsidianInternals } from "./internals";
import { MutationOriginTracker } from "./mutation-origin";
import { failure, ok } from "./protocol";
import { discoveryVerbs } from "./verbs/discovery";
import { noteVerbs, type CliVerb } from "./verbs/notes";
import { runtimeVerbs } from "./verbs/runtime";
import type { VerbContext } from "./verbs/types";

export default class NucleicBridgePlugin extends Plugin {
  private eventHub: EventHub | null = null;
  private unloading = false;

  override async onload(): Promise<void> {
    const mutations = new MutationOriginTracker();
    const events = new EventHub(this, mutations);
    this.eventHub = events;
    await events.start();

    const context: VerbContext = {
      app: this.app,
      events,
      internals: new ObsidianInternals(this.app),
      mutations,
    };
    const verbs: CliVerb[] = [
      ...runtimeVerbs(context),
      ...noteVerbs(context),
      ...discoveryVerbs(context),
    ];
    for (const verb of verbs) {
      this.registerCliHandler(verb.command, verb.description, verb.flags, (data: CliData) =>
        Promise.resolve(verb.handler(data)).then(ok).catch(failure),
      );
    }

    this.app.workspace.onLayoutReady(() => {
      if (!this.unloading) events.registerObsidianEvents();
    });
  }

  override onunload(): void {
    this.unloading = true;
    this.eventHub?.shutdown();
    this.eventHub = null;
  }
}
