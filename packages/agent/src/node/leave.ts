// `waitboard-agent leave` (Sources/WaitBoardRelay/Enrollment.swift `leaveRelay`, relay DESIGN 2.7): sign a declaration for the vault epoch this device
// holds, send it with the revocation of this device, and forget the identity whether or not the relay took it (a signed declaration left behind
// could revoke an honest agent later).
import {
  forget,
  refreshVaultKey,
  signLeave,
  type KeyStore,
  type RelayHttpClient,
  type RelaySession,
} from '@waitboard/relay-crypto';

/** Returns the error of the sign-out when there was one (the identity is gone anyway); throws only when the local wipe fails. */
export async function leaveRelay(
  session: RelaySession,
  client: Pick<RelayHttpClient, 'revokeDevice'>,
  store: KeyStore,
): Promise<unknown> {
  let failure: unknown = null;
  try {
    // catch up with the vault first and sign only the epoch this device holds: a declaration made for an epoch nobody holds yet could be kept and used
    // later. A device that cannot catch up sends no declaration at all.
    await refreshVaultKey(session);
    const leave = signLeave(
      session.identity,
      session.relayId.bytes,
      session.keyring.epoch,
      session.relayTime(),
    );
    await client.revokeDevice(session.deviceId, leave);
  } catch (e) {
    failure = e;
  }
  forget(store);
  return failure;
}
