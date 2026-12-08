// The agent's identity, vault keys and trust record in one JSON file (`/data/identity.json`), in exactly the format Swift `FileKeyStore` writes:
// an object of name to base64url (no padding), mode 0600, in a directory of mode 0700. An agent upgraded from the Swift build keeps its identity.
import {
  chmodSync,
  closeSync,
  existsSync,
  fsyncSync,
  mkdirSync,
  openSync,
  readFileSync,
  renameSync,
  unlinkSync,
  writeSync,
} from 'node:fs';
import { randomUUID } from 'node:crypto';
import { basename, dirname, join } from 'node:path';
import { base64urlDecode, base64urlEncode, type KeyStore } from '@waitboard/relay-crypto';

type Items = Readonly<Record<string, string>>;

const isItems = (v: unknown): v is Items =>
  typeof v === 'object' &&
  v !== null &&
  !Array.isArray(v) &&
  Object.values(v).every((x) => typeof x === 'string');

export class FileKeyStore implements KeyStore {
  constructor(private readonly path: string) {}

  /** The directory the file lives in: created (0700) if needed and forced to 0700 if it exists with another mode. Call it at start-up. */
  secureDirectory(): void {
    const dir = dirname(this.path);
    mkdirSync(dir, { recursive: true, mode: 0o700 });
    chmodSync(dir, 0o700);
  }

  /**
   * A missing file is an empty store; a file that cannot be read or does not parse is an error (an empty answer would look like "never enrolled"
   * and a later write would then replace the real keys).
   */
  private load(): Items {
    if (!existsSync(this.path)) return {};
    const parsed: unknown = JSON.parse(readFileSync(this.path, 'utf8'));
    if (!isItems(parsed)) throw new Error('identity.json is not a map of strings');
    return parsed;
  }

  /** The private file is created exclusively with its final mode, filled, synced and renamed over the old one. */
  private save(items: Items): void {
    const dir = dirname(this.path);
    mkdirSync(dir, { recursive: true, mode: 0o700 });
    const tmp = join(dir, `.${basename(this.path)}.${randomUUID()}.tmp`);
    const fd = openSync(tmp, 'wx', 0o600);
    let done = false;
    try {
      const data = Buffer.from(JSON.stringify(items), 'utf8');
      let offset = 0;
      while (offset < data.length) offset += writeSync(fd, data, offset, data.length - offset);
      fsyncSync(fd);
      closeSync(fd);
      renameSync(tmp, this.path);
      done = true;
    } finally {
      if (!done) {
        try {
          closeSync(fd);
        } catch {
          // already closed
        }
        try {
          unlinkSync(tmp);
        } catch {
          // already gone
        }
      }
    }
  }

  read(name: string): Uint8Array | null {
    const v = this.load()[name];
    return v === undefined ? null : base64urlDecode(v);
  }

  write(name: string, data: Uint8Array): void {
    this.save({ ...this.load(), [name]: base64urlEncode(data) });
  }

  remove(name: string): void {
    const items = this.load();
    if (!(name in items)) return;
    const { [name]: _gone, ...rest } = items;
    this.save(rest);
  }

  names(): readonly string[] {
    return Object.keys(this.load());
  }
}
