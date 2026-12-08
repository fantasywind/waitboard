// Raw deflate (RFC 1951), as Sources/WaitBoardCore/Deflate.swift: no zlib or gzip header, inflate capped so a hostile blob cannot
// exhaust memory (requirement 8).
import { deflateSync, Inflate } from 'fflate';

export const MAX_INFLATE = 32 << 20;

export const deflateRaw = (input: Uint8Array): Uint8Array => deflateSync(input, { level: 6 });

/** Throws `tooLarge` past `maxSize` and `corrupt` for a stream that is not valid or not complete. */
export function inflateRaw(input: Uint8Array, maxSize: number = MAX_INFLATE): Uint8Array {
  const chunks: Uint8Array[] = [];
  let total = 0;
  let over = false;
  let finished = false;
  const stream = new Inflate((chunk, final) => {
    total += chunk.length;
    if (total > maxSize) over = true;
    else chunks.push(chunk);
    if (final) finished = true;
  });
  try {
    // feed in slices so a bomb is noticed long before it is fully expanded
    for (let at = 0; at < input.length && !over; at += 4096) {
      stream.push(input.subarray(at, Math.min(input.length, at + 4096)), at + 4096 >= input.length);
    }
    if (input.length === 0) stream.push(input, true);
  } catch {
    throw new Error('corrupt');
  }
  if (over) throw new Error('tooLarge');
  if (!finished) throw new Error('corrupt');
  const out = new Uint8Array(total);
  let at = 0;
  for (const c of chunks) {
    out.set(c, at);
    at += c.length;
  }
  return out;
}
