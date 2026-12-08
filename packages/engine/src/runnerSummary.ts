// How runner groups are written (RunnerSummary.swift), as descriptors; ordering and counts only here, the words are the host's.
import type { RunnerGroupRow } from './board';
import { desc, fmt } from './descriptor';
import type { Descriptor } from './descriptor';
import { archOrder, QUEUE_ATTENTION_SECONDS } from './runner';

const cmp = (a: string, b: string): number => (a < b ? -1 : a > b ? 1 : 0);

/** Architectures of one organization side by side: x64 first, then ARM64, then the rest by name. */
export const sortedGroups = (groups: readonly RunnerGroupRow[]): readonly RunnerGroupRow[] =>
  [...groups].sort((a, b) => archOrder(a.arch) - archOrder(b.arch) || cmp(a.arch, b.arch));

/** "x64 2/2 busy" or "ARM64 0/2" */
export const archText = (busy: number, total: number, arch: string): Descriptor =>
  busy > 0 ? desc('%@ %d/%d busy', desc(arch), busy, total) : desc('%@ %d/%d', desc(arch), busy, total);

/** "3 queued · oldest 19 min" */
export const queueText = (count: number, oldest: number): Descriptor =>
  desc('%d queued · oldest %@', count, fmt('duration', oldest));

/** Jobs queued for an organization; the same job is not counted again for every architecture that could take it. */
export function queuedCount(members: readonly RunnerGroupRow[]): number {
  const ids = new Set(members.flatMap((m) => m.queuedJobIDs));
  return ids.size === 0 ? members.reduce((acc, m) => Math.max(acc, m.queued), 0) : ids.size;
}

/** The count shown next to the organization name, only when its oldest queued job has waited past the attention threshold. */
export function queueBadge(members: readonly RunnerGroupRow[]): number | undefined {
  const queued = queuedCount(members);
  const oldest = members.reduce((acc, m) => Math.max(acc, m.oldestWait), 0);
  return queued > 0 && oldest > QUEUE_ATTENTION_SECONDS ? queued : undefined;
}

/** "x64 2/2 busy · ARM64 0/2 · 11 queued · oldest 19 min" for all architectures of an organization (pop-up subtitle), as parts. */
export function orgParts(members: readonly RunnerGroupRow[]): readonly Descriptor[] {
  const readable = sortedGroups(members.filter((m) => m.total > 0));
  const queued = queuedCount(members);
  const oldest = members.reduce((acc, m) => Math.max(acc, m.oldestWait), 0);
  return [
    ...readable.map((m) => archText(m.busy, m.total, m.arch)),
    ...(queued > 0 ? [queueText(queued, oldest)] : []),
    ...(readable.length === 0 && queued > 0 ? [desc('runners unreadable')] : []),
  ];
}
