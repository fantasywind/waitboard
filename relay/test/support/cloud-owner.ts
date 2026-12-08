// The owner side of a relay with the cloud agent enabled, with real crypto (relay-crypto): setup, the cloud agent's approval, a second device
// ("phone") that joins by pairing, a manifest naming the watched PR, the Mac going to sleep, and reading the events the agent posts. The
// transport and the clock are injected: workerd tests (SELF, a frozen clock) and the wrangler dev run (fetch, the real clock) share it.
import { decodeBody, encodeBody, defaultDevicePrefs } from '@waitboard/engine';
import type { SessionManifest } from '@waitboard/engine';
import { wireCodec, WireJson } from '@waitboard/agent';
import {
  MemoryKeyStore,
  RelayHttpClient,
  RelaySession,
  VaultKeyring,
  base64urlEncode,
  genesisDigest,
  identityOf,
  idBytesOf,
  join,
  makeClaim,
  parseRelayId,
  sealWrap,
  utf8,
  utf8Decode,
} from '@waitboard/relay-crypto';
import type {
  Approval,
  DeviceIdentity,
  HttpTransport,
  JoinApi,
  PairingLink,
  RelayApi,
  StoredEvent,
} from '@waitboard/relay-crypto';
import { approvePairing, newPairingLink, signApproval } from '@waitboard/relay-crypto/src/testing';
import { envelope } from './sim';

export interface Member {
  readonly identity: DeviceIdentity;
  readonly client: RelayHttpClient;
  readonly session: RelaySession;
}

export interface OwnerWorld {
  readonly owner: Member;
  readonly relayId: string;
  readonly vaultKey: Uint8Array;
  /** `githubToken` is what the agent will send to GitHub. */
  enableCloudAgent(
    githubToken?: string,
  ): Promise<{ readonly agent: DeviceIdentity; readonly bundle: string }>;
  joinPhone(): Promise<Member>;
  /** The owner publishes a manifest naming the sessions of the golden scenario (a PR of the made-up repository Acme/Widget). */
  publishSessions(): Promise<void>;
  /** The owner holds the lease, then goes to sleep and releases it. */
  macSleeps(): Promise<void>;
  /** Events the relay holds, opened by `member`; unreadable or not addressed to it: left out. */
  eventsFor(
    member: Member,
  ): Promise<readonly { readonly stored: StoredEvent; readonly event: Record<string, unknown> }[]>;
  rawEvents(): Promise<readonly StoredEvent[]>;
  /** The body of a vault rotation to epoch 2 that revokes `revokeId`: a wrap for every device that stays (the relay checks the shape only). */
  rotation(revokeId: string): Promise<Uint8Array>;
}

/** The reference time of the golden scenarios (2027-01-15T08:00:00Z). */
export const SCENARIO_T0 = 1_800_000_000_000;

