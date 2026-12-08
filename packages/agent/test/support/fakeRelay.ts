// A relay in memory, enough for the lease protocol, views, handoffs, events, waits and manifests. Every device talks to it through its own
// handle (`relay.api(deviceId)`), so two sessions (an owner and the agent) can share it.
import {
  base64urlEncode,
  RelayApiError,
  type DeviceRecord,
  type EventPost,
  type HandoffRef,
  type RelayApi,
  type StoredEvent,
  type StoredManifest,
  type StoredWait,
} from '@waitboard/relay-crypto';

interface Lease {
  state: 'FREE' | 'HELD';
  holder: string | null;
  epoch: number;
}

export class FakeRelay {
  lease: Lease = { state: 'FREE', holder: null, epoch: 0 };
  now: () => number = () => 0;
  records: DeviceRecord[] = [];
  viewers = 0;
  readonly calls: string[] = [];
  views: { viewEnv: string; leaseEpoch: number; seq: number; receivedAt: number } | null = null;
  handoff: HandoffRef | null = null;
  readonly blobs = new Map<string, Uint8Array[]>();
  readonly committed = new Set<string>();
  readonly events: StoredEvent[] = [];
  /** What holders posted, as posted (clear `targets` and `live` included). */
  readonly posts: EventPost[] = [];
  /** How many events each `postEvents` call carried (the real relay takes at most 50). */
  readonly postSizes: number[] = [];
  /** Makes `postEvents` fail as unreachable. */
  failPostEvents = false;
  readonly waits: StoredWait[] = [];
  readonly manifests = new Map<string, StoredManifest>();
  private blobCount = 0;
  private cursor = 0;
  /** Makes `createHandoff` never settle (an upload that does not finish within the budget). */
  stallHandoff = false;
  /** The shared preferences as the relay holds them (an owner device wrote them). */
  prefs: { version: number; env: Uint8Array } | null = null;
  putSharedPrefs(env: Uint8Array): number {
    const version = (this.prefs?.version ?? 0) + 1;
    this.prefs = { version, env };
    return version;
  }
  released: { epoch: number; reason: string; blob: string | null }[] = [];

  count(name: string): number {
    return this.calls.filter((c) => c === name).length;
  }

