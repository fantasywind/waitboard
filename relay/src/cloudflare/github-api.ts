// The GitHub API base of the cloud agent. The agent's token goes wherever this points, so it names only two kinds of place: api.github.com, or this
// machine over plain http (local runs against a fake). GitHub Enterprise Server is a separate, explicit setting.
const GITHUB_API_DEFAULT = 'https://api.github.com';

const isLocal = (u: URL): boolean =>
  u.hostname === 'localhost' || u.hostname === '127.0.0.1' || u.hostname === '[::1]';

const parse = (raw: string | undefined): URL | null => {
  const text = raw?.trim();
  if (text === undefined || text === '') return null;
  try {
    return new URL(text);
  } catch {
    return null;
  }
};

export function githubApiOf(env: {
  readonly WB_GITHUB_API?: string | undefined;
  readonly WB_GITHUB_ENTERPRISE_API?: string | undefined;
}): string {
  // an Enterprise Server the owner chose on purpose (https only)
  const ghes = parse(env.WB_GITHUB_ENTERPRISE_API);
  if (ghes !== null && ghes.protocol === 'https:') return ghes.href.replace(/\/$/, '');
  const u = parse(env.WB_GITHUB_API);
  if (u === null) return GITHUB_API_DEFAULT;
  if (u.protocol === 'http:' && isLocal(u)) return u.href.replace(/\/$/, '');
  if (u.protocol === 'https:' && u.hostname === 'api.github.com') return GITHUB_API_DEFAULT;
  return GITHUB_API_DEFAULT;
}
