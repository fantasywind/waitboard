import type { ApnsPush, ServerMessage } from '../../src/core/ports';
import type { Sim, Target } from './sim';

export const SETUP_SECRET = 'test-setup-secret-0123456789abcdef0123456789';

/** What a conformance suite needs from a relay under test (Node adapters or the Durable Object). */
export interface Harness extends Target {
  /** Moves the relay clock forward and runs every timer that came due. */
  advance(ms: number): Promise<void>;
  /** Messages delivered over WebSocket to a device so far. */
  messages(deviceId: string): ServerMessage[];
  /** Registers an open socket for the device so that it counts as connected. */
  connect(sim: Sim): Promise<void>;
  /** Observable side effects, only available when the harness controls the ports. */
  readonly hooks: { agentStarts: number; agentStops: number; pushes: ApnsPush[] } | null;
  /** Drops every in-memory object and rebuilds the relay from storage (DO eviction, process restart). */
  restart(): Promise<void>;
  close(): Promise<void>;
}