  api(me: string): RelayApi {
    const note = (name: string): void => {
      this.calls.push(name);
    };
    const holderOnly = (epoch: number): void => {
      if (this.lease.holder !== me || this.lease.epoch !== epoch)
        throw new RelayApiError('http', 409, 'lease_lost');
    };
    return {
      clockOffsetMs: 0,
      postStatus: () => {
        note('postStatus');
        return Promise.resolve({
          lease: { state: this.lease.state, holder: this.lease.holder, epoch: this.lease.epoch },
          offer: false,
          demand: { viewers: this.viewers, waits: this.waits.length },
          waitsCursor: this.cursor,
        });
      },
      acquire: () => {
        note('acquire');
        if (this.lease.state === 'HELD' && this.lease.holder !== me)
          throw new RelayApiError('http', 409, 'held');
        this.lease = { state: 'HELD', holder: me, epoch: this.lease.epoch + 1 };
        return Promise.resolve({
          epoch: this.lease.epoch,
          ttlMs: 45_000,
          ...(this.handoff === null ? {} : { handoff: this.handoff }),
        });
      },
      renew: (epoch: number) => {
        note('renew');
        holderOnly(epoch);
        return Promise.resolve({
          ttlMs: 45_000,
          yield: false,
          demand: { viewers: this.viewers, waits: 0 },
          waitsCursor: this.cursor,
        });
      },
      release: (epoch: number, reason: string, blob: string | null) => {
        note('release');
        holderOnly(epoch);
        this.released.push({ epoch, reason, blob });
        if (blob !== null && this.committed.has(blob))
          this.handoff = { blobId: blob, size: concatLength(this.blobs.get(blob) ?? []), leaseEpoch: epoch };
        this.lease = { state: 'FREE', holder: null, epoch: this.lease.epoch };
        return Promise.resolve();
      },
      postView: (v) => {
        note('postView');
        holderOnly(v.leaseEpoch);
        if (v.viewEnv !== undefined)
          this.views = { viewEnv: v.viewEnv, leaseEpoch: v.leaseEpoch, seq: v.seq, receivedAt: this.now() };
        else if (this.views !== null) this.views = { ...this.views, seq: v.seq, receivedAt: this.now() };
        return Promise.resolve();
      },
      latestView: () => {
        note('latestView');
        return Promise.resolve(this.views);
      },
      createHandoff: (_epoch: number, _size: number, _chunks: number) => {
        note('createHandoff');
        if (this.stallHandoff) return new Promise<string>(() => undefined);
        const id = `blob${++this.blobCount}`;
        this.blobs.set(id, []);
        return Promise.resolve(id);
      },
      putHandoffChunk: (id: string, _index: number, data: Uint8Array) => {
        note('putHandoffChunk');
        this.blobs.set(id, [...(this.blobs.get(id) ?? []), data]);
        return Promise.resolve();
      },
      commitHandoff: (id: string) => {
        note('commitHandoff');
        this.committed.add(id);
        return Promise.resolve();
      },
      getHandoff: (id: string) => {
        note('getHandoff');
        const parts = this.blobs.get(id);
        if (parts === undefined) throw new RelayApiError('http', 404, 'not_found');
        const out = new Uint8Array(concatLength(parts));
        parts.reduce((at, p) => (out.set(p, at), at + p.length), 0);
        return Promise.resolve(out);
      },
      postEvents: (_epoch: number, events: readonly EventPost[]) => {
        note('postEvents');
        if (this.failPostEvents) return Promise.reject(new RelayApiError('unreachable'));
        if (events.length > 50) return Promise.reject(new RelayApiError('http', 400, 'bad_request'));
        this.postSizes.push(events.length);
        this.posts.push(...events);
        for (const e of events)
          this.events.push({
            cursor: ++this.cursor,
            id: e.id,
            collapseId: e.collapseId,
            receivedAt: this.now(),
            eventEnv: e.eventEnv,
          });
        return Promise.resolve(events.length);
      },
      events: (after: number) => {
        note('events');
        return Promise.resolve({ events: this.events.filter((e) => e.cursor > after), more: false });
      },
      putMeta: () => {
        note('putMeta');
        return Promise.resolve();
      },
      sharedPrefs: () => {
        note('sharedPrefs');
        return Promise.resolve(
          this.prefs === null
            ? null
            : { version: this.prefs.version, prefsEnv: base64urlEncode(this.prefs.env) },
        );
      },
      putManifest: (envelope: Uint8Array) => {
        note('putManifest');
        this.manifests.set(me, {
          deviceId: me,
          receivedAt: this.now(),
          manifestEnv: base64urlEncode(envelope),
        });
        return Promise.resolve();
      },
      manifests: () => {
        note('manifests');
        return Promise.resolve([...this.manifests.values()].filter((m) => m.deviceId !== me));
      },
      postWait: (id: string, expiresAt: number, waitEnv: string) => {
        note('postWait');
        this.waits.push({ cursor: ++this.cursor, id, expiresAt, creator: me, waitEnv });
        return Promise.resolve(this.cursor);
      },
      deleteWait: () => Promise.resolve(),
      waits: (after: number) => {
        note('waits');
        return Promise.resolve(this.waits.filter((w) => w.cursor > after));
      },
      devices: () => {
        note('devices');
        return Promise.resolve({ vaultEpoch: 1, devices: this.records });
      },
      vaultWrap: () => {
        throw new RelayApiError('http', 404, 'not_found');
      },
    };
  }
}

const concatLength = (parts: readonly Uint8Array[]): number => parts.reduce((n, p) => n + p.length, 0);
