import type { Demand, LeaseView, LiveStage, RelayConfig, ServerMessage, Sql } from './ports';
import type { DeviceRow, LeaseRow } from './types';
import { STATUS_FRESH } from './constants';

export type OutItem =
  | { k: 'send'; to: string; msg: ServerMessage }
  | { k: 'broadcast'; msg: ServerMessage; filter?: (deviceId: string) => boolean }
  | { k: 'close'; id: string; code: number }
  | {
      k: 'event';
      to: string;
      msg: Extract<ServerMessage, { t: 'event' }>;
      live?: LiveStage;
      liveWidget?: string;
    }
  | { k: 'agentStart' }
  | { k: 'agentStop' };

/** Side effects collected during a transaction and flushed after it commits. */
export class Outbox {
  readonly items: OutItem[] = [];
  add(item: OutItem): void {
    this.items.push(item);
  }
  send(to: string, msg: ServerMessage): void {
    this.add({ k: 'send', to, msg });
  }
  broadcast(msg: ServerMessage, filter?: (deviceId: string) => boolean): void {
    this.add(filter ? { k: 'broadcast', msg, filter } : { k: 'broadcast', msg });
  }
}

export interface Ctx {
  sql: Sql;
  now: number;
  cfg: RelayConfig;
  out: Outbox;
}

export function getMeta(sql: Sql, key: string): string | null {
  return sql.all<{ value: string }>('SELECT value FROM meta WHERE key = ?', key)[0]?.value ?? null;
}

export function setMeta(sql: Sql, key: string, value: string): void {
  sql.run(
    'INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value',
    key,
    value,
  );
}

export const getDevice = (sql: Sql, id: string): DeviceRow | null =>
  sql.all<DeviceRow>('SELECT * FROM devices WHERE device_id = ?', id)[0] ?? null;

export const activeDevices = (sql: Sql): DeviceRow[] =>
  sql.all<DeviceRow>('SELECT * FROM devices WHERE revoked_at IS NULL ORDER BY device_id');

export const getLease = (sql: Sql): LeaseRow =>
  sql.all<LeaseRow>('SELECT * FROM lease WHERE id = 1')[0] as LeaseRow;

const LEASE_COLUMNS = new Set<string>([
  'state',
  'holder',
  'epoch',
  'granted_at',
  'expires_at',
  'successor',
  'handoff_deadline',
  'offered_to',
  'offer_expires_at',
  'last_release_reason',
  'freed_at',
  'yield_blocked_epoch',
]);

export function updateLease(sql: Sql, patch: Partial<LeaseRow>): void {
  const entries = Object.entries(patch);
  if (entries.length === 0) return;
  for (const [k] of entries) if (!LEASE_COLUMNS.has(k)) throw new Error(`unknown lease column ${k}`);
  sql.run(
    `UPDATE lease SET ${entries.map(([k]) => `${k} = ?`).join(', ')} WHERE id = 1`,
    ...entries.map(([, v]) => v as string | number | null),
  );
}

export const isInitialized = (sql: Sql): boolean =>
  (sql.all<{ n: number }>('SELECT COUNT(*) AS n FROM devices')[0]?.n ?? 0) > 0;

export const vaultEpoch = (sql: Sql): number => Number(getMeta(sql, 'vault_epoch') ?? 0);

export const relayId = (sql: Sql): string | null => getMeta(sql, 'relay_id');

export function leaseView(lease: LeaseRow, now: number): LeaseView {
  return {
    state: lease.state,
    holder: lease.holder,
    epoch: lease.epoch,
    heldForMs: lease.state === 'FREE' || lease.granted_at === null ? 0 : Math.max(0, now - lease.granted_at),
  };
}

export function demandOf(sql: Sql, now: number): Demand {
  const viewers =
    sql.all<{ n: number }>(
      'SELECT COUNT(*) AS n FROM devices WHERE revoked_at IS NULL AND viewing = 1 AND status_at IS NOT NULL AND status_at >= ?',
      now - STATUS_FRESH,
    )[0]?.n ?? 0;
  const waits =
    sql.all<{ n: number }>('SELECT COUNT(*) AS n FROM waits WHERE expires_at > ?', now)[0]?.n ?? 0;
  return { viewers, waits };
}

const maxOf = (sql: Sql, table: string, col: string): number =>
  sql.all<{ m: number | null }>(`SELECT MAX(${col}) AS m FROM ${table}`)[0]?.m ?? 0;

export const eventsCursor = (sql: Sql): number => maxOf(sql, 'events', 'cursor');
export const waitsCursor = (sql: Sql): number => maxOf(sql, 'waits', 'cursor');
export const viewSeq = (sql: Sql): number => maxOf(sql, 'view', 'seq');

export function broadcastLease(ctx: Ctx): void {
  ctx.out.broadcast({ t: 'lease', lease: leaseView(getLease(ctx.sql), ctx.now) });
}

export function broadcastDemandToHolder(ctx: Ctx, before: Demand): void {
  const after = demandOf(ctx.sql, ctx.now);
  if (after.viewers === before.viewers && after.waits === before.waits) return;
  const lease = getLease(ctx.sql);
  if (lease.holder && lease.state !== 'FREE') ctx.out.send(lease.holder, { t: 'demand', ...after });
}

export const ownerIds = (sql: Sql): Set<string> =>
  new Set(
    sql
      .all<{ device_id: string }>("SELECT device_id FROM devices WHERE revoked_at IS NULL AND role = 'owner'")
      .map((r) => r.device_id),
  );

/** The cloud agent bundle, only while the device it belongs to is enrolled and not revoked. */
export const activeAgentBundle = (sql: Sql): { device_id: string; sealed: string } | null =>
  sql.all<{ device_id: string; sealed: string }>(
    'SELECT b.device_id, b.sealed FROM agent_bundle b JOIN devices d ON d.device_id = b.device_id WHERE d.revoked_at IS NULL',
  )[0] ?? null;
