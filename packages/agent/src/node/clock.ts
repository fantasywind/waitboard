// The clocks of the Node host. The lease runs on a monotonic clock that counts sleep (DESIGN engine 2.2, requirement 16): `process.hrtime` stops
// while a VM or laptop is suspended, so a lease that ran out during the pause would still look valid on return. The wall clock keeps going, so
// whatever it advanced beyond the monotonic clock (more than `slackMs`) is added to the monotonic reading. The result never goes backwards and
// never counts a backward wall-clock step.
export interface ClockSources {
  readonly wallMs: () => number;
  readonly monotonicMs: () => number;
}

export const systemSources: ClockSources = {
  wallMs: () => Date.now(),
  monotonicMs: () => Number(process.hrtime.bigint() / 1_000_000n),
};

export function sleepAwareMonotonic(
  src: ClockSources = systemSources,
  slackMs: number = 2_000,
): () => number {
  let lastWall = src.wallMs();
  let lastMono = src.monotonicMs();
  let slept = 0;
  return () => {
    const wall = src.wallMs();
    const mono = src.monotonicMs();
    const gap = wall - lastWall - (mono - lastMono);
    if (gap > slackMs) slept += gap;
    lastWall = wall;
    lastMono = mono;
    return mono + slept;
  };
}

export { zoneOffsetMinutes } from '../runtime/zones';