export async function ownerWorld(o: {
  readonly base: string;
  readonly transport: HttpTransport;
  readonly now: () => number;
  readonly setupSecret: string;
}): Promise<OwnerWorld> {
  const BASE = o.base;
  const transport = (): HttpTransport => o.transport;
  const clock = o.now;
  const SETUP_SECRET = o.setupSecret;
  const T0 = SCENARIO_T0;
  const ownerIdentity = identityOf(new MemoryKeyStore());
  const ownerClient = new RelayHttpClient(BASE, ownerIdentity, transport(), clock);
  const setup = await ownerClient.send('POST', '/v1/setup', {
    body: utf8(
      JSON.stringify({
        setupSecret: SETUP_SECRET,
        device: {
          deviceId: ownerIdentity.deviceId,
          signPub: base64urlEncode(ownerIdentity.signPub),
          kxPub: base64urlEncode(ownerIdentity.kxPub),
          kind: 'mac',
          role: 'owner',
          encMeta: base64urlEncode(envelope({ type: 7, sender: ownerIdentity.deviceId })),
        },
        vault: {
          epoch: 1,
          wraps: [{ deviceId: ownerIdentity.deviceId, wrap: base64urlEncode(new Uint8Array(93).fill(1)) }],
        },
      }),
    ),
  });
  const relayId = (JSON.parse(utf8Decode(setup.body)) as { relayId: string }).relayId;
  const rid = parseRelayId(relayId);
  if (rid === null) throw new Error('no relay id');
  const vaultKey = new Uint8Array(32).fill(0x42);

  const memberOf = (
    identity: DeviceIdentity,
    kind: 'mac' | 'ios',
    role: 'owner' | 'agent',
    trusted: ReadonlyMap<string, 'owner' | 'agent'>,
    client: RelayApi,
    keyring?: VaultKeyring,
  ): RelaySession => {
    const store = new MemoryKeyStore();
    const ring = keyring ?? new VaultKeyring(store);
    if (keyring === undefined) ring.install(vaultKey, 1, genesisDigest(rid.bytes), ownerIdentity.deviceId);
    return new RelaySession({
      config: { relayURL: BASE, relayId, deviceId: identity.deviceId, kind, role },
      identity,
      keyring: ring,
      api: client,
      store,
      trustedSeeds: trusted,
      now: clock,
      codec: wireCodec,
    });
  };
  const owner: Member = {
    identity: ownerIdentity,
    client: ownerClient,
    session: memberOf(ownerIdentity, 'mac', 'owner', new Map(), ownerClient),
  };

  const world: OwnerWorld = {
    owner,
    relayId,
    vaultKey,
    enableCloudAgent: async (githubToken = 'github_pat_secret_value_0123456789') => {
      const agent = identityOf(new MemoryKeyStore());
      const approval: Approval = {
        v: 1,
        pairingId: 'cloud',
        relayId,
        approverDeviceId: ownerIdentity.deviceId,
        device: {
          deviceId: agent.deviceId,
          signPub: base64urlEncode(agent.signPub),
          kxPub: base64urlEncode(agent.kxPub),
          kind: 'agent-cf',
        },
        role: 'agent',
        vaultEpoch: 1,
        wraps: [
          {
            deviceId: agent.deviceId,
            wrap: base64urlEncode(
              sealWrap(vaultKey, agent.kxPub, idBytesOf(agent.deviceId) ?? new Uint8Array(16), 1, rid.bytes),
            ),
          },
        ],
        trustedDeviceIds: [],
        trustedOwnerIds: [ownerIdentity.deviceId],
        revokedDeviceIds: [],
        vaultDigest: base64urlEncode(genesisDigest(rid.bytes)),
      };
      const bundle = {
        deviceId: agent.deviceId,
        signPriv: base64urlEncode(agent.signKey),
        kxPriv: base64urlEncode(agent.kxKey),
        githubToken,
      };
      const res = await ownerClient.send('POST', '/v1/agent/cloud', {
        body: utf8(
          JSON.stringify({
            device: {
              deviceId: agent.deviceId,
              signPub: approval.device.signPub,
              kxPub: approval.device.kxPub,
              approval,
              approvalSig: signApproval(approval, ownerIdentity),
            },
            vaultWrap: approval.wraps[0]?.wrap,
            bundle,
          }),
        ),
      });
      if (res.status !== 201) throw new Error(`enable failed: ${res.status}`);
      return { agent, bundle: JSON.stringify(bundle) };
    },
    joinPhone: async () => {
      const link: PairingLink = newPairingLink(BASE, ownerIdentity);
      await ownerClient.send('POST', '/v1/pairings', {
        body: utf8(JSON.stringify({ pairingId: link.pairingId, expiresInSec: 300 })),
      });
      const store = new MemoryKeyStore();
      const phone = identityOf(store);
      let approved = false;
      const approve = async (): Promise<void> => {
        if (approved) return;
        approved = true;
        const claim = makeClaim(link, phone, 'ios', { name: 'phone', model: 'test' });
        const { approval, signature } = approvePairing({
          link,
          claim,
          approver: ownerIdentity,
          relay: rid,
          vaultKey,
          vaultEpoch: 1,
          vaultDigest: genesisDigest(rid.bytes),
          role: 'owner',
          trusted: [],
          trustedOwners: [ownerIdentity.deviceId],
          revoked: [],
        });
        await ownerClient.send('POST', `/v1/pairings/${link.pairingId}/approve`, {
          body: utf8(JSON.stringify({ approval, approvalSig: signature })),
        });
      };
      let client: RelayHttpClient | null = null;
      const enrolled = await join({
        link,
        kind: 'ios',
        meta: { name: 'phone', model: 'test' },
        store,
        connect: (url, id): JoinApi => (client = new RelayHttpClient(url, id, transport(), clock)),
        sessionOptions: { codec: wireCodec, now: clock },
        sleep: approve,
        allowHttpHosts: [new URL(BASE).hostname],
        now: clock,
        timeoutMs: 60_000,
        pollEveryMs: 1,
      });
      if (client === null) throw new Error('no client');
      return { identity: phone, client, session: enrolled.session };
    },
    publishSessions: async () => {
      const sessions: SessionManifest = {
        sessions: [
          {
            id: 's1',
            name: 'Fix login',
            phase: 'working',
            cwd: '',
            children: [{ id: '12', href: 'https://github.com/Acme/Widget/pull/12', kind: 'pr' }],
            updatedAt: T0,
            cliVersion: '2.1.0',
          },
        ],
        contexts: {
          s1: { repo: { owner: 'Acme', name: 'Widget' }, branch: 'feat-login', isWorktree: false },
        },
        formatUnreadable: false,
        total: 1,
        timeZone: 'UTC',
        updatedAt: T0,
      };
      await owner.session.publishManifest(
        new WireJson(
          encodeBody('manifest', {
            sessions,
            prefs: defaultDevicePrefs('UTC'),
            timeZone: 'UTC',
            publishedAt: clock(),
          }),
        ),
      );
    },
    macSleeps: async () => {
      await ownerClient.postStatus({
        eligible: true,
        score: 100,
        tier: 'human',
        viewing: false,
        protocol: 1,
        schema: 1,
      });
      const grant = await ownerClient.acquire();
      await ownerClient.release(grant.epoch, 'ineligible', null);
      await ownerClient.postStatus({
        eligible: false,
        score: 0,
        tier: 'human',
        viewing: false,
        ineligibleReason: 'asleep',
        protocol: 1,
        schema: 1,
      });
    },
    eventsFor: async (member) => {
      // what a running device does every 30 s: learn who else is trusted from the signed approvals in the device list
      member.session.updateTrust((await member.client.devices()).devices);
      const page = await member.client.events(0, 100);
      const out: { stored: StoredEvent; event: Record<string, unknown> }[] = [];
      for (const stored of page.events) {
        try {
          const opened = member.session.openEvent<Record<string, unknown>>(stored.id, stored.eventEnv);
          if (opened !== null)
            out.push({
              stored,
              event: decodeBody('event', JSON.stringify(opened.event)) as unknown as Record<string, unknown>,
            });
        } catch {
          // not addressed to this device, or not readable
        }
      }
      return out;
    },
    rotation: async (revokeId) => {
      const list = (await ownerClient.devices()).devices.filter(
        (d) => d.deviceId !== revokeId && d.revoked !== true,
      );
      return utf8(
        JSON.stringify({
          vault: {
            epoch: 2,
            wraps: list.map((d) => ({
              deviceId: d.deviceId,
              wrap: base64urlEncode(new Uint8Array(93).fill(2)),
            })),
          },
        }),
      );
    },
    rawEvents: async () => (await ownerClient.events(0, 100)).events,
  };
  return world;
}
