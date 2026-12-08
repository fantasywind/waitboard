// `agent-status.json` as the Swift agent writes it (a Swift `Codable` with the default date strategy: seconds since 2001-01-01), so
// `waitboard-agent status` of either build reads the file of the other, and the e2e harness reads `leaseEpoch` from it.
import { readFileSync, renameSync, writeFileSync } from 'node:fs';
import { logSafe, type DeviceKind } from '@waitboard/relay-crypto';
import type { RuntimeStatus } from '../runtime/runtime';

/** `Date.timeIntervalSinceReferenceDate` is seconds since 2001-01-01T00:00:00Z. */
const REFERENCE_EPOCH_MS = 978_307_200_000;
const toReference = (ms: number): number => (ms - REFERENCE_EPOCH_MS) / 1000;
const fromReference = (s: number): number => s * 1000 + REFERENCE_EPOCH_MS;

export interface AgentStatusFile {
  readonly updatedAt: number;
  readonly deviceId: string;
  readonly kind: string;
  readonly leaseState: string;
  readonly leaseEpoch: number;
  readonly holder?: string;
  readonly degraded: boolean;
  readonly lastPollAt?: number;
  readonly githubRequestsThisHour: number;
}

export function statusFile(deviceId: string, kind: DeviceKind, s: RuntimeStatus, nowMs: number): string {
  const body: Record<string, unknown> = {
    updatedAt: toReference(nowMs),
    deviceId,
    kind,
    leaseState: s.state,
    leaseEpoch: s.leaseEpoch,
    ...(s.holder === null ? {} : { holder: s.holder }),
    degraded: s.degraded,
    ...(s.lastPollAt === null ? {} : { lastPollAt: toReference(s.lastPollAt) }),
    githubRequestsThisHour: s.githubRequestsThisHour,
  };
  return JSON.stringify(body);
}

export function writeStatus(path: string, text: string): void {
  const tmp = `${path}.tmp`;
  writeFileSync(tmp, text);
  renameSync(tmp, path);
}

/** What `waitboard-agent status` prints; null when there is no readable status file. */
export function describeStatus(path: string): string | null {
  let o: Record<string, unknown>;
  try {
    o = JSON.parse(readFileSync(path, 'utf8')) as Record<string, unknown>;
  } catch {
    return null;
  }
  if (typeof o['deviceId'] !== 'string' || typeof o['leaseState'] !== 'string') return null;
  const holder = typeof o['holder'] === 'string' ? o['holder'] : '-';
  const poll =
    typeof o['lastPollAt'] === 'number' ? new Date(fromReference(o['lastPollAt'])).toISOString() : 'never';
  return [
    `device ${String(o['deviceId'])} (${String(o['kind'])})`,
    `lease ${String(o['leaseState'])} epoch ${String(o['leaseEpoch'])} holder ${logSafe(holder)}`,
    `last poll ${poll}, requests this hour ${String(o['githubRequestsThisHour'])}`,
  ].join('\n');
}
