/** One cached `GET /v1/info` body, valid for `ttlMs` (0 disables caching). Lives in the Worker, in front of the Durable Object. */
export class InfoCache {
  private entry: { body: string; at: number } | null = null;

  constructor(private readonly ttlMs: number) {}

  get(now: number): string | null {
    const e = this.entry;
    if (!e || this.ttlMs <= 0 || now < e.at || now - e.at >= this.ttlMs) return null;
    return e.body;
  }

  set(body: string, now: number): void {
    if (this.ttlMs > 0) this.entry = { body, at: now };
  }

  clear(): void {
    this.entry = null;
  }
}
