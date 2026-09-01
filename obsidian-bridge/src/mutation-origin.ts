export type EventOrigin = "user" | "bridge";

export class MutationOriginTracker {
  private readonly bridgeMutations = new Map<string, number>();

  mark(path: string, now = Date.now()): void {
    this.bridgeMutations.set(path, now + 2_000);
  }

  originFor(path: string, now = Date.now()): EventOrigin {
    for (const [candidate, expiresAt] of this.bridgeMutations) {
      if (expiresAt < now) this.bridgeMutations.delete(candidate);
    }
    return (this.bridgeMutations.get(path) ?? 0) >= now ? "bridge" : "user";
  }
}
