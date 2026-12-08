// Classification of merge train comments (TrainNote.swift; see plugins/merge-train/skills/adopt-merge-train/kit/train.mjs for the wording).
// Two generations of wording are understood: the English one the kit emits since 0.2.0, and the Chinese one older integrators still post.
// The one-line summaries are descriptors; the host renders them in the system language.
import { desc, literal } from './descriptor';
import type { Descriptor } from './descriptor';

const ENGLISH_DROP_PREFIX = 'Merge train removed this PR';

/** Whether the comment says the PR was taken off the train (either wording). */
export const isRemoval = (note: string): boolean =>
  note.includes('移出') || note.toLowerCase().includes('removed this pr');

const NEWLINE = /[\n\v\f\r\u0085\u2028\u2029]/;
const trimWhitespace = (s: string): string => s.replace(/^[ \t]+|[ \t]+$/g, '');
const trimSeparators = (s: string): string => s.replace(/^[：: ]+|[：: ]+$/g, '');

/** First non-empty line (Swift `split(whereSeparator: \.isNewline).first`). */
export const firstLine = (text: string): string => text.split(NEWLINE).find((l) => l !== '') ?? '';

export function stripEmoji(text: string): string {
  return trimWhitespace(text.replace(/\p{Emoji_Presentation}|️|[\u{1F000}-\u{10FFFF}]/gu, ''));
}

export function firstSentence(text: string): string {
  const chars = Array.from(text);
  const stop = chars.findIndex((c, i) => {
    if (c === '。' || c === '：' || c === ':') return true;
    if (c !== '.') return false;
    const next = chars[i + 1];
    return next === undefined || /\s/.test(next);
  });
  return trimWhitespace((stop < 0 ? chars : chars.slice(0, stop)).join(''));
}

export function prNumbers(text: string): readonly number[] {
  const found = Array.from(text.matchAll(/#(\d+)/g)).map((m) => Number(m[1]));
  return found.filter((n, i) => found.indexOf(n) === i);
}

/** "🚂 Boarded merge train #120 (url). ..." (or the older Chinese wording) -> "Train #120"; other wording falls back to its first sentence without emoji. */
export function boardedText(note: string): Descriptor {
  const m = /^\s*🚂\s*(?:Boarded merge train|搭上列車)\s*#(\d+)/.exec(note);
  if (m !== null) return desc('Train #%@', m[1] as string);
  // Older Chinese-language integrators posted the boarding note with only the train PR URL.
  const u = /\/pull\/(\d+)/.exec(note);
  if (u !== null) return desc('Train #%@', u[1] as string);
  return literal(firstSentence(stripEmoji(note)));
}

const conflictLine = (numbers: readonly number[]): Descriptor =>
  desc('Conflicts with %@', numbers.map((n) => `#${n}`).join(' '));

/** "Conflicts with main or train members (#130 #131):" -> "Conflicts with #130 #131"; "(none)" -> "Conflicts with main" */
function englishConflict(reason: string): Descriptor | null {
  const m = /^Conflicts with (\S+) or train members \(([^)]*)\)/i.exec(reason);
  if (m === null) return null;
  const numbers = prNumbers(m[2] as string);
  return numbers.length === 0 ? desc('Conflicts with %@', m[1] as string) : conflictLine(numbers);
}

function conflict(reason: string): Descriptor | null {
  const english = englishConflict(reason);
  if (english !== null) return english;
  const at = reason.indexOf('衝突');
  if (at < 0) return null;
  const numbers = prNumbers(reason.slice(0, at));
  return numbers.length === 0 ? null : conflictLine(numbers);
}

/** "Base is `develop`, not `main` (...)" -> "Base is not main" */
function baseText(reason: string): Descriptor | null {
  const m = /^Base is `?[^`,]+`?,\s*not `?([^`\s(]+)`?/i.exec(reason);
  return m === null ? null : desc('Base is not %@', m[1] as string);
}

function trainFailure(reason: string): Descriptor | null {
  const en = /^Train\s*#(\d+) CI failed\s*\(([^)]+)\)/i.exec(reason);
  if (en !== null) return desc('Train #%1$@: %2$@ failed', en[1] as string, en[2] as string);
  const zh = /(?:合併)?列車\s*#(\d+)\s*的\s*(.+?)\s*失敗/.exec(reason);
  return zh === null ? null : desc('Train #%1$@: %2$@ failed', zh[1] as string, zh[2] as string);
}

/**
 * Why a PR left the train, in one short line: "Conflicts with #130 #131", "Train #121: test failed".
 * Anything it does not recognise falls back to the comment's first sentence without emoji.
 */
export function dropReason(body: string): Descriptor {
  const first = stripEmoji(firstLine(body));
  const marker = first.indexOf('移出');
  const reason = first.startsWith(ENGLISH_DROP_PREFIX)
    ? trimSeparators(first.slice(ENGLISH_DROP_PREFIX.length))
    : marker >= 0 && Array.from(first.slice(0, marker)).length <= 12
      ? // Older Chinese-language integrators open with a removal phrase that ends in this keyword.
        trimSeparators(first.slice(marker + '移出'.length))
      : first;
  return (
    conflict(reason) ??
    trainFailure(reason) ??
    baseText(reason) ??
    literal(firstSentence(reason === '' ? first : reason))
  );
}
