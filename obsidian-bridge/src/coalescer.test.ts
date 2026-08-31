import { afterEach, describe, expect, it, vi } from "vitest";
import { KeyedCoalescer } from "./coalescer";

describe("KeyedCoalescer", () => {
  afterEach(() => vi.useRealTimers());

  it("emits the last scheduled event once per key", () => {
    vi.useFakeTimers();
    const emitted: string[] = [];
    const coalescer = new KeyedCoalescer(250, (key) => emitted.push(key));
    coalescer.schedule("a.md");
    vi.advanceTimersByTime(200);
    coalescer.schedule("a.md");
    vi.advanceTimersByTime(249);
    expect(emitted).toEqual([]);
    vi.advanceTimersByTime(1);
    expect(emitted).toEqual(["a.md"]);
    coalescer.clear();
  });
});
