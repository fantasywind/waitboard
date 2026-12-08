// Command line and environment (relay DESIGN 8.1). Empty values count as unset, as in the Swift agent.
import { hostname } from 'node:os';
import type { DeviceKind } from '@waitboard/relay-crypto';
import type { Env } from './tokens';

export interface AgentConfig {
  readonly dataDir: string;
  readonly name: string;
  readonly githubAPI: string;
  readonly pairingLink: string | null;
  readonly kind: DeviceKind;
  readonly debug: boolean;
  /** `WB_ALLOW_HTTP_HOSTS`: further hosts that may use plain http (the end-to-end run only). */
  readonly allowHttpHosts: readonly string[];
}

const nonEmpty = (v: string | undefined): string | null => (v === undefined || v === '' ? null : v);

export function parseConfig(args: readonly string[], env: Env, host: () => string = hostname): AgentConfig {
  let githubAPI = nonEmpty(env['WB_GITHUB_API']) ?? 'https://api.github.com';
  let kind: DeviceKind = 'agent-vm';
  for (let i = 0; i < args.length; i++) {
    const a = args[i];
    const v = args[i + 1];
    if (a === '--github-api' && v !== undefined) githubAPI = v;
    if (a === '--simulate' && v !== undefined) kind = v === 'ios' ? 'ios' : 'mac';
  }
  return {
    dataDir: nonEmpty(env['WB_DATA_DIR']) ?? '/data',
    name: nonEmpty(env['WB_AGENT_NAME']) ?? host(),
    githubAPI,
    pairingLink: nonEmpty(env['WB_PAIRING_LINK']),
    kind,
    debug: env['WB_LOG'] === 'debug',
    allowHttpHosts: (env['WB_ALLOW_HTTP_HOSTS'] ?? '')
      .split(',')
      .map((h) => h.trim())
      .filter((h) => h !== ''),
  };
}
