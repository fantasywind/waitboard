// Whose train comments are believed (TrainLog.trustedAuthors in Swift).
import type { TrainData } from './trainData';

/** The accounts whose train comments are believed: authors of train PRs and known integrators, lowercased. Anyone can comment on a PR. */
export function trustedTrainAuthors(
  data: TrainData | undefined,
  integrators: Iterable<string> = [],
): ReadonlySet<string> {
  return new Set(
    [data?.train?.author, data?.closedTrainAuthor, ...integrators].flatMap((a) =>
      a === undefined || a === '' ? [] : [a.toLowerCase()],
    ),
  );
}
