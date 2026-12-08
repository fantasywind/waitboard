// Who gets which notification in relay mode (DeliveryPlanner.swift; relay DESIGN 7.2 and 7.4). The holder finds every candidate with
// `NotifyEngine.events`; the planner applies each device's own preferences, time zone and mute, and picks the targets.
import { makeNoticeEvent, hasFailure } from './notice';
import type { NoticeEvent } from './notice';
import type { ZonePort } from './ports';
import { inQuietHours } from './prefs';
import type { DevicePrefs, NotifyOn } from './prefs';

export interface PlannerDevice {
  readonly id: string;
  /** Agents are never targets. */
  readonly isHuman: boolean;
  /** An iPhone: the only kind of device that can show a Live Activity (7.5). */
  readonly isPhone?: boolean;
  readonly prefs: DevicePrefs;
  /** Mac input within 120 s, or the iPhone in the foreground. */
  readonly userActive: boolean;
}

export interface PlannedEvent {
  readonly event: NoticeEvent;
  readonly targets: readonly string[];
}

export interface Held {
  readonly pass: number;
  readonly fail: number;
  readonly wasMuted: boolean;
}

/** Per device: what was held back while muted, and whether it was muted at the last look. */
export interface PlannerState {
  readonly held: Readonly<Record<string, Held>>;
}

const NONE: Held = { pass: 0, fail: 0, wasMuted: false };

/** Whether a device's switches and scope allow this event at all (mute and quiet hours come after). */
export function allows(e: NoticeEvent, p: DevicePrefs, markedTargets: ReadonlySet<string>): boolean {
  const passOK =
    p.notifyCIDone && (p.ciScope === 'all' || e.entries.some((x) => !x.failed && markedTargets.has(x.key)));
  switch (e.kind) {
    case 'ciFailed':
      return p.notifyCIFailed;
    case 'ciPassed':
      return passOK;
    case 'ciMixed':
      return (e.failCount > 0 && p.notifyCIFailed) || (e.passCount > 0 && passOK);
    case 'runnerQueue':
      return p.notifyRunnerQueue;
    case 'trainStalled':
      return p.notifyTrainStall;
    case 'summary':
      return true;
  }
}

export class DeliveryPlanner {
  state: PlannerState = { held: {} };

  constructor(private readonly zones: ZonePort) {}

  plan(args: {
    readonly events: readonly NoticeEvent[];
    readonly devices: readonly PlannerDevice[];
    readonly notifyOn: NotifyOn;
    readonly markedTargets?: ReadonlySet<string>;
    readonly now: number;
  }): readonly PlannedEvent[] {
    const { events, devices, notifyOn, now } = args;
    const marked = args.markedTargets ?? new Set<string>();
    const humans = devices.filter((d) => d.isHuman);
    const held = new Map<string, Held>(Object.entries(this.state.held));
    const summaries: PlannedEvent[] = [];
    const isMutedNow = (d: PlannerDevice): boolean =>
      d.prefs.mutedUntil !== undefined && d.prefs.mutedUntil > now;

    for (const d of humans) {
      const h = held.get(d.id) ?? NONE;
      const muted = isMutedNow(d);
      let next = h;
      if (!muted && h.wasMuted && h.pass + h.fail > 0) {
        summaries.push({
          event: makeNoticeEvent({
            id: `summary-${d.id}-${Math.floor(now / 1000)}`,
            kind: 'summary',
            passCount: h.pass,
            failCount: h.fail,
          }),
          targets: [d.id],
        });
        next = { ...next, pass: 0, fail: 0 };
      }
      held.set(d.id, { ...next, wasMuted: muted });
    }
    for (const id of [...held.keys()]) if (!humans.some((d) => d.id === id)) held.delete(id);

    const out: PlannedEvent[] = [];
    for (const e of events) {
      // devices whose own settings let this event through
      const allowed: PlannerDevice[] = [];
      for (const d of humans) {
        if (!allows(e, d.prefs, marked)) continue;
        if (isMutedNow(d)) {
          const h = held.get(d.id) ?? NONE;
          held.set(d.id, { ...h, pass: h.pass + e.passCount, fail: h.fail + e.failCount });
          continue;
        }
        if (inQuietHours(d.prefs, now, this.zones, d.prefs.timeZone) && !hasFailure(e)) continue;
        allowed.push(d);
      }
      const active = allowed.filter((d) => d.userActive);
      const chosen = notifyOn === 'allDevices' ? allowed : active.length === 0 ? allowed : active;
      if (chosen.length > 0) out.push({ event: e, targets: chosen.map((d) => d.id) });
    }
    this.state = { held: Object.fromEntries(held) };
    return [...summaries, ...out];
  }
}
