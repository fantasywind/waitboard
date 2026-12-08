// How the cloud agent comes to hold an enrollment without a pairing link (DESIGN engine 6.5, relay 8.3).
//
// The owner device registered the agent through `POST /v1/agent/cloud`: the relay lists the agent's own device record with the approval the owner
// signed and the vault wrap sealed to the agent's key. The agent has only its keys (the bundle), so it reads that record back through its own
// signed `GET /v1/devices` and goes through the same `join` a paired agent does: the approval's signature, the relay, the device and the wrap
// are verified exactly as for a QR pairing.
//
// The one difference is the pin on the approver. A QR carries the approver's fingerprint; here the fingerprint is taken from the relay's device
// list. That is no weaker than the trust statement already says (the relay operator can read everything the cloud agent holds); the approver
// still has to be an owner the relay lists, its id must hash from its keys, and the signature must verify under those keys.
import {
  base64urlEncode,
  fingerprintOf,
  join,
  restore,
  type DeviceIdentity,
  type EnrolledDevice,
  type HttpTransport,
  type JoinApi,
  type KeyStore,
  type PairingClaim,
  type PairingResultReply,
  type Restored,
  RelayHttpClient,
  type SessionOptions,
} from '@waitboard/relay-crypto';
import { base64urlDecode } from '@waitboard/relay-crypto';

/** Only a label: the transport sends every request to the `RelayHub` stub whatever the host says. `join` wants an https URL. */
export const RELAY_LABEL_URL = 'https://relay.internal';

type SessionDefaults = Pick<SessionOptions, 'codec' | 'now'>;

class PreloadedClient extends RelayHttpClient implements JoinApi {
  constructor(
    url: string,
    identity: DeviceIdentity,
    transport: HttpTransport,
    now: () => number,
    private readonly result: PairingResultReply,
  ) {
    super(url, identity, transport, now);
  }
  override claimPairing(_id: string, _claim: PairingClaim): Promise<void> {
    return Promise.resolve();
  }
  override pairingResult(): Promise<PairingResultReply | null> {
    return Promise.resolve(this.result);
  }
}

/** The enrollment the relay holds for this identity, as a `join` result. Throws when the relay has none, or when any check of `join` fails. */
export async function enrollFromRelay(
  store: KeyStore,
  identity: DeviceIdentity,
  transport: HttpTransport,
  now: () => number,
  sessionOptions: SessionDefaults,
): Promise<EnrolledDevice> {
  const probe = new RelayHttpClient(RELAY_LABEL_URL, identity, transport, now);
  const list = await probe.devices();
  const own = list.devices.find((d) => d.deviceId === identity.deviceId);
  if (own === undefined || own.approval === undefined || own.approvalSig === undefined)
    throw new Error('the relay holds no approval for this agent');
  const approver = list.devices.find((d) => d.deviceId === own.approval?.approverDeviceId);
  if (approver === undefined || approver.role !== 'owner') throw new Error('the approver is not an owner');
  const signPub = base64urlDecode(approver.signPub);
  const kxPub = base64urlDecode(approver.kxPub);
  if (signPub === null || kxPub === null) throw new Error('the approver keys are unreadable');
  const result: PairingResultReply = {
    approval: own.approval,
    approvalSig: own.approvalSig,
    approverSignPub: base64urlEncode(signPub),
    approverKxPub: base64urlEncode(kxPub),
  };
  return join({
    link: {
      relayURL: RELAY_LABEL_URL,
      pairingId: own.approval.pairingId,
      code: '',
      approverFingerprint: fingerprintOf(signPub, kxPub),
      approverRole: 'owner',
    },
    kind: 'agent-cf',
    meta: { name: 'cloud agent', model: 'cloudflare-durable-object' },
    store,
    connect: (url, id) => new PreloadedClient(url, id, transport, now, result),
    sessionOptions,
    sleep: () => Promise.resolve(),
    now,
    timeoutMs: 1_000,
    pollEveryMs: 1,
  });
}

/** A stored enrollment as a session, or null when the agent never enrolled. */
export function restoreEnrollment(
  store: KeyStore,
  transport: HttpTransport,
  now: () => number,
  sessionOptions: SessionDefaults,
): Restored | null {
  return restore(store, {
    connect: (url, identity) => new RelayHttpClient(url, identity, transport, now),
    sessionOptions,
  });
}
