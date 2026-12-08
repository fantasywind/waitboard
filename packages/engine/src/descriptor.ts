// Message descriptors (DESIGN 0, 3.5): what to say, not how. `key` is the English source string of `Localizable.strings` wherever one
// exists, `args` are in the order of its placeholders; the host renders `LF(key, args...)`.
// Durations and clock times are passed as numbers with the format the host should apply (`Fmt.*`, its own time zone).

/** A number the host formats: `duration` ("5 min"), `estimate` ("about 18 min"), `approx` ("18 min"), `clock` ("1 min 20 sec"), `time` (HH:mm, `value` = epoch ms), `dayTime` (see `ref`). */
export interface FmtArg {
  readonly fmt: 'duration' | 'estimate' | 'approx' | 'clock' | 'time' | 'dayTime';
  readonly value: number;
  /** `dayTime` only: "HH:mm" when `value` falls on the same day as `ref`, else "M/d HH:mm" (epoch ms, the host's calendar). */
  readonly ref?: number;
}

/** Items the host joins with its list separator (", " or "、"). */
export interface ListArg {
  readonly list: readonly DescriptorArg[];
}

export type DescriptorArg = string | number | boolean | FmtArg | ListArg | Descriptor;

export interface Descriptor {
  readonly key: string;
  readonly args?: readonly DescriptorArg[];
}

export const desc = (key: string, ...args: readonly DescriptorArg[]): Descriptor =>
  args.length === 0 ? { key } : { key, args };

/** Text that is data (a repo name, a check name, a GitHub title): rendered as it is. */
export const literal = (text: string): Descriptor => ({ key: '%@', args: [text] });

export const fmt = (kind: FmtArg['fmt'], value: number, ref?: number): FmtArg =>
  ref === undefined ? { fmt: kind, value } : { fmt: kind, value, ref };

/** "status · detail": the parts the host joins with " · " after rendering (empty parts are dropped by the host). */
export type DescriptorParts = readonly Descriptor[];

export const isDescriptor = (v: DescriptorArg): v is Descriptor => typeof v === 'object' && 'key' in v;
export const isListArg = (v: DescriptorArg): v is ListArg => typeof v === 'object' && 'list' in v;
export const list = (...items: readonly DescriptorArg[]): ListArg => ({ list: items });
/** A literal empty text: the same as no text at all. */
export const isBlank = (d: Descriptor): boolean => d.key === '%@' && d.args?.length === 1 && d.args[0] === '';
