// What the cloud agent keeps in its Durable Object's SQLite, sealed (DESIGN engine 6.5): every item is AES-256-GCM under the Worker secret
// `AGENT_SEAL_KEY`, with the item's name as associated data so a row cannot be moved to another name. Plaintext exists only in memory.
//
// The cipher is @noble/ciphers' `gcm` and not WebCrypto because `KeyStore` (relay-crypto) is synchronous: a key written must be on disk when the
// call returns (the receiver's replay counters, the vault key before its pointer). The output is the same `iv ‖ ciphertext ‖ tag` WebCrypto
// writes, so `core/cloud.ts` can open what this seals and the other way round.
import { gcm } from '@noble/ciphers/aes.js';
import { randomBytes } from '@noble/hashes/utils.js';
import type { KeyStore } from '@waitboard/relay-crypto';
import type { Sql } from '../core/ports';

const IV_BYTES = 12;
const TAG_BYTES = 16;
const encoder = new TextEncoder();

/** The Worker secret: base64 of 32 bytes. Null when it is missing or malformed (the agent then refuses to start). */
export function sealKeyOf(secret: string | null | undefined): Uint8Array | null {
  if (secret === null || secret === undefined || secret.trim() === '') return null;
  try {
    const raw = Uint8Array.from(atob(secret.trim()), (c) => c.charCodeAt(0));
    return raw.length === 32 ? raw : null;
  } catch {
    return null;
  }
}

export function seal(key: Uint8Array, aad: string, plaintext: Uint8Array): Uint8Array {
  const iv = randomBytes(IV_BYTES);
  const ct = gcm(key, iv, encoder.encode(aad)).encrypt(plaintext);
  const out = new Uint8Array(IV_BYTES + ct.length);
  out.set(iv, 0);
  out.set(ct, IV_BYTES);
  return out;
}

/** Null when the data was not sealed under this key and name (or was altered). */
export function open(key: Uint8Array, aad: string, sealed: Uint8Array): Uint8Array | null {
  if (sealed.length < IV_BYTES + TAG_BYTES) return null;
  try {
    return gcm(key, sealed.subarray(0, IV_BYTES), encoder.encode(aad)).decrypt(sealed.subarray(IV_BYTES));
  } catch {
    return null;
  }
}

export const SEALED_TABLE_SQL =
  'CREATE TABLE IF NOT EXISTS ca_sealed (name TEXT PRIMARY KEY, sealed BLOB NOT NULL)';

/** relay-crypto's `KeyStore` over the `ca_sealed` table. A row that does not open (wrong key, altered) reads as absent. */
export class SealedKeyStore implements KeyStore {
  constructor(
    private readonly sql: Sql,
    private readonly key: Uint8Array,
  ) {}

  read(name: string): Uint8Array | null {
    const row = this.sql.all<{ sealed: Uint8Array }>('SELECT sealed FROM ca_sealed WHERE name = ?', name)[0];
    return row === undefined ? null : open(this.key, name, row.sealed);
  }

  write(name: string, data: Uint8Array): void {
    this.sql.run(
      'INSERT OR REPLACE INTO ca_sealed (name, sealed) VALUES (?, ?)',
      name,
      seal(this.key, name, data),
    );
  }

  remove(name: string): void {
    this.sql.run('DELETE FROM ca_sealed WHERE name = ?', name);
  }

  names(): readonly string[] {
    return this.sql.all<{ name: string }>('SELECT name FROM ca_sealed ORDER BY name').map((r) => r.name);
  }
}
