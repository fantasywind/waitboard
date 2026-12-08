// A test-only English renderer for descriptors: the Swift host renders them with `LF(key, args...)` and `Fmt.*`; this applies the same
// printf rules and the English `Fmt` wording so tests can assert whole lines. Times render in UTC.
import { isDescriptor, isListArg } from '../../src/descriptor';
import type { Descriptor, DescriptorArg } from '../../src/descriptor';

const two = (n: number): string => String(n).padStart(2, '0');

export const fmtDuration = (seconds: number): string => {
  const s = Math.max(0, Math.floor(seconds));
  if (s < 60) return `${s} sec`;
  const m = Math.floor(s / 60);
  if (m < 60) return `${m} min`;
  const h = Math.floor(m / 60);
  return h < 48 ? `${h} hr` : `${Math.floor(h / 24)} d`;
};
export const fmtApprox = (seconds: number): string => {
  const m = Math.max(1, Math.round(seconds / 60));
  return m < 60 ? `${m} min` : `${Math.floor(m / 60)} hr`;
};
export const fmtClock = (seconds: number): string => {
  const s = Math.max(0, Math.round(seconds));
  return s < 60 ? `${s} sec` : `${Math.floor(s / 60)} min ${two(s % 60)} sec`;
};
const hhmm = (ms: number): string => {
  const d = new Date(ms);
  return `${two(d.getUTCHours())}:${two(d.getUTCMinutes())}`;
};
const sameDay = (a: number, b: number): boolean => Math.floor(a / 86_400_000) === Math.floor(b / 86_400_000);

function renderArg(a: DescriptorArg): string {
  if (typeof a === 'string') return a;
  if (typeof a === 'number' || typeof a === 'boolean') return String(a);
  if (isDescriptor(a)) return render(a);
  if (isListArg(a)) return a.list.map(renderArg).join(', ');
  switch (a.fmt) {
    case 'duration':
      return fmtDuration(a.value);
    case 'estimate':
      return `about ${fmtApprox(a.value)}`;
    case 'approx':
      return fmtApprox(a.value);
    case 'clock':
      return fmtClock(a.value);
    case 'time':
      return hhmm(a.value);
    case 'dayTime': {
      if (a.ref !== undefined && sameDay(a.value, a.ref)) return hhmm(a.value);
      const d = new Date(a.value);
      return `${d.getUTCMonth() + 1}/${d.getUTCDate()} ${hhmm(a.value)}`;
    }
  }
}

/** `%@`, `%d`, `%1$@`, `%2$d` and `%%` as `String(format:)` reads them. */
/** Keys of Localizable.strings that are not their own English text (Loc.englishFallback). */
const ENGLISH_KEYS: Readonly<Record<string, string>> = {
  'fmt.clauseSeparator': ', ',
  'fmt.paren': ' (%@)',
  'list.separator': ', ',
  'queue.wait': '%@',
  'runner.count': '%1$@ %2$@',
  'legend.hours': '%@ h',
  'tip.times': '%1$@ started · %2$@ · waited %3$@',
  'tip.runner': '%1$@ · %2$d runners then',
};

export function render(d: Descriptor): string {
  const args = d.args ?? [];
  const format = ENGLISH_KEYS[d.key] ?? d.key;
  let next = 0;
  return format.replace(/%(?:(\d+)\$)?([@d%])/g, (_m, pos: string | undefined, kind: string) => {
    if (kind === '%') return '%';
    const index = pos === undefined ? next++ : Number(pos) - 1;
    const a = args[index];
    return a === undefined ? '' : renderArg(a);
  });
}

/** `Copy.status`: parts joined with " · ", empty ones dropped. */
export const renderStatus = (parts: readonly Descriptor[]): string =>
  parts
    .map(render)
    .filter((p) => p !== '')
    .join(' · ');
