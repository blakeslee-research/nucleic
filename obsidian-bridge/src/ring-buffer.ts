export class RingBuffer<T> {
  private readonly values: T[] = [];

  constructor(readonly capacity: number) {
    if (!Number.isSafeInteger(capacity) || capacity < 1) {
      throw new Error("Ring buffer capacity must be a positive integer");
    }
  }

  push(value: T): void {
    this.values.push(value);
    if (this.values.length > this.capacity) this.values.shift();
  }

  all(): readonly T[] {
    return this.values;
  }

  get size(): number {
    return this.values.length;
  }
}
