// Public surface of the engine (DESIGN 2). Hosts get `createEngine` and the payload codecs; the pure functions serve the CLI and tests.
export const ENGINE_VERSION = '0.1.0';

export { createEngine } from './engine';
export type { Engine, EngineInit, TickResult, UsageStats } from './engine';
export type * from './ports';
export {
  decodeBody,
  decodePayload,
  decodeLiveSealed,
  decodeLiveState,
  encodeBody,
  encodeLiveSealed,
  encodeLiveState,
  encodePayload,
  payload,
  EngineSchemaError,
  WIRE_SCHEMAS,
} from './wire/v1';
export type { Payload, PayloadBodies, PayloadType } from './wire/v1';
export { buildBoard } from './boardBuilder';
export { pollInterval, quotaOf, quotaPercentLeft } from './github';
export type { QuotaInfo } from './github';
export { evaluateWait } from './wait';
export { parseSession } from './session';
export { splitLegacyPrefs } from './legacyPrefs';
export { decodeSessionManifest } from './wire/v1';
export { installHost, UNKNOWN_ZONE } from './hostShim';
export type { NativeHost } from './hostShim';
export type { WaitRequest } from './wait';
export type { NoticeEvent } from './notice';
export type { PlannedEvent, PlannerDevice } from './delivery';
export type { DevicePrefs, NotifyOn, SharedPrefKey, SharedPrefs } from './prefs';
export type { DeviceManifest, EngineMode, SessionManifest, WatchInput } from './watch';
export {
  changedSharedPrefs,
  defaultDevicePrefs,
  defaultSharedPrefs,
  overlaySharedPrefs,
  sanitizeSharedPrefs,
  SHARED_PREF_KEYS,
  SHARED_PREFS_LIMITS,
} from './prefs';
export type {
  LiveActivityState,
  LiveDevice,
  LivePhase,
  LiveRow,
  LiveStage,
  LiveTrack,
  PlannedLive,
} from './live';
export {
  LIVE_MAX_ROWS,
  LIVE_ROW_LINGER_MS,
  LIVE_UPDATE_MIN_MS,
  LivePlanner,
  liveTargets,
  plannedLive,
} from './live';
