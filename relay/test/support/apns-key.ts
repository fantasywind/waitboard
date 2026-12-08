import { generateKeyPairSync } from 'node:crypto';

type VerifyKey = Awaited<ReturnType<typeof crypto.subtle.importKey>>;

/** A throwaway ES256 key in the .p8 format (PKCS#8 PEM) and its public half for verifying provider tokens. */
export function testP8(): { pem: string; publicKey: Promise<VerifyKey> } {
  const { privateKey, publicKey } = generateKeyPairSync('ec', { namedCurve: 'P-256' });
  const pem = privateKey.export({ type: 'pkcs8', format: 'pem' }).toString();
  const spki = publicKey.export({ type: 'spki', format: 'der' });
  return {
    pem,
    publicKey: crypto.subtle.importKey('spki', spki, { name: 'ECDSA', namedCurve: 'P-256' }, false, [
      'verify',
    ]),
  };
}

/** Verifies `header.claims.signature` and returns the decoded header and claims, or null when the signature is wrong. */
export async function verifyJwt(
  jwt: string,
  publicKey: VerifyKey,
): Promise<{ header: Record<string, unknown>; claims: Record<string, unknown> } | null> {
  const [h, c, s] = jwt.split('.');
  if (!h || !c || !s) return null;
  const sig = Buffer.from(s, 'base64url');
  const ok = await crypto.subtle.verify(
    { name: 'ECDSA', hash: 'SHA-256' },
    publicKey,
    sig,
    new TextEncoder().encode(`${h}.${c}`),
  );
  if (!ok || sig.length !== 64) return null;
  return {
    header: JSON.parse(Buffer.from(h, 'base64url').toString()) as Record<string, unknown>,
    claims: JSON.parse(Buffer.from(c, 'base64url').toString()) as Record<string, unknown>,
  };
}
