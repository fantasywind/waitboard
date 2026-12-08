import { MIN_SETUP_SECRET_BYTES, MIN_SETUP_SECRET_DISTINCT } from './constants';

/**
 * Why a setup secret is unacceptable, or null when it is fine. Entropy cannot be measured, so this is a floor on length
 * and variety that rejects short and visibly repetitive values; the documented way to make one is `openssl rand -base64 32`.
 */
export function setupSecretProblem(secret: string): string | null {
  if (new TextEncoder().encode(secret).length < MIN_SETUP_SECRET_BYTES)
    return `setup secret must be at least ${MIN_SETUP_SECRET_BYTES} bytes (generate one with: openssl rand -base64 32)`;
  if (new Set(secret).size < MIN_SETUP_SECRET_DISTINCT)
    return `setup secret is too repetitive: it needs at least ${MIN_SETUP_SECRET_DISTINCT} distinct characters`;
  return null;
}
