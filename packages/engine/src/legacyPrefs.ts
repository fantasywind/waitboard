// Swift `Prefs` JSON (what the app keeps in UserDefaults and what `WaitJSON` writes) to the engine's two preference sets.
import { defaultDevicePrefs, defaultSharedPrefs } from './prefs';
import type { DevicePrefs, SharedPrefs } from './prefs';
import { normalizeTrainConfig } from './train';
import { parseISO } from './util';

const DEVICE_KEYS: ReadonlySet<string> = new Set([
  'notifyCIFailed',
  'notifyCIDone',
  'notifyRunnerQueue',
  'notifyTrainStall',
  'ciScope',
  'quietStartMinute',
  'quietEndMinute',
]);

export function splitLegacyPrefs(
  raw: Readonly<Record<string, unknown>>,
  timeZone: string = 'UTC',
): { readonly shared: SharedPrefs; readonly device: DevicePrefs } {
  const shared: Record<string, unknown> = { ...defaultSharedPrefs() };
  const device: Record<string, unknown> = { ...defaultDevicePrefs(timeZone) };
  for (const [k, v] of Object.entries(raw)) {
    if (k === 'trainRepos')
      shared[k] = (Array.isArray(v) ? v : []).flatMap((c: unknown) => normalizeTrainConfig(c) ?? []);
    else if (k === 'mutedUntil') {
      const ms = typeof v === 'string' ? parseISO(v) : undefined;
      if (ms !== undefined && ms !== null) device[k] = ms;
    } else if (DEVICE_KEYS.has(k)) device[k] = v;
    else shared[k] = v;
  }
  return { shared: shared as unknown as SharedPrefs, device: device as unknown as DevicePrefs };
}
