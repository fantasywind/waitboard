# CI conditions: skip member PRs, always run the train PR

Goal: member PRs carrying `memberLabel` (default `merge-train`) do not run their own CI; the train PR (title prefix `train:`, no label) runs full CI.
The examples use GitHub Actions; replace `merge-train` with your configured `memberLabel`.

## 1. Add labeled / unlabeled to the trigger events

```yaml
on:
  pull_request:
    # labeled: adding merge-train starts an all-skipped run that cancels the older run still in progress (see concurrency).
    # unlabeled: removing the label (when dropped from a train) reruns full CI.
    # ready_for_review / converted_to_draft: draft PRs do not run CI (see the draft condition below).
    types: [opened, synchronize, reopened, ready_for_review, converted_to_draft, labeled, unlabeled]
```

## 2. Add the same `if:` to every job

```yaml
jobs:
  test:
    # Skip when:
    #   - the PR is a draft
    #   - the PR is a member carrying merge-train (the train PR runs CI for it)
    #   - the event is labeled/unlabeled for some other label (just tagging, must not rerun CI)
    if: >-
      ${{ github.event_name != 'pull_request' || (
        !github.event.pull_request.draft &&
        !contains(github.event.pull_request.labels.*.name, 'merge-train') &&
        !((github.event.action == 'labeled' || github.event.action == 'unlabeled') && github.event.label.name != 'merge-train')
      ) }}
```

Non-`pull_request` events (push, schedule, workflow_dispatch) always run.
To not skip drafts, remove `!github.event.pull_request.draft` (members should still be opened as draft, so the `opened` event does not run CI once for nothing).

## 3. concurrency: other label events must not cancel the real CI

```yaml
concurrency:
  group: ci-${{ github.ref }}${{ (github.event.action == 'labeled' || github.event.action == 'unlabeled') && github.event.label.name != 'merge-train' && format('-{0}', github.run_id) || '' }}
  cancel-in-progress: ${{ github.event_name == 'pull_request' }}
```

The `merge-train` labeled event shares a group with the original run and cancels the older CI still running (intended);
events for other labels use their own group (run_id suffix); otherwise they would cancel the real CI on the same ref.

## 4. The train PR must run full CI

- The train PR title starts with `trainTitlePrefix` and its branch with `trainBranchPrefix`, and it carries **no label**, so the conditions above are always true for it and every job runs.
- It is the only quality gate of the whole mechanism: member CI is skipped, so green depends entirely on it.
- Required checks in branch protection must point at jobs that run on the train PR. On member PRs the jobs are skipped, which GitHub treats as passing; the integrator still confirms the train CI is green before merging.
- If your CI runs only the affected scope (diffing against base), the train diff is the union of all members and is covered naturally.
- For workflows other than `ci.yml` (lint, e2e, ...) add the same `if:`, otherwise member PRs still occupy runners.
- Whether CI runs again after merging into base is independent of the train; decide per repo.
