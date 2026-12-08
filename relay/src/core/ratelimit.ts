interface Window {
  start: number;
  count: number;
}

const WINDOW_MS = 60_000;

/** Fixed one-minute windows per key. When full it evicts expired windows, then the oldest, never everything at once. */
export class RateLimiter {
  private readonly windows = new Map<string, Window>();

  constructor(private readonly maxKeys = 5000) {}

  get size(): number {
    return this.windows.size;
  }

  /** Counts one hit; returns null when allowed, or the milliseconds until the window resets. */
  hit(key: string, now: number, limit: number): number | null {
    const w = this.windows.get(key);
    if (w && now - w.start < WINDOW_MS) {
      w.count += 1;
      return w.count > limit ? Math.max(1, WINDOW_MS - (now - w.start)) : null;
    }
    this.windows.delete(key);
    this.makeRoom(now);
    this.windows.set(key, { start: now, count: 1 });
    return null;
  }

  private makeRoom(now: number): void {
    if (this.windows.size < this.maxKeys) return;
    for (const [k, w] of this.windows) if (now - w.start >= WINDOW_MS) this.windows.delete(k);
    while (this.windows.size >= this.maxKeys) {
      const oldest = this.windows.keys().next().value;
      if (oldest === undefined) break;
      this.windows.delete(oldest);
    }
  }
}

/**
 * Counters for a few fixed keys (one per endpoint) that must survive any amount of traffic: no eviction, one fixed
 * window per key. Only used with keys the server itself chooses, never with client-supplied ones.
 */
export class FailureBudget {
  private readonly windows = new Map<string, Window>();

  /** Records one failure. */
  add(key: string, now: number): void {
    const w = this.windows.get(key);
    if (w && now - w.start < WINDOW_MS) w.count += 1;
    else this.windows.set(key, { start: now, count: 1 });
  }

  /** Milliseconds until the window resets when `limit` failures were recorded in it; null while there is room. */
  exceeded(key: string, now: number, limit: number): number | null {
    const w = this.windows.get(key);
    if (!w || now - w.start >= WINDOW_MS || w.count < limit) return null;
    return Math.max(1, WINDOW_MS - (now - w.start));
  }
}
