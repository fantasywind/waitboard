import { toBuffer } from './encoding';

type Key = Awaited<ReturnType<typeof crypto.subtle.importKey>>;

const keyCache = new Map<string, Key>();

async function importKey(pub: Uint8Array): Promise<Key> {
  const id = Array.from(pub).join(',');
  const hit = keyCache.get(id);
  if (hit) return hit;
  const key = await crypto.subtle.importKey('raw', toBuffer(pub), { name: 'Ed25519' }, false, ['verify']);
  if (keyCache.size > 256) keyCache.clear();
  keyCache.set(id, key);
  return key;
}

/** Ed25519 verification with WebCrypto (Workers and Node 24). Malformed input is a failed verification. */
export async function verifyEd25519(
  pub: Uint8Array,
  message: Uint8Array,
  signature: Uint8Array,
): Promise<boolean> {
  if (pub.length !== 32 || signature.length !== 64) return false;
  try {
    return await crypto.subtle.verify(
      { name: 'Ed25519' },
      await importKey(pub),
      toBuffer(signature),
      toBuffer(message),
    );
  } catch {
    return false;
  }
}
