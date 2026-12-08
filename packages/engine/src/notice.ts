// Notification candidates as structured, locale-independent data (NotifyEngine.swift `NoticeEntry`, `NoticeEvent`; relay DESIGN 7.2).
// The receiving device renders the text in its own language (`NoticeRenderer` stays in the host).
import type { StallInfo } from './trainStatus';

export type NoticeKind = 'ciFailed' | 'ciPassed' | 'ciMixed' | 'runnerQueue' | 'trainStalled' | 'summary';

export interface NoticeEntry {
  readonly key: string;
  readonly label: string;
  readonly short: string;
  readonly failed: boolean;
  readonly failedNames: readonly string[];
  readonly checkCount: number;
  /** Seconds. */
  readonly duration?: number;
  readonly session: string;
  readonly prURL?: string;
  readonly runURL?: string;
  /** The key `History.notified` uses for this outcome. */
  readonly dedupeKey: string;
}

export interface NoticeEvent {
  readonly id: string;
  readonly kind: NoticeKind;
  readonly rowKey?: string;
  readonly passCount: number;
  readonly failCount: number;
  /** CI kinds: the entries; ciMixed also needs the session key. */
  readonly entries: readonly NoticeEntry[];
  readonly sessionKey: string;
  /** runnerQueue */
  readonly groupName: string;
  readonly queued: number;
  readonly oldestWait: number;
  readonly thresholdMinutes: number;
  /** trainStalled */
  readonly trainName: string;
  /** English, for wire v1 readers; `stall` carries the same as data. */
  readonly stallText: string;
  readonly stall?: StallInfo;
  /** The notified keys this event stands for (`"<row>:<sha>:fail"`): two holders reporting the same failure get the same event id (7.3). */
  readonly dedupeKeys: readonly string[];
}

export const hasFailure = (e: Pick<NoticeEvent, 'failCount'>): boolean => e.failCount > 0;

export function makeNoticeEvent(
  e: Pick<NoticeEvent, 'id' | 'kind' | 'passCount' | 'failCount'> &
    Partial<Omit<NoticeEvent, 'id' | 'kind' | 'passCount' | 'failCount'>>,
): NoticeEvent {
  return {
    entries: [],
    sessionKey: '',
    groupName: '',
    queued: 0,
    oldestWait: 0,
    thresholdMinutes: 0,
    trainName: '',
    stallText: '',
    dedupeKeys: [],
    ...e,
  };
}
