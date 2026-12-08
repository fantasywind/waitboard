import type { CloudAgent } from './cloud-agent';
import type { RelayHub } from './relay-hub';

export interface Env {
  RELAY: DurableObjectNamespace<RelayHub>;
  /** The cloud agent (DESIGN engine 6): instance `getByName("agent")`. */
  AGENT: DurableObjectNamespace<CloudAgent>;
  /** wrangler secret: first-device setup and admin reset */
  WB_SETUP_SECRET?: string;
  WB_ALLOW_RESET?: string;
  WB_CLOUD_AGENT?: string;
  /** seconds the Worker caches GET /v1/info in front of the Durable Object; default 5, 0 disables */
  WB_INFO_CACHE_SECONDS?: string;
  /** GitHub API base for the cloud agent; https, or http to localhost (local runs with a fake). Default https://api.github.com */
  WB_GITHUB_API?: string;
  /** GitHub Enterprise Server API root (https), chosen on purpose; the token is sent there. */
  WB_GITHUB_ENTERPRISE_API?: string;
  /** wrangler secret, base64 32 bytes: seals the cloud agent bundle and everything the agent keeps */
  AGENT_SEAL_KEY?: string;
  /** APNs is disabled unless APNS_ENABLED is "true" and all of the following are set (phase 2) */
  APNS_ENABLED?: string;
  APNS_KEY_P8?: string;
  APNS_KEY_ID?: string;
  APNS_TEAM_ID?: string;
  APNS_TOPIC?: string;
}
