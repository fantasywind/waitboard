// Which architecture a label or stored name means, and the pure parts of runner groups (RunnerSummary.swift).
// `archText`, `queueText`, `orgText` are text and stay in the host.
export const ARCH_X64 = 'x64';
export const ARCH_ARM64 = 'ARM64';
export const ARCH_OTHER = 'Other';

/** "Linux x64", "linux-x64", "X64", "amd64", "x86_64" -> "x64"; "ARM64", "arm64", "aarch64" -> "ARM64"; anything else -> "Other". */
export function normalizeArch(name: string): string {
  const lower = name.toLowerCase();
  const tokens = lower.split(/[^\p{L}\p{N}]+/u).filter((t) => t !== '');
  if (tokens.some((t) => t === 'arm64' || t === 'aarch64')) return ARCH_ARM64;
  if (
    tokens.some((t) => t === 'x64' || t === 'amd64') ||
    lower.includes('x86-64') ||
    lower.includes('x86_64')
  )
    return ARCH_X64;
  return ARCH_OTHER;
}

/** "org|arch" keys with the arch part normalized and duplicates dropped, so names saved from an older version still match. */
export function normalizeArchKeys(keys: readonly string[]): readonly string[] {
  const normalized = keys.map((key) => {
    const bar = key.lastIndexOf('|');
    return bar < 0 ? key : `${key.slice(0, bar)}|${normalizeArch(key.slice(bar + 1))}`;
  });
  return normalized.filter((k, i) => normalized.indexOf(k) === i);
}

/** The architecture a runner's labels announce (first label that names one), else "Other". */
export function archOfLabels(labels: readonly string[]): string {
  return labels.map(normalizeArch).find((a) => a !== ARCH_OTHER) ?? ARCH_OTHER;
}

export function archOrder(arch: string): number {
  const a = normalizeArch(arch);
  return a === ARCH_X64 ? 0 : a === ARCH_ARM64 ? 1 : 2;
}

/** Architectures of one organization side by side: x64 first, then ARM64, then the rest by name. */
export function sortRunnerGroups<T extends { readonly arch: string }>(groups: readonly T[]): readonly T[] {
  return [...groups].sort(
    (a, b) => archOrder(a.arch) - archOrder(b.arch) || (a.arch < b.arch ? -1 : a.arch > b.arch ? 1 : 0),
  );
}

/** A queue that has waited this long is worth a look (orange on the panel). */
export const QUEUE_ATTENTION_SECONDS = 10 * 60;
