import type { Scheduler } from '../core/ports';

const MAX_DELAY = 2 ** 31 - 1;

/** Scheduler over setTimeout: a single timer that is replaced on every setNextWake. */
export class TimerScheduler implements Scheduler {
  private timer: ReturnType<typeof setTimeout> | null = null;
  constructor(
    private readonly wake: () => void,
    private readonly now: () => number = Date.now,
  ) {}

  setNextWake(atMs: number | null): void {
    if (this.timer) clearTimeout(this.timer);
    this.timer = null;
    if (atMs === null) return;
    const delay = Math.min(Math.max(0, atMs - this.now()), MAX_DELAY);
    this.timer = setTimeout(() => {
      this.timer = null;
      try {
        this.wake();
      } catch (e) {
        console.error('wake failed', e);
      }
    }, delay);
  }

  stop(): void {
    this.setNextWake(null);
  }
}
