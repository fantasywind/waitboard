// A device's signed declaration that it leaves the relay (Sources/WaitBoardRelay/Leave.swift, DESIGN relay 2.7). Requirement 24.
import { base64urlDecode, base64urlEncode, concat, u32be, u64be, utf8 } from './encoding';
import { plausible } from './freshness';
import { deviceIdOf, idBytesOf, type DeviceIdentity } from './identity';
import { ed25519Sign, ed25519Verify } from './primitives';
import type { LeaveDeclaration } from './relayApi';

export const LEAVE_MAX_AGE_MS = 7 * 24 * 3600 * 1000;

/** `"WBLEAVE1" ‖ relayId (16) ‖ deviceId (16) ‖ u32be(vaultEpoch) ‖ u64be(ms)`; the relay and device are in it so it cannot be moved. */
export const leaveMessage = (
  relayId: Uint8Array,
  deviceId: Uint8Array,
  vaultEpoch: number,
  timestamp: number,
): Uint8Array => concat(utf8('WBLEAVE1'), relayId, deviceId, u32be(vaultEpoch), u64be(BigInt(timestamp)));

export const isFresh = (leave: LeaveDeclaration, nowMs: number): boolean =>
  nowMs - leave.timestamp <= LEAVE_MAX_AGE_MS;

/** Sign the declaration. The epoch is the device's own: never below it (callers pass `keyring.epoch`). */
export function signLeave(
  identity: DeviceIdentity,
  relayId: Uint8Array,
  vaultEpoch: number,
  nowMs: number,
): LeaveDeclaration {
  const ts = Math.round(nowMs);
  const sig = ed25519Sign(identity.signKey, leaveMessage(relayId, identity.deviceIdBytes, vaultEpoch, ts));
  return { vaultEpoch, timestamp: ts, sig: base64urlEncode(sig) };
}

/**
 * True when `leave` is a signature by `signPub` over this relay, this device and this epoch, with a plausible time. `deviceId` must be the
 * id `signPub` and `kxPub` hash to; the caller checks that the device is trusted and that `vaultEpoch` is the epoch it holds.
 */
export function verifyLeave(
  leave: LeaveDeclaration,
  deviceId: string,
  signPub: Uint8Array,
  kxPub: Uint8Array,
  relayId: Uint8Array,
  nowMs: number,
): boolean {
  const idBytes = idBytesOf(deviceId);
  if (idBytes === null || deviceIdOf(signPub, kxPub) !== deviceId || !plausible(leave.timestamp, nowMs))
    return false;
  const sig = base64urlDecode(leave.sig);
  if (sig === null) return false;
  try {
    return ed25519Verify(signPub, leaveMessage(relayId, idBytes, leave.vaultEpoch, leave.timestamp), sig);
  } catch {
    return false; // an epoch outside u32 or a time that is not an integer cannot have been signed
  }
}
